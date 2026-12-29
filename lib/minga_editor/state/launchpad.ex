defmodule MingaEditor.State.Launchpad do
  @moduledoc """
  State for the project home, `*home*` (#4056, #6093): the resting view Minga opens on when there is nothing to restore.

  The home describes where you are (`:project`, `:folder`, or `:outside`), owns the prompt composer state (`composer_focused?`, `composer_text`), and holds snapshotted projects/files/git metadata. Vim launches in list navigation (`composer_focused?: false`; `i` focuses the composer). CUA launches with the composer focused (`composer_focused?: true`; `Tab` toggles focus and `Esc` blurs to the list).

  Filesystem, git and project data are snapshotted once when the home is entered, so the render builder stays pure and frame builds never touch the filesystem. Minga's tasks are live: callers pass the current task ids to the focus functions, and the builder reads them from the frame.

  This module owns focus movement and composer draft transitions; activation and submission semantics live in `MingaEditor.Commands.Launchpad` so both frontends behave identically.
  """

  alias Minga.Config.Options
  alias Minga.Git.Repo, as: GitRepo
  alias Minga.Project.Detector
  alias Minga.RenderModel.UI.EmptyState
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Snapshot, as: CredentialSnapshot
  alias MingaAgent.InferenceRoute.Status, as: InferenceRouteStatus
  alias MingaAgent.ImageInput
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Credential.{ApiKey, OAuth, RouteOwned}
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Providers.Native
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Feedback

  @max_rows EmptyState.max_primary_rows()
  @max_composer_bytes EmptyState.max_composer_bytes()
  @max_recent_chats EmptyState.max_recent_chats()
  @max_composer_images 4

  @typedoc "A captured Home image with a stable ID for removal."
  @type composer_image :: {pos_integer(), ImageInput.image()}

  @typedoc "A Home prompt with captured images keeps its source project for recovery."
  @type image_prompt :: %{
          text: String.t(),
          images: [composer_image(), ...],
          root: String.t() | nil
        }

  @typedoc "The first prompt from Home, either text alone or text with captured images."
  @type composer_submission :: String.t() | image_prompt()

  @typedoc "Where the home was opened: a marked project, a plain folder used as the root, or no root at all."
  @type place :: :project | :folder | :outside

  @typedoc "Git state for the project header, from the cached repository status."
  @type git :: %{
          optional(:last_commit_at) => integer(),
          branch: String.t(),
          changed: non_neg_integer() | nil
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
          root_git_root: String.t() | nil,
          launch_directory: String.t(),
          git: git() | nil,
          git_statuses: %{String.t() => String.t()},
          git_status_roots: %{String.t() => String.t()},
          recents: [String.t()],
          canonical_recents: %{String.t() => String.t()},
          recent_visits: %{String.t() => non_neg_integer() | nil},
          projects: [String.t()],
          canonical_projects: %{String.t() => String.t()},
          project_visits: %{String.t() => non_neg_integer() | nil},
          project_git: %{String.t() => git()},
          project_git_roots: %{String.t() => String.t()},
          focused_id: String.t() | nil,
          composer_focused?: boolean(),
          composer_text: String.t(),
          composer_images: [composer_image()],
          composer_image_offer: non_neg_integer(),
          composer_image_reading?: boolean(),
          composer_image_promise: non_neg_integer() | nil,
          composer_generation: non_neg_integer(),
          composer_acknowledged_edit_seq: non_neg_integer(),
          pending_submit?: boolean(),
          model_choice: model_choice() | nil,
          readiness_cache: readiness_cache() | nil,
          pending_g?: boolean(),
          waiting: MapSet.t(String.t()),
          snapshot_ref: reference() | nil,
          git_status_available?: boolean(),
          overrides: home_overrides()
        }

  defstruct place: :outside,
            root: nil,
            canonical_root: nil,
            root_git_root: nil,
            launch_directory: "",
            git: nil,
            git_statuses: %{},
            git_status_roots: %{},
            recents: [],
            canonical_recents: %{},
            recent_visits: %{},
            projects: [],
            canonical_projects: %{},
            project_visits: %{},
            project_git: %{},
            project_git_roots: %{},
            focused_id: nil,
            composer_focused?: false,
            composer_text: "",
            composer_images: [],
            composer_image_offer: 0,
            composer_image_reading?: false,
            composer_image_promise: nil,
            composer_generation: 0,
            composer_acknowledged_edit_seq: 0,
            pending_submit?: false,
            model_choice: nil,
            readiness_cache: nil,
            pending_g?: false,
            waiting: MapSet.new(),
            snapshot_ref: nil,
            git_status_available?: false,
            overrides: %{}

  @known_home_actions [
    :project_new,
    :project_switch,
    :project_add,
    :find_file,
    :project_find_file,
    :toggle_file_tree,
    :git_status_toggle,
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
      Keyword.get_lazy(opts, :composer_focused?, fn ->
        default_composer_focused?(editing_model)
      end)

    canonical_root = if(root, do: canonical(root))
    canonical_projects = Map.new(projects, &{&1, canonical(&1)})
    bounded_recents = Enum.take(recents, @max_rows)
    canonical_recents = resolve_canonical_recents(bounded_recents, root, canonical_root)
    snapshot_ref = Keyword.get_lazy(opts, :snapshot_ref, &make_ref/0)
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())
    watch = {self(), snapshot_ref}

    {git, git_statuses, git_status_roots, root_git_root, resident_watched, request_dirs} =
      resolve_initial_git(
        opts,
        place,
        root,
        canonical_root,
        bounded_recents
      )

    {project_git, project_git_roots, project_watched, project_request_dirs} =
      resolve_initial_project_git(opts, projects, canonical_projects)

    home = %__MODULE__{
      place: place,
      root: root,
      canonical_root: canonical_root,
      root_git_root: root_git_root,
      launch_directory: Keyword.get_lazy(opts, :launch_directory, &launch_directory/0),
      git: git,
      git_statuses: git_statuses,
      git_status_roots: git_status_roots,
      recents: bounded_recents,
      canonical_recents: canonical_recents,
      recent_visits: visits |> Enum.take(@max_rows) |> Map.new(),
      project_visits: project_visits |> Enum.take(@max_rows) |> Map.new(),
      projects: projects,
      canonical_projects: canonical_projects,
      project_git: project_git,
      project_git_roots: project_git_roots,
      composer_focused?: composer_focused?,
      composer_text: Keyword.get(opts, :composer_text, "") |> clamp_composer_text(),
      composer_image_offer: System.unique_integer([:positive, :monotonic]),
      snapshot_ref: snapshot_ref,
      git_status_available?: Keyword.get(opts, :git_status_available?, false),
      overrides: overrides
    }

    unless Keyword.has_key?(opts, :git) do
      watched = MapSet.union(resident_watched, project_watched)
      all_requests = merge_request_items(request_dirs ++ project_request_dirs)
      announce_home_git_watches(watch, watched, project_git_roots, events_registry)

      Enum.each(all_requests, fn {dir, refresh?} ->
        request_git_status(dir, events_registry, watch, refresh?)
      end)
    end

    initial_chats = ordered_chat_ids(home, [])
    default_focus = if composer_focused?, do: nil, else: List.first(item_ids(home, initial_chats))
    %{home | focused_id: default_focus}
  end

  @doc "Builds a replacement home, bumping `composer_generation` and resetting `composer_acknowledged_edit_seq` when replacing an active home so visible frontends adopt the new draft."
  @spec replace(t() | nil, keyword()) :: t()
  def replace(%__MODULE__{} = previous, opts) do
    home = new(opts)
    home = %{home | composer_generation: next_composer_generation(previous.composer_generation)}

    case previous do
      %__MODULE__{root: root, composer_images: [_ | _] = images} when root == home.root ->
        %{home | composer_text: previous.composer_text, composer_images: images}

      _other ->
        home
    end
  end

  def replace(nil, opts), do: new(opts)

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

  @doc "Updates whether the optional `:git_status_toggle` extension command is registered."
  @spec put_git_status_available(t(), boolean()) :: t()
  def put_git_status_available(%__MODULE__{} = home, available?) when is_boolean(available?),
    do: %{home | git_status_available?: available?}

  @doc "Returns true when `:git_status_toggle` is registered in the editor's command registry."
  @spec git_status_available?(map()) :: boolean()
  def git_status_available?(%{interaction: %{command_registry: nil}}), do: false

  def git_status_available?(%{interaction: %{command_registry: registry}}) do
    match?({:ok, _}, Minga.Command.Registry.lookup(registry, :git_status_toggle))
  end

  def git_status_available?(_state), do: false

  @doc "The next actions for this home, as `{command, label}` in display order."
  @spec actions(t()) :: [{atom(), String.t()}]
  def actions(%__MODULE__{place: :project, git_status_available?: true}) do
    [
      {:project_find_file, "Find a file"},
      {:toggle_file_tree, "File tree"},
      {:git_status_toggle, "Git status"},
      {:project_switch, "Switch project"}
    ]
  end

  def actions(%__MODULE__{place: :project}) do
    [
      {:project_find_file, "Find a file"},
      {:toggle_file_tree, "File tree"},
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

  @doc "Returns whether `*home*` focuses the prompt composer by default for `editing_model`."
  @spec default_composer_focused?(:vim | :cua) :: boolean()
  def default_composer_focused?(editing_model), do: editing_model == :cua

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

  @doc "Replaces the prompt composer draft text when it fits within `max_composer_bytes/0`. Keeps `composer_generation` unchanged and echoes `edit_seq` when positive."
  @spec set_composer_text_checked(t(), String.t(), non_neg_integer()) ::
          {:ok, t()} | {:error, :composer_limit_exceeded}
  def set_composer_text_checked(home, text, edit_seq \\ 0)

  def set_composer_text_checked(%__MODULE__{} = home, text, edit_seq)
      when is_binary(text) and is_integer(edit_seq) and edit_seq in 0..0xFFFF_FFFF do
    if byte_size(text) <= @max_composer_bytes do
      ack = if(edit_seq > 0, do: edit_seq, else: home.composer_acknowledged_edit_seq)

      {:ok,
       %{home | composer_text: text, composer_acknowledged_edit_seq: ack, pending_submit?: false}}
    else
      {:error, :composer_limit_exceeded}
    end
  end

  @doc "Bumps `composer_generation` and resets `composer_acknowledged_edit_seq` so frontends adopt the BEAM's authoritative draft."
  @spec bump_composer_generation(t()) :: t()
  def bump_composer_generation(%__MODULE__{} = home) do
    %{
      home
      | composer_generation: next_composer_generation(home.composer_generation),
        composer_acknowledged_edit_seq: 0
    }
  end

  @spec next_composer_generation(non_neg_integer()) :: pos_integer()
  defp next_composer_generation(current) when current >= 0xFFFF_FFFF, do: 1
  defp next_composer_generation(current), do: current + 1

  @doc "Replaces the prompt composer draft text, keeping the existing draft if it would exceed `max_composer_bytes/0`."
  @spec set_composer_text(t(), String.t()) :: t()
  def set_composer_text(%__MODULE__{} = home, text) when is_binary(text) do
    case set_composer_text_checked(home, text) do
      {:ok, updated} -> updated
      {:error, :composer_limit_exceeded} -> home
    end
  end

  @doc "Appends text to the prompt composer draft when the combined text fits within `max_composer_bytes/0`, bumping `composer_generation`."
  @spec append_composer_text_checked(t(), String.t()) ::
          {:ok, t()} | {:error, :composer_limit_exceeded}
  def append_composer_text_checked(%__MODULE__{composer_text: text} = home, addition)
      when is_binary(addition) do
    if byte_size(text) + byte_size(addition) <= @max_composer_bytes do
      {:ok,
       bump_composer_generation(%{home | composer_text: text <> addition, pending_submit?: false})}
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

  @doc "Deletes the last grapheme from the prompt composer draft and bumps `composer_generation`."
  @spec delete_composer_grapheme(t()) :: t()
  def delete_composer_grapheme(%__MODULE__{composer_text: ""} = home), do: home

  def delete_composer_grapheme(%__MODULE__{composer_text: text} = home) do
    next =
      case String.graphemes(text) do
        [] -> ""
        graphemes -> graphemes |> Enum.drop(-1) |> Enum.join()
      end

    bump_composer_generation(%{home | composer_text: next, pending_submit?: false})
  end

  @doc "Clears the submitted Home draft, including images, and retires its drop offer."
  @spec clear_composer(t()) :: t()
  def clear_composer(%__MODULE__{} = home) do
    bump_composer_generation(%{
      home
      | composer_text: "",
        composer_images: [],
        composer_image_offer: System.unique_integer([:positive, :monotonic]),
        composer_image_reading?: false,
        composer_image_promise: nil,
        pending_submit?: false
    })
  end

  @doc "Returns display names and IDs, never paths or image bytes."
  @spec composer_image_labels(t() | nil) :: [{pos_integer(), String.t()}]
  def composer_image_labels(%__MODULE__{composer_images: images}),
    do: for({id, image} <- images, do: {id, Path.basename(image.path)})

  def composer_image_labels(nil), do: []

  @doc "Projects Home for rendering without sending its captured image bytes to the renderer."
  @spec render_snapshot(t() | nil) :: t() | nil
  def render_snapshot(%__MODULE__{composer_images: [_ | _]} = home),
    do: %{home | composer_images: []}

  def render_snapshot(home), do: home

  @doc "Returns the first prompt to send, including captured images when present."
  @spec composer_submission(t()) :: composer_submission()
  def composer_submission(%__MODULE__{composer_text: text, composer_images: []}), do: text

  def composer_submission(%__MODULE__{composer_text: text, composer_images: images, root: root}),
    do: %{text: text, images: images, root: root}

  @doc "Reserves Home for an accepted file promise before the sender starts writing the screenshot."
  @spec reserve_composer_image(t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, t()} | {:error, String.t()}
  def reserve_composer_image(home, offer, drop_id) do
    with {:ok, reserved} <- begin_composer_image_drop(home, offer, 1, drop_id) do
      {:ok, %{reserved | composer_image_promise: drop_id, composer_image_reading?: false}}
    end
  end

  @doc "Retires a canceled or expired promise and the offer it used."
  @spec cancel_composer_image(t(), non_neg_integer(), non_neg_integer()) :: t()
  def cancel_composer_image(
        %__MODULE__{composer_image_offer: offer, composer_image_promise: drop_id} = home,
        offer,
        drop_id
      ) do
    %{
      home
      | composer_image_offer: System.unique_integer([:positive, :monotonic]),
        composer_image_promise: nil
    }
  end

  def cancel_composer_image(home, _offer, _drop_id), do: home

  @doc "Reserves the current Home draft for a bounded file read and cancels a deferred Send."
  @spec begin_composer_image_drop(t(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {:ok, t()} | {:error, String.t()}
  def begin_composer_image_drop(
        %__MODULE__{composer_image_offer: offer} = home,
        offer,
        count,
        drop_id
      ) do
    cond do
      home.composer_image_reading? or home.composer_image_promise not in [nil, drop_id] ->
        {:error, "Wait for the previous image drop to finish."}

      count + length(home.composer_images) > @max_composer_images ->
        {:error, "Home can attach up to #{@max_composer_images} images."}

      true ->
        {:ok,
         %{
           home
           | composer_image_promise: nil,
             composer_image_reading?: true,
             pending_submit?: false
         }}
    end
  end

  def begin_composer_image_drop(%__MODULE__{}, _offer, _count, _drop_id),
    do: {:error, "The Home draft changed. Drop the files again."}

  @doc "Settles a read only into the Home draft that accepted it."
  @spec finish_composer_image_drop(t(), non_neg_integer(), [ImageInput.image()]) ::
          {:ok, t()} | {:refused, t()} | :stale
  def finish_composer_image_drop(
        %__MODULE__{composer_image_offer: offer, composer_image_reading?: true} = home,
        offer,
        images
      ) do
    home = %{home | composer_image_reading?: false}

    if length(home.composer_images) + length(images) <= @max_composer_images do
      captures = Enum.map(images, &{System.unique_integer([:positive, :monotonic]), &1})
      {:ok, %{home | composer_images: home.composer_images ++ captures}}
    else
      {:refused, home}
    end
  end

  def finish_composer_image_drop(%__MODULE__{}, _offer, _images), do: :stale

  @doc "Removes the exact Home image represented by the action."
  @spec remove_composer_image(t(), non_neg_integer()) :: t()
  def remove_composer_image(%__MODULE__{} = home, id) do
    case List.keytake(home.composer_images, id, 0) do
      {_image, rest} -> %{home | composer_images: rest, pending_submit?: false}
      nil -> home
    end
  end

  @doc "Puts an unsent image prompt back on Home only when it will not replace a newer draft or drop."
  @spec restore_image_prompt(t(), image_prompt()) :: t()
  def restore_image_prompt(
        %__MODULE__{
          composer_text: text,
          composer_images: [],
          composer_image_promise: nil,
          composer_image_reading?: false
        } = home,
        %{text: draft, images: images, root: root}
      )
      when root == home.root and text in ["", draft] do
    bump_composer_generation(%{
      home
      | composer_text: draft,
        composer_images: images,
        composer_image_offer: System.unique_integer([:positive, :monotonic]),
        pending_submit?: false
    })
  end

  def restore_image_prompt(%__MODULE__{} = home, _draft), do: home

  @doc "Recovers one unsent image prompt when its original Home is reopened with an empty draft."
  @spec recover_home_image_prompt(MingaEditor.State.t()) :: MingaEditor.State.t()
  def recover_home_image_prompt(
        %{
          workspace: %{
            launchpad:
              %__MODULE__{
                composer_text: "",
                composer_images: [],
                composer_image_promise: nil,
                composer_image_reading?: false,
                root: root
              } = home
          }
        } = state
      ) do
    Enum.find_value(state.conversations, state, fn
      {id,
       %Conversation{
         pending_home_draft: %{root: ^root, images: [_ | _]} = draft,
         pending_home_draft_session: nil
       }} ->
        state = Conversations.update(state, id, &Conversation.set_pending_home_draft(&1, nil))

        %{
          state
          | workspace:
              MingaEditor.Session.State.set_launchpad(
                state.workspace,
                restore_image_prompt(home, draft)
              )
        }

      _ ->
        nil
    end)
  end

  def recover_home_image_prompt(state), do: state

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

  Reads pre-captured `readiness_cache` and overrides instead of touching disk or calling `Credentials.snapshot/1`.
  """
  @spec home_summary(map(), t()) :: {:none | :connected | :installing, String.t(), String.t()}
  def home_summary(state, %__MODULE__{} = home) do
    status = cached_provider_status(state, home)
    {model_label, thinking_label} = cached_model_summary(state, home, status)
    {status, model_label, thinking_label}
  end

  @spec cached_provider_status(map(), t()) :: :none | :connected | :installing
  defp cached_provider_status(_state, %__MODULE__{overrides: %{provider_status: status}})
       when status in [:none, :connected, :installing],
       do: status

  defp cached_provider_status(state, home) do
    installing_count = state.feedback |> Feedback.installing_extensions() |> length()

    cond do
      installing_count > 0 ->
        :installing

      cached_send_ready?(state, home) ->
        :connected

      cached_discovery_loading?(home) ->
        :installing

      cached_model_selection_needed?(state, home) ->
        :connected

      true ->
        :none
    end
  end

  @spec cached_send_ready?(map(), t()) :: boolean()
  defp cached_send_ready?(
         state,
         %__MODULE__{
           model_choice: choice,
           readiness_cache: %{choice: choice, send_ready?: ready?} = cache
         } = home
       )
       when is_boolean(ready?) do
    ready? and cache_consistent?(state, home, cache)
  end

  defp cached_send_ready?(_state, _home), do: false

  @spec cached_discovery_loading?(t()) :: boolean()
  defp cached_discovery_loading?(%__MODULE__{
         model_choice: choice,
         readiness_cache: %{choice: choice, discovery_loading?: loading?}
       })
       when is_boolean(loading?),
       do: loading?

  defp cached_discovery_loading?(_home), do: false

  @spec cached_model_selection_needed?(map(), t()) :: boolean()
  defp cached_model_selection_needed?(state, home) do
    provider_opts = state.agent_connection.agent_provider_opts
    configured = cached_configured_model(home, state.interaction.options_server)

    is_nil(home_model_choice(home)) and is_nil(configured) and
      (not shared_discovery_path?(provider_opts) or
         ModelDiscovery.shared_terminal_error() == :ok) and
      cached_any_provider_ready?(state, home)
  end

  @spec cached_any_provider_ready?(map(), t()) :: boolean()
  defp cached_any_provider_ready?(state, home) do
    provider_module = state.agent_connection.agent_provider_module
    test_provider = Application.get_env(:minga, :test_provider_module)

    (not is_nil(provider_module) and provider_module != Native) or
      (is_nil(provider_module) and not is_nil(test_provider) and test_provider != Native) or
      cached_any_native_ready?(home) or
      any_extension_provider_ready?()
  end

  @spec cached_any_native_ready?(t()) :: boolean()
  defp cached_any_native_ready?(%__MODULE__{readiness_cache: %{any_native?: ready?}})
       when is_boolean(ready?),
       do: ready?

  defp cached_any_native_ready?(_home), do: false

  @spec cached_model_summary(map(), t(), :none | :connected | :installing) ::
          {String.t(), String.t()}
  defp cached_model_summary(_state, _home, status) when status != :connected, do: {"", ""}

  defp cached_model_summary(state, home, :connected) do
    if cached_send_ready?(state, home) do
      home
      |> cached_resolved_choice(state)
      |> format_model_choice_summary()
    else
      {"", ""}
    end
  end

  @spec cached_resolved_choice(t(), map()) :: model_choice() | nil
  defp cached_resolved_choice(
         %__MODULE__{
           model_choice: choice,
           readiness_cache: %{choice: choice, resolved_choice: resolved} = cache
         } = home,
         state
       ) do
    if cache_consistent?(state, home, cache), do: resolved, else: nil
  end

  defp cached_resolved_choice(_home, _state), do: nil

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
  Takes a repository's new status for the header and matching recent project rows, when a tracked path is inside that repository.

  `Git.Repo` publishes status on `:git_status_changed`; the home starts without it when the repository was not tracked yet.
  """
  @spec accept_git(t(), Minga.Events.GitStatusEvent.t()) :: t()
  def accept_git(%__MODULE__{} = home, %Minga.Events.GitStatusEvent{} = event)
      when is_binary(event.branch) do
    scope_root = Map.get(event, :entry_base_path) || event.git_root
    scope_canonical = canonical(scope_root)
    git_canonical = canonical(event.git_root)

    {git, root_git_root} =
      case header_git_update(home, event, scope_root, scope_canonical, git_canonical) do
        {:ok, updated_git} -> {updated_git, event.git_root}
        {:incomplete, updated_git} -> {updated_git, event.git_root}
        :ignore -> {home.git, home.root_git_root}
      end

    {git_statuses, git_status_roots} =
      update_git_statuses(home, event, scope_root, scope_canonical, git_canonical)

    {project_git, project_git_roots} =
      Enum.reduce(home.projects, {home.project_git, home.project_git_roots}, fn proj_root,
                                                                                {git_acc,
                                                                                 roots_acc} ->
        proj_canonical = Map.get(home.canonical_projects, proj_root)
        known_git_root = Map.get(roots_acc, proj_root)

        if owns_git_target?(
             proj_root,
             proj_canonical,
             known_git_root,
             event.git_root,
             git_canonical
           ) do
          apply_project_git_update(
            {git_acc, roots_acc},
            proj_root,
            proj_canonical,
            event,
            scope_root,
            scope_canonical
          )
        else
          {git_acc, roots_acc}
        end
      end)

    %{
      home
      | git: git,
        git_statuses: git_statuses,
        git_status_roots: git_status_roots,
        root_git_root: root_git_root,
        project_git: project_git,
        project_git_roots: project_git_roots
    }
  end

  def accept_git(%__MODULE__{} = home, _event), do: home

  @spec apply_project_git_update(
          {%{String.t() => git()}, %{String.t() => String.t()}},
          String.t(),
          String.t() | nil,
          Minga.Events.GitStatusEvent.t(),
          String.t(),
          String.t()
        ) :: {%{String.t() => git()}, %{String.t() => String.t()}}
  defp apply_project_git_update(
         {git_acc, roots_acc},
         proj_root,
         proj_canonical,
         event,
         scope_root,
         scope_canonical
       ) do
    case project_git_facts(proj_root, proj_canonical, event, scope_root, scope_canonical) do
      {:ok, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, event.git_root)}

      {:incomplete, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, event.git_root)}
    end
  end

  @spec header_git_update(t(), map(), String.t(), String.t(), String.t()) ::
          {:ok, git()} | {:incomplete, git()} | :ignore
  defp header_git_update(
         %__MODULE__{
           place: :project,
           root: root,
           canonical_root: canonical_root,
           root_git_root: known_git_root
         },
         event,
         scope_root,
         scope_canonical,
         git_canonical
       )
       when is_binary(root) do
    if owns_git_target?(root, canonical_root, known_git_root, event.git_root, git_canonical) do
      project_git_facts(root, canonical_root, event, scope_root, scope_canonical)
    else
      :ignore
    end
  end

  defp header_git_update(_home, _event, _scope_root, _scope_canonical, _git_canonical),
    do: :ignore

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
      do: %{home | focused_id: id, composer_focused?: false, pending_g?: false},
      else: home
  end

  @doc "Refreshes the Outside Home recent projects list after a project is removed."
  @spec refresh_projects(t(), GenServer.server(), String.t() | nil, [String.t()]) :: t()
  def refresh_projects(home, project_server, removed_path \\ nil, task_ids \\ [])

  def refresh_projects(
        %__MODULE__{place: :outside} = home,
        project_server,
        removed_path,
        task_ids
      ) do
    removed_canonical = if is_binary(removed_path), do: canonical(removed_path)
    visits = projects_of(:outside, project_server)

    {projects, project_visits} =
      if visits != [] do
        filtered =
          visits
          |> Enum.reject(fn {path, _at} ->
            matches_project_path?(path, removed_path, removed_canonical)
          end)
          |> Enum.take(@max_rows)

        {Enum.map(filtered, &elem(&1, 0)), Map.new(filtered)}
      else
        remaining =
          home.projects
          |> Enum.reject(&matches_project_path?(&1, removed_path, removed_canonical))
          |> Enum.take(@max_rows)

        {remaining, Map.take(home.project_visits, remaining)}
      end

    canonical_projects = Map.new(projects, &{&1, canonical(&1)})

    updated = %{
      home
      | projects: projects,
        project_visits: project_visits,
        canonical_projects: canonical_projects,
        project_git: Map.take(home.project_git, projects),
        project_git_roots: Map.take(home.project_git_roots, projects),
        waiting: MapSet.intersection(home.waiting, MapSet.new(projects))
    }

    ids = item_ids(updated, task_ids)

    focused_id =
      cond do
        updated.composer_focused? -> updated.focused_id
        is_binary(updated.focused_id) and updated.focused_id in ids -> updated.focused_id
        true -> List.first(ids)
      end

    %{updated | focused_id: focused_id}
  end

  def refresh_projects(%__MODULE__{} = home, _project_server, _removed_path, _task_ids), do: home

  @spec matches_project_path?(String.t(), String.t() | nil, String.t() | nil) :: boolean()
  defp matches_project_path?(_path, nil, _removed_canonical), do: false

  defp matches_project_path?(path, removed_path, removed_canonical) do
    path == removed_path or canonical(path) == removed_canonical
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

  @doc "Releases repository watches held for a departing Home snapshot."
  @spec maybe_release_git_watches(t() | nil, t() | nil, Minga.Events.registry()) :: :ok
  def maybe_release_git_watches(%__MODULE__{snapshot_ref: ref}, nil, registry)
      when is_reference(ref) do
    Minga.Events.broadcast(
      :home_git_watched,
      %Minga.Events.HomeGitWatchedEvent{owner: self(), ref: ref, mode: :release, repos: []},
      registry
    )

    :ok
  end

  def maybe_release_git_watches(_old_home, _new_home, _registry), do: :ok

  @typep watch_context :: {pid(), reference()}

  @typep request_item :: String.t() | {:refresh, String.t()}

  @spec resolve_initial_git(
          keyword(),
          place(),
          String.t() | nil,
          String.t() | nil,
          [String.t()]
        ) ::
          {git() | nil, %{String.t() => String.t()}, %{String.t() => String.t()},
           String.t() | nil, MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp resolve_initial_git(opts, place, root, canonical_root, recents) do
    if Keyword.has_key?(opts, :git) do
      git = Keyword.get(opts, :git)

      known_root =
        Keyword.get(opts, :root_git_root) || if(is_map(git), do: Map.get(git, :git_root))

      statuses = explicit_git_statuses(opts, git, root)

      status_roots =
        if is_binary(known_root), do: Map.new(Map.keys(statuses), &{&1, known_root}), else: %{}

      {git, statuses, status_roots, known_root, MapSet.new(), []}
    else
      git_of(place, root, canonical_root, recents)
    end
  end

  @spec resolve_initial_project_git(keyword(), [String.t()], %{String.t() => String.t()}) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp resolve_initial_project_git(opts, projects, canonical_projects) do
    if Keyword.has_key?(opts, :project_git) do
      {Keyword.get(opts, :project_git, %{}), Keyword.get(opts, :project_git_roots, %{}),
       MapSet.new(), []}
    else
      project_git_of(projects, canonical_projects)
    end
  end

  @spec explicit_git_statuses(keyword(), git() | map() | nil, String.t() | nil) ::
          %{String.t() => String.t()}
  defp explicit_git_statuses(opts, git, root) do
    case {Keyword.fetch(opts, :git_statuses), git} do
      {{:ok, map}, _} when is_map(map) ->
        map

      {:error, %{entries: entries} = map} ->
        base = Map.get(map, :entry_base_path) || Map.get(map, :git_root) || root
        if is_binary(base), do: git_statuses_from_entries(entries, base), else: %{}

      _other ->
        %{}
    end
  end

  @spec git_of(place(), String.t() | nil, String.t() | nil, [String.t()]) ::
          {git() | nil, %{String.t() => String.t()}, %{String.t() => String.t()},
           String.t() | nil, MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp git_of(:project, root, canonical_root, recents) when is_binary(root) do
    {git, root_git_root, requested, header_watched, header_requests} =
      case resident_git_status(root) do
        {:ok, %{branch: branch} = snapshot} when is_binary(branch) ->
          {header_git, git_root, header_requests} =
            seed_header_git(root, canonical_root, snapshot)

          watched =
            if is_binary(git_root),
              do: MapSet.new([{git_root, root}]),
              else: MapSet.new()

          {header_git, git_root, MapSet.new(), watched, header_requests}

        {:ok, snapshot} ->
          header_requests = branchless_header_requests(root, canonical_root, snapshot)
          watched = MapSet.new([{snapshot.git_root, root}])

          {nil, nil, MapSet.new(), watched, header_requests}

        status when status in [:not_tracked, :pending] ->
          {nil, nil, MapSet.new([root]), MapSet.new(), [root]}
      end

    {statuses, status_roots, recent_watched, recent_requests} =
      seed_recent_git_statuses(recents, root, canonical_root, requested)

    {git, statuses, status_roots, root_git_root, MapSet.union(header_watched, recent_watched),
     header_requests ++ recent_requests}
  end

  defp git_of(:folder, root, canonical_root, recents) when is_binary(root) do
    {statuses, status_roots, recent_watched, recent_requests} =
      seed_recent_git_statuses(recents, root, canonical_root, MapSet.new())

    {nil, statuses, status_roots, nil, recent_watched, recent_requests}
  end

  defp git_of(_place, _root, _canonical_root, _recents),
    do: {nil, %{}, %{}, nil, MapSet.new(), []}

  @spec branchless_header_requests(String.t(), String.t() | nil, GitRepo.status_snapshot()) ::
          [request_item()]
  defp branchless_header_requests(root, canonical_root, snapshot) do
    scope_root = snapshot.entry_base_path
    scope_canonical = canonical(scope_root)

    if path_in_git_root?(root, canonical_root, scope_root, scope_canonical) do
      [{:refresh, root}]
    else
      [root]
    end
  end

  @spec seed_header_git(String.t(), String.t() | nil, GitRepo.status_snapshot()) ::
          {git() | nil, String.t() | nil, [request_item()]}
  defp seed_header_git(root, canonical_root, snapshot) do
    scope_root = snapshot.entry_base_path
    scope_canonical = canonical(scope_root)
    git_canonical = canonical(snapshot.git_root)

    if owns_git_target?(root, canonical_root, nil, snapshot.git_root, git_canonical) do
      case project_git_facts(root, canonical_root, snapshot, scope_root, scope_canonical) do
        {:ok, git} -> {git, snapshot.git_root, []}
        {:incomplete, git} -> {git, snapshot.git_root, [{:refresh, root}]}
      end
    else
      {nil, nil, [root]}
    end
  end

  @spec seed_recent_git_statuses(
          [String.t()],
          String.t(),
          String.t() | nil,
          MapSet.t(String.t())
        ) ::
          {%{String.t() => String.t()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [String.t()]}
  defp seed_recent_git_statuses([], _root, _canonical_root, _requested),
    do: {%{}, %{}, MapSet.new(), []}

  defp seed_recent_git_statuses(recents, root, canonical_root, requested) do
    candidate_lists = Enum.map(recents, &recent_candidates(&1, root, canonical_root))

    all_targets =
      candidate_lists
      |> List.flatten()
      |> MapSet.new()

    state = %{
      statuses: %{},
      status_roots: %{},
      all_targets: all_targets,
      repo_cache: %{},
      requested: requested,
      request_dirs: [],
      watched: MapSet.new()
    }

    final =
      Enum.reduce(candidate_lists, state, fn candidates, acc ->
        seed_one_recent_git(candidates, root, canonical_root, nil, acc)
      end)

    {final.statuses, final.status_roots, final.watched, Enum.reverse(final.request_dirs)}
  end

  @spec seed_one_recent_git(
          [String.t()],
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          map()
        ) :: map()
  defp seed_one_recent_git([], _root, _canonical_root, _registry, acc), do: acc

  defp seed_one_recent_git([primary | _] = candidates, root, canonical_root, registry, acc) do
    case find_resident_candidate_status(candidates) do
      {:ok, cand, %{git_root: file_git_root} = snapshot} ->
        apply_recent_snapshot(
          candidates,
          cand,
          snapshot,
          file_git_root,
          root,
          canonical_root,
          registry,
          acc
        )

      {:pending, cand} ->
        stop_root = tracked_git_root(cand, canonical(cand)) || root

        request_recent_git_dir(
          Path.dirname(cand),
          root,
          canonical_root,
          stop_root,
          stop_root,
          registry,
          acc
        )

      :not_tracked ->
        request_recent_git_dir(
          Path.dirname(primary),
          root,
          canonical_root,
          root,
          root,
          registry,
          acc
        )
    end
  end

  @spec request_recent_git_dir(
          String.t(),
          String.t(),
          String.t() | nil,
          String.t(),
          String.t(),
          Minga.Events.registry(),
          map()
        ) :: map()
  defp request_recent_git_dir(dir, root, canonical_root, stop_root, fallback_key, registry, acc) do
    stop_canonical = canonical(stop_root)

    case nearest_dot_git_dir(Path.expand(dir), Path.expand(stop_root)) ||
           nearest_dot_git_dir(canonical(dir), stop_canonical) do
      nil ->
        target = scoped_request_dir(dir, root, canonical_root)
        key = if target == root, do: fallback_key, else: target
        request_git_status_once(target, key, registry, acc)

      found ->
        request_git_status_once(found, found, registry, acc)
    end
  end

  @spec scoped_request_dir(String.t(), String.t(), String.t() | nil) :: String.t()
  defp scoped_request_dir(dir, root, canonical_root) do
    root_canonical = canonical_root || canonical(root)
    if path_in_git_root?(dir, canonical(dir), root, root_canonical), do: root, else: dir
  end

  @spec find_resident_candidate_status([String.t()]) ::
          {:ok, String.t(), Minga.Git.Repo.status_snapshot()}
          | {:pending, String.t()}
          | :not_tracked
  defp find_resident_candidate_status(candidates) do
    Enum.reduce_while(candidates, :not_tracked, fn cand, acc ->
      case resident_git_status(cand) do
        {:ok, snapshot} -> {:halt, {:ok, cand, snapshot}}
        :pending -> {:cont, first_pending(acc, cand)}
        :not_tracked -> {:cont, acc}
      end
    end)
  end

  @spec first_pending(:not_tracked | {:pending, String.t()}, String.t()) :: {:pending, String.t()}
  defp first_pending({:pending, _existing} = pending, _cand), do: pending
  defp first_pending(_acc, cand), do: {:pending, cand}

  @spec apply_recent_snapshot(
          [String.t()],
          String.t(),
          map(),
          String.t(),
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          map()
        ) :: map()
  defp apply_recent_snapshot(
         candidates,
         primary,
         snapshot,
         file_git_root,
         root,
         canonical_root,
         registry,
         acc
       ) do
    primary_canonical = canonical(primary)
    git_canonical = canonical(file_git_root)

    if owns_git_target?(primary, primary_canonical, nil, file_git_root, git_canonical) do
      merge_recent_snapshot_statuses(
        candidates,
        primary,
        snapshot,
        file_git_root,
        root,
        canonical_root,
        registry,
        acc
      )
    else
      maybe_request_nested_git(
        Path.dirname(primary),
        file_git_root,
        git_canonical,
        registry,
        acc
      )
    end
  end

  @spec merge_recent_snapshot_statuses(
          [String.t()],
          String.t(),
          map(),
          String.t(),
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          map()
        ) :: map()
  defp merge_recent_snapshot_statuses(
         candidates,
         primary,
         snapshot,
         file_git_root,
         root,
         canonical_root,
         registry,
         acc
       ) do
    scope_root = snapshot.entry_base_path
    scope_canonical = canonical(scope_root)

    case Enum.filter(
           candidates,
           &path_in_git_root?(&1, canonical(&1), scope_root, scope_canonical)
         ) do
      [] ->
        target = scoped_request_dir(Path.dirname(primary), root, canonical_root)
        request_git_status_once(target, file_git_root, registry, acc)

      in_scope ->
        watch_scope = recent_watch_scope(file_git_root, root, canonical_root)
        acc = Map.update!(acc, :watched, &MapSet.put(&1, {file_git_root, watch_scope}))

        merge_complete_in_scope(
          in_scope,
          snapshot,
          file_git_root,
          scope_root,
          watch_scope || file_git_root,
          registry,
          acc
        )
    end
  end

  @spec recent_watch_scope(String.t(), String.t(), String.t() | nil) :: String.t() | nil
  defp recent_watch_scope(file_git_root, root, canonical_root) do
    if path_in_git_root?(root, canonical_root, file_git_root, canonical(file_git_root)),
      do: root,
      else: nil
  end

  @spec merge_complete_in_scope(
          [String.t()],
          map(),
          String.t(),
          String.t(),
          String.t(),
          Minga.Events.registry(),
          map()
        ) :: map()
  defp merge_complete_in_scope(
         _in_scope,
         %{entries_complete?: false},
         file_git_root,
         _scope_root,
         refresh_target,
         registry,
         acc
       ) do
    request_git_status_once({:refresh, refresh_target}, file_git_root, registry, acc)
  end

  defp merge_complete_in_scope(
         in_scope,
         snapshot,
         file_git_root,
         scope_root,
         _refresh_target,
         _registry,
         acc
       ) do
    {entry_statuses, acc} =
      cached_event_statuses(acc, file_git_root, snapshot.entries, scope_root)

    Enum.reduce(
      in_scope,
      acc,
      &put_recent_candidate_status(&2, &1, entry_statuses, file_git_root)
    )
  end

  @spec request_git_status_once(request_item(), String.t(), term(), map()) :: map()
  defp request_git_status_once(item, key, _registry, acc) do
    if MapSet.member?(acc.requested, key) do
      acc
    else
      %{
        acc
        | requested: MapSet.put(acc.requested, key),
          request_dirs: [item | acc.request_dirs]
      }
    end
  end

  @spec cached_event_statuses(map(), String.t(), term(), String.t()) ::
          {%{String.t() => String.t()}, map()}
  defp cached_event_statuses(acc, git_root, entries, scope_root) do
    case Map.fetch(acc.repo_cache, git_root) do
      {:ok, cached} ->
        {cached, acc}

      :error ->
        computed = git_statuses_from_entries(entries, scope_root, acc.all_targets)
        {computed, %{acc | repo_cache: Map.put(acc.repo_cache, git_root, computed)}}
    end
  end

  @spec put_recent_candidate_status(map(), String.t(), %{String.t() => String.t()}, String.t()) ::
          map()
  defp put_recent_candidate_status(acc, cand, entry_statuses, git_root) do
    case Map.fetch(entry_statuses, cand) do
      {:ok, code} ->
        %{
          acc
          | statuses: Map.put(acc.statuses, cand, code),
            status_roots: Map.put(acc.status_roots, cand, git_root)
        }

      :error ->
        acc
    end
  end

  @spec maybe_request_nested_git(
          String.t(),
          String.t(),
          String.t(),
          Minga.Events.registry(),
          map()
        ) :: map()
  defp maybe_request_nested_git(dir, stop_root, stop_canonical, registry, acc) do
    nested_root =
      nearest_dot_git_dir(Path.expand(dir), Path.expand(stop_root)) ||
        nearest_dot_git_dir(canonical(dir), stop_canonical)

    case nested_root do
      nil -> acc
      found -> request_git_status_once(found, found, registry, acc)
    end
  end

  @spec update_git_statuses(
          t(),
          Minga.Events.GitStatusEvent.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: {%{String.t() => String.t()}, %{String.t() => String.t()}}
  defp update_git_statuses(
         home,
         %{entries_complete?: false} = event,
         scope_root,
         scope_canonical,
         git_canonical
       ) do
    drop_owned_git_statuses(
      home.git_statuses,
      home.git_status_roots,
      event.git_root,
      git_canonical,
      scope_root,
      scope_canonical
    )
  end

  defp update_git_statuses(home, event, scope_root, scope_canonical, git_canonical) do
    {statuses, status_roots} =
      drop_owned_git_statuses(
        home.git_statuses,
        home.git_status_roots,
        event.git_root,
        git_canonical,
        scope_root,
        scope_canonical
      )

    owned_targets =
      owned_recent_candidates(
        home,
        status_roots,
        event.git_root,
        git_canonical,
        scope_root,
        scope_canonical
      )

    matched = git_statuses_from_entries(event.entries, scope_root, owned_targets)

    Enum.reduce(matched, {statuses, status_roots}, fn {path, code}, {s_acc, r_acc} ->
      {Map.put(s_acc, path, code), Map.put(r_acc, path, event.git_root)}
    end)
  end

  @spec drop_owned_git_statuses(
          %{String.t() => String.t()},
          %{String.t() => String.t()},
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: {%{String.t() => String.t()}, %{String.t() => String.t()}}
  defp drop_owned_git_statuses(
         statuses,
         status_roots,
         git_root,
         git_canonical,
         scope_root,
         scope_canonical
       ) do
    Enum.reduce(statuses, {%{}, %{}}, fn {path, code}, {s_acc, r_acc} ->
      owner = Map.get(status_roots, path)

      stale? =
        is_binary(owner) and
          same_root?(owner, canonical(owner), git_root, git_canonical) and
          path_in_git_root?(path, canonical(path), scope_root, scope_canonical)

      if stale? do
        {s_acc, r_acc}
      else
        {Map.put(s_acc, path, code), if(owner, do: Map.put(r_acc, path, owner), else: r_acc)}
      end
    end)
  end

  @spec owned_recent_candidates(
          t(),
          %{String.t() => String.t()},
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: MapSet.t(String.t())
  defp owned_recent_candidates(%__MODULE__{root: nil}, _sr, _gr, _gc, _sc_r, _sc_c),
    do: MapSet.new()

  defp owned_recent_candidates(%__MODULE__{recents: []}, _sr, _gr, _gc, _sc_r, _sc_c),
    do: MapSet.new()

  defp owned_recent_candidates(
         %__MODULE__{root: root, canonical_root: canonical_root, recents: recents},
         status_roots,
         git_root,
         git_canonical,
         scope_root,
         scope_canonical
       ) do
    recents
    |> Enum.flat_map(&recent_candidates(&1, root, canonical_root))
    |> Enum.reduce(MapSet.new(), fn cand, acc ->
      cand_canonical = canonical(cand)
      owner = Map.get(status_roots, cand)

      if owns_git_target?(cand, cand_canonical, owner, git_root, git_canonical) and
           path_in_git_root?(cand, cand_canonical, scope_root, scope_canonical) do
        MapSet.put(acc, cand)
      else
        acc
      end
    end)
  end

  @doc "Returns candidate paths for a Home recent file row without filesystem calls, including any resolved canonical target."
  @spec recent_candidate_paths(t(), String.t()) :: [String.t()]
  def recent_candidate_paths(%__MODULE__{} = home, path) when is_binary(path) do
    base = expanded_candidate_paths(path, home.root, home.canonical_root)

    case Map.get(home.canonical_recents, path) do
      canonical_path when is_binary(canonical_path) ->
        if canonical_path in base,
          do: base,
          else: Enum.reverse([canonical_path | Enum.reverse(base)])

      nil ->
        base
    end
  end

  @doc "Returns expanded and root-swapped candidate paths for a recent path without filesystem calls."
  @spec expanded_candidate_paths(String.t(), String.t() | nil, String.t() | nil) :: [String.t()]
  def expanded_candidate_paths(path, root, canonical_root) when is_binary(path) do
    candidates =
      case Path.type(path) do
        :absolute ->
          expanded = Path.expand(path)

          swapped =
            swap_root_prefix(expanded, root, canonical_root) ++
              swap_root_prefix(expanded, canonical_root, root)

          [expanded | swapped] ++ [path]

        _relative ->
          [
            if(is_binary(root), do: Path.expand(path, root)),
            if(is_binary(canonical_root) and canonical_root != root,
              do: Path.expand(path, canonical_root)
            ),
            path
          ]
      end

    candidates |> Enum.filter(&is_binary/1) |> Enum.uniq()
  end

  @spec resolve_canonical_recents([String.t()], String.t() | nil, String.t() | nil) ::
          %{String.t() => String.t()}
  defp resolve_canonical_recents([], _root, _canonical_root), do: %{}

  defp resolve_canonical_recents(recents, root, canonical_root) do
    Enum.reduce(recents, %{}, fn recent, acc ->
      case resolve_canonical_recent(recent, root, canonical_root) do
        nil -> acc
        resolved -> Map.put(acc, recent, resolved)
      end
    end)
  end

  @spec resolve_canonical_recent(String.t(), String.t() | nil, String.t() | nil) ::
          String.t() | nil
  defp resolve_canonical_recent(recent, root, canonical_root) do
    target =
      case Path.type(recent) do
        :absolute -> Path.expand(recent)
        _relative when is_binary(root) -> Path.expand(recent, root)
        _relative when is_binary(canonical_root) -> Path.expand(recent, canonical_root)
        _relative -> nil
      end

    if is_binary(target), do: canonical(target)
  end

  @spec recent_candidates(String.t(), String.t(), String.t() | nil) :: [String.t()]
  defp recent_candidates(recent, root, canonical_root) do
    recent
    |> expanded_candidate_paths(root, canonical_root)
    |> Enum.reject(&(&1 == recent and Path.type(recent) != :absolute))
    |> Enum.flat_map(&[&1, canonical(&1)])
    |> Enum.uniq()
  end

  @spec swap_root_prefix(String.t(), String.t() | nil, String.t() | nil) :: [String.t()]
  defp swap_root_prefix(path, from_root, to_root)
       when is_binary(from_root) and is_binary(to_root) and from_root != to_root do
    expanded_from = Path.expand(from_root)
    prefix = if expanded_from == "/", do: "/", else: expanded_from <> "/"

    if String.starts_with?(path, prefix) do
      [Path.expand(String.replace_prefix(path, prefix, ""), to_root)]
    else
      []
    end
  end

  defp swap_root_prefix(_path, _from_root, _to_root), do: []

  @spec nearest_dot_git_dir(String.t(), String.t()) :: String.t() | nil
  defp nearest_dot_git_dir(dir, stop_root) do
    cond do
      dir == stop_root or not under_git_root?(dir, stop_root) ->
        nil

      Detector.version_controlled?(dir) ->
        dir

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: nil, else: nearest_dot_git_dir(parent, stop_root)
    end
  end

  @spec project_git_of([String.t()], %{String.t() => String.t()}) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp project_git_of([], _canonical_projects), do: {%{}, %{}, MapSet.new(), []}

  defp project_git_of(projects, canonical_projects) do
    {git, roots, watched, request_dirs} =
      Enum.reduce(projects, {%{}, %{}, MapSet.new(), []}, fn proj_root, acc ->
        proj_canonical = Map.get(canonical_projects, proj_root)
        put_resident_project_git(acc, proj_root, proj_canonical)
      end)

    {git, roots, watched, Enum.reverse(request_dirs)}
  end

  @spec put_resident_project_git(
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]},
          String.t(),
          String.t() | nil
        ) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp put_resident_project_git(
         {git_acc, roots_acc, watched_acc, request_acc},
         proj_root,
         proj_canonical
       ) do
    case resident_git_status(proj_root) do
      {:ok, %{branch: branch, git_root: git_root} = snapshot} when is_binary(branch) ->
        apply_resident_project_snapshot(
          {git_acc, roots_acc, watched_acc, request_acc},
          proj_root,
          proj_canonical,
          snapshot,
          snapshot.entry_base_path,
          git_root
        )

      {:ok, %{git_root: git_root}} ->
        {git_acc, roots_acc, MapSet.put(watched_acc, {git_root, proj_root}),
         [{:refresh, proj_root} | request_acc]}

      _missing_or_pending ->
        {git_acc, roots_acc, watched_acc, [proj_root | request_acc]}
    end
  end

  @spec apply_resident_project_snapshot(
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]},
          String.t(),
          String.t() | nil,
          GitRepo.status_snapshot(),
          String.t(),
          String.t()
        ) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp apply_resident_project_snapshot(
         {git_acc, roots_acc, watched_acc, request_acc},
         proj_root,
         proj_canonical,
         snapshot,
         scope_root,
         git_root
       ) do
    case owned_project_git_facts(proj_root, proj_canonical, snapshot, scope_root, git_root) do
      {:ok, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, git_root),
         MapSet.put(watched_acc, {git_root, proj_root}), request_acc}

      {:incomplete, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, git_root),
         MapSet.put(watched_acc, {git_root, proj_root}), [{:refresh, proj_root} | request_acc]}

      :ignore ->
        {git_acc, roots_acc, watched_acc, [proj_root | request_acc]}
    end
  end

  @spec owned_project_git_facts(String.t(), String.t() | nil, map(), String.t(), String.t()) ::
          {:ok, git()} | {:incomplete, git()} | :ignore
  defp owned_project_git_facts(proj_root, proj_canonical, snapshot, scope_root, git_root) do
    if owns_git_target?(proj_root, proj_canonical, nil, git_root, canonical(git_root)) do
      project_git_facts(proj_root, proj_canonical, snapshot, scope_root, canonical(scope_root))
    else
      :ignore
    end
  end

  @spec resident_git_status(String.t()) ::
          {:ok, Minga.Git.Repo.status_snapshot()} | :pending | :not_tracked
  defp resident_git_status(root) do
    case Minga.Git.Repo.resident_status_for_path(root) do
      {:ok, _snapshot} = ok ->
        ok

      :pending ->
        :pending

      :not_tracked ->
        canonical_root = canonical(root)

        if canonical_root != Path.expand(root),
          do: Minga.Git.Repo.resident_status_for_path(canonical_root),
          else: :not_tracked
    end
  end

  @spec owns_git_target?(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          String.t(),
          String.t()
        ) :: boolean()
  defp owns_git_target?(target, target_canonical, known_git_root, git_root, git_canonical) do
    path_in_git_root?(target, target_canonical, git_root, git_canonical) and
      not stricter_known_root?(known_git_root, git_root, git_canonical) and
      not stricter_tracked_root?(target, target_canonical, git_root, git_canonical) and
      not intermediate_git_boundary?(target, target_canonical, git_root, git_canonical)
  end

  @spec stricter_known_root?(String.t() | nil, String.t(), String.t()) :: boolean()
  defp stricter_known_root?(nil, _git_root, _git_canonical), do: false

  defp stricter_known_root?(known_git_root, git_root, git_canonical) do
    known_canonical = canonical(known_git_root)

    not same_root?(known_git_root, known_canonical, git_root, git_canonical) and
      not path_in_git_root?(git_root, git_canonical, known_git_root, known_canonical)
  end

  @spec stricter_tracked_root?(String.t(), String.t() | nil, String.t(), String.t()) :: boolean()
  defp stricter_tracked_root?(target, target_canonical, git_root, git_canonical) do
    case tracked_git_root(target, target_canonical) do
      nil ->
        false

      tracked_root ->
        tracked_canonical = canonical(tracked_root)

        not same_root?(tracked_root, tracked_canonical, git_root, git_canonical) and
          path_in_git_root?(tracked_root, tracked_canonical, git_root, git_canonical)
    end
  end

  @spec tracked_git_root(String.t(), String.t() | nil) :: String.t() | nil
  defp tracked_git_root(target, target_canonical) do
    case Minga.Git.Repo.tracked_git_root_for_path(target) do
      nil when is_binary(target_canonical) ->
        if target_canonical != Path.expand(target),
          do: Minga.Git.Repo.tracked_git_root_for_path(target_canonical)

      root ->
        root
    end
  end

  @spec intermediate_git_boundary?(String.t(), String.t() | nil, String.t(), String.t()) ::
          boolean()
  defp intermediate_git_boundary?(target, target_canonical, git_root, git_canonical) do
    if same_root?(target, target_canonical, git_root, git_canonical) do
      false
    else
      has_nested_dot_git?(Path.expand(target), Path.expand(git_root)) or
        (is_binary(target_canonical) and
           has_nested_dot_git?(target_canonical, git_canonical))
    end
  end

  @spec has_nested_dot_git?(String.t(), String.t()) :: boolean()
  defp has_nested_dot_git?(dir, stop_root) do
    cond do
      dir == stop_root or not under_git_root?(dir, stop_root) ->
        false

      Detector.version_controlled?(dir) ->
        true

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: false, else: has_nested_dot_git?(parent, stop_root)
    end
  end

  @spec project_git_facts(
          String.t(),
          String.t() | nil,
          map(),
          String.t(),
          String.t()
        ) :: {:ok, git()} | {:incomplete, git()}
  defp project_git_facts(
         proj_root,
         proj_canonical,
         %{branch: branch} = snapshot,
         scope_root,
         scope_canonical
       ) do
    if path_in_git_root?(proj_root, proj_canonical, scope_root, scope_canonical) and
         Map.get(snapshot, :entries_complete?, true) do
      changed =
        scoped_changed_count(
          snapshot.entries,
          proj_root,
          proj_canonical,
          scope_root,
          scope_canonical
        )

      {:ok, build_git_facts(branch, changed, Map.get(snapshot, :last_commit_at))}
    else
      {:incomplete, build_git_facts(branch, nil, Map.get(snapshot, :last_commit_at))}
    end
  end

  @spec scoped_changed_count(
          term(),
          String.t(),
          String.t() | nil,
          String.t(),
          String.t()
        ) :: non_neg_integer()
  defp scoped_changed_count(entries, proj_root, proj_canonical, scope_root, scope_canonical)
       when is_list(entries) do
    matching =
      if same_root?(proj_root, proj_canonical, scope_root, scope_canonical) do
        entries
      else
        Enum.filter(
          entries,
          &entry_in_root?(&1, scope_root, scope_canonical, proj_root, proj_canonical)
        )
      end

    distinct_changed_count(matching, scope_root)
  end

  defp scoped_changed_count(_entries, _proj_root, _proj_canonical, _scope_root, _scope_canonical),
    do: 0

  @spec distinct_changed_count([term()], String.t()) :: non_neg_integer()
  defp distinct_changed_count(entries, scope_root) do
    entries
    |> Enum.map(fn
      %{path: path} when is_binary(path) -> Path.expand(path, scope_root)
      other -> other
    end)
    |> Enum.uniq()
    |> length()
  end

  @spec same_root?(String.t(), String.t() | nil, String.t(), String.t()) :: boolean()
  defp same_root?(left, left_canonical, right, right_canonical) do
    Path.expand(left) == Path.expand(right) or
      (is_binary(left_canonical) and left_canonical == right_canonical)
  end

  @spec entry_in_root?(term(), String.t(), String.t(), String.t(), String.t() | nil) ::
          boolean()
  defp entry_in_root?(%{path: entry_path}, scope_root, scope_canonical, proj_root, proj_canonical)
       when is_binary(entry_path) do
    expanded = Path.expand(entry_path, scope_root)
    canonical_entry = Path.expand(entry_path, scope_canonical)

    under_git_root?(expanded, proj_root) or
      (is_binary(proj_canonical) and under_git_root?(canonical_entry, proj_canonical))
  end

  defp entry_in_root?(_entry, _scope_root, _scope_canonical, _proj_root, _proj_canonical),
    do: false

  @spec path_in_git_root?(String.t(), String.t() | nil, String.t(), String.t()) :: boolean()
  defp path_in_git_root?(path, canonical_path, git_root, canonical_git_root) do
    under_git_root?(path, git_root) or
      (is_binary(canonical_path) and under_git_root?(canonical_path, canonical_git_root))
  end

  @spec under_git_root?(String.t(), String.t()) :: boolean()
  defp under_git_root?(path, git_root) do
    expanded_path = Path.expand(path)
    expanded_root = Path.expand(git_root)
    prefix = if expanded_root == "/", do: "/", else: expanded_root <> "/"
    expanded_path == expanded_root or String.starts_with?(expanded_path, prefix)
  end

  @spec git_statuses_from_entries(term(), String.t(), MapSet.t(String.t()) | nil) ::
          %{String.t() => String.t()}
  defp git_statuses_from_entries(entries, base, targets \\ nil)

  defp git_statuses_from_entries(entries, base, targets)
       when is_list(entries) and is_binary(base) do
    if targets != nil and MapSet.size(targets) == 0 do
      %{}
    else
      entries
      |> Enum.reduce(%{}, &reduce_git_entry(&1, &2, base, targets))
      |> Map.new(fn {abs_path, status} -> {abs_path, git_status_code(status)} end)
    end
  end

  defp git_statuses_from_entries(_entries, _base, _targets), do: %{}

  @spec reduce_git_entry(term(), %{String.t() => atom()}, String.t(), MapSet.t(String.t()) | nil) ::
          %{String.t() => atom()}
  defp reduce_git_entry(%{path: path, status: :untracked}, acc, base, %MapSet{} = targets)
       when is_binary(path) do
    if String.ends_with?(path, "/") do
      reduce_untracked_dir_entry(path, acc, base, targets)
    else
      reduce_exact_git_entry(path, :untracked, acc, base, targets)
    end
  end

  defp reduce_git_entry(%{path: path, status: status}, acc, base, targets)
       when is_binary(path) do
    reduce_exact_git_entry(path, status, acc, base, targets)
  end

  defp reduce_git_entry(_other, acc, _base, _targets), do: acc

  @spec reduce_untracked_dir_entry(
          String.t(),
          %{String.t() => atom()},
          String.t(),
          MapSet.t(String.t())
        ) :: %{String.t() => atom()}
  defp reduce_untracked_dir_entry(path, acc, base, targets) do
    abs_dir = Path.expand(path, base)
    dir_prefix = if abs_dir == "/", do: "/", else: abs_dir <> "/"

    Enum.reduce(targets, acc, fn target, inner ->
      if String.starts_with?(target, dir_prefix),
        do: merge_git_status(inner, target, :untracked),
        else: inner
    end)
  end

  @spec reduce_exact_git_entry(
          String.t(),
          atom(),
          %{String.t() => atom()},
          String.t(),
          MapSet.t(String.t()) | nil
        ) :: %{String.t() => atom()}
  defp reduce_exact_git_entry(path, status, acc, base, targets) do
    abs_path = Path.expand(path, base)

    if targets == nil or MapSet.member?(targets, abs_path) do
      merge_git_status(acc, abs_path, status)
    else
      acc
    end
  end

  @spec merge_git_status(%{String.t() => atom()}, String.t(), atom()) :: %{String.t() => atom()}
  defp merge_git_status(acc, abs_path, status) do
    if git_status_code(status) == "" do
      acc
    else
      Map.update(acc, abs_path, status, &higher_priority_status(status, &1))
    end
  end

  @spec higher_priority_status(atom(), atom()) :: atom()
  defp higher_priority_status(candidate, existing) do
    if git_status_priority(candidate) > git_status_priority(existing),
      do: candidate,
      else: existing
  end

  @spec git_status_priority(atom()) :: non_neg_integer()
  defp git_status_priority(:conflict), do: 7
  defp git_status_priority(:modified), do: 6
  defp git_status_priority(:deleted), do: 5
  defp git_status_priority(:renamed), do: 4
  defp git_status_priority(:copied), do: 3
  defp git_status_priority(:added), do: 2
  defp git_status_priority(:untracked), do: 1
  defp git_status_priority(_status), do: 0

  @spec git_status_code(atom()) :: String.t()
  defp git_status_code(:modified), do: "M"
  defp git_status_code(:added), do: "A"
  defp git_status_code(:deleted), do: "D"
  defp git_status_code(:untracked), do: "?"
  defp git_status_code(:renamed), do: "R"
  defp git_status_code(:copied), do: "C"
  defp git_status_code(:conflict), do: "!"
  defp git_status_code(_status), do: ""

  @spec announce_home_git_watches(
          watch_context(),
          MapSet.t({String.t(), String.t() | nil}),
          %{String.t() => String.t()},
          Minga.Events.registry()
        ) :: :ok
  defp announce_home_git_watches({owner, ref}, watched, project_git_roots, registry) do
    project_watched =
      Enum.map(project_git_roots, fn {proj_root, git_root} -> {git_root, proj_root} end)

    repos = Enum.uniq(MapSet.to_list(watched) ++ project_watched)

    Minga.Events.broadcast(
      :home_git_watched,
      %Minga.Events.HomeGitWatchedEvent{owner: owner, ref: ref, mode: :replace, repos: repos},
      registry
    )

    :ok
  end

  @spec merge_request_items([request_item()]) :: [{String.t(), boolean()}]
  defp merge_request_items(items) do
    {order, refresh_map} =
      Enum.reduce(items, {[], %{}}, fn item, {order_acc, map_acc} ->
        {dir, refresh?} = normalize_request_item(item)
        new_order = if Map.has_key?(map_acc, dir), do: order_acc, else: [dir | order_acc]
        {new_order, Map.update(map_acc, dir, refresh?, &(&1 or refresh?))}
      end)

    order |> Enum.reverse() |> Enum.map(&{&1, Map.fetch!(refresh_map, &1)})
  end

  @spec normalize_request_item(request_item()) :: {String.t(), boolean()}
  defp normalize_request_item({:refresh, dir}), do: {dir, true}
  defp normalize_request_item(dir) when is_binary(dir), do: {dir, false}

  @spec request_git_status(String.t(), Minga.Events.registry(), watch_context(), boolean()) :: :ok
  defp request_git_status(root, registry, watch, refresh?) do
    # A cold Home may have recent files but no open buffer or file tree yet.
    # Let the existing repository service publish its status without waiting for Git on the editor.
    if Process.whereis(Minga.Eval.TaskSupervisor) do
      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
        ensure_git_repo(root, registry, watch, refresh?)
      end)
    end

    :ok
  end

  @spec ensure_git_repo(String.t(), Minga.Events.registry(), watch_context(), boolean()) ::
          :ok | {:ok, pid()} | {:error, term()}
  defp ensure_git_repo(root, registry, watch, refresh?) do
    case Minga.Git.root_for(root) do
      {:ok, git_root} ->
        already_tracked? = is_pid(GitRepo.lookup(git_root))
        result = GitRepo.ensure_started(git_root, root, registry)

        handle_ensure_repo_result(
          result,
          already_tracked?,
          refresh?,
          git_root,
          root,
          registry,
          watch
        )

        result

      :not_git ->
        :ok
    end
  end

  @spec handle_ensure_repo_result(
          {:ok, pid()} | {:error, term()},
          boolean(),
          boolean(),
          String.t(),
          String.t(),
          Minga.Events.registry(),
          watch_context()
        ) :: :ok
  defp handle_ensure_repo_result({:ok, pid}, true, true, git_root, root, registry, {owner, ref}) do
    maybe_refresh_incomplete_repo(pid)
    broadcast_home_git_add(owner, ref, git_root, root, registry)
  end

  defp handle_ensure_repo_result(
         {:ok, _pid},
         _already_tracked?,
         _refresh?,
         git_root,
         root,
         registry,
         {owner, ref}
       ) do
    broadcast_home_git_add(owner, ref, git_root, root, registry)
  end

  defp handle_ensure_repo_result(
         {:error, {:already_started, pid}},
         _already_tracked?,
         refresh?,
         git_root,
         root,
         registry,
         {owner, ref}
       ) do
    if refresh?, do: maybe_refresh_incomplete_repo(pid)
    broadcast_home_git_add(owner, ref, git_root, root, registry)
  end

  defp handle_ensure_repo_result(
         _error,
         _already_tracked?,
         _refresh?,
         _git_root,
         _root,
         _registry,
         _watch
       ),
       do: :ok

  @spec maybe_refresh_incomplete_repo(pid()) :: :ok
  defp maybe_refresh_incomplete_repo(pid) do
    case GitRepo.status_snapshot(pid) do
      %{entries_complete?: false} -> GitRepo.refresh(pid)
      %{branch: nil} -> GitRepo.refresh(pid)
      _complete -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  @spec broadcast_home_git_add(
          pid(),
          reference(),
          String.t(),
          String.t(),
          Minga.Events.registry()
        ) :: :ok
  defp broadcast_home_git_add(owner, ref, git_root, root, registry) do
    Minga.Events.broadcast(
      :home_git_watched,
      %Minga.Events.HomeGitWatchedEvent{
        owner: owner,
        ref: ref,
        mode: :add,
        repos: [{git_root, root}]
      },
      registry
    )
  end

  @spec build_git_facts(String.t(), non_neg_integer() | nil, integer() | nil) :: git()
  defp build_git_facts(branch, changed, at) do
    facts = %{branch: branch, changed: changed}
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
