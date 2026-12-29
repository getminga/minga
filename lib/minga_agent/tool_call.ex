defmodule MingaAgent.ToolCall do
  @moduledoc """
  A single tool call in the agent conversation.

  Tracks the tool's identity (id, name, args), its execution lifecycle
  (status, result, error state, timing), and display state (collapsed).

  Mutation methods live here so consumers don't scatter `%{tc | ...}`
  updates across 11 files. Each method encodes a domain transition:
  `complete/2` records success, while failure, denial, cancellation and approval
  expiry retain distinct terminal facts. Ordinary late events never reopen a call.
  """

  alias MingaAgent.Redaction
  alias MingaAgent.ShellRules
  alias MingaAgent.Tool.Output
  alias MingaAgent.ToolApproval.Preview

  @http_reason_phrases %{
    301 => "Moved Permanently",
    302 => "Found",
    304 => "Not Modified",
    307 => "Temporary Redirect",
    308 => "Permanent Redirect",
    400 => "Bad Request",
    401 => "Unauthorized",
    402 => "Payment Required",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    408 => "Request Timeout",
    409 => "Conflict",
    410 => "Gone",
    413 => "Payload Too Large",
    414 => "URI Too Long",
    415 => "Unsupported Media Type",
    422 => "Unprocessable Content",
    429 => "Too Many Requests",
    451 => "Unavailable For Legal Reasons",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    502 => "Bad Gateway",
    503 => "Service Unavailable",
    504 => "Gateway Timeout"
  }

  @fetch_failure_patterns [
    {"request timed out", "Timed out"},
    {": :timeout", "Timed out"},
    {": :connect_timeout", "Timed out"},
    {"DNS lookup failed for ", "DNS lookup failed"},
    {": DNS lookup failed", "DNS lookup failed"},
    {": :nxdomain", "DNS lookup failed"},
    {"blocked URL host:", "Blocked host"},
    {"blocked resolved URL host:", "Blocked host"},
    {"unsupported URL scheme:", "Unsupported URL scheme"},
    {"url must include http:// or https://", "Invalid URL"},
    {"invalid URL:", "Invalid URL"},
    {"url is required", "URL is required"},
    {"timeout_ms must be", "Invalid timeout"},
    {"max_bytes must be", "Invalid output limit"},
    {"fetch failed: invalid HTTP response", "Invalid HTTP response"},
    {"retention_unavailable", "Couldn’t save response"}
  ]

  @edit_tools ~w(edit_file write_file)

  @typedoc "Tool call execution status."
  @type status :: :running | :complete | :denied | :cancelled | :error
  @type outcome :: :complete | :denied | :cancelled | :error
  @type terminal_reason :: :approval_timeout | :no_working_folder | :before_execution | nil
  @type diff_counts :: {added :: non_neg_integer(), removed :: non_neg_integer()}

  @typedoc "Exact historical file receipt for a successfully committed tool occurrence."
  @type source :: %{identity: MingaAgent.Tool.Invocation.key(), path: String.t()}

  defguardp valid_terminal_outcome?(outcome, reason)
            when (is_nil(reason) and outcome in [:complete, :denied, :cancelled, :error]) or
                   (outcome == :error and reason == :approval_timeout) or
                   (outcome == :denied and reason == :no_working_folder) or
                   (outcome == :cancelled and reason == :before_execution)

  @typedoc "Scope that auto-approved this tool call."
  @type auto_approved_scope :: :session | :turn

  @typedoc "A tool call."
  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          args: map(),
          invocation_key: MingaAgent.Tool.Invocation.key() | nil,
          source: source() | nil,
          status: status(),
          terminal_reason: terminal_reason(),
          recovery_text: String.t() | nil,
          result: String.t(),
          output: Output.t() | nil,
          is_error: boolean(),
          collapsed: boolean(),
          auto_approved_scope: auto_approved_scope() | nil,
          preview: Preview.t() | nil,
          diff_counts: diff_counts() | nil,
          started_at: integer() | nil,
          started_at_unix_ms: non_neg_integer() | nil,
          duration_ms: non_neg_integer() | nil,
          failure_summary: String.t() | nil
        }

  @enforce_keys [:id, :name]
  defstruct id: nil,
            name: nil,
            args: %{},
            invocation_key: nil,
            source: nil,
            status: :running,
            terminal_reason: nil,
            recovery_text: nil,
            result: "",
            output: nil,
            is_error: false,
            collapsed: true,
            auto_approved_scope: nil,
            preview: nil,
            diff_counts: nil,
            started_at: nil,
            started_at_unix_ms: nil,
            duration_ms: nil,
            failure_summary: nil

  @doc "Creates a running tool call, optionally linked to its live invocation."
  @spec new(String.t(), String.t(), map(), MingaAgent.Tool.Invocation.key() | nil) :: t()
  def new(id, name, args \\ %{}, invocation_key \\ nil) when is_binary(id) and is_binary(name) do
    %__MODULE__{
      id: id,
      name: name,
      args: args,
      invocation_key: invocation_key,
      started_at: System.monotonic_time(:millisecond),
      started_at_unix_ms: System.system_time(:millisecond)
    }
  end

  @doc "Reserves a transcript row before the provider starts executing the tool."
  @spec waiting(String.t(), String.t(), map(), MingaAgent.Tool.Invocation.key() | nil) :: t()
  def waiting(id, name, args, invocation_key) when is_binary(id) and is_binary(name) do
    %__MODULE__{id: id, name: name, args: args, invocation_key: invocation_key}
  end

  @doc "Installs the execution clocks once; duplicate or late signals do not change the call."
  @spec begin_execution(t(), integer(), non_neg_integer()) :: t()
  def begin_execution(%__MODULE__{status: :running, started_at: nil} = tc, monotonic_ms, unix_ms)
      when is_integer(monotonic_ms) and is_integer(unix_ms) and unix_ms >= 0 do
    %{tc | started_at: monotonic_ms, started_at_unix_ms: unix_ms}
  end

  def begin_execution(%__MODULE__{} = tc, _monotonic_ms, _unix_ms), do: tc

  @doc "Distinguishes actual execution from an unfinished call still waiting to start."
  @spec executing?(t()) :: boolean()
  def executing?(%__MODULE__{status: :running, started_at: start}), do: is_integer(start)
  def executing?(%__MODULE__{}), do: false

  @doc false
  @spec restore(keyword()) :: t()
  def restore(attrs) when is_list(attrs), do: struct!(__MODULE__, attrs)

  @doc "Binds the admitted file receipt to its exact completed invocation."
  @spec bind_source(t(), source() | nil) :: t()
  def bind_source(
        %__MODULE__{status: :complete, invocation_key: identity, source: nil} = tc,
        %{identity: identity, path: path} = source
      )
      when is_tuple(identity) and is_binary(path) and byte_size(path) > 0,
      do: %{tc | source: source}

  def bind_source(%__MODULE__{} = tc, _source), do: tc

  @doc "Resets legacy provider clocks on approval; calls that report execution separately still wait."
  @spec approve_execution(t()) :: t()
  def approve_execution(%__MODULE__{status: :running, started_at: start} = tc)
      when is_integer(start) do
    %{
      tc
      | started_at: System.monotonic_time(:millisecond),
        started_at_unix_ms: System.system_time(:millisecond)
    }
  end

  def approve_execution(%__MODULE__{} = tc), do: tc

  @doc "Records successful completion without reopening a terminal call."
  @spec complete(t(), String.t(), Output.t() | nil) :: t()
  def complete(tc, result, output \\ nil), do: finish(tc, :complete, nil, result, output)

  @doc "Records an execution failure without inventing its cause."
  @spec error(t(), String.t(), Output.t() | nil) :: t()
  def error(tc, result, output \\ nil), do: finish(tc, :error, nil, result, output)

  @doc "Records a known pre-execution refusal."
  @spec deny(t(), String.t(), Output.t() | nil) :: t()
  def deny(tc, result, output \\ nil), do: finish(tc, :denied, nil, result, output)

  @doc "Records that a call could not start because the conversation has no working folder."
  @spec refuse_without_folder(t(), String.t(), Output.t() | nil, String.t() | nil) :: t()
  def refuse_without_folder(tc, result, output \\ nil, authored_text \\ nil),
    do: finish(tc, :denied, :no_working_folder, result, output, authored_text)

  @doc "Returns the exact authored text for this folder-blocked call, if known."
  @spec recovery_text(t()) :: String.t() | nil
  def recovery_text(%__MODULE__{status: :denied, terminal_reason: :no_working_folder} = tc),
    do: tc.recovery_text

  def recovery_text(%__MODULE__{}), do: nil

  @doc "Records known cancellation, not an indeterminate admitted effect."
  @spec cancel(t(), String.t(), Output.t() | nil) :: t()
  def cancel(tc, result, output \\ nil), do: finish(tc, :cancelled, nil, result, output)

  @doc "Records approval expiry as an error without an execution duration."
  @spec expire_approval(t(), String.t(), Output.t() | nil) :: t()
  def expire_approval(tc, result, output \\ nil),
    do: finish(tc, :error, :approval_timeout, result, output)

  @doc "Records uncertain result persistence, not an invented execution outcome or duration."
  @spec result_persistence_failed(t(), String.t(), Output.t() | nil) :: t()
  def result_persistence_failed(%__MODULE__{status: :running} = tc, explanation, output)
      when is_binary(explanation) and (is_struct(output, Output) or is_nil(output)) do
    %{
      tc
      | status: :error,
        terminal_reason: nil,
        result: explanation,
        output: output,
        is_error: true,
        collapsed: true,
        duration_ms: nil
    }
  end

  def result_persistence_failed(%__MODULE__{status: status} = tc, _explanation, _output)
      when status in [:complete, :denied, :cancelled, :error], do: tc

  @doc "Marks interrupted execution as uncertain, preserving captured output and expansion."
  @spec abort(t()) :: t()
  def abort(%__MODULE__{status: :running} = tc) do
    %{
      tc
      | status: :error,
        terminal_reason: nil,
        result: aborted_text(tc.result),
        is_error: true,
        duration_ms: terminal_duration(tc, :error, nil)
    }
  end

  def abort(%__MODULE__{status: status} = tc)
      when status in [:complete, :denied, :cancelled, :error],
      do: tc

  @doc """
  Marks a call the user stopped mid-run: it is cancelled, not failed, and keeps its captured output and expansion. Its outcome may still be uncertain; the transcript says it was stopped.
  """
  @spec stop(t()) :: t()
  def stop(%__MODULE__{status: :running} = tc) do
    %{
      tc
      | status: :cancelled,
        terminal_reason: nil,
        result: stopped_text(tc.result),
        is_error: true,
        duration_ms: terminal_duration(tc, :cancelled, nil)
    }
  end

  def stop(%__MODULE__{status: status} = tc)
      when status in [:complete, :denied, :cancelled, :error],
      do: tc

  @doc """
  Marks a running call the user stopped with the result it ends with, for a call whose outcome is certain: a file edit dropped while it waited for the user to save was never made.
  """
  @spec stop(t(), String.t()) :: t()
  def stop(%__MODULE__{status: :running} = tc, result) when is_binary(result) do
    %{
      tc
      | status: :cancelled,
        terminal_reason: nil,
        result: result,
        is_error: true,
        duration_ms: terminal_duration(tc, :cancelled, nil)
    }
  end

  def stop(%__MODULE__{} = tc, _result), do: stop(tc)

  defp stopped_text(""), do: "stopped"
  defp stopped_text(partial), do: "stopped\n\n" <> partial

  defp aborted_text(""), do: "aborted"
  defp aborted_text(partial), do: "aborted\n\n" <> partial

  @doc "Installs explicitly reconciled durable truth, preserving display state."
  @spec reconcile(t(), outcome(), terminal_reason(), String.t(), Output.t() | nil) :: t()
  @spec reconcile(
          t(),
          outcome(),
          terminal_reason(),
          String.t(),
          Output.t() | nil,
          String.t() | nil
        ) ::
          t()
  def reconcile(%__MODULE__{} = tc, outcome, reason, result, output, authored_text \\ nil)
      when valid_terminal_outcome?(outcome, reason) and
             is_binary(result) and (is_struct(output, Output) or is_nil(output)) do
    %{
      tc
      | status: outcome,
        source: if(outcome == :complete, do: tc.source),
        diff_counts: if(outcome == :complete, do: tc.diff_counts),
        terminal_reason: reason,
        recovery_text: if(reason == :no_working_folder, do: authored_text || recovery_text(tc)),
        result: result,
        output: output,
        collapsed: terminal_collapsed(tc, outcome, reason),
        is_error: outcome != :complete,
        duration_ms: terminal_duration(tc, outcome, reason),
        failure_summary: failure_summary(tc, outcome, reason, result, output)
    }
  end

  @doc "Reconciles proven non-execution without counting pre-execution waiting as execution."
  @spec reconcile_not_executed(t(), String.t(), Output.t() | nil) :: t()
  def reconcile_not_executed(%__MODULE__{} = tc, result, output)
      when is_binary(result) and (is_struct(output, Output) or is_nil(output)) do
    %{
      tc
      | status: :error,
        source: nil,
        diff_counts: nil,
        terminal_reason: nil,
        recovery_text: nil,
        result: result,
        output: output,
        is_error: true,
        duration_ms: nil,
        failure_summary: nil
    }
  end

  @spec failure_summary(t(), outcome(), terminal_reason(), String.t(), Output.t() | nil) ::
          String.t() | nil
  defp failure_summary(
         %__MODULE__{name: "shell", args: args},
         :error,
         nil,
         _result,
         %Output{job_verdict: {:failed, code}, view: view}
       )
       when is_integer(code) and code != 0 do
    case test_failure_count(args, view) do
      nil -> "Exit status #{code}"
      1 -> "1 failure"
      count -> "#{count} failures"
    end
  end

  defp failure_summary(
         %__MODULE__{name: "shell"},
         :error,
         nil,
         _result,
         %Output{job_verdict: {:timeout, nil}}
       ),
       do: "Timed out"

  defp failure_summary(%__MODULE__{name: "fetch_url"}, :error, nil, result, _output) do
    fetch_url_failure_summary(result)
  end

  # Output's live job verdict is not encoded. Keep the summary when reconciling the same
  # saved error after a restart rather than trying to reconstruct it from untyped output.
  defp failure_summary(
         %__MODULE__{status: :error, terminal_reason: reason, result: result, output: output} = tc,
         :error,
         reason,
         result,
         output
       ),
       do: tc.failure_summary

  defp failure_summary(_tc, _outcome, _reason, _result, _output), do: nil

  @doc """
  Summarizes a `fetch_url` error string for the collapsed activity row.

  Returns `nil` when the message is empty or carries no useful reason.
  """
  @spec fetch_url_failure_summary(String.t()) :: String.t() | nil
  def fetch_url_failure_summary(message) when is_binary(message) do
    case String.trim(message) do
      "" -> nil
      trimmed -> classify_fetch_failure(trimmed)
    end
  end

  def fetch_url_failure_summary(_other), do: nil

  @spec classify_fetch_failure(String.t()) :: String.t() | nil
  defp classify_fetch_failure(trimmed) do
    with nil <- http_failure_summary(trimmed),
         nil <- known_fetch_failure(trimmed),
         nil <- fetch_failure_reason(trimmed) do
      fallback_fetch_failure_summary(trimmed)
    end
  end

  @spec http_failure_summary(String.t()) :: String.t() | nil
  defp http_failure_summary(message) do
    case Regex.run(~r/^fetch failed with HTTP (\d{3})\b/, message) do
      [_, code_str] ->
        code = String.to_integer(code_str)

        case Map.fetch(@http_reason_phrases, code) do
          {:ok, reason} -> "#{code} #{reason}"
          :error -> "HTTP #{code}"
        end

      nil ->
        nil
    end
  end

  @spec known_fetch_failure(String.t()) :: String.t() | nil
  defp known_fetch_failure(message) do
    Enum.find_value(@fetch_failure_patterns, fn {fragment, label} ->
      if String.contains?(message, fragment), do: label
    end)
  end

  @spec fetch_failure_reason(String.t()) :: String.t() | nil
  defp fetch_failure_reason(message) do
    case Regex.run(~r/^failed to fetch \S+:\s*(.+)\z/s, message) do
      [_, raw_reason] -> raw_reason |> String.trim() |> humanize_fetch_reason()
      nil -> nil
    end
  end

  @spec humanize_fetch_reason(String.t()) :: String.t()
  defp humanize_fetch_reason(""), do: "Fetch failed"
  defp humanize_fetch_reason(":econnrefused"), do: "Connection refused"
  defp humanize_fetch_reason(":econnreset"), do: "Connection reset"
  defp humanize_fetch_reason(":closed"), do: "Connection closed"
  defp humanize_fetch_reason(":ehostunreach"), do: "Host unreachable"
  defp humanize_fetch_reason(":enetunreach"), do: "Network unreachable"
  defp humanize_fetch_reason(":nxdomain"), do: "DNS lookup failed"
  defp humanize_fetch_reason(":timeout"), do: "Timed out"
  defp humanize_fetch_reason(":connect_timeout"), do: "Timed out"
  defp humanize_fetch_reason(reason), do: fallback_fetch_failure_summary(reason) || "Fetch failed"

  @spec fallback_fetch_failure_summary(String.t()) :: String.t() | nil
  defp fallback_fetch_failure_summary(text) do
    summary =
      text
      |> Redaction.redact_string()
      |> String.split(["\r\n", "\n", "\r"], parts: 2)
      |> hd()
      |> String.trim()

    cond do
      summary == "" -> nil
      String.length(summary) > 60 -> String.slice(summary, 0, 59) <> "…"
      true -> summary
    end
  end

  @spec test_failure_count(map(), String.t()) :: pos_integer() | nil
  defp test_failure_count(%{"command" => command}, view) when is_binary(command) do
    if ShellRules.analyze(command) == {:ok, [["mix", "test"]]} do
      view
      |> String.replace(~r/\e\[[0-9;]*m/, "")
      |> String.replace(~r/\n\[exit code: \d+\]\s*\z/, "")
      |> String.trim_trailing()
      |> ex_unit_failures()
    end
  end

  defp test_failure_count(_args, _view), do: nil

  # ExUnit 1.20 prints the passing fraction above its Failed line; older ExUnit
  # prints the count directly. Only a final summary, not a line in the test log, qualifies.
  @spec ex_unit_failures(String.t()) :: pos_integer() | nil
  defp ex_unit_failures(text) do
    case Regex.run(~r/(?:\A|\n)Result: (\d+)\/(\d+) passed[^\r\n]*\r?\nFailed: [^\r\n]+\z/, text) do
      [_, passed, total] ->
        count = String.to_integer(total) - String.to_integer(passed)
        if count > 0, do: count

      nil ->
        case Regex.run(
               ~r/(?:\A|\n)(?:\d+ (?:doctests?|properties|property|tests?), )+([1-9]\d*) failures?(?:, \d+ (?:invalid|skipped|excluded))*\z/,
               text
             ) do
          [_, count] -> String.to_integer(count)
          nil -> nil
        end
    end
  end

  @doc "Reads canonical saved outcomes; legacy defaults belong only to the versioned reader."
  @spec saved_outcome(map()) ::
          {:ok, outcome(), terminal_reason()} | {:error, :invalid_tool_outcome}
  def saved_outcome(%{tool_outcome: outcome, is_error: is_error} = metadata)
      when is_error == (outcome != :complete) do
    reason = Map.get(metadata, :tool_outcome_reason)

    cond do
      not valid_terminal_outcome?(outcome, reason) ->
        {:error, :invalid_tool_outcome}

      outcome == :cancelled and is_nil(reason) and metadata[:minga_effect_status] == :not_executed ->
        {:ok, :cancelled, :before_execution}

      true ->
        {:ok, outcome, reason}
    end
  end

  def saved_outcome(%{}), do: {:error, :invalid_tool_outcome}

  defp finish(tc, outcome, reason, result, output, authored_text \\ nil)

  defp finish(%__MODULE__{status: :running} = tc, outcome, reason, result, output, authored_text)
       when is_binary(result) and (is_struct(output, Output) or is_nil(output)) do
    reconcile(tc, outcome, reason, result, output, authored_text)
  end

  # An immediate Deny can acquire its matching durable output exactly once.
  defp finish(
         %__MODULE__{status: :denied, result: result, output: nil} = tc,
         :denied,
         nil,
         result,
         %Output{} = output,
         nil
       ),
       do: %{tc | output: output}

  defp finish(
         %__MODULE__{status: status} = tc,
         _outcome,
         _reason,
         _result,
         _output,
         _authored_text
       )
       when status in [:complete, :denied, :cancelled, :error],
       do: tc

  # A call that failed while running opens its output by itself, so the reader sees why without a click.
  # An expired approval never ran, so it has no output to open. Every other finish folds to its one row.
  defp terminal_collapsed(%__MODULE__{status: :running}, :error, reason)
       when reason != :approval_timeout,
       do: false

  defp terminal_collapsed(%__MODULE__{status: :running}, _outcome, _reason), do: true

  defp terminal_collapsed(%__MODULE__{status: status, collapsed: collapsed}, _outcome, _reason)
       when status in [:complete, :denied, :cancelled, :error], do: collapsed

  defp terminal_duration(_tc, :denied, _reason), do: nil
  defp terminal_duration(_tc, :error, :approval_timeout), do: nil
  defp terminal_duration(%__MODULE__{status: :running}, :cancelled, _reason), do: nil
  defp terminal_duration(%__MODULE__{status: :running} = tc, _outcome, _reason), do: elapsed(tc)

  defp terminal_duration(%__MODULE__{status: status, duration_ms: duration}, _outcome, _reason)
       when status in [:complete, :denied, :cancelled, :error], do: duration

  @doc "Updates only running output; late partials cannot erase terminal facts."
  @spec update_partial(t(), String.t()) :: t()
  def update_partial(%__MODULE__{status: :running} = tc, partial_result)
      when is_binary(partial_result) do
    %{tc | result: partial_result, output: nil, collapsed: false}
  end

  def update_partial(%__MODULE__{status: status} = tc, partial_result)
      when status in [:complete, :denied, :cancelled, :error] and is_binary(partial_result),
      do: tc

  @doc "Toggles the collapsed display state."
  @spec toggle_collapsed(t()) :: t()
  def toggle_collapsed(%__MODULE__{} = tc) do
    %{tc | collapsed: !tc.collapsed}
  end

  @doc "Sets the collapsed state to a specific value."
  @spec set_collapsed(t(), boolean()) :: t()
  def set_collapsed(%__MODULE__{} = tc, collapsed) when is_boolean(collapsed) do
    %{tc | collapsed: collapsed}
  end

  @doc "Records the trust scope that auto-approved this tool call."
  @spec set_auto_approved_scope(t(), auto_approved_scope() | nil) :: t()
  def set_auto_approved_scope(%__MODULE__{} = tc, scope) when scope in [:session, :turn, nil] do
    %{tc | auto_approved_scope: scope}
  end

  @doc "Records the transcript preview captured while the tool executed."
  @spec set_preview(t(), Preview.t()) :: t()
  def set_preview(%__MODULE__{} = tc, %Preview{} = preview) do
    %{tc | preview: preview}
  end

  @doc "Records exact counts from a successful file receipt, independently of its preview."
  @spec record_committed_file_counts(t(), diff_counts() | nil) :: t()
  def record_committed_file_counts(%__MODULE__{status: :complete, name: name} = tc, counts)
      when name in @edit_tools,
      do: %{tc | diff_counts: counts}

  def record_committed_file_counts(%__MODULE__{} = tc, _counts), do: tc

  @doc "Returns true when the tool call has a terminal outcome."
  @spec finished?(t()) :: boolean()
  def finished?(%__MODULE__{status: :running}), do: false

  def finished?(%__MODULE__{status: status})
      when status in [:complete, :denied, :cancelled, :error],
      do: true

  # Computes elapsed milliseconds from started_at, or nil if no start time.
  @spec elapsed(t()) :: non_neg_integer() | nil
  defp elapsed(%__MODULE__{started_at: nil}), do: nil

  defp elapsed(%__MODULE__{started_at: started_at}) do
    System.monotonic_time(:millisecond) - started_at
  end
end
