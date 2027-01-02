defmodule MingaAgent.Providers.Native.LoopCtx do
  @moduledoc """
  Immutable parameters captured for one native agent turn loop.

  `turn_pid` is the process that runs the turn. It holds the leases on the buffers the turn's file edits use, so a buffer opened only for Minga closes when the turn ends (ADR-0012, decision 8).
  """

  alias MingaAgent.ModelSelection
  alias MingaAgent.ProjectView
  alias MingaAgent.Session.Request

  @enforce_keys [
    :provider_pid,
    :request,
    :generation,
    :selection,
    :config,
    :tools,
    :project_root,
    :git_backend,
    :working_folder,
    :tool_metadata,
    :max_retries,
    :llm_client,
    :hook_runner,
    :max_turns,
    :max_cost
  ]
  defstruct [
    :provider_pid,
    :request,
    :generation,
    :selection,
    :config,
    :tools,
    :project_root,
    :git_backend,
    :working_folder,
    :project_view,
    :tool_metadata,
    :max_retries,
    :llm_client,
    :hook_runner,
    :max_turns,
    :max_cost,
    :session_pid,
    :turn_pid,
    :tool_deadline_clock,
    :stream_idle_clock,
    stream_idle_timeout_ms: 300_000,
    inference_routes: MingaAgent.InferenceRouteRegistry,
    history_projection: :unchanged,
    retry_base_delay_ms: 1_000,
    turn_count: 0,
    session_cost: 0.0,
    accumulated_usage: nil
  ]

  @type t :: %__MODULE__{
          provider_pid: pid(),
          request: Request.t(),
          generation: pos_integer(),
          selection: ModelSelection.t(),
          config: MingaAgent.Config.t(),
          tools: [term()],
          project_root: String.t(),
          git_backend: module(),
          working_folder: MingaAgent.WorkingFolder.t(),
          project_view: ProjectView.t() | nil,
          tool_metadata: map(),
          max_retries: non_neg_integer(),
          llm_client: term(),
          hook_runner: MingaAgent.Providers.Native.hook_runner(),
          max_turns: pos_integer(),
          max_cost: float() | nil,
          session_pid: pid(),
          turn_pid: pid() | nil,
          tool_deadline_clock: {pid(), :atomics.atomics_ref()} | nil,
          stream_idle_clock: {pid(), :atomics.atomics_ref()} | nil,
          stream_idle_timeout_ms: pos_integer() | :infinity,
          inference_routes: GenServer.server(),
          history_projection:
            :unchanged | {:ok, non_neg_integer(), [ReqLLM.Message.t()]} | {:error, term()},
          retry_base_delay_ms: pos_integer(),
          turn_count: non_neg_integer(),
          session_cost: float(),
          accumulated_usage: MingaAgent.TurnUsage.t() | nil
        }
end
