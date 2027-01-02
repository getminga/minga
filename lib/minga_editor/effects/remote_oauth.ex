defmodule MingaEditor.Effects.RemoteOAuth do
  @moduledoc """
  Scheduled effect that runs local-browser-assisted OpenAI OAuth sign-in sequentially for one or more currently connected remote headless Minga servers.

  Each server generates its own PKCE verifier and mints its own independent refresh token on the remote host, so local credentials are never copied or invalidated. Immediate per-host RPC failures (such as a disconnect or an older daemon missing host-level OAuth) are recorded and execution continues to the next server; a browser timeout, cancellation, or local listener failure halts remaining servers so no unexpected browser tabs open.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Distribution.ConnectionManager
  alias MingaAgent.OAuth.Flow, as: OAuthFlow
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @type host_error ::
          :upgrade_required
          | :disconnected
          | :timeout
          | :cancelled
          | :ports_unavailable
          | :already_in_progress
          | :invalid_authorize_url
          | {:browser_launch_failed, term()}
          | {:server_start_failed, String.t()}
          | :callback_missing_state
          | :callback_state_mismatch
          | :authorization_denied
          | {:begin_failed, term()}
          | {:complete_failed, term()}

  @type host_outcome :: :ok | :skipped | {:error, host_error()}
  @type batch_result :: %{results: [{String.t(), host_outcome()}]}

  @enforce_keys [:destinations]
  defstruct [:destinations, opts: []]

  @type t :: %__MODULE__{
          destinations: [ConnectionManager.destination()],
          opts: keyword()
        }

  @per_host_timeout_ms 155_000

  @doc "Schedules local-browser-assisted OpenAI OAuth sign-in for one or more currently connected destinations."
  @spec start(EditorState.t(), [ConnectionManager.destination()], keyword()) :: EditorState.t()
  def start(state, destinations, opts \\ [])

  def start(%EditorState{} = state, [], _opts), do: state

  def start(%EditorState{effect_scheduler: nil} = state, _destinations, _opts) do
    NoticeWorkflow.publish(state, "Remote OpenAI sign-in is unavailable in this session.")
  end

  def start(%EditorState{} = state, destinations, opts)
      when is_list(destinations) and is_list(opts) do
    effect = %__MODULE__{destinations: destinations, opts: opts}

    req =
      Request.new(effect, :remote_oauth, Policy.fifo(0),
        timeout_ms: length(destinations) * @per_host_timeout_ms
      )

    case EffectScheduler.schedule(state.effect_scheduler, req) do
      {:ok, _id, _scheduler} ->
        NoticeWorkflow.publish(state, start_notice(destinations))

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "Could not start remote OpenAI sign-in right now.")
    end
  catch
    :exit, _reason ->
      NoticeWorkflow.publish(state, "Remote OpenAI sign-in scheduler is unavailable.")
  end

  @impl true
  @spec run(t()) :: {:ok, batch_result()}
  def run(%__MODULE__{destinations: destinations, opts: opts}) do
    results = run_batch(destinations, opts, [])
    {:ok, %{results: results}}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{value: {:completed, %{results: results}}} = outcome)
      when is_list(results) do
    message = format_summary(results)
    safe_api_message(message)
    {NoticeWorkflow.publish(state, message), outcome}
  end

  def apply(state, %Outcome{value: {:failed, :timeout}} = outcome) do
    message = "Remote OpenAI sign-in timed out. Local login is unchanged."
    safe_api_message(message)
    {NoticeWorkflow.publish(state, message), outcome}
  end

  def apply(state, %Outcome{value: {:failed, reason}} = outcome) do
    message = "Remote OpenAI sign-in failed (#{safe_reason(reason)}). Local login is unchanged."
    safe_api_message(message)
    {NoticeWorkflow.publish(state, message), outcome}
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: true

  @doc "Formats a concise, secret-free summary for single or multi-server remote OpenAI OAuth results."
  @spec format_summary([{String.t(), host_outcome()}]) :: String.t()
  def format_summary([{name, :ok}]) do
    "Signed in #{name} with OpenAI. Local login is unchanged."
  end

  def format_summary([{name, {:error, reason}}]) do
    "Could not sign in #{name} with OpenAI: #{format_error(reason)}. Local login is unchanged."
  end

  def format_summary(results) when is_list(results) do
    succeeded = for {name, :ok} <- results, do: name
    failed = for {name, {:error, reason}} <- results, do: {name, reason}
    skipped = for {name, :skipped} <- results, do: name

    parts =
      [
        if(succeeded != [], do: "Signed in: #{Enum.join(succeeded, ", ")}."),
        if(failed != [],
          do:
            "Failed: #{Enum.map_join(failed, ", ", fn {name, reason} -> "#{name} (#{short_error(reason)})" end)}."
        ),
        if(skipped != [], do: "Skipped: #{Enum.join(skipped, ", ")}."),
        "Local login is unchanged."
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(parts, " ")
  end

  @doc "Formats a detailed, secret-free error description for one remote OpenAI OAuth failure."
  @spec format_error(host_error()) :: String.t()
  def format_error(:upgrade_required),
    do:
      "remote server needs an upgrade (run `minga remote upgrade` or `/login --manual` inside a remote session)"

  def format_error(:disconnected), do: "server is no longer connected"
  def format_error(:timeout), do: "browser sign-in timed out"
  def format_error(:cancelled), do: "sign-in was cancelled"
  def format_error(:ports_unavailable), do: "local callback ports 1455 and 1457 are in use"
  def format_error(:already_in_progress), do: "another OAuth sign-in is already in progress"

  def format_error(:invalid_authorize_url),
    do: "remote server returned an invalid OpenAI authorization URL"

  def format_error({:browser_launch_failed, _reason}), do: "could not launch local browser"
  def format_error({:server_start_failed, _msg}), do: "could not start local callback server"
  def format_error(:callback_missing_state), do: "OAuth redirect was missing the state parameter"
  def format_error(:callback_state_mismatch), do: "OAuth state mismatch"
  def format_error(:authorization_denied), do: "authorization was denied or failed"

  def format_error({:begin_failed, reason}),
    do: "could not start remote OAuth (#{safe_reason(reason)})"

  def format_error({:complete_failed, reason}),
    do: "token exchange failed (#{safe_reason(reason)})"

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec start_notice([ConnectionManager.destination()]) :: String.t()
  defp start_notice([%{name: name}]),
    do: "Signing in #{name} with OpenAI in your browser…"

  defp start_notice(destinations),
    do: "Signing in #{length(destinations)} connected servers with OpenAI in your browser…"

  @spec run_batch([ConnectionManager.destination()], keyword(), [{String.t(), host_outcome()}]) ::
          [{String.t(), host_outcome()}]
  defp run_batch([], _opts, acc), do: Enum.reverse(acc)

  defp run_batch([row | rest], opts, acc) do
    offered_fun = Keyword.get(opts, :offered_fun, &ConnectionManager.revalidate/1)

    if offered_fun.(row) do
      run_offered_host(row, rest, opts, offered_fun, acc)
    else
      run_batch(rest, opts, [{row.name, {:error, :disconnected}} | acc])
    end
  end

  @spec run_offered_host(
          ConnectionManager.destination(),
          [ConnectionManager.destination()],
          keyword(),
          (ConnectionManager.destination() -> boolean()),
          [{String.t(), host_outcome()}]
        ) :: [{String.t(), host_outcome()}]
  defp run_offered_host(row, rest, opts, offered_fun, acc) do
    case run_one(row, offered_fun, opts) do
      {:ok, :openai} ->
        run_batch(rest, opts, [{row.name, :ok} | acc])

      {:error, reason} ->
        record_host_failure(row.name, normalize_host_error(reason), rest, opts, acc)
    end
  end

  @spec record_host_failure(
          String.t(),
          host_error(),
          [ConnectionManager.destination()],
          keyword(),
          [{String.t(), host_outcome()}]
        ) :: [{String.t(), host_outcome()}]
  defp record_host_failure(name, mapped, rest, opts, acc) do
    next_acc = [{name, {:error, mapped}} | acc]

    if halt_remaining?(mapped) do
      skipped = Enum.map(rest, &{&1.name, :skipped})
      Enum.reverse(next_acc) ++ skipped
    else
      run_batch(rest, opts, next_acc)
    end
  end

  @spec run_one(
          ConnectionManager.destination(),
          (ConnectionManager.destination() -> boolean()),
          keyword()
        ) :: OAuthFlow.external_result()
  defp run_one(%{node: remote_node} = row, offered_fun, opts) do
    flow_fun = Keyword.get(opts, :flow_fun, &OAuthFlow.run_external_browser_flow/3)
    begin_fun = Keyword.get(opts, :begin_fun, &SessionClient.begin_host_oauth/3)
    complete_fun = Keyword.get(opts, :complete_fun, &SessionClient.complete_host_oauth/4)
    flow_opts = Keyword.get(opts, :flow_opts, [])
    client_pid = self()

    begin_for_host = fn port ->
      if offered_fun.(row),
        do: begin_fun.(remote_node, client_pid, port: port),
        else: {:error, {:remote_unavailable, :noconnection}}
    end

    complete_for_host = fn ref, pasted ->
      if offered_fun.(row),
        do: complete_fun.(remote_node, ref, pasted, client_pid),
        else: {:error, {:remote_unavailable, :noconnection}}
    end

    flow_fun.(begin_for_host, complete_for_host, flow_opts)
  end

  @spec normalize_host_error(OAuthFlow.external_error()) :: host_error()
  defp normalize_host_error({:begin_failed, :unsupported}), do: :upgrade_required
  defp normalize_host_error({:begin_failed, {:remote_unavailable, _reason}}), do: :disconnected
  defp normalize_host_error({:complete_failed, :unsupported}), do: :upgrade_required
  defp normalize_host_error({:complete_failed, {:remote_unavailable, _reason}}), do: :disconnected
  defp normalize_host_error(reason), do: reason

  @spec halt_remaining?(host_error()) :: boolean()
  defp halt_remaining?(reason)
       when reason in [
              :timeout,
              :cancelled,
              :authorization_denied,
              :ports_unavailable,
              :already_in_progress
            ],
       do: true

  defp halt_remaining?({:browser_launch_failed, _reason}), do: true
  defp halt_remaining?({:server_start_failed, _msg}), do: true
  defp halt_remaining?(_other), do: false

  @spec short_error(host_error()) :: String.t()
  defp short_error(:upgrade_required), do: "upgrade required"
  defp short_error(:disconnected), do: "disconnected"
  defp short_error(:timeout), do: "timed out"
  defp short_error(:cancelled), do: "cancelled"
  defp short_error(:ports_unavailable), do: "callback ports busy"
  defp short_error(:already_in_progress), do: "OAuth already in progress"
  defp short_error(:invalid_authorize_url), do: "invalid authorization URL"
  defp short_error({:browser_launch_failed, _reason}), do: "browser unavailable"
  defp short_error({:server_start_failed, _msg}), do: "callback server failed"
  defp short_error(:callback_missing_state), do: "missing OAuth state"
  defp short_error(:callback_state_mismatch), do: "OAuth state mismatch"
  defp short_error(:authorization_denied), do: "authorization denied"
  defp short_error({:begin_failed, _reason}), do: "failed to start"
  defp short_error({:complete_failed, _reason}), do: "token exchange failed"

  @spec safe_reason(term()) :: String.t()
  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(_other), do: "error"

  @spec safe_api_message(String.t()) :: :ok
  defp safe_api_message(message) when is_binary(message) do
    Minga.API.message(message)
  catch
    :exit, _reason -> :ok
  end
end
