defmodule MingaEditor.Effects.McpSetup do
  @moduledoc """
  Typed scheduler effect and runner for `minga-mcp setup` and `minga-mcp doctor`.

  All harness detection, registration, and diagnostic inspection happens inside
  the `minga-mcp` Go binary; this module runs it off the Editor GenServer via
  `MingaEditor.EffectScheduler` and applies the structured outcome back onto
  `MingaEditor.State`.
  """

  @behaviour MingaEditor.Effect

  alias Minga.CLI
  alias Minga.Config.Options
  alias MingaEditor.Commands.Help
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.Shell.Traditional.McpSetupDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @timeout_ms 15_000

  @type action :: :inspect | :apply | :doctor
  @type runner :: (String.t(), [String.t()] -> {String.t(), non_neg_integer()})

  @enforce_keys [:action]
  defstruct [
    :action,
    :executable,
    :project_dir,
    :scope,
    :runner,
    targets: [],
    label: ""
  ]

  @type t :: %__MODULE__{
          action: action(),
          executable: String.t() | nil,
          project_dir: String.t() | nil,
          scope: String.t() | nil,
          runner: runner() | nil,
          targets: [String.t()],
          label: String.t()
        }

  @doc "Builds a scheduler request to inspect external MCP harnesses via `minga-mcp setup --json`."
  @spec inspect_request(keyword()) :: Request.t()
  def inspect_request(opts \\ []) do
    effect = %__MODULE__{
      action: :inspect,
      project_dir: Keyword.get(opts, :project_dir),
      executable: Keyword.get(opts, :executable),
      runner: Keyword.get(opts, :runner),
      label: "Inspect MCP harnesses"
    }

    Request.new(effect, {:mcp_setup, :inspect}, Policy.latest_wins(), timeout_ms: @timeout_ms)
  end

  @doc "Builds a scheduler request to apply `minga-mcp setup` for one or more targets."
  @spec apply_request([String.t()], keyword()) :: Request.t()
  def apply_request(targets, opts \\ []) when is_list(targets) do
    effect = %__MODULE__{
      action: :apply,
      targets: targets,
      scope: Keyword.get(opts, :scope),
      project_dir: Keyword.get(opts, :project_dir),
      executable: Keyword.get(opts, :executable),
      runner: Keyword.get(opts, :runner),
      label: Keyword.get(opts, :label, Enum.join(targets, ", "))
    }

    Request.new(effect, {:mcp_setup, :apply}, Policy.fifo(4), timeout_ms: @timeout_ms)
  end

  @doc "Builds a scheduler request to run `minga-mcp doctor`."
  @spec doctor_request(keyword()) :: Request.t()
  def doctor_request(opts \\ []) do
    effect = %__MODULE__{
      action: :doctor,
      project_dir: Keyword.get(opts, :project_dir),
      executable: Keyword.get(opts, :executable),
      runner: Keyword.get(opts, :runner),
      label: "MCP Doctor"
    }

    Request.new(effect, {:mcp_setup, :doctor}, Policy.latest_wins(), timeout_ms: @timeout_ms)
  end

  @doc """
  Runs `minga-mcp setup --json` (dry-run) and returns the decoded report map.

  Intended to be called from an async `EffectScheduler` worker (such as
  `inspect_request/1` or onboarding probes), never on the Editor process.
  """
  @spec inspect_setup(keyword()) :: {:ok, map(), String.t()} | {:error, String.t()}
  def inspect_setup(opts \\ []) do
    project_dir = Keyword.get(opts, :project_dir)
    executable = Keyword.get(opts, :executable)
    runner = Keyword.get(opts, :runner) || (&default_runner/2)

    with {:ok, exe} <- resolve_executable(executable),
         args = build_setup_inspect_args(project_dir),
         {:ok, report} <- run_json_command(exe, args, runner) do
      {:ok, report, exe}
    end
  end

  @impl true
  @spec run(t()) :: {:ok, term()} | {:error, term()}
  def run(%__MODULE__{action: :inspect} = effect) do
    case inspect_setup(
           project_dir: effect.project_dir,
           executable: effect.executable,
           runner: effect.runner
         ) do
      {:ok, report, exe} -> {:ok, %{report: report, executable: exe}}
      {:error, reason} -> {:error, reason}
    end
  end

  def run(%__MODULE__{action: :apply} = effect) do
    runner = effect.runner || (&default_runner/2)

    with {:ok, exe} <- resolve_executable(effect.executable) do
      args = build_setup_apply_args(effect.targets, effect.scope, effect.project_dir)
      run_json_command(exe, args, runner)
    end
  end

  def run(%__MODULE__{action: :doctor} = effect) do
    runner = effect.runner || (&default_runner/2)

    with {:ok, exe} <- resolve_executable(effect.executable) do
      args = build_doctor_args(effect.project_dir)
      {output, status} = runner.(exe, args)

      if status == 0 do
        {:ok, output}
      else
        {:error, format_command_failure("minga-mcp doctor", output, status)}
      end
    end
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{
          value: {:completed, %{report: report, executable: exe}},
          request: %Request{effect: %__MODULE__{action: :inspect} = effect}
        } = outcome
      )
      when is_map(report) do
    next_state =
      McpSetupDrawerWorkflow.apply_inspect_report(state, report,
        project_dir: effect.project_dir,
        executable: exe,
        runner: effect.runner
      )

    {next_state, outcome}
  end

  def apply(
        state,
        %Outcome{
          value: {:completed, report},
          request: %Request{effect: %__MODULE__{action: :apply}}
        } =
          outcome
      )
      when is_map(report) do
    next_state =
      state
      |> apply_setup_outcome(report)
      |> McpSetupDrawerWorkflow.apply_setup_report(report)

    {next_state, outcome}
  end

  def apply(
        state,
        %Outcome{
          value: {:completed, output},
          request: %Request{effect: %__MODULE__{action: :doctor}}
        } = outcome
      )
      when is_binary(output) do
    {Help.show_in_help_buffer(state, output, filetype: :text), outcome}
  end

  def apply(
        state,
        %Outcome{
          value: {:failed, reason},
          request: %Request{effect: %__MODULE__{action: action}}
        } = outcome
      ) do
    message = failure_message(reason)
    Minga.Log.warning(:editor, message)

    next_state =
      state
      |> maybe_record_drawer_error(action, message)
      |> NoticeWorkflow.publish(message)

    {next_state, outcome}
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @spec maybe_record_drawer_error(EditorState.t(), action(), String.t()) :: EditorState.t()
  defp maybe_record_drawer_error(state, action, message) when action in [:inspect, :apply],
    do: McpSetupDrawerWorkflow.apply_error(state, message)

  defp maybe_record_drawer_error(state, _action, _message), do: state

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {status, _payload}}) when status in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false

  @doc "Formats and applies a completed `minga-mcp setup --apply --json` report onto EditorState."
  @spec apply_setup_outcome(EditorState.t(), map()) :: EditorState.t()
  def apply_setup_outcome(%EditorState{} = state, report) when is_map(report) do
    harnesses = Map.get(report, "harnesses", [])
    {configured, failed, skipped} = classify_harness_results(harnesses)
    mcp_off? = mcp_server_off?(state, report)

    summary = build_apply_summary(configured, failed, skipped, mcp_off?)
    Minga.Log.info(:editor, summary)
    NoticeWorkflow.publish(state, summary)
  end

  @doc "Builds the argument list for `minga-mcp setup --json`."
  @spec build_setup_inspect_args(String.t() | nil) :: [String.t()]
  def build_setup_inspect_args(nil), do: ["setup", "--json"]
  def build_setup_inspect_args(""), do: ["setup", "--json"]
  def build_setup_inspect_args(project_dir), do: ["setup", "--json", "--project", project_dir]

  @doc "Builds the argument list for `minga-mcp setup <targets> --apply --json`."
  @spec build_setup_apply_args([String.t()], String.t() | nil, String.t() | nil) :: [String.t()]
  def build_setup_apply_args(targets, scope, project_dir) do
    args = ["setup" | targets] ++ ["--apply", "--json"]
    args = if is_binary(scope) and scope != "", do: args ++ ["--scope", scope], else: args

    if is_binary(project_dir) and project_dir != "",
      do: args ++ ["--project", project_dir],
      else: args
  end

  @doc "Builds the argument list for `minga-mcp doctor`."
  @spec build_doctor_args(String.t() | nil) :: [String.t()]
  def build_doctor_args(nil), do: ["doctor"]
  def build_doctor_args(""), do: ["doctor"]
  def build_doctor_args(project_dir), do: ["doctor", "--project", project_dir]

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec resolve_executable(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  defp resolve_executable(exe) when is_binary(exe) and exe != "" do
    if File.regular?(exe) do
      {:ok, exe}
    else
      {:error, "minga-mcp executable not found at #{exe}"}
    end
  end

  defp resolve_executable(_nil_or_empty) do
    case CLI.find_mcp_bridge_executable() do
      {:ok, exe} -> {:ok, exe}
      :error -> {:error, "minga-mcp binary not found; run `make native.mcp` or reinstall Minga"}
    end
  end

  @spec run_json_command(String.t(), [String.t()], runner()) ::
          {:ok, map()} | {:error, String.t()}
  defp run_json_command(exe, args, runner) do
    {output, status} = runner.(exe, args)

    case JSON.decode(output) do
      {:ok, %{} = decoded} ->
        if status == 0 or is_list(Map.get(decoded, "harnesses")) do
          {:ok, decoded}
        else
          {:error,
           Map.get(decoded, "error") || format_command_failure("minga-mcp", output, status)}
        end

      {:ok, _other} ->
        {:error, "minga-mcp returned unexpected JSON output"}

      {:error, _reason} ->
        {:error, format_command_failure("minga-mcp", output, status)}
    end
  end

  @spec default_runner(String.t(), [String.t()]) :: {String.t(), non_neg_integer()}
  defp default_runner(exe, args) do
    # minga:allow-blocking — runs inside EffectScheduler worker task, never on the Editor GenServer
    System.cmd(exe, args, stderr_to_stdout: true)
  end

  @spec classify_harness_results([map()]) :: {[String.t()], [String.t()], [String.t()]}
  defp classify_harness_results(harnesses) do
    Enum.reduce(harnesses, {[], [], []}, fn harness, {ok_acc, fail_acc, skip_acc} ->
      name = Map.get(harness, "name") || Map.get(harness, "id") || "unknown"
      status = Map.get(harness, "status")
      err = Map.get(harness, "error", "")

      case status do
        "configured" -> {[name | ok_acc], fail_acc, skip_acc}
        "failed" -> {ok_acc, ["#{name} (#{err})" | fail_acc], skip_acc}
        "skipped" -> {ok_acc, fail_acc, [name | skip_acc]}
        _ -> {ok_acc, fail_acc, skip_acc}
      end
    end)
    |> then(fn {ok_acc, fail_acc, skip_acc} ->
      {Enum.reverse(ok_acc), Enum.reverse(fail_acc), Enum.reverse(skip_acc)}
    end)
  end

  @spec mcp_server_off?(EditorState.t(), map()) :: boolean()
  defp mcp_server_off?(state, report) do
    live_running? = SessionState.mcp_server(state.session) != nil
    configured_mode = Options.get(state.interaction.options_server, :mcp_server)
    report_enabled? = get_in(report, ["config", "enabled"]) == true

    not live_running? and configured_mode == :off and not report_enabled?
  catch
    :exit, _ ->
      get_in(report, ["config", "enabled"]) != true
  end

  @spec build_apply_summary([String.t()], [String.t()], [String.t()], boolean()) :: String.t()
  defp build_apply_summary(configured, failed, skipped, mcp_off?) do
    parts =
      [
        if(configured != [], do: "Connected MCP: #{Enum.join(configured, ", ")}"),
        if(failed != [], do: "Failed: #{Enum.join(failed, "; ")}"),
        if(skipped != [], do: "Skipped: #{Enum.join(skipped, ", ")}")
      ]
      |> Enum.reject(&is_nil/1)

    base =
      case parts do
        [] -> "No MCP harness changes applied"
        _ -> Enum.join(parts, " | ")
      end

    if mcp_off? do
      base <>
        " (Note: :mcp_server is :off; add `set :mcp_server, :read_only` to config.exs or pass `--mcp-server read_only`)"
    else
      base
    end
  end

  @spec format_command_failure(String.t(), String.t(), integer()) :: String.t()
  defp format_command_failure(cmd, output, status) do
    trimmed = String.trim(output)

    if trimmed == "" do
      "#{cmd} exited with status #{status}"
    else
      "#{cmd} failed (#{status}): #{trimmed}"
    end
  end

  @spec failure_message(term()) :: String.t()
  defp failure_message(reason) when is_binary(reason), do: reason
  defp failure_message(reason), do: "MCP setup failed: #{inspect(reason)}"
end
