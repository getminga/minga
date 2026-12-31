defmodule MingaAgent.Provider do
  @moduledoc """
  Behaviour for AI agent provider backends.

  A provider manages the connection to an AI agent (LLM API, subprocess,
  etc.) and translates between the provider's native protocol and Minga's
  internal `Agent.Event` structs. The provider process runs under the
  agent supervisor and is crash-isolated from the editor.

  ## Implementing a provider

      defmodule MyProvider do
        @behaviour MingaAgent.Provider

        use GenServer

        @impl MingaAgent.Provider
        def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

        @impl MingaAgent.Provider
        def send_prompt(pid, request), do: GenServer.call(pid, {:prompt, request})
        # ... other callbacks
      end

  Turn-scoped events are delivered to the subscriber (typically `Agent.Session`)
  as `{:agent_provider_event, request_id, event}`. A provider that accepts a request must emit `Event.AgentEnd` for that request, including after `Event.Error`. If an extension stops reporting progress or never ends after an error, Session fails the turn and refuses further work until the provider confirms the turn ended. Registered approval and question waits do not count as response silence.

  ## Installed Help

  Registered providers receive a private `:help_binding` with their `:subscriber` in `start_link/1`. Use `MingaAgent.Provider.Help.list_for_session/2` after startup to read the permitted descriptors. Call `MingaAgent.Provider.Help.call_for_session/5` from a transport worker with the active Minga request ID. Session owns policy and approval. Keep the binding local and refresh it after restart.

  ## Interactive questions

  During an active turn (after emitting `%MingaAgent.Event.AgentStart{}`), a provider can emit `%MingaAgent.Event.QuestionRequest{tool_call_id: id, question: question, reply_to: self()}` to display Minga's native question card. `question` accepts either a `MingaAgent.Question.t()` or a raw map matching `MingaAgent.Question.from_arguments/1`; Session validates both forms through `MingaAgent.Question.validate/1` before publishing a card.

  When the user submits or cancels, Session sends `{:question_response, tool_call_id, outcome}` to `reply_to`, where `outcome` is `{:answered, answer}`, `:cancelled`, or `:declined`. If the request cannot be presented (for example `:no_question_driver`, `{:invalid_question, reason}`, `:turn_not_active`, `:interaction_pending`, or `:stale_request`), or if the active turn is interrupted (`:question_interrupted`), Session sends `{:question_error, tool_call_id, reason}` to `reply_to`.

  Session assigns a fresh monotonic `question_id` on every admitted `MingaAgent.Question.Target` so a stale driver answer can never resolve a replacement card even when a provider reuses `tool_call_id` sequentially. Providers should still assign a distinct `tool_call_id` to each emitted request so concurrent `:interaction_pending` or `:stale_request` errors cannot collide with an active wait. Provider `ToolStart` and `ToolEnd` events continue independently while a provider question is pending; `Event.AgentEnd` (even when a provider tool has not settled) and orderly Session shutdown retire the pending card and notify `reply_to` with `{:question_error, tool_call_id, :question_interrupted}`.
  """

  alias MingaAgent.Event
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelSelection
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
          optional(:model_selection) => ModelSelection.t(),
          model: model_info() | String.t() | nil,
          is_streaming: boolean(),
          token_usage: Event.token_usage() | nil
        }

  @doc """
  Starts the provider process.

  Options must include `:subscriber` (the pid that receives events).
  Provider-specific options (model, binary path, etc.) are also passed here.
  """
  @callback start_link(opts()) :: GenServer.on_start()

  @doc "Starts work from an immutable, versioned request snapshot. Return `{:error, {:request_admission_refused, reason}}` if the provider rejected the request before beginning any work. A transport failure is not evidence of refusal."
  @callback send_prompt(provider(), MingaAgent.Session.Request.t()) :: :ok | {:error, term()}

  @doc """
  Cancels the work admitted for the request named by `request_id`.

  The cancellation is bound to that request: when the provider is idle, or is running a different (replacement) request, the call does nothing and returns `:ok`. A delayed or repeated cancellation therefore cannot stop newer work.
  """
  @callback abort(provider(), request_id :: String.t()) :: :ok

  @doc "Resets provider runtime state for a fresh Session-owned conversation."
  @callback new_session(provider()) :: :ok | {:error, term()}

  @doc "Continues work from an immutable, versioned request snapshot, with the same admission contract as `send_prompt/2`."
  @callback continue(provider(), MingaAgent.Session.Request.t()) :: :ok | {:error, term()}

  @doc """
  Returns the function that runs one compaction summary request on this provider's current route.

  Session owns compaction and calls the function from its own worker, so it must not depend on the provider process staying idle. A provider without this callback cannot compact.
  """
  @callback compaction_summarizer(provider()) ::
              {:ok,
               ([ReqLLM.Message.t()], keyword() -> {:ok, String.t(), map()} | {:error, term()})}
              | {:error, term()}

  @doc """
  Returns the function that compacts the conversation on the provider's server, when the current route supports it.

  The function takes the stored model history and returns the provider's replacement history as one assistant message, the estimated tokens of the visible history it replays, and the request's usage. Session tries it before the portable summary and falls back to the summary when it fails. A provider without this callback, or a route without server compaction, compacts with the summary alone.
  """
  @callback server_compactor(provider()) ::
              {:ok,
               ([ReqLLM.Message.t()] ->
                  {:ok, ReqLLM.Message.t(), non_neg_integer(), map()} | {:error, term()})}
              | {:error, :unsupported}

  @doc "Returns the current session state (model info, streaming status, etc.)."
  @callback get_state(provider()) :: {:ok, session_state()} | {:error, term()}

  @doc "Returns exact resolved model route candidates from the provider."
  @callback get_available_models(provider()) ::
              {:ok, [ModelCandidate.t()]} | {:error, term()}

  @doc "Returns available commands (extensions, skills, prompts) from the provider."
  @callback get_commands(provider()) :: {:ok, [map()]} | {:error, term()}

  @doc ~S'Sets the thinking level (e.g. "low", "medium", "high").'
  @callback set_thinking_level(provider(), String.t()) :: :ok | {:error, term()}

  @doc "Cycles to the next thinking level and returns the new level."
  @callback cycle_thinking_level(provider()) :: {:ok, term()} | {:error, term()}

  @doc "Requests cycling; Session-owned resolvers should normally perform this transition."
  @callback cycle_model(provider()) :: {:ok, map()} | {:error, term()}

  @doc "Installs an already-resolved model selection without resetting conversation context."
  @callback set_model(provider(), ModelSelection.t() | String.t()) :: :ok | {:error, term()}

  @doc "Forks the provider's conversation state when the user branches from its latest answer."
  @callback fork_session(provider()) :: {:ok, String.t()} | {:error, term()}

  @typedoc """
  Where a provider works: a detected project, a plain folder, or no folder with the reason.

  The contract of the value that `MingaAgent.WorkingFolder` builds and checks.
  """
  @type working_folder ::
          {:project, String.t()} | {:folder, String.t()} | {:unavailable, term()}

  @doc """
  Returns the folder the provider decided to work in when it started.

  A provider that works in a folder declares it, so the session can record it with the conversation and restore the conversation into the same folder. A provider without one is restored wherever its options say.
  """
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
