defmodule MingaAgent.Provider do
  @moduledoc """
  Behaviour for AI agent provider backends.

  This is a compile-time stub. At runtime, Minga's `MingaAgent.Session` calls these callbacks and receives `{:agent_provider_event, request_id, event}` messages. A provider that accepts a request must emit `Event.AgentEnd` for that request, even after `Event.Error`. If a provider stops reporting progress or never ends after an error, the host may fail that turn and refuse further work until the provider confirms the turn ended.

  Registered providers receive a private `:help_binding` with their `:subscriber` in `start_link/1`. Use `MingaAgent.Provider.Help.list_for_session/2` after startup to read the permitted descriptors. Call `MingaAgent.Provider.Help.call_for_session/5` from a transport worker with the active Minga request ID. Session owns policy and approval. Keep the binding local and refresh it after restart.
  """

  @typedoc "Provider configuration options."
  @type opts :: keyword()

  @typedoc "Provider state reference (pid or name)."
  @type provider :: GenServer.server()

  @typedoc "Model information returned by the provider."
  @type model_info :: %{
          id: String.t(),
          name: String.t(),
          provider: String.t()
        }

  @typedoc "Session state returned by the provider."
  @type session_state :: %{
          optional(:system_prompt) => String.t() | nil,
          optional(:thinking_level) => String.t() | nil,
          optional(:active_skill_names) => [String.t()],
          optional(:project_root) => String.t() | nil,
          optional(:mcp_status) => [map()],
          optional(:model_selection) => term(),
          model: model_info() | String.t() | nil,
          is_streaming: boolean(),
          token_usage: MingaAgent.TurnUsage.t() | nil
        }

  @typedoc "Where a provider works: a detected project, a plain folder, or no folder with the reason."
  @type working_folder ::
          {:project, String.t()} | {:folder, String.t()} | {:unavailable, term()}

  @doc "Starts the provider process."
  @callback start_link(opts()) :: GenServer.on_start()

  @doc "Starts work from an immutable, versioned request snapshot. Return `{:error, {:request_admission_refused, reason}}` if the provider rejected the request before beginning any work. A transport failure is not evidence of refusal."
  @callback send_prompt(provider(), term()) :: :ok | {:error, term()}

  @doc "Cancels the work admitted for `request_id`."
  @callback abort(provider(), request_id :: String.t()) :: :ok

  @doc "Resets provider runtime state for a fresh Session-owned conversation."
  @callback new_session(provider()) :: :ok | {:error, term()}

  @doc "Continues work from an immutable, versioned request snapshot, with the same admission contract as `send_prompt/2`."
  @callback continue(provider(), term()) :: :ok | {:error, term()}

  @doc "Returns the function that runs one compaction summary request on this provider's current route."
  @callback compaction_summarizer(provider()) ::
              {:ok, ([term()], keyword() -> {:ok, String.t(), map()} | {:error, term()})}
              | {:error, term()}

  @doc "Returns the function that compacts the conversation on the provider's server, when supported."
  @callback server_compactor(provider()) ::
              {:ok, ([term()] -> {:ok, term(), non_neg_integer(), map()} | {:error, term()})}
              | {:error, :unsupported}

  @doc "Returns the current session state (model info, streaming status, etc.)."
  @callback get_state(provider()) :: {:ok, session_state()} | {:error, term()}

  @doc "Returns exact resolved model route candidates from the provider."
  @callback get_available_models(provider()) :: {:ok, [term()]} | {:error, term()}

  @doc "Returns available commands (extensions, skills, prompts) from the provider."
  @callback get_commands(provider()) :: {:ok, [map()]} | {:error, term()}

  @doc ~S'Sets the thinking level (e.g. "low", "medium", "high").'
  @callback set_thinking_level(provider(), String.t()) :: :ok | {:error, term()}

  @doc "Cycles to the next thinking level and returns the new level."
  @callback cycle_thinking_level(provider()) :: {:ok, term()} | {:error, term()}

  @doc "Requests cycling; Session-owned resolvers should normally perform this transition."
  @callback cycle_model(provider()) :: {:ok, map()} | {:error, term()}

  @doc "Installs an already-resolved model selection without resetting conversation context."
  @callback set_model(provider(), term()) :: :ok | {:error, term()}

  @doc "Forks the provider's conversation state when the user branches from its latest answer."
  @callback fork_session(provider()) :: {:ok, String.t()} | {:error, term()}

  @doc "Returns the folder the provider decided to work in when it started."
  @callback working_folder(provider()) :: working_folder()

  @optional_callbacks [
    working_folder: 1,
    get_available_models: 1,
    get_commands: 1,
    set_thinking_level: 2,
    cycle_thinking_level: 1,
    cycle_model: 1,
    set_model: 2,
    fork_session: 1,
    continue: 2,
    compaction_summarizer: 1,
    server_compactor: 1
  ]
end
