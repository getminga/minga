defmodule MingaEditor.State.Launchpad do
  @moduledoc """
  State for the project home, `*home*` (#4056, #6093): the resting view Minga opens on when there is nothing to restore.

  The home describes where you are (`:project`, `:folder`, or `:outside`), owns the prompt composer state (`composer_focused?`, `composer_text`), and holds snapshotted projects/files/git metadata. Vim launches in list navigation (`composer_focused?: false`; `i` focuses the composer). CUA launches with the composer focused (`composer_focused?: true`; `Tab` toggles focus and `Esc` blurs to the list).

  Filesystem, git and project data are snapshotted once when the home is entered, so the render builder stays pure and frame builds never touch the filesystem. Minga's tasks are live: callers pass the current task ids to the focus functions, and the builder reads them from the frame.

  This module owns focus movement and composer draft transitions; activation and submission semantics live in `MingaEditor.Commands.Launchpad` so both frontends behave identically.
  """

  alias Minga.Config.Options
  alias Minga.Project.Detector
  alias Minga.RenderModel.UI.EmptyState
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Snapshot, as: CredentialSnapshot
  alias MingaAgent.InferenceRoute.Status, as: InferenceRouteStatus
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Credential.{ApiKey, OAuth, RouteOwned}
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Providers.Native
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Feedback

  @max_rows EmptyState.max_primary_rows()
  @max_composer_bytes EmptyState.max_composer_bytes()
  @max_recent_chats EmptyState.max_recent_chats()

  @typedoc "Where the home was opened: a marked project, a plain folder used as the root, or no root at all."
  @type place :: :project | :folder | :outside

  @typedoc "Git state for the project header, from the cached repository status."
  @type git :: %{
          optional(:last_commit_at) => integer(),
          branch: String.t(),
          changed: non_neg_integer()
        }

  @typedoc "Optional override for a recent chat row (used by tests and Storyboard fixtures)."
  @type chat_override :: %{
          required(:id) => String.t(),
          required(:label) => String.t(),
          optional(:live_state) => :none | :needs_you | :working | :done,
          optional(:group) => :none | :active | :earlier,
          optional(:is_scratch?) => boolean(),
          optional(:target_label) => String.t(),
          optional(:recency_label) => String.t(),
          optional(:snippet) => String.t()
        }

  @typedoc "Optional provider/model summary override (used by tests and Storyboard fixtures)."
  @type home_overrides :: %{
          optional(:provider_status) => :none | :connected | :installing,
          optional(:model_label) => String.t(),
          optional(:thinking_label) => String.t(),
          optional(:installing_label) => String.t(),
          optional(:review_count) => non_neg_integer(),
          optional(:recent_chats) => [chat_override()],
          optional(:file_meta) => %{optional(String.t()) => map()},
          optional(:project_meta) => %{optional(String.t()) => map()}
        }

  @typedoc "Explicit model or extension provider chosen on Home before starting a conversation."
  @type model_choice ::
          ModelSelection.t()
          | {:provider, provider_id :: String.t(), label :: String.t()}
          | {:provider_model, provider_id :: String.t(), model_id :: String.t(),
             label :: String.t()}

  @typedoc "Outcome of resolving a configured `:agent_model` option on Home."
  @type configured_resolution ::
          {:ok, ModelSelection.t()} | {:error, term()} | {:pending, :discovery} | :unconfigured

  @typedoc "Cached readiness snapshot refreshed at Home entry, events, and Home actions."
  @type readiness_cache :: %{
          native?: boolean(),
          any_native?: boolean(),
          discovery_loading?: boolean(),
          choice: model_choice() | nil,
          resolved_choice: model_choice() | nil,
          send_ready?: boolean(),
          configured_provider: atom() | String.t(),
          configured_model: String.t() | nil,
          configured_resolution: configured_resolution(),
          provider_id: String.t() | nil,
          extension_lookup: {:ok, ProviderRegistry.Entry.t()} | {:error, term()} | nil,
          route_statuses: route_status_snapshot(),
          extension_ready?: boolean()
        }

  @typep route_status_snapshot :: {:ok, %{String.t() => InferenceRouteStatus.t()}} | :unavailable

  @typep readiness_snapshot :: %{
           provider_module: module() | nil,
           test_provider: module() | nil,
           provider_opts: keyword(),
           options_server: Minga.Config.Options.server(),
           configured_provider: atom() | String.t(),
           configured_model: String.t() | nil,
           remembered: ModelChoices.remembered(),
           provider_id: String.t() | nil,
           extension_lookup: {:ok, ProviderRegistry.Entry.t()} | {:error, term()} | nil,
           route_statuses: route_status_snapshot(),
           shared_discovery: ModelDiscovery.snapshot() | :unavailable | :isolated,
           shared_loading?: boolean()
         }

  @typep readiness_eval :: %{
           native?: boolean(),
           any_native?: boolean(),
           discovery_loading?: boolean(),
           configured_resolution: configured_resolution(),
           resolved_choice: model_choice() | nil,
           send_ready?: boolean(),
           extension_ready?: boolean()
         }

  @type t :: %__MODULE__{
          place: place(),
          root: String.t() | nil,
          canonical_root: String.t() | nil,
          launch_directory: String.t(),
          git: git() | nil,
          recents: [String.t()],
          recent_visits: %{String.t() => non_neg_integer() | nil},
          projects: [String.t()],
          canonical_projects: %{String.t() => String.t()},
          project_visits: %{String.t() => non_neg_integer() | nil},
          focused_id: String.t() | nil,
          composer_focused?: boolean(),
          composer_text: String.t(),
          pending_submit?: boolean(),
          model_choice: model_choice() | nil,
          readiness_cache: readiness_cache() | nil,
          pending_g?: boolean(),
          waiting: MapSet.t(String.t()),
          overrides: home_overrides()
        }

  defstruct place: :outside,
            root: nil,
            canonical_root: nil,
            launch_directory: "",
            git: nil,
            recents: [],
            recent_visits: %{},
            projects: [],
            canonical_projects: %{},
            project_visits: %{},
            focused_id: nil,
            composer_focused?: false,
            composer_text: "",
            pending_submit?: false,
            model_choice: nil,
            readiness_cache: nil,
            pending_g?: false,
            waiting: MapSet.new(),
            overrides: %{}

  @known_home_actions [
    :project_new,
    :project_switch,
    :project_add,
    :find_file,
    :project_find_file,
    :toggle_file_tree,
    :git_status,
    :task_review,
    :agent_session_history,
    :agent_pick_model,
    :agent_new_task
  ]

  @doc """
  Builds the home by snapshotting project, git and recent data.

  Options: `:project_root` (nil outside a project), `:project_server`, `:events_registry`, `:editing_model` (`:vim` or `:cua`, defaulting `:composer_focused?` to `true` in CUA and `false` in Vim), `:composer_focused?`, and `:composer_text`. Tests and Storyboard can also override `:place`, `:recents`, `:recent_visits`, `:projects`, `:project_visits`, `:git`, `:provider_status`, `:model_label`, `:thinking_label`, `:installing_label`, `:review_count`, `:recent_chats`, `:file_meta`, and `:project_meta`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    root = Keyword.get(opts, :project_root)
    place = Keyword.get_lazy(opts, :place, fn -> place_of(root) end)
    server = Keyword.get(opts, :project_server, Minga.Project)
    editing_model = Keyword.get(opts, :editing_model, :vim)

    visits =
      Keyword.get_lazy(opts, :recent_visits, fn ->
        if Keyword.has_key?(opts, :recents), do: [], else: recent_visits_of(place, server)
      end)

    recents = Keyword.get_lazy(opts, :recents, fn -> Enum.map(visits, &elem(&1, 0)) end)

    project_visits =
      Keyword.get_lazy(opts, :project_visits, fn ->
        if Keyword.has_key?(opts, :projects), do: [], else: projects_of(place, server)
      end)

    projects = Keyword.get_lazy(opts, :projects, fn -> Enum.map(project_visits, &elem(&1, 0)) end)
    projects = Enum.take(projects, @max_rows)

    overrides =
      opts
      |> Keyword.take([
        :provider_status,
        :model_label,
        :thinking_label,
        :installing_label,
        :review_count,
        :recent_chats,
        :file_meta,
        :project_meta
      ])
      |> Map.new()

    composer_focused? =
      Keyword.get_lazy(opts, :composer_focused?, fn -> editing_model == :cua end)

    home = %__MODULE__{
      place: place,
      root: root,
      canonical_root: if(root, do: canonical(root)),
      launch_directory: Keyword.get_lazy(opts, :launch_directory, &launch_directory/0),
      git:
        Keyword.get_lazy(opts, :git, fn ->
          git_of(
            place,
            root,
            Keyword.get(opts, :events_registry, Minga.Events.default_registry())
          )
        end),
      recents: Enum.take(recents, @max_rows),
      recent_visits: visits |> Enum.take(@max_rows) |> Map.new(),
      project_visits: project_visits |> Enum.take(@max_rows) |> Map.new(),
      projects: projects,
      canonical_projects: Map.new(projects, &{&1, canonical(&1)}),
      composer_focused?: composer_focused?,
      composer_text: Keyword.get(opts, :composer_text, "") |> clamp_composer_text(),
      overrides: overrides
    }

    initial_chats = ordered_chat_ids(home, [])
    default_focus = if composer_focused?, do: nil, else: List.first(item_ids(home, initial_chats))
    %{home | focused_id: default_focus}
  end

  @doc """
  Ordered focusable item ids: primary left card rows (recent projects or recent files), then Recent chats/tasks, then actions, then All sessions.
  """
  @spec item_ids(t(), [String.t()]) :: [String.t()]
  def item_ids(%__MODULE__{} = home, task_ids) do
    action_ids =
      home
      |> actions()
      |> Enum.reverse()
      |> Enum.reduce([action_id(:agent_session_history)], fn action, acc ->
        [action_id(action) | acc]
      end)

    rows(home) ++ chat_item_ids(home, task_ids) ++ action_ids
  end

  @spec chat_item_ids(t(), [String.t()]) :: [String.t()]
  defp chat_item_ids(%__MODULE__{}, task_ids), do: Enum.take(task_ids, @max_recent_chats)

  @doc "The next actions for this home, as `{command, label}` in display order."
  @spec actions(t()) :: [{atom(), String.t()}]
  def actions(%__MODULE__{place: :project}) do
    [
      {:project_find_file, "Find a file"},
      {:toggle_file_tree, "File tree"},
      {:git_status, "Git status"},
      {:project_switch, "Switch project"}
    ]
  end

  def actions(%__MODULE__{place: :folder}) do
    [
      {:toggle_file_tree, "File tree"},
      {:project_find_file, "Find a file"},
      {:project_add, "Add as project"}
    ]
  end

  def actions(%__MODULE__{place: :outside}) do
    [
      {:project_new, "New project"},
      {:project_switch, "Switch project"},
      {:find_file, "Find a file"}
    ]
  end

  @doc "Focuses the prompt composer, clearing pending `gg` and active list focus."
  @spec focus_composer(t()) :: t()
  def focus_composer(%__MODULE__{} = home) do
    %{home | composer_focused?: true, pending_g?: false}
  end

  @doc "Blurs the prompt composer back to list navigation, restoring a default focused row if none is set or the previous focus is no longer visible."
  @spec blur_composer(t(), [String.t()]) :: t()
  def blur_composer(%__MODULE__{} = home, task_ids \\ []) do
    ids = item_ids(home, task_ids)

    focused =
      if is_binary(home.focused_id) and home.focused_id in ids do
        home.focused_id
      else
        List.first(ids)
      end

    %{
      home
      | composer_focused?: false,
        focused_id: focused,
        pending_g?: false,
        pending_submit?: false
    }
  end

  @doc "Toggles focus between the prompt composer and the list."
  @spec toggle_composer_focus(t(), [String.t()]) :: t()
  def toggle_composer_focus(%__MODULE__{composer_focused?: true} = home, task_ids),
    do: blur_composer(home, task_ids)

  def toggle_composer_focus(%__MODULE__{composer_focused?: false} = home, _task_ids),
    do: focus_composer(home)

  @doc "Maximum UTF-8 byte length accepted by the Home prompt composer."
  @spec max_composer_bytes() :: pos_integer()
  def max_composer_bytes, do: @max_composer_bytes

  @doc "User-visible notice shown when composer input exceeds `max_composer_bytes/0`."
  @spec composer_limit_notice() :: String.t()
  def composer_limit_notice do
    "Home prompt is limited to #{@max_composer_bytes} bytes; keeping existing draft"
  end

  @doc "Replaces the prompt composer draft text when it fits within `max_composer_bytes/0`."
  @spec set_composer_text_checked(t(), String.t()) ::
          {:ok, t()} | {:error, :composer_limit_exceeded}
  def set_composer_text_checked(%__MODULE__{} = home, text) when is_binary(text) do
    if byte_size(text) <= @max_composer_bytes do
      {:ok, %{home | composer_text: text, pending_submit?: false}}
    else
      {:error, :composer_limit_exceeded}
    end
  end

  @doc "Replaces the prompt composer draft text, keeping the existing draft if it would exceed `max_composer_bytes/0`."
  @spec set_composer_text(t(), String.t()) :: t()
  def set_composer_text(%__MODULE__{} = home, text) when is_binary(text) do
    case set_composer_text_checked(home, text) do
      {:ok, updated} -> updated
      {:error, :composer_limit_exceeded} -> home
    end
  end

  @doc "Appends text to the prompt composer draft when the combined text fits within `max_composer_bytes/0`."
  @spec append_composer_text_checked(t(), String.t()) ::
          {:ok, t()} | {:error, :composer_limit_exceeded}
  def append_composer_text_checked(%__MODULE__{composer_text: text} = home, addition)
      when is_binary(addition) do
    if byte_size(text) + byte_size(addition) <= @max_composer_bytes do
      {:ok, %{home | composer_text: text <> addition, pending_submit?: false}}
    else
      {:error, :composer_limit_exceeded}
    end
  end

  @doc "Appends text to the prompt composer draft, keeping the existing draft if it would exceed `max_composer_bytes/0`."
  @spec append_composer_text(t(), String.t()) :: t()
  def append_composer_text(%__MODULE__{} = home, addition) when is_binary(addition) do
    case append_composer_text_checked(home, addition) do
      {:ok, updated} -> updated
      {:error, :composer_limit_exceeded} -> home
    end
  end

  @spec clamp_composer_text(String.t()) :: String.t()
  defp clamp_composer_text(text) when is_binary(text) and byte_size(text) <= @max_composer_bytes,
    do: text

  defp clamp_composer_text(text) when is_binary(text),
    do: Minga.Frontend.Protocol.Encoding.utf8_prefix_bytes(text, @max_composer_bytes)

  @doc "Deletes the last grapheme from the prompt composer draft."
  @spec delete_composer_grapheme(t()) :: t()
  def delete_composer_grapheme(%__MODULE__{composer_text: ""} = home), do: home

  def delete_composer_grapheme(%__MODULE__{composer_text: text} = home) do
    next =
      case String.graphemes(text) do
        [] -> ""
        graphemes -> graphemes |> Enum.drop(-1) |> Enum.join()
      end

    %{home | composer_text: next, pending_submit?: false}
  end

  @doc "Clears the prompt composer draft text."
  @spec clear_composer(t()) :: t()
  def clear_composer(%__MODULE__{} = home),
    do: %{home | composer_text: "", pending_submit?: false}

  @doc "Marks the preserved Home draft as waiting for shared discovery to settle before sending."
  @spec mark_pending_submit(t()) :: t()
  def mark_pending_submit(%__MODULE__{} = home) do
    _ = ModelDiscovery.preload()
    %{home | pending_submit?: true}
  end

  @doc "Clears any pending Home submit waiting on discovery."
  @spec clear_pending_submit(t()) :: t()
  def clear_pending_submit(%__MODULE__{} = home), do: %{home | pending_submit?: false}

  @doc "Records the explicit model or provider choice selected on Home for the next chat."
  @spec select_model(t(), model_choice() | nil) :: t()
  def select_model(%__MODULE__{} = home, choice),
    do: %{home | model_choice: choice, pending_submit?: false}

  @doc "The item id for a next action."
  @spec action_id({atom(), String.t()} | atom()) :: String.t()
  def action_id({command, _label}), do: action_id(command)
  def action_id(command) when is_atom(command), do: "action-" <> Atom.to_string(command)

  @doc "The item id for the recent file at 1-based position `i`."
  @spec recent_id(pos_integer()) :: String.t()
  def recent_id(i) when is_integer(i) and i > 0, do: "recent-#{i}"

  @doc "The item id for the recent project at 1-based position `i`."
  @spec project_id(pos_integer()) :: String.t()
  def project_id(i) when is_integer(i) and i > 0, do: "project-#{i}"

  @doc "The item id for a Minga task or recent chat, by its exact conversation id."
  @spec task_id(String.t()) :: String.t()
  def task_id(id) when is_binary(id), do: "task-" <> id

  @type activation ::
          {:edit, String.t()}
          | {:open_project, String.t()}
          | {:conversation, String.t()}
          | {:command, atom()}

  @type ordered_chat :: {:override, chat_override()} | {:task, task()}

  @doc """
  Refreshes cached Home readiness from credentials, inference routes, and provider registry.

  Called when entering Home, on relevant events, and before Home submit/picker actions so
  per-frame `FrameIntent` builds avoid disk I/O and GenServer calls.
  """
  @spec refresh_readiness(map()) :: map()
  def refresh_readiness(%{workspace: %{launchpad: %__MODULE__{} = home}} = state) do
    {eval, snapshot} = evaluate_fresh_readiness(state, home)

    cache = %{
      native?: eval.native?,
      any_native?: eval.any_native?,
      discovery_loading?: eval.discovery_loading?,
      choice: home.model_choice,
      resolved_choice: eval.resolved_choice,
      send_ready?: eval.send_ready?,
      configured_provider: snapshot.configured_provider,
      configured_model: snapshot.configured_model,
      configured_resolution: eval.configured_resolution,
      provider_id: snapshot.provider_id,
      extension_lookup: snapshot.extension_lookup,
      route_statuses: snapshot.route_statuses,
      extension_ready?: eval.extension_ready?
    }

    updated = %{home | readiness_cache: cache}
    %{state | workspace: MingaEditor.Session.State.set_launchpad(state.workspace, updated)}
  end

  def refresh_readiness(state), do: state

  @doc "Returns true when shared Home discovery is applicable and has not started yet."
  @spec shared_discovery_unstarted?(map(), t() | nil) :: boolean()
  def shared_discovery_unstarted?(_state, %__MODULE__{overrides: %{provider_status: _}}),
    do: false

  def shared_discovery_unstarted?(state, home) do
    provider_opts = state.agent_connection.agent_provider_opts
    configured_provider = cached_configured_provider(home, state.interaction.options_server)

    llm_override? =
      Keyword.has_key?(provider_opts, :llm_client) and
        not Keyword.has_key?(provider_opts, :credential_opts)

    native_provider_target?(state, home, configured_provider) and
      shared_discovery_path?(provider_opts) and
      not llm_override? and ModelDiscovery.shared_unstarted?()
  end

  @doc """
  Returns true when Home is waiting for shared model discovery or an exact configured-model rebuild.
  """
  @spec discovery_loading?(map()) :: boolean()
  def discovery_loading?(state), do: discovery_loading?(state, state.workspace.launchpad)

  @spec discovery_loading?(map(), t() | nil) :: boolean()
  def discovery_loading?(_state, %__MODULE__{
        overrides: %{provider_status: :installing} = overrides
      }),
      do: not is_binary(overrides[:installing_label])

  def discovery_loading?(_state, %__MODULE__{overrides: %{provider_status: _status}}), do: false

  def discovery_loading?(
        _state,
        %__MODULE__{
          model_choice: choice,
          readiness_cache: %{choice: choice, discovery_loading?: loading?}
        }
      )
      when is_boolean(loading?),
      do: loading?

  def discovery_loading?(state, home) do
    {eval, _snapshot} = evaluate_fresh_readiness(state, home)
    eval.discovery_loading?
  end

  @doc """
  Returns the effective model/provider choice backing both Home's displayed model label and Send's session start options.
  """
  @spec resolved_model_choice(map()) :: model_choice() | nil
  def resolved_model_choice(%{workspace: %{launchpad: home}} = state) do
    resolved_model_choice(state, home)
  end

  @spec resolved_model_choice(map(), t() | nil) :: model_choice() | nil
  defp resolved_model_choice(state, home) do
    if send_ready?(state, home) do
      cached_or_computed_resolved_choice(state, home)
    else
      nil
    end
  end

  @doc """
  Returns true when Home cannot launch with empty `selected_model_opts` and requires a resolved choice.
  """
  @spec requires_resolved_choice?(map()) :: boolean()
  def requires_resolved_choice?(%{workspace: %{launchpad: home}} = state) do
    requires_resolved_choice?(state, home)
  end

  @spec requires_resolved_choice?(map(), t() | nil) :: boolean()
  defp requires_resolved_choice?(
         state,
         %__MODULE__{
           model_choice: choice,
           readiness_cache: %{
             choice: choice,
             provider_id: provider_id,
             configured_model: configured_model
           }
         } = home
       ) do
    requires_resolved_choice_values?(state, home, provider_id, configured_model)
  end

  defp requires_resolved_choice?(state, home) do
    options_server = state.interaction.options_server
    configured_provider = configured_agent_provider(options_server)
    provider_id = target_extension_provider_id(home, configured_provider)
    configured_model = safe_configured_model(options_server)
    requires_resolved_choice_values?(state, home, provider_id, configured_model)
  end

  @doc """
  Returns true when Home has a runnable configured or selected model/provider for Send, independent of background extension installation progress.
  """
  @spec send_ready?(map()) :: boolean()
  def send_ready?(state), do: send_ready?(state, state.workspace.launchpad)

  @spec send_ready?(map(), t() | nil) :: boolean()
  def send_ready?(_state, %__MODULE__{overrides: %{provider_status: status}})
      when status in [:none, :installing],
      do: false

  def send_ready?(_state, %__MODULE__{overrides: %{provider_status: :connected}}), do: true

  def send_ready?(
        state,
        %__MODULE__{
          model_choice: choice,
          readiness_cache: %{choice: choice, send_ready?: ready?} = cache
        } = home
      )
      when is_boolean(ready?) do
    if Keyword.has_key?(state.agent_connection.agent_provider_opts, :credentials_configured_fn) do
      {eval, _snapshot} = evaluate_fresh_readiness(state, home)
      eval.send_ready?
    else
      ready? and cache_consistent?(state, home, cache)
    end
  end

  def send_ready?(state, home) do
    {eval, _snapshot} = evaluate_fresh_readiness(state, home)
    eval.send_ready?
  end

  @spec cached_or_computed_resolved_choice(map(), t() | nil) :: model_choice() | nil
  defp cached_or_computed_resolved_choice(
         state,
         %__MODULE__{
           model_choice: choice,
           readiness_cache: %{choice: choice, resolved_choice: resolved} = cache
         } = home
       ) do
    cond do
      Keyword.has_key?(state.agent_connection.agent_provider_opts, :credentials_configured_fn) ->
        {eval, _snapshot} = evaluate_fresh_readiness(state, home)
        eval.resolved_choice

      cache_consistent?(state, home, cache) ->
        resolved

      true ->
        nil
    end
  end

  defp cached_or_computed_resolved_choice(state, home) do
    {eval, _snapshot} = evaluate_fresh_readiness(state, home)
    eval.resolved_choice
  end

  @doc """
  Resolves `{provider_status, model_label, thinking_label}` in one pass for `FrameIntent`.
  """
  @spec home_summary(map(), t()) :: {:none | :connected | :installing, String.t(), String.t()}
  def home_summary(state, %__MODULE__{} = home) do
    status = provider_status(state, home)
    {model_label, thinking_label} = model_summary(state, home, status)
    {status, model_label, thinking_label}
  end

  @doc """
  Resolves the Home composer's provider readiness (`:none | :connected | :installing`) from
  explicit overrides, active extension installs, injected providers, open conversations, and
  actual configured provider/credential readiness.

  Shared by `FrameIntent` (for the Home composer UI) and `MingaEditor.Commands.Launchpad` so
  displayed connection state and Home actions never disagree.
  """
  @spec provider_status(map()) :: :none | :connected | :installing
  def provider_status(state), do: provider_status(state, state.workspace.launchpad)

  @spec provider_status(map(), t() | nil) :: :none | :connected | :installing
  def provider_status(_state, %__MODULE__{overrides: %{provider_status: status}})
      when status in [:none, :connected, :installing],
      do: status

  def provider_status(state, home) do
    installing_count = state.feedback |> Feedback.installing_extensions() |> length()

    cond do
      installing_count > 0 ->
        :installing

      send_ready?(state, home) ->
        :connected

      discovery_loading?(state, home) ->
        :installing

      model_selection_needed?(state, home) ->
        :connected

      true ->
        :none
    end
  end

  @spec model_selection_needed?(map(), t() | nil) :: boolean()
  defp model_selection_needed?(state, home) do
    provider_opts = state.agent_connection.agent_provider_opts
    configured = cached_configured_model(home, state.interaction.options_server)

    is_nil(home_model_choice(home)) and is_nil(configured) and
      (not shared_discovery_path?(provider_opts) or
         ModelDiscovery.shared_terminal_error() == :ok) and
      any_provider_ready?(state)
  end

  @doc """
  Returns true when any provider on Home is available for picking or switching, even if the
  currently selected `model_choice` went offline.
  """
  @spec any_provider_ready?(map()) :: boolean()
  def any_provider_ready?(%{
        workspace: %{launchpad: %__MODULE__{overrides: %{provider_status: status}}}
      })
      when status in [:none, :installing],
      do: false

  def any_provider_ready?(%{
        workspace: %{launchpad: %__MODULE__{overrides: %{provider_status: :connected}}}
      }),
      do: true

  def any_provider_ready?(state) do
    provider_module = state.agent_connection.agent_provider_module
    provider_opts = state.agent_connection.agent_provider_opts
    test_provider = Application.get_env(:minga, :test_provider_module)

    (not is_nil(provider_module) and provider_module != Native) or
      (is_nil(provider_module) and not is_nil(test_provider) and test_provider != Native) or
      any_native_ready?(state.workspace.launchpad, provider_opts) or
      any_extension_provider_ready?()
  end

  @doc """
  Explains in plain words why the selected or configured Home provider cannot currently send.
  """
  @spec unavailable_reason(map()) :: String.t()
  def unavailable_reason(state) do
    home = state.workspace.launchpad
    provider_opts = state.agent_connection.agent_provider_opts

    case home_model_choice(home) do
      %ModelSelection{} = selection ->
        selected_unavailable_reason(selection, home, provider_opts)

      {:provider, provider_id, label} ->
        lookup = cached_extension_lookup(home, provider_id)
        format_extension_lookup_unavailable(lookup, nil, label)

      {:provider_model, provider_id, model_id, label} ->
        lookup = cached_extension_lookup(home, provider_id)
        format_extension_lookup_unavailable(lookup, model_id, label)

      nil ->
        default_unavailable_reason(state, home, provider_opts)
    end
  end

  @spec cached_extension_lookup(t() | nil, String.t()) ::
          {:ok, ProviderRegistry.Entry.t()} | {:error, term()}
  defp cached_extension_lookup(
         %__MODULE__{
           model_choice: choice,
           readiness_cache: %{
             choice: choice,
             provider_id: provider_id,
             extension_lookup: {tag, _} = lookup
           }
         },
         provider_id
       )
       when tag in [:ok, :error],
       do: matching_extension_lookup(lookup, provider_id)

  defp cached_extension_lookup(_home, provider_id) do
    provider_id
    |> ProviderRegistry.cached_lookup()
    |> matching_extension_lookup(provider_id)
  end

  @spec matching_extension_lookup(
          {:ok, ProviderRegistry.Entry.t()} | {:error, term()} | nil,
          String.t()
        ) :: {:ok, ProviderRegistry.Entry.t()} | {:error, term()} | nil
  defp matching_extension_lookup({:ok, %ProviderRegistry.Entry{spec: %{id: id}}} = lookup, id),
    do: lookup

  defp matching_extension_lookup({:ok, %ProviderRegistry.Entry{}}, _provider_id),
    do: {:error, :not_found}

  defp matching_extension_lookup(other, _provider_id), do: other

  @spec selected_unavailable_reason(ModelSelection.t(), t() | nil, keyword()) :: String.t()
  defp selected_unavailable_reason(
         %ModelSelection{
           route: %{origin: {:contributed, _route_id, _model_id}, provider_label: label}
         } = selection,
         home,
         provider_opts
       ) do
    route_statuses = cached_or_fresh_route_statuses(home, provider_opts)
    shared_loading? = shared_discovery_path?(provider_opts) and ModelDiscovery.shared_loading?()

    case contributed_route_status(selection, route_statuses, shared_loading?, provider_opts) do
      {:unavailable, message} ->
        bound_remedy(message)

      :pending ->
        "#{label} is not ready yet. Choose another model or wait for it to connect."

      :ready ->
        "#{label} is unavailable."
    end
  end

  defp selected_unavailable_reason(%ModelSelection{route: %{request_provider: :apple}}, _h, _opts) do
    "Apple Intelligence is unavailable on this device. Choose another model in /model."
  end

  defp selected_unavailable_reason(%ModelSelection{credential: %OAuth{}}, _home, _opts) do
    "OpenAI Codex credentials are unavailable. Sign in again or choose another model."
  end

  defp selected_unavailable_reason(
         %ModelSelection{credential: %ApiKey{provider: provider}},
         _home,
         _opts
       ) do
    "No LLM credentials are configured for #{provider}."
  end

  defp selected_unavailable_reason(%ModelSelection{}, _home, _opts) do
    "No LLM credentials are configured for the selected Native model."
  end

  @spec cached_or_fresh_route_statuses(t() | nil, keyword()) :: route_status_snapshot()
  defp cached_or_fresh_route_statuses(
         %__MODULE__{model_choice: choice, readiness_cache: %{choice: choice, route_statuses: s}},
         _provider_opts
       ),
       do: s

  defp cached_or_fresh_route_statuses(_home, provider_opts),
    do: cached_route_statuses_snapshot(provider_opts)

  @spec any_extension_provider_ready?() :: boolean()
  defp any_extension_provider_ready? do
    ProviderRegistry.cached_all()
    |> Enum.any?(fn entry ->
      entry.enabled? and entry.spec.id != "native" and
        not match?(%{availability: {:unavailable, _, _}}, entry.status)
    end)
  end

  @spec format_extension_lookup_unavailable(
          {:ok, ProviderRegistry.Entry.t()} | {:error, term()},
          String.t() | nil,
          String.t()
        ) :: String.t()
  defp format_extension_lookup_unavailable(
         {:ok, %{status: %{availability: {:unavailable, _reason, remedy}}}},
         _model_id,
         label
       ) do
    "#{label} cannot send: #{bound_remedy(remedy)}"
  end

  defp format_extension_lookup_unavailable(
         {:ok, %ProviderRegistry.Entry{} = entry},
         model_id,
         label
       ) do
    if is_binary(model_id) and not ProviderRegistry.model_offered?(entry, model_id) do
      "#{label} was removed from #{entry.spec.display_name}. Choose another model in /model."
    else
      "#{label} is unavailable."
    end
  end

  defp format_extension_lookup_unavailable({:error, :disabled}, _model_id, label),
    do: "#{label} is disabled."

  defp format_extension_lookup_unavailable({:error, :not_found}, _model_id, label),
    do: "#{label} is no longer available."

  @spec bound_remedy(String.t()) :: String.t()
  defp bound_remedy(remedy), do: Minga.Frontend.Protocol.Encoding.utf8_prefix_bytes(remedy, 200)

  @spec default_unavailable_reason(map(), t() | nil, keyword()) :: String.t()
  defp default_unavailable_reason(state, home, provider_opts) do
    options_server = state.interaction.options_server

    case cached_configured_provider(home, options_server) do
      provider_id when is_binary(provider_id) and provider_id not in ["", "native"] ->
        lookup = cached_extension_lookup(home, provider_id)
        format_extension_lookup_unavailable(lookup, nil, provider_id)

      _native_or_auto ->
        native_default_unavailable_reason(state, home, options_server, provider_opts)
    end
  end

  @spec native_default_unavailable_reason(
          map(),
          t() | nil,
          Minga.Config.Options.server(),
          keyword()
        ) :: String.t()
  defp native_default_unavailable_reason(state, home, options_server, provider_opts) do
    case cached_configured_model(home, options_server) do
      configured when is_binary(configured) and configured != "" ->
        configured_model_unavailable_reason(home, configured, options_server, provider_opts)

      _unconfigured ->
        unconfigured_unavailable_reason(state, provider_opts)
    end
  end

  @spec unconfigured_unavailable_reason(map(), keyword()) :: String.t()
  defp unconfigured_unavailable_reason(state, provider_opts) do
    case shared_terminal_unavailable_reason(provider_opts) do
      {:error, message} ->
        message

      :ok ->
        cond do
          oauth_only_for_default?(provider_opts) ->
            "Choose a model offered by your Codex account in /model."

          any_provider_ready?(state) ->
            "Choose a model in /model before sending."

          true ->
            "No Agent provider is configured yet."
        end
    end
  end

  @spec shared_terminal_unavailable_reason(keyword()) :: {:error, String.t()} | :ok
  defp shared_terminal_unavailable_reason(provider_opts) do
    if shared_discovery_path?(provider_opts) do
      case ModelDiscovery.shared_terminal_error() do
        {:error, message} -> {:error, bound_remedy(message)}
        :ok -> :ok
      end
    else
      :ok
    end
  end

  @spec configured_model_unavailable_reason(
          t() | nil,
          String.t(),
          Minga.Config.Options.server(),
          keyword()
        ) :: String.t()
  defp configured_model_unavailable_reason(home, configured, options_server, provider_opts) do
    resolution =
      case home do
        %__MODULE__{
          readiness_cache: %{configured_model: ^configured, configured_resolution: cached}
        } ->
          cached

        _other ->
          route_statuses = cached_route_statuses_snapshot(provider_opts)

          shared_loading? =
            shared_discovery_path?(provider_opts) and ModelDiscovery.shared_loading?()

          resolve_configured_model(
            configured,
            options_server,
            provider_opts,
            route_statuses,
            shared_loading?
          )
      end

    case resolution do
      {:error, reason} -> bound_remedy(ModelResolver.message(reason))
      _other -> "No Agent provider is configured yet."
    end
  end

  @spec oauth_only_for_default?(keyword()) :: boolean()
  defp oauth_only_for_default?(provider_opts) do
    case shared_discovery(provider_opts) do
      {:ok, candidates, _notice, _token} ->
        Enum.any?(candidates, &(&1.selection.route.request_provider == :openai_codex)) and
          not Enum.any?(candidates, &default_selectable_candidate?(&1, %{}))

      _isolated_or_unavailable ->
        snapshot_oauth_only?(provider_opts)
    end
  end

  @spec snapshot_oauth_only?(keyword()) :: boolean()
  defp snapshot_oauth_only?(provider_opts) do
    snapshot = read_credential_snapshot(provider_opts)
    not is_nil(snapshot.oauth_ref) and map_size(snapshot.provider_sources) == 0
  end

  @doc "Returns `{model_label, thinking_label}` for the Home composer."
  @spec model_summary(map()) :: {String.t(), String.t()}
  def model_summary(%{workspace: %{launchpad: %__MODULE__{} = home}} = state) do
    model_summary(state, home, provider_status(state, home))
  end

  def model_summary(state), do: model_summary(state, nil, provider_status(state, nil))

  @spec model_summary(map(), t() | nil, :none | :connected | :installing) ::
          {String.t(), String.t()}
  defp model_summary(_state, _home, status) when status != :connected, do: {"", ""}

  defp model_summary(state, home, :connected) do
    state
    |> resolved_model_choice(home)
    |> format_model_choice_summary()
  end

  @spec format_model_choice_summary(model_choice() | nil) :: {String.t(), String.t()}
  defp format_model_choice_summary(%ModelSelection{} = selection) do
    {
      ModelChoices.short_name(selection.route.display_name),
      format_thinking_level(selection.policy.reasoning.effort)
    }
  end

  defp format_model_choice_summary({:provider, _provider_id, label}),
    do: {ModelChoices.short_name(label), ""}

  defp format_model_choice_summary({:provider_model, _provider_id, _model_id, label}),
    do: {ModelChoices.short_name(label), ""}

  defp format_model_choice_summary(nil), do: {"", ""}

  @spec cached_configured_provider(t() | nil, Minga.Config.Options.server()) ::
          atom() | String.t()
  defp cached_configured_provider(
         %__MODULE__{
           model_choice: choice,
           readiness_cache: %{choice: choice, configured_provider: configured_provider}
         },
         _options_server
       ),
       do: configured_provider

  defp cached_configured_provider(_home, options_server),
    do: configured_agent_provider(options_server)

  @spec cached_configured_model(t() | nil, Minga.Config.Options.server()) :: String.t() | nil
  defp cached_configured_model(
         %__MODULE__{
           model_choice: choice,
           readiness_cache: %{choice: choice, configured_model: configured_model}
         },
         _options_server
       ),
       do: configured_model

  defp cached_configured_model(_home, options_server),
    do: safe_configured_model(options_server)

  @spec target_extension_provider_id(t() | nil, atom() | String.t()) :: String.t() | nil
  defp target_extension_provider_id(%__MODULE__{model_choice: {:provider, id, _}}, _configured),
    do: id

  defp target_extension_provider_id(
         %__MODULE__{model_choice: {:provider_model, id, _, _}},
         _configured
       ),
       do: id

  defp target_extension_provider_id(%__MODULE__{model_choice: %ModelSelection{}}, _configured),
    do: nil

  defp target_extension_provider_id(_home, provider)
       when is_binary(provider) and provider not in ["", "native"],
       do: provider

  defp target_extension_provider_id(_home, _configured), do: nil

  @spec configured_agent_provider(Minga.Config.Options.server()) :: atom() | String.t()
  defp configured_agent_provider(options_server) do
    Options.get(options_server, :agent_provider) || :auto
  rescue
    ArgumentError -> :auto
  catch
    :exit, _reason -> :auto
  end

  @spec isolated_provider_opts?(keyword()) :: boolean()
  defp isolated_provider_opts?(provider_opts) do
    Keyword.has_key?(provider_opts, :credential_opts) or
      Keyword.has_key?(provider_opts, :model_resolver_opts)
  end

  @spec shared_discovery(keyword()) :: ModelDiscovery.snapshot() | :unavailable | :isolated
  defp shared_discovery(provider_opts) do
    case Keyword.fetch(provider_opts, :shared_discovery_fn) do
      {:ok, fun} when is_function(fun, 0) ->
        fun.()

      :error ->
        if isolated_provider_opts?(provider_opts),
          do: :isolated,
          else: ModelDiscovery.cached_shared()
    end
  end

  @spec evaluate_fresh_readiness(map(), t() | nil) :: {readiness_eval(), readiness_snapshot()}
  defp evaluate_fresh_readiness(state, home) do
    snapshot = capture_readiness_snapshot(state, home)
    {evaluate_readiness(home, snapshot), snapshot}
  end

  @spec capture_readiness_snapshot(map(), t() | nil) :: readiness_snapshot()
  defp capture_readiness_snapshot(state, home) do
    provider_opts = state.agent_connection.agent_provider_opts
    options_server = state.interaction.options_server
    configured_provider = configured_agent_provider(options_server)
    configured_model = safe_configured_model(options_server)
    remembered = remembered_levels(options_server)
    provider_id = target_extension_provider_id(home, configured_provider)

    extension_lookup =
      if is_binary(provider_id) do
        provider_id
        |> ProviderRegistry.cached_lookup()
        |> matching_extension_lookup(provider_id)
      end

    %{
      provider_module: state.agent_connection.agent_provider_module,
      test_provider: Application.get_env(:minga, :test_provider_module),
      provider_opts: provider_opts,
      options_server: options_server,
      configured_provider: configured_provider,
      configured_model: configured_model,
      remembered: remembered,
      provider_id: provider_id,
      extension_lookup: extension_lookup,
      route_statuses: cached_route_statuses_snapshot(provider_opts),
      shared_discovery: shared_discovery(provider_opts),
      shared_loading?: shared_discovery_path?(provider_opts) and ModelDiscovery.shared_loading?()
    }
  end

  @spec evaluate_readiness(t() | nil, readiness_snapshot()) :: readiness_eval()
  defp evaluate_readiness(home, snapshot) do
    {native?, extension_ready?, configured_resolution, resolved_choice, send_ready?} =
      evaluate_choice_readiness(home, snapshot)

    any_native? =
      compute_any_native_ready?(
        snapshot.provider_opts,
        snapshot.shared_discovery,
        snapshot.route_statuses
      )

    discovery_loading? =
      compute_discovery_loading?(home, native?, configured_resolution, snapshot)

    %{
      native?: native?,
      any_native?: any_native?,
      discovery_loading?: discovery_loading?,
      configured_resolution: configured_resolution,
      resolved_choice: resolved_choice,
      send_ready?: send_ready?,
      extension_ready?: extension_ready?
    }
  end

  @spec evaluate_choice_readiness(t() | nil, readiness_snapshot()) ::
          {boolean(), boolean(), configured_resolution(), model_choice() | nil, boolean()}
  defp evaluate_choice_readiness(home, snapshot) do
    explicit_non_native? =
      not is_nil(snapshot.provider_module) and snapshot.provider_module != Native

    if explicit_non_native? do
      {false, false, :unconfigured, nil, true}
    else
      evaluate_model_or_default(home_model_choice(home), snapshot)
    end
  end

  @spec evaluate_model_or_default(model_choice() | nil, readiness_snapshot()) ::
          {boolean(), boolean(), configured_resolution(), model_choice() | nil, boolean()}
  defp evaluate_model_or_default(%ModelSelection{} = selection, snapshot) do
    native? = selected_native_ready?(selection, snapshot)
    {native?, false, :unconfigured, if(native?, do: selection, else: nil), native?}
  end

  defp evaluate_model_or_default({:provider, provider_id, _label} = choice, snapshot) do
    evaluate_explicit_extension(choice, provider_id, snapshot)
  end

  defp evaluate_model_or_default(
         {:provider_model, provider_id, _model_id, _label} = choice,
         snapshot
       ) do
    evaluate_explicit_extension(choice, provider_id, snapshot)
  end

  defp evaluate_model_or_default(nil, snapshot) do
    fallback_non_native? =
      is_nil(snapshot.provider_module) and not is_nil(snapshot.test_provider) and
        snapshot.test_provider != Native

    cond do
      fallback_non_native? ->
        {false, false, :unconfigured, nil, true}

      is_binary(snapshot.provider_id) ->
        ext_ready? =
          extension_lookup_ready?(nil, snapshot.provider_id, snapshot.extension_lookup, snapshot)

        resolved =
          if ext_ready? do
            default_extension_choice_from_lookup(
              snapshot.provider_id,
              snapshot.extension_lookup,
              snapshot.configured_model
            )
          end

        {false, ext_ready?, :unconfigured, resolved, ext_ready? and not is_nil(resolved)}

      is_binary(snapshot.configured_model) and snapshot.configured_model != "" ->
        resolution =
          resolve_configured_model(
            snapshot.configured_model,
            snapshot.options_server,
            snapshot.provider_opts,
            snapshot.route_statuses,
            snapshot.shared_loading?
          )

        {native?, resolved} =
          case resolution do
            {:ok, %ModelSelection{} = selection} -> {true, selection}
            _other -> {false, nil}
          end

        {native?, false, resolution, resolved, native?}

      true ->
        {native?, resolved} = default_native_ready_and_choice(snapshot)
        {native?, false, :unconfigured, resolved, native?}
    end
  end

  @spec evaluate_explicit_extension(model_choice(), String.t(), readiness_snapshot()) ::
          {boolean(), boolean(), configured_resolution(), model_choice() | nil, boolean()}
  defp evaluate_explicit_extension(choice, provider_id, snapshot) do
    ext_ready? =
      extension_lookup_ready?(choice, provider_id, snapshot.extension_lookup, snapshot)

    {false, ext_ready?, :unconfigured, if(ext_ready?, do: choice, else: nil), ext_ready?}
  end

  @spec cache_consistent?(map(), t() | nil, map()) :: boolean()
  defp cache_consistent?(state, home, cache) do
    extension_ok? =
      case Map.get(cache, :provider_id) do
        provider_id when is_binary(provider_id) ->
          case Map.get(cache, :extension_lookup) do
            {:ok, %ProviderRegistry.Entry{spec: %{id: ^provider_id}}} -> true
            {:ok, %ProviderRegistry.Entry{}} -> false
            _error_or_nil -> not Map.get(cache, :send_ready?, false)
          end

        _nil ->
          true
      end

    resolved_ok? =
      not Map.get(cache, :send_ready?, false) or
        not requires_resolved_choice_from_cache?(state, home, cache) or
        not is_nil(Map.get(cache, :resolved_choice))

    extension_ok? and resolved_ok?
  end

  @spec requires_resolved_choice_from_cache?(map(), t() | nil, map()) :: boolean()
  defp requires_resolved_choice_from_cache?(state, home, cache) do
    requires_resolved_choice_values?(
      state,
      home,
      Map.get(cache, :provider_id),
      Map.get(cache, :configured_model)
    )
  end

  @spec requires_resolved_choice_values?(map(), t() | nil, String.t() | nil, String.t() | nil) ::
          boolean()
  defp requires_resolved_choice_values?(state, home, provider_id, configured_model) do
    provider_module = state.agent_connection.agent_provider_module
    provider_opts = state.agent_connection.agent_provider_opts
    choice = home_model_choice(home)

    cond do
      match?(%__MODULE__{overrides: %{provider_status: _}}, home) ->
        false

      explicit_non_native_module?(provider_module) ->
        false

      not is_nil(choice) ->
        true

      fallback_non_native_module?(provider_module) ->
        false

      is_binary(provider_id) ->
        true

      true ->
        not unconfigured_test_provider_opts?(provider_opts, configured_model)
    end
  end

  @spec explicit_non_native_module?(module() | nil) :: boolean()
  defp explicit_non_native_module?(provider_module),
    do: not is_nil(provider_module) and provider_module != Native

  @spec fallback_non_native_module?(module() | nil) :: boolean()
  defp fallback_non_native_module?(nil) do
    test_provider = Application.get_env(:minga, :test_provider_module)
    not is_nil(test_provider) and test_provider != Native
  end

  defp fallback_non_native_module?(_provider_module), do: false

  @spec unconfigured_test_provider_opts?(keyword(), String.t() | nil) :: boolean()
  defp unconfigured_test_provider_opts?(provider_opts, configured_model) do
    llm_only? =
      Keyword.has_key?(provider_opts, :llm_client) and
        not Keyword.has_key?(provider_opts, :credential_opts)

    unconfigured_isolated? =
      isolated_provider_opts?(provider_opts) and
        (is_nil(configured_model) or configured_model == "")

    Keyword.has_key?(provider_opts, :credentials_configured_fn) or llm_only? or
      unconfigured_isolated?
  end

  @spec any_native_ready?(t() | nil, keyword()) :: boolean()
  defp any_native_ready?(home, provider_opts) do
    if Keyword.has_key?(provider_opts, :credentials_configured_fn) do
      compute_any_native_ready?(
        provider_opts,
        shared_discovery(provider_opts),
        cached_route_statuses_snapshot(provider_opts)
      )
    else
      case home do
        %__MODULE__{readiness_cache: %{any_native?: ready?}} when is_boolean(ready?) ->
          ready?

        _other ->
          compute_any_native_ready?(
            provider_opts,
            shared_discovery(provider_opts),
            cached_route_statuses_snapshot(provider_opts)
          )
      end
    end
  end

  @spec compute_discovery_loading?(
          t() | nil,
          boolean(),
          configured_resolution(),
          readiness_snapshot()
        ) :: boolean()
  defp compute_discovery_loading?(
         %__MODULE__{overrides: %{provider_status: _status}},
         _native?,
         _configured_resolution,
         _snapshot
       ),
       do: false

  defp compute_discovery_loading?(home, native?, configured_resolution, snapshot) do
    shared_path? =
      native_provider_target?(
        %{agent_connection: %{agent_provider_module: snapshot.provider_module}},
        home,
        snapshot.configured_provider
      ) and shared_discovery_path?(snapshot.provider_opts)

    shared_path? and
      (configured_resolution == {:pending, :discovery} or
         pending_unconfigured_or_selected?(home, native?, snapshot))
  end

  @spec native_provider_target?(map(), t() | nil, atom() | String.t()) :: boolean()
  defp native_provider_target?(state, home, configured_provider) do
    provider_module = state.agent_connection.agent_provider_module
    test_provider = Application.get_env(:minga, :test_provider_module)

    native_mod? =
      provider_module == Native or
        (is_nil(provider_module) and (is_nil(test_provider) or test_provider == Native))

    native_mod? and is_nil(target_extension_provider_id(home, configured_provider))
  end

  @spec shared_discovery_path?(keyword()) :: boolean()
  defp shared_discovery_path?(provider_opts) do
    not isolated_provider_opts?(provider_opts) and
      not Keyword.has_key?(provider_opts, :credentials_configured_fn) and
      not Keyword.has_key?(provider_opts, :shared_discovery_fn)
  end

  @spec pending_unconfigured_or_selected?(t() | nil, boolean(), readiness_snapshot()) ::
          boolean()
  defp pending_unconfigured_or_selected?(home, native?, snapshot) do
    provider_opts = snapshot.provider_opts

    llm_override? =
      Keyword.has_key?(provider_opts, :llm_client) and
        not Keyword.has_key?(provider_opts, :credential_opts)

    choice = home_model_choice(home)
    apple_choice? = match?(%ModelSelection{route: %{request_provider: :apple}}, choice)

    contributed_pending? =
      match?(%ModelSelection{route: %{origin: {:contributed, _, _}}}, choice) and
        route_selection_readiness(
          choice,
          snapshot.route_statuses,
          snapshot.shared_loading?,
          provider_opts
        ) == :pending

    waiting_on_unconfigured? =
      is_nil(snapshot.configured_model) and is_nil(choice) and not native?

    waiting_on_selection? =
      match?(%ModelSelection{}, choice) and
        (apple_choice? or contributed_pending? or snapshot.shared_discovery == :unavailable)

    not llm_override? and snapshot.shared_loading? and
      (waiting_on_unconfigured? or waiting_on_selection?)
  end

  @spec selected_native_ready?(ModelSelection.t(), readiness_snapshot()) :: boolean()
  defp selected_native_ready?(
         %ModelSelection{route: %{origin: {:contributed, _route_id, _model_id}}} = selection,
         snapshot
       ) do
    contributed_route_status(
      selection,
      snapshot.route_statuses,
      snapshot.shared_loading?,
      snapshot.provider_opts
    ) == :ready
  end

  defp selected_native_ready?(%ModelSelection{route: %{request_provider: :apple}}, snapshot),
    do: apple_ready?(snapshot.provider_opts, snapshot.shared_discovery)

  defp selected_native_ready?(
         %ModelSelection{credential: %OAuth{} = oauth} = selection,
         snapshot
       ) do
    provider_opts = snapshot.provider_opts

    cond do
      Keyword.has_key?(provider_opts, :credentials_configured_fn) ->
        configured_fn_ready?(provider_opts)

      Keyword.has_key?(provider_opts, :llm_client) and
          not Keyword.has_key?(provider_opts, :credential_opts) ->
        true

      true ->
        case snapshot.shared_discovery do
          {:ok, candidates, _notice, _token} ->
            Enum.any?(
              candidates,
              &(ModelSelection.id(&1.selection) == ModelSelection.id(selection))
            )

          _isolated_or_unavailable ->
            oauth_matches_snapshot?(oauth, read_credential_snapshot(provider_opts))
        end
    end
  end

  defp selected_native_ready?(
         %ModelSelection{credential: %ApiKey{provider: cred_provider, source: cred_source}} =
           selection,
         snapshot
       ) do
    provider_opts = snapshot.provider_opts

    cond do
      Keyword.has_key?(provider_opts, :credentials_configured_fn) ->
        configured_fn_ready?(provider_opts)

      Keyword.has_key?(provider_opts, :llm_client) and
          not Keyword.has_key?(provider_opts, :credential_opts) ->
        true

      true ->
        case snapshot.shared_discovery do
          {:ok, candidates, _notice, _token} ->
            Enum.any?(
              candidates,
              &(ModelSelection.id(&1.selection) == ModelSelection.id(selection))
            )

          _isolated_or_unavailable ->
            CredentialSnapshot.provider_source(
              read_credential_snapshot(provider_opts),
              cred_provider
            ) == cred_source
        end
    end
  end

  defp selected_native_ready?(%ModelSelection{}, _snapshot), do: false

  @spec oauth_matches_snapshot?(OAuth.t(), CredentialSnapshot.t()) :: boolean()
  defp oauth_matches_snapshot?(oauth, %CredentialSnapshot{oauth_ref: %OAuth{} = current}) do
    current.account_id == oauth.account_id and current.source_id == oauth.source_id
  end

  defp oauth_matches_snapshot?(_oauth, _snapshot), do: false

  @spec resolve_configured_model(
          String.t() | nil,
          Minga.Config.Options.server(),
          keyword(),
          route_status_snapshot(),
          boolean()
        ) :: configured_resolution()
  defp resolve_configured_model(
         nil,
         _options_server,
         _provider_opts,
         _route_statuses,
         _shared_loading?
       ),
       do: :unconfigured

  defp resolve_configured_model(
         configured,
         options_server,
         provider_opts,
         route_statuses,
         shared_loading?
       )
       when is_binary(configured) do
    cond do
      Keyword.has_key?(provider_opts, :credentials_configured_fn) and
          not configured_fn_ready?(provider_opts) ->
        {:error, {:credential_unavailable, "configured-profile"}}

      Keyword.has_key?(provider_opts, :shared_discovery_fn) ->
        {:error, :no_available_model}

      not isolated_provider_opts?(provider_opts) ->
        resolve_from_shared_discovery(
          configured,
          options_server,
          provider_opts,
          route_statuses,
          shared_loading?
        )

      true ->
        resolve_isolated_configured(
          configured,
          options_server,
          provider_opts,
          route_statuses,
          shared_loading?
        )
    end
  end

  @spec resolve_from_shared_discovery(
          String.t(),
          Minga.Config.Options.server(),
          keyword(),
          route_status_snapshot(),
          boolean()
        ) :: configured_resolution()
  defp resolve_from_shared_discovery(
         configured,
         options_server,
         provider_opts,
         route_statuses,
         shared_loading?
       ) do
    case ModelDiscovery.cached_shared_configured(configured) do
      {:ok, {:ok, selection}} ->
        verify_resolved_selection(
          selection,
          options_server,
          provider_opts,
          route_statuses,
          shared_loading?
        )

      {:ok, {:error, reason} = error} ->
        if ModelDiscovery.shared_credentials_error() == :ok and
             configured_route_error_pending?(configured, reason, provider_opts, shared_loading?),
           do: {:pending, :discovery},
           else: error

      :unavailable ->
        resolve_unavailable_shared(options_server, shared_loading?)
    end
  end

  @spec configured_route_error_pending?(String.t(), term(), keyword(), boolean()) :: boolean()
  defp configured_route_error_pending?(configured, reason, provider_opts, shared_loading?)
       when is_binary(configured) do
    provisional_error? =
      match?({:model_not_found, _}, reason) or
        match?({:selection_correction_required, _}, reason) or
        match?({:route_unavailable, _}, reason) or
        reason == :no_available_model

    provisional_error? and configured_route_pending?(configured, provider_opts, shared_loading?)
  end

  @spec configured_route_pending?(String.t(), keyword(), boolean()) :: boolean()
  defp configured_route_pending?("ms2_" <> _rest = configured, provider_opts, shared_loading?) do
    case String.split(configured, ":", parts: 2) do
      [_id, route_id] ->
        route_probe_pending?(route_id, provider_opts, shared_loading?)

      [_id] ->
        not isolated_provider_opts?(provider_opts) and shared_loading? and
          ModelDiscovery.any_shared_route_pending?()
    end
  end

  defp configured_route_pending?(configured, provider_opts, shared_loading?) do
    case String.split(configured, ":", parts: 2) do
      [route_id, _model_id] -> route_probe_pending?(route_id, provider_opts, shared_loading?)
      _other -> false
    end
  end

  @spec resolve_unavailable_shared(Minga.Config.Options.server(), boolean()) ::
          configured_resolution()
  defp resolve_unavailable_shared(options_server, shared_loading?) do
    case ModelDiscovery.shared_credentials_error() do
      {:error, message} ->
        if shared_loading?,
          do: {:pending, :discovery},
          else: {:error, {:route_unavailable, message}}

      :ok ->
        _ = ModelDiscovery.preload()

        if shared_loading? or
             (options_server == Minga.Config.Options and ModelDiscovery.shared_ready?()),
           do: {:pending, :discovery},
           else: {:error, :no_available_model}
    end
  end

  @spec resolve_isolated_configured(
          String.t(),
          Minga.Config.Options.server(),
          keyword(),
          route_status_snapshot(),
          boolean()
        ) :: {:ok, ModelSelection.t()} | {:error, term()}
  defp resolve_isolated_configured(
         configured,
         options_server,
         provider_opts,
         route_statuses,
         shared_loading?
       ) do
    snapshot = read_credential_snapshot(provider_opts)
    config = isolated_resolver_config(configured, options_server, provider_opts)
    model_resolver_opts = Keyword.get(provider_opts, :model_resolver_opts, [])

    base_opts = [
      backend_spec: MingaAgent.ProviderPacks.Native.spec(),
      config: config,
      route_lookup: :cached
    ]

    resolver_opts =
      base_opts
      |> Keyword.merge(model_resolver_opts)
      |> maybe_override_snapshot(provider_opts, snapshot)
      |> Keyword.put_new(:require_apple_ready, true)
      |> maybe_put_apple_readiness()

    case ModelResolver.resolve(configured, resolver_opts) do
      {:ok, selection} ->
        verify_resolved_selection(
          selection,
          options_server,
          provider_opts,
          route_statuses,
          shared_loading?
        )

      {:error, _reason} = error ->
        error
    end
  end

  @spec maybe_override_snapshot(keyword(), keyword(), CredentialSnapshot.t()) :: keyword()
  defp maybe_override_snapshot(resolver_opts, provider_opts, snapshot) do
    if Keyword.has_key?(provider_opts, :credential_opts) or
         not Keyword.has_key?(resolver_opts, :credential_snapshot) do
      Keyword.put(resolver_opts, :credential_snapshot, snapshot)
    else
      resolver_opts
    end
  end

  @spec maybe_put_apple_readiness(keyword()) :: keyword()
  defp maybe_put_apple_readiness(resolver_opts) do
    apple_readiness = Keyword.get(resolver_opts, :apple_discovery, {:error, :unsupported})
    Keyword.put_new(resolver_opts, :apple_selection_readiness, apple_readiness)
  end

  @spec isolated_resolver_config(
          String.t(),
          Minga.Config.Options.server(),
          keyword()
        ) :: AgentConfig.t()
  defp isolated_resolver_config(configured, options_server, provider_opts) do
    Keyword.get_lazy(provider_opts, :config, fn ->
      %AgentConfig{
        model: configured,
        model_favorites: safe_option(options_server, :agent_model_favorites, []),
        models: safe_option(options_server, :agent_models, [])
      }
    end)
  end

  @spec safe_option(Minga.Config.Options.server(), atom(), term()) :: term()
  defp safe_option(options_server, name, default) do
    Options.get(options_server, name) || default
  rescue
    ArgumentError -> default
  catch
    :exit, _reason -> default
  end

  @spec verify_resolved_selection(
          ModelSelection.t(),
          Minga.Config.Options.server(),
          keyword(),
          route_status_snapshot(),
          boolean()
        ) :: configured_resolution()
  defp verify_resolved_selection(
         selection,
         options_server,
         provider_opts,
         route_statuses,
         shared_loading?
       ) do
    case route_selection_readiness(selection, route_statuses, shared_loading?, provider_opts) do
      :ready ->
        {:ok, apply_configured_thinking(selection, options_server)}

      :pending ->
        {:pending, :discovery}

      :unavailable ->
        message =
          route_unavailable_message(selection, route_statuses, shared_loading?, provider_opts)

        {:error, {:route_unavailable, message}}
    end
  end

  @spec apply_configured_thinking(ModelSelection.t(), Minga.Config.Options.server()) ::
          ModelSelection.t()
  defp apply_configured_thinking(selection, options_server) do
    level = safe_configured_thinking_level(options_server)

    if is_binary(level) and level in selection.policy.reasoning.options do
      case ModelSelection.with_reasoning(selection, level) do
        {:ok, updated} -> updated
        {:error, _reason} -> selection
      end
    else
      selection
    end
  end

  @spec route_selection_readiness(
          ModelSelection.t(),
          route_status_snapshot(),
          boolean(),
          keyword()
        ) :: :ready | :pending | :unavailable
  defp route_selection_readiness(
         %ModelSelection{route: %{origin: {:contributed, _route_id, _model_id}}} = selection,
         route_statuses,
         shared_loading?,
         provider_opts
       ) do
    case contributed_route_status(selection, route_statuses, shared_loading?, provider_opts) do
      :ready -> :ready
      :pending -> :pending
      {:unavailable, _message} -> :unavailable
    end
  end

  defp route_selection_readiness(%ModelSelection{}, _route_statuses, _shared_loading?, _opts),
    do: :ready

  @spec contributed_route_status(
          ModelSelection.t(),
          route_status_snapshot(),
          boolean(),
          keyword()
        ) :: :ready | :pending | {:unavailable, String.t()}
  defp contributed_route_status(
         %ModelSelection{
           route: %{origin: {:contributed, route_id, _model_id}, provider_label: label},
           credential: cred
         } = selection,
         route_statuses,
         shared_loading?,
         provider_opts
       ) do
    if route_probe_pending?(route_id, provider_opts, shared_loading?) do
      :pending
    else
      statuses = route_statuses_map(route_statuses)

      case Map.get(statuses, route_id) do
        %InferenceRouteStatus{availability: {:ready, account}} ->
          contributed_ready_account_status(
            selection,
            route_id,
            label,
            account,
            cred,
            provider_opts
          )

        %InferenceRouteStatus{availability: {:unavailable, _reason, remedy}} ->
          {:unavailable, remedy}

        %InferenceRouteStatus{availability: :unknown} ->
          {:unavailable,
           "#{label} is not ready yet. Choose another model or wait for it to connect."}

        nil ->
          {:unavailable, InferenceRouteRegistry.unregistered_message(route_id)}
      end
    end
  end

  @spec contributed_ready_account_status(
          ModelSelection.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          ModelSelection.credential_ref(),
          keyword()
        ) :: :ready | {:unavailable, String.t()}
  defp contributed_ready_account_status(
         selection,
         route_id,
         _label,
         account,
         %RouteOwned{account_ref: account},
         provider_opts
       ) do
    registry = route_registry(provider_opts)

    case InferenceRouteRegistry.cached_lookup_snapshot(registry, route_id) do
      {:ok, entry} ->
        case ModelResolver.validate_contributed_selection(selection, entry) do
          :ok -> :ready
          {:error, message} -> {:unavailable, message}
        end

      :unavailable ->
        :ready

      {:error, :not_found} ->
        {:unavailable, InferenceRouteRegistry.unregistered_message(route_id)}
    end
  end

  defp contributed_ready_account_status(
         _selection,
         _route_id,
         label,
         _account,
         _other_cred,
         _provider_opts
       ) do
    {:unavailable, "#{label} is signed in to a different account. Choose a model again."}
  end

  @spec route_registry(keyword()) :: GenServer.server()
  defp route_registry(provider_opts) do
    provider_opts
    |> Keyword.get(:model_resolver_opts, [])
    |> Keyword.get(:inference_routes, InferenceRouteRegistry)
  end

  @spec route_probe_pending?(String.t(), keyword(), boolean()) :: boolean()
  defp route_probe_pending?(route_id, provider_opts, shared_loading?) when is_binary(route_id) do
    not isolated_provider_opts?(provider_opts) and
      shared_loading? and
      (ModelDiscovery.shared_route_pending?(route_id) or registry_route_unverified?(route_id))
  end

  @spec registry_route_unverified?(String.t()) :: boolean()
  defp registry_route_unverified?(route_id) do
    case InferenceRouteRegistry.cached_lookup(InferenceRouteRegistry, route_id) do
      {:ok, %{models_pending?: true}} -> true
      {:ok, %{status: %InferenceRouteStatus{availability: :unknown}}} -> true
      _other -> false
    end
  end

  @spec route_unavailable_message(
          ModelSelection.t(),
          route_status_snapshot(),
          boolean(),
          keyword()
        ) :: String.t()
  defp route_unavailable_message(
         %ModelSelection{route: %{provider_label: label}} = selection,
         route_statuses,
         shared_loading?,
         provider_opts
       ) do
    case contributed_route_status(selection, route_statuses, shared_loading?, provider_opts) do
      {:unavailable, message} -> bound_remedy(message)
      :pending -> "#{label} is not ready yet. Choose another model or wait for it to connect."
      :ready -> "#{label} is unavailable."
    end
  end

  @spec default_native_ready_and_choice(readiness_snapshot()) ::
          {boolean(), ModelSelection.t() | nil}
  defp default_native_ready_and_choice(snapshot) do
    provider_opts = snapshot.provider_opts

    cond do
      Keyword.has_key?(provider_opts, :credentials_configured_fn) ->
        {configured_fn_ready?(provider_opts), nil}

      Keyword.has_key?(provider_opts, :llm_client) and
          not Keyword.has_key?(provider_opts, :credential_opts) ->
        {true, nil}

      true ->
        case snapshot.shared_discovery do
          {:ok, candidates, _notice, _token} ->
            selection =
              default_selection_from_candidates(
                candidates,
                snapshot.remembered,
                snapshot.route_statuses
              )

            {not is_nil(selection), selection}

          :isolated ->
            ready? =
              ready_inference_route?(snapshot.route_statuses) or
                default_api_key_ready?(provider_opts)

            {ready?, nil}

          :unavailable ->
            {false, nil}
        end
    end
  end

  @spec default_api_key_ready?(keyword()) :: boolean()
  defp default_api_key_ready?(provider_opts) do
    snapshot = read_credential_snapshot(provider_opts)

    map_size(snapshot.provider_sources) > 0 and
      catalog_has_models_for_snapshot?(provider_opts, snapshot)
  end

  @spec catalog_has_models_for_snapshot?(keyword(), CredentialSnapshot.t()) :: boolean()
  defp catalog_has_models_for_snapshot?(provider_opts, snapshot) do
    resolver_opts = Keyword.get(provider_opts, :model_resolver_opts, [])

    case Keyword.fetch(resolver_opts, :models) do
      {:ok, []} ->
        false

      {:ok, models} when is_list(models) ->
        Enum.any?(models, fn model ->
          provider = model_provider_string(model)
          not is_nil(CredentialSnapshot.provider_source(snapshot, provider))
        end)

      :error ->
        true
    end
  end

  defguardp valid_provider_value(v)
            when (is_binary(v) and v != "") or (is_atom(v) and v not in [nil, false, true])

  @spec model_provider_string(map()) :: String.t()
  defp model_provider_string(%{provider: provider}) when valid_provider_value(provider),
    do: normalize_provider_prefix(provider)

  defp model_provider_string(%{"provider" => provider}) when valid_provider_value(provider),
    do: normalize_provider_prefix(provider)

  defp model_provider_string(%{id: id}) when valid_provider_value(id),
    do: normalize_provider_prefix(id)

  defp model_provider_string(%{"id" => id}) when valid_provider_value(id),
    do: normalize_provider_prefix(id)

  defp model_provider_string(_model), do: ""

  @spec normalize_provider_prefix(atom() | String.t()) :: String.t()
  defp normalize_provider_prefix(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp normalize_provider_prefix(bin) when is_binary(bin),
    do: bin |> String.split("/", parts: 2) |> hd()

  @spec compute_any_native_ready?(
          keyword(),
          ModelDiscovery.snapshot() | :unavailable | :isolated,
          route_status_snapshot()
        ) :: boolean()
  defp compute_any_native_ready?(provider_opts, shared, route_snapshot) do
    cond do
      Keyword.has_key?(provider_opts, :credentials_configured_fn) ->
        configured_fn_ready?(provider_opts)

      Keyword.has_key?(provider_opts, :llm_client) and
          not Keyword.has_key?(provider_opts, :credential_opts) ->
        true

      true ->
        case shared do
          {:ok, candidates, _notice, _token} ->
            Enum.any?(candidates, &candidate_ready?(&1, route_snapshot))

          :isolated ->
            ready_inference_route?(route_snapshot) or
              apple_ready?(provider_opts, shared) or
              Credentials.any_configured?(read_credential_snapshot(provider_opts))

          :unavailable ->
            false
        end
    end
  end

  @spec apple_ready?(keyword(), ModelDiscovery.snapshot() | :unavailable | :isolated) :: boolean()
  defp apple_ready?(provider_opts, shared) do
    resolver_opts = Keyword.get(provider_opts, :model_resolver_opts, [])

    case Keyword.fetch(resolver_opts, :apple_discovery) do
      {:ok, {:ok, limit}} when is_integer(limit) and limit > 0 ->
        true

      {:ok, _unavailable} ->
        false

      :error ->
        case shared do
          {:ok, candidates, _notice, _token} ->
            Enum.any?(candidates, &(&1.selection.route.request_provider == :apple))

          _isolated_or_unavailable ->
            false
        end
    end
  end

  @spec configured_fn_ready?(keyword()) :: boolean()
  defp configured_fn_ready?(provider_opts) do
    case Keyword.get(provider_opts, :credentials_configured_fn) do
      fun when is_function(fun, 0) -> fun.() == true
      _other -> false
    end
  end

  @spec read_credential_snapshot(keyword()) :: CredentialSnapshot.t()
  defp read_credential_snapshot(provider_opts) do
    cond do
      Keyword.has_key?(provider_opts, :credential_opts) ->
        Credentials.snapshot(Keyword.fetch!(provider_opts, :credential_opts))

      isolated_provider_opts?(provider_opts) ->
        provider_opts
        |> Keyword.get(:model_resolver_opts, [])
        |> Keyword.get(:credential_snapshot, CredentialSnapshot.new(%{}, nil))

      true ->
        case ModelDiscovery.cached_shared_credentials() do
          {:ok, snapshot} ->
            snapshot

          :unavailable ->
            _ = ModelDiscovery.preload()
            CredentialSnapshot.new(%{}, nil)
        end
    end
  end

  @spec cached_route_statuses_snapshot(keyword()) :: route_status_snapshot()
  defp cached_route_statuses_snapshot(provider_opts) do
    provider_opts
    |> route_registry()
    |> InferenceRouteRegistry.cached_statuses_snapshot()
  end

  @spec route_statuses_map(route_status_snapshot()) :: %{String.t() => InferenceRouteStatus.t()}
  defp route_statuses_map({:ok, statuses}), do: statuses
  defp route_statuses_map(:unavailable), do: %{}

  @spec candidate_ready?(ModelCandidate.t(), route_status_snapshot()) :: boolean()
  defp candidate_ready?(
         %ModelCandidate{
           selection: %ModelSelection{route: %{origin: {:contributed, route_id, _}}}
         },
         {:ok, statuses}
       ) do
    case Map.get(statuses, route_id) do
      %InferenceRouteStatus{} = status -> InferenceRouteStatus.ready?(status)
      nil -> false
    end
  end

  defp candidate_ready?(
         %ModelCandidate{
           selection: %ModelSelection{route: %{request_provider: :contributed}},
           inference_route: %{status: status}
         },
         :unavailable
       ),
       do: InferenceRouteStatus.ready?(status)

  defp candidate_ready?(%ModelCandidate{}, _route_snapshot), do: true

  @spec default_selectable_candidate?(ModelCandidate.t(), route_status_snapshot() | map()) ::
          boolean()
  defp default_selectable_candidate?(
         %ModelCandidate{selection: %ModelSelection{route: %{request_provider: provider}}},
         _route_snapshot
       )
       when provider in [:apple, :openai_codex],
       do: false

  defp default_selectable_candidate?(%ModelCandidate{} = candidate, {:ok, _} = route_snapshot),
    do: candidate_ready?(candidate, route_snapshot)

  defp default_selectable_candidate?(%ModelCandidate{} = candidate, :unavailable),
    do: candidate_ready?(candidate, :unavailable)

  defp default_selectable_candidate?(%ModelCandidate{} = candidate, statuses)
       when is_map(statuses),
       do: candidate_ready?(candidate, {:ok, statuses})

  @spec ready_inference_route?(route_status_snapshot()) :: boolean()
  defp ready_inference_route?({:ok, statuses}) do
    Enum.any?(statuses, fn {_id, status} -> InferenceRouteStatus.ready?(status) end)
  end

  defp ready_inference_route?(:unavailable), do: false

  @spec extension_lookup_ready?(
          model_choice() | nil,
          String.t(),
          {:ok, ProviderRegistry.Entry.t()} | {:error, term()} | nil,
          readiness_snapshot()
        ) :: boolean()
  defp extension_lookup_ready?(choice, provider_id, lookup, snapshot) do
    case matching_extension_lookup(lookup, provider_id) do
      {:ok, %{spec: %{module: Native}}} ->
        {ready?, _choice} = default_native_ready_and_choice(snapshot)
        ready?

      {:ok, %{status: %{availability: {:unavailable, _reason, _remedy}}}} ->
        false

      {:ok, %ProviderRegistry.Entry{} = entry} ->
        extension_choice_model_offered?(choice, entry)

      _error_or_nil ->
        false
    end
  end

  @spec extension_choice_model_offered?(model_choice() | nil, ProviderRegistry.Entry.t()) ::
          boolean()
  defp extension_choice_model_offered?({:provider_model, _id, model_id, _label}, entry),
    do: ProviderRegistry.model_offered?(entry, model_id)

  defp extension_choice_model_offered?(_choice, _entry), do: true

  @spec home_model_choice(t() | nil) :: model_choice() | nil
  defp home_model_choice(%__MODULE__{model_choice: choice}), do: choice
  defp home_model_choice(_home), do: nil

  @spec default_extension_choice_from_lookup(
          String.t(),
          {:ok, ProviderRegistry.Entry.t()} | {:error, term()} | nil,
          String.t() | nil
        ) :: model_choice() | nil
  defp default_extension_choice_from_lookup(provider_id, lookup, configured_model) do
    case matching_extension_lookup(lookup, provider_id) do
      {:ok, %ProviderRegistry.Entry{spec: spec} = entry} ->
        configured_extension_choice(provider_id, spec.display_name, entry, configured_model)

      _unavailable ->
        nil
    end
  end

  @spec configured_extension_choice(
          String.t(),
          String.t(),
          ProviderRegistry.Entry.t(),
          String.t() | nil
        ) :: model_choice()
  defp configured_extension_choice(
         provider_id,
         display_name,
         %ProviderRegistry.Entry{models_reported?: true, models: models},
         configured_model
       )
       when is_binary(configured_model) and configured_model != "" do
    case Enum.find(models, &(&1.id == configured_model)) do
      %{id: model_id, name: model_label} ->
        {:provider_model, provider_id, model_id, model_label || model_id}

      nil ->
        {:provider, provider_id, display_name}
    end
  end

  defp configured_extension_choice(provider_id, display_name, _entry, _configured_model),
    do: {:provider, provider_id, display_name}

  @spec default_selection_from_candidates(
          [ModelCandidate.t()],
          ModelChoices.remembered(),
          route_status_snapshot()
        ) :: ModelSelection.t() | nil
  defp default_selection_from_candidates(candidates, remembered, route_snapshot) do
    case default_candidate(candidates, route_snapshot) do
      %ModelCandidate{} = matched ->
        choice = ModelChoices.choice(matched, remembered)
        apply_choice_level(matched.selection, choice.level)

      nil ->
        nil
    end
  end

  @spec apply_choice_level(ModelSelection.t(), String.t() | nil) :: ModelSelection.t()
  defp apply_choice_level(selection, level)
       when is_binary(level) and level != "" do
    if level in selection.policy.reasoning.options do
      case ModelSelection.with_reasoning(selection, level) do
        {:ok, updated} -> updated
        {:error, _reason} -> selection
      end
    else
      selection
    end
  end

  defp apply_choice_level(selection, _level), do: selection

  @doc false
  @spec default_candidate([ModelCandidate.t()], route_status_snapshot() | map()) ::
          ModelCandidate.t() | nil
  def default_candidate(candidates, route_snapshot \\ :unavailable) do
    Enum.find(candidates, &default_selectable_candidate?(&1, route_snapshot))
  end

  @spec remembered_levels(Minga.Config.Options.server()) :: ModelChoices.remembered()
  defp remembered_levels(options_server) do
    {overrides, default} = AgentConfig.remembered_thinking_levels(options_server)
    %{overrides: overrides, default: default, in_use: nil}
  rescue
    ArgumentError -> %{overrides: %{}, default: nil, in_use: nil}
  catch
    :exit, _reason -> %{overrides: %{}, default: nil, in_use: nil}
  end

  @spec safe_configured_model(Minga.Config.Options.server()) :: String.t() | nil
  defp safe_configured_model(options_server) do
    AgentConfig.configured_model(options_server)
  rescue
    ArgumentError -> nil
  catch
    :exit, _reason -> nil
  end

  @spec safe_configured_thinking_level(Minga.Config.Options.server()) :: String.t() | nil
  defp safe_configured_thinking_level(options_server) do
    AgentConfig.configured_thinking_level(options_server)
  rescue
    ArgumentError -> nil
  catch
    :exit, _reason -> nil
  end

  @spec format_thinking_level(String.t() | nil) :: String.t()
  defp format_thinking_level(level) when is_binary(level) and level != "",
    do: ModelChoices.level_label(level)

  defp format_thinking_level(_other), do: ""

  @doc "Maps a live state atom to its `recent_chats` subgroup (`:active` for needs-you/working, `:earlier` otherwise)."
  @spec chat_group(atom() | nil) :: :active | :earlier
  def chat_group(state) when state in [:needs_you, :working], do: :active
  def chat_group(_state), do: :earlier

  @doc """
  Orders Home's recent chats with `:active` rows ahead of `:earlier` rows, preserving order within each group.

  Shared by `item_ids/2`, `numbered_activation/3`, and `EmptyStateBuilder` so jump keys, list focus order, and number activation always agree.
  """
  @spec order_chats(t(), [task()]) :: [ordered_chat()]
  def order_chats(%__MODULE__{overrides: %{recent_chats: chats}}, _tasks)
      when is_list(chats) do
    {active, earlier} =
      Enum.split_with(chats, fn chat ->
        live_state = Map.get(chat, :live_state, :none)
        Map.get(chat, :group, chat_group(live_state)) == :active
      end)

    (active ++ earlier)
    |> Enum.take(@max_recent_chats)
    |> Enum.map(&{:override, &1})
  end

  def order_chats(%__MODULE__{}, tasks) do
    {active, earlier} =
      Enum.split_with(tasks, fn {_id, entry, _root} ->
        chat_group(MingaEditor.Agent.Tasks.Entry.state(entry)) == :active
      end)

    (active ++ earlier)
    |> Enum.take(@max_recent_chats)
    |> Enum.map(&{:task, &1})
  end

  @doc "The ordered item ids of the Home's recent chats (active before earlier)."
  @spec ordered_chat_ids(t(), [task()]) :: [String.t()]
  def ordered_chat_ids(%__MODULE__{} = home, tasks) do
    Enum.map(order_chats(home, tasks), fn
      {:override, chat} -> task_id(chat.id)
      {:task, {id, _entry, _root}} -> task_id(id)
    end)
  end

  @doc "Resolves the number key's recent file, recent project, or chat row on this home."
  @spec numbered_activation(t(), pos_integer()) :: activation() | nil
  @spec numbered_activation(t(), pos_integer(), [task()]) :: activation() | nil
  def numbered_activation(home, number, tasks \\ [])

  def numbered_activation(%__MODULE__{place: :outside, projects: projects} = home, number, tasks) do
    if number <= length(projects) do
      row_activation(home, :project, number)
    else
      chat_activation_at(home, tasks, number - length(projects))
    end
  end

  def numbered_activation(%__MODULE__{recents: recents} = home, number, tasks) do
    if number <= length(recents) do
      row_activation(home, :recent, number)
    else
      chat_activation_at(home, tasks, number - length(recents))
    end
  end

  @doc "Resolves the number key's recent file, recent project, or chat row on this home from the rendered chat item IDs."
  @spec numbered_activation_for_chat_ids(t(), pos_integer(), [String.t()]) :: activation() | nil
  def numbered_activation_for_chat_ids(
        %__MODULE__{place: :outside, projects: projects} = home,
        number,
        chat_ids
      )
      when is_list(chat_ids) do
    if number <= length(projects) do
      row_activation(home, :project, number)
    else
      chat_activation_by_id(home, chat_ids, number - length(projects))
    end
  end

  def numbered_activation_for_chat_ids(
        %__MODULE__{recents: recents} = home,
        number,
        chat_ids
      )
      when is_list(chat_ids) do
    if number <= length(recents) do
      row_activation(home, :recent, number)
    else
      chat_activation_by_id(home, chat_ids, number - length(recents))
    end
  end

  @spec chat_activation_by_id(t(), [String.t()], pos_integer()) :: activation() | nil
  defp chat_activation_by_id(%__MODULE__{} = home, chat_ids, index) when index > 0 do
    case Enum.at(chat_ids, index - 1) do
      id when is_binary(id) -> activation(home, id)
      nil -> nil
    end
  end

  defp chat_activation_by_id(%__MODULE__{}, _chat_ids, _index), do: nil

  @spec chat_activation_at(t(), [task()], pos_integer()) :: activation() | nil
  defp chat_activation_at(%__MODULE__{} = home, tasks, index) when index > 0 do
    case Enum.at(order_chats(home, tasks), index - 1) do
      {:override, %{id: id}} when is_binary(id) -> {:conversation, id}
      {:task, {id, _entry, _root}} when is_binary(id) -> {:conversation, id}
      _other -> nil
    end
  end

  defp chat_activation_at(%__MODULE__{}, _tasks, _index), do: nil

  @doc "Resolves a home item ID in the current snapshot without performing its action."
  @spec activation(t(), String.t()) :: activation() | nil
  def activation(%__MODULE__{} = home, "recent-" <> idx),
    do: resolve_row(home, :recent, idx)

  def activation(%__MODULE__{} = home, "project-" <> idx),
    do: resolve_row(home, :project, idx)

  def activation(%__MODULE__{}, "task-" <> id) when byte_size(id) > 0,
    do: {:conversation, id}

  def activation(%__MODULE__{}, "chat-" <> id) when byte_size(id) > 0,
    do: {:conversation, id}

  def activation(%__MODULE__{} = home, "action-" <> name = id) do
    from_actions =
      Enum.find_value(actions(home), fn {command, _label} ->
        if action_id(command) == id, do: {:command, command}
      end)

    from_actions || known_action(name)
  end

  def activation(%__MODULE__{}, _id), do: nil

  @spec known_action(String.t()) :: {:command, atom()} | nil
  defp known_action(name) do
    case Enum.find(@known_home_actions, &(Atom.to_string(&1) == name)) do
      nil -> nil
      command -> {:command, command}
    end
  end

  @spec resolve_row(t(), :recent | :project, String.t()) :: activation() | nil
  defp resolve_row(home, kind, idx) do
    case Integer.parse(idx) do
      {i, ""} when i > 0 -> row_activation(home, kind, i)
      _other -> nil
    end
  end

  @spec row_activation(t(), :recent | :project, pos_integer()) :: activation() | nil
  defp row_activation(%__MODULE__{recents: recents, root: root}, :recent, i) do
    case Enum.at(recents, i - 1) do
      path when is_binary(path) -> {:edit, if(root, do: Path.expand(path, root), else: path)}
      _other -> nil
    end
  end

  defp row_activation(%__MODULE__{projects: projects}, :project, i) do
    case Enum.at(projects, i - 1) do
      nil -> nil
      root -> {:open_project, root}
    end
  end

  @doc """
  Marks the recent projects with unsaved text waiting in swap files (`Minga.Session.recoverable_projects/1`), so the home says where text can be recovered.

  Roots are compared as canonical paths, the way session files are keyed.
  """
  @spec mark_waiting(t(), [%{root: String.t() | nil, files: pos_integer()}]) :: t()
  def mark_waiting(%__MODULE__{projects: projects} = home, waiting) do
    roots =
      for %{root: root} when is_binary(root) <- waiting, into: MapSet.new(), do: canonical(root)

    %{
      home
      | waiting: projects |> Enum.filter(&MapSet.member?(roots, canonical(&1))) |> MapSet.new()
    }
  end

  @doc "True when a recent project has unsaved text waiting."
  @spec waiting?(t(), String.t()) :: boolean()
  def waiting?(%__MODULE__{waiting: waiting}, root), do: MapSet.member?(waiting, root)

  @spec canonical(String.t()) :: String.t()
  defp canonical(root) do
    case Minga.Project.Root.canonical_path(root) do
      {:ok, path} -> path
      _error -> Path.expand(root)
    end
  end

  @doc """
  Takes a repository's new status for the header, when the home's root is inside that repository.

  `Git.Repo` publishes status on `:git_status_changed`; the home starts without it when the repository was not tracked yet.
  """
  @spec accept_git(t(), Minga.Events.GitStatusEvent.t()) :: t()
  def accept_git(%__MODULE__{root: root} = home, %Minga.Events.GitStatusEvent{} = event)
      when is_binary(root) and is_binary(event.branch) do
    if root == event.git_root or String.starts_with?(root, event.git_root <> "/"),
      do: %{home | git: git_facts(event)},
      else: home
  end

  def accept_git(%__MODULE__{} = home, _event), do: home

  @type task :: {String.t(), MingaEditor.Agent.Tasks.Entry.t(), String.t() | nil}

  @doc "Lists the project's tracked tasks whose exact conversation can open from Home."
  @spec tasks(MingaEditor.Agent.Tasks.t(), MingaEditor.State.Conversations.t(), t()) :: [task()]
  def tasks(%MingaEditor.Agent.Tasks{} = tasks, conversations, %__MODULE__{} = home) do
    for %{item: %MingaEditor.Agent.Tasks.Entry{pid: pid, task_id: id} = entry, depth: 0} <-
          MingaEditor.Agent.Tasks.tree(tasks),
        %Conversation{session: ^pid} = conversation <- [Map.get(conversations, id)],
        in_project?(conversation, home),
        do: {id, entry, conversation.project_root}
  end

  @spec in_project?(Conversation.t(), t()) :: boolean()
  defp in_project?(%Conversation{project_root: nil}, _home), do: true
  defp in_project?(_conversation, %__MODULE__{root: nil}), do: true

  # Local conversations capture their canonical source root at launch or restore.
  defp in_project?(%Conversation{remote_session: nil, project_root: task_root}, home),
    do: task_root == home.canonical_root

  # A remote conversation is associated with the original local tree spelling.
  defp in_project?(%Conversation{project_root: task_root}, home),
    do: Path.expand(task_root) == Path.expand(home.root)

  @doc "The item ids of the tasks the home lists, for the focus functions."
  @spec task_ids(MingaEditor.Agent.Tasks.t(), MingaEditor.State.Conversations.t(), t()) :: [
          String.t()
        ]
  def task_ids(tasks, conversations, home),
    do: tasks |> tasks(conversations, home) |> Enum.map(fn {id, _entry, _root} -> task_id(id) end)

  @doc "Moves focus by one step or to an edge, over the primary rows, recent chats, actions, and All sessions."
  @spec move_focus(t(), :next | :prev | :first | :last, [String.t()]) :: t()
  def move_focus(%__MODULE__{} = home, direction, task_ids) do
    ids = item_ids(home, task_ids)
    current = Enum.find_index(ids, &(&1 == home.focused_id)) || 0

    target =
      case direction do
        :next -> min(current + 1, length(ids) - 1)
        :prev -> max(current - 1, 0)
        :first -> 0
        :last -> length(ids) - 1
      end

    %{home | focused_id: Enum.at(ids, target), composer_focused?: false}
  end

  @doc "Sets focus to a specific item id when it exists."
  @spec focus(t(), String.t(), [String.t()]) :: t()
  def focus(%__MODULE__{} = home, id, task_ids) do
    if id in item_ids(home, task_ids),
      do: %{home | focused_id: id, composer_focused?: false},
      else: home
  end

  @doc """
  Handles a `g` keypress for the `gg` go-to-first chord.

  The first `g` arms the pending state; the second moves focus to the first item. Any other key must call `clear_pending_g/1`.
  """
  @spec press_g(t(), [String.t()]) :: t()
  def press_g(%__MODULE__{pending_g?: true} = home, task_ids) do
    %{move_focus(home, :first, task_ids) | pending_g?: false}
  end

  def press_g(%__MODULE__{} = home, _task_ids), do: %{home | pending_g?: true}

  @doc "Disarms a pending `gg` chord."
  @spec clear_pending_g(t()) :: t()
  def clear_pending_g(%__MODULE__{} = home), do: %{home | pending_g?: false}

  @spec rows(t()) :: [String.t()]
  defp rows(%__MODULE__{place: :outside, projects: projects}),
    do: projects |> Enum.with_index(1) |> Enum.map(fn {_root, i} -> project_id(i) end)

  defp rows(%__MODULE__{recents: recents}),
    do: recents |> Enum.with_index(1) |> Enum.map(fn {_path, i} -> recent_id(i) end)

  # A root with a project marker (`.git`, `mix.exs` and the others) is a project.
  # Any other directory is a folder Minga uses as the root for now.
  @spec place_of(String.t() | nil) :: place()
  defp place_of(nil), do: :outside

  defp place_of(root) do
    case Detector.detect_at_directory(root) do
      {:ok, ^root, _type} -> :project
      _other -> :folder
    end
  end

  @spec git_of(place(), String.t() | nil, Minga.Events.registry()) :: git() | nil
  defp git_of(:project, root, registry) do
    case Minga.Git.Repo.cached_status_for_path(root) do
      {:ok, %{branch: branch} = facts} when is_binary(branch) ->
        git_facts(facts)

      :not_tracked ->
        request_git_status(root, registry)

        nil

      _pending ->
        nil
    end
  end

  defp git_of(_place, _root, _registry), do: nil

  @spec request_git_status(String.t(), Minga.Events.registry()) :: :ok
  defp request_git_status(root, registry) do
    # A cold Home may have recent files but no open buffer or file tree yet.
    # Let the existing repository service publish its status without waiting for Git on the editor.
    if Process.whereis(Minga.Eval.TaskSupervisor) do
      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
        ensure_git_repo(root, registry)
      end)
    end

    :ok
  end

  @spec ensure_git_repo(String.t(), Minga.Events.registry()) ::
          :ok | {:ok, pid()} | {:error, term()}
  defp ensure_git_repo(root, registry) do
    case Minga.Git.root_for(root) do
      {:ok, git_root} -> Minga.Git.Repo.ensure_started(git_root, root, registry)
      :not_git -> :ok
    end
  end

  @spec git_facts(map()) :: git()
  defp git_facts(%{branch: branch, entries: entries, last_commit_at: at}) do
    facts = %{branch: branch, changed: length(entries)}
    if is_integer(at), do: Map.put(facts, :last_commit_at, at), else: facts
  end

  @spec launch_directory() :: String.t()
  defp launch_directory do
    case Minga.CLI.launch() do
      {:terminal, directory} -> directory
      :app -> System.user_home!()
    end
  end

  @spec recent_visits_of(place(), GenServer.server()) :: [{String.t(), non_neg_integer() | nil}]
  defp recent_visits_of(:outside, _server), do: []

  defp recent_visits_of(_place, server) do
    Minga.Project.recent_visits(server)
  catch
    :exit, _ -> []
  end

  @spec projects_of(place(), GenServer.server()) :: [{String.t(), non_neg_integer() | nil}]
  defp projects_of(:outside, server) do
    Minga.Project.recent_projects(server)
  catch
    :exit, _ -> []
  end

  defp projects_of(_place, _server), do: []
end
