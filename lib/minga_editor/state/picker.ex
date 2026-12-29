defmodule MingaEditor.State.Picker do
  @moduledoc """
  Groups picker-related fields from EditorState.

  Tracks the current picker instance, the source module providing candidates,
  and the exact editor location to restore on cancel.
  """

  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.State.Picker.Extension
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.BufferAllSource
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.LocationSource
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.ProjectSearchSource
  alias MingaEditor.UI.Picker.PublicSource
  alias MingaEditor.UI.Picker.RecentFileSource
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.UI.Picker.TodoSearchSource
  alias MingaEditor.UI.Picker.WorkspaceSymbolSource

  @typedoc "Async loading status for sources that fetch candidates in the background."
  @type load_status :: :ready | :loading | {:error, String.t()}

  @typedoc "Contribution source semantically authorized to provide picker candidates."
  @type callback_source :: Minga.Extension.ContributionCleanup.contribution_source() | nil

  @typedoc "Source-switch state for the picker currently shown."
  @type source_switch :: :original | {:switched, module(), String.t()}
  @type source_transition :: {:switch, String.t()} | :restore

  @typedoc "Source metadata installed by a picker source transition."
  @type source_target ::
          {module(), callback_source(), MingaEditor.UI.Picker.Source.layout()}

  @typedoc "Correlation generation for native full-query editing."
  @type query_generation :: non_neg_integer()

  @typedoc "Latest native query edit accepted by the BEAM."
  @type query_edit_seq :: non_neg_integer()

  @typedoc """
  Latest-wins guard for async candidate fetches. Each `open_async` mints a fresh
  reference; a result whose revision doesn't match the live picker's is stale and
  dropped. A newer search, project switch, or reopen supersedes older in-flight
  fetches.
  """
  @type fetch_revision :: reference() | nil
  @type fetch_identity :: term() | nil

  @typedoc "Where a landing fetch leaves the selection: at the same position, or on the same item."
  @type fetch_selection :: :position | :item

  @typedoc "The buffer, pane and cursor checkpoint from which the picker opened."
  @type origin :: %{
          tab: MingaEditor.State.Tab.id() | nil,
          window: MingaEditor.Window.id(),
          buffer: pid(),
          cursor: Minga.Buffer.Cursor.checkpoint()
        }

  @typedoc "Async disk preview state for built-in file-backed picker items."
  @type file_preview_id :: String.t() | MingaEditor.UI.Picker.ProjectFileCandidate.t()

  @type file_preview ::
          nil
          | {:pending, reference(), file_preview_id()}
          | {:resolved, file_preview_id(),
             MingaEditor.Extension.Picker.Source.styled_lines() | nil}

  @type t :: %__MODULE__{
          picker: MingaEditor.UI.Picker.t() | nil,
          source: module() | nil,
          callback_source: callback_source(),
          restore: origin() | nil,
          restore_theme: MingaEditor.UI.Theme.t() | nil,
          context: map() | nil,
          extension: Extension.t() | nil,
          layout: MingaEditor.UI.Picker.Source.layout(),
          source_switch: source_switch(),
          load_status: load_status(),
          fetch_revision: fetch_revision(),
          fetch_identity: fetch_identity(),
          fetch_selection: fetch_selection(),
          query_generation: query_generation(),
          acknowledged_query_edit_seq: query_edit_seq(),
          activation_offer: ActivationOffer.t(),
          file_preview: file_preview(),
          parent: t() | nil
        }

  @derive {Inspect, except: [:context]}
  defstruct picker: nil,
            source: nil,
            callback_source: nil,
            restore: nil,
            restore_theme: nil,
            context: nil,
            extension: nil,
            layout: :bottom,
            source_switch: :original,
            load_status: :ready,
            fetch_revision: nil,
            fetch_identity: nil,
            fetch_selection: :position,
            query_generation: 0,
            acknowledged_query_edit_seq: 0,
            activation_offer: %ActivationOffer{generation: 1},
            file_preview: nil,
            parent: nil

  @attachment_sources [
    MingaEditor.UI.Picker.AgentDraftAttachmentSource,
    MingaEditor.UI.Picker.FileAttachmentSource,
    MingaEditor.UI.Picker.DiagnosticAttachmentSource,
    MingaEditor.UI.Picker.SelectionAttachmentTargetSource
  ]

  @doc "Whether a picker source can carry captured attachment bytes."
  @spec attachment_source?(module() | nil) :: boolean()
  def attachment_source?(source), do: source in @attachment_sources

  @doc "Whether the live picker or a suspended parent carries captured attachment data."
  @spec private_attachment?(t() | nil) :: boolean()
  def private_attachment?(%__MODULE__{source: source, parent: parent}),
    do: attachment_source?(source) or private_attachment?(parent)

  def private_attachment?(nil), do: false

  @doc "Returns the display-only picker state; the live context and exact activation choices remain in the Editor."
  @spec render_snapshot(t()) :: t()
  def render_snapshot(
        %__MODULE__{source: MingaEditor.UI.Picker.FileAttachmentSource, context: context} = state
      )
      when not is_map(context) or not is_map_key(context, :file) do
    # The initial file inventory has no captured bytes. Keep its deferred file display metadata.
    %{state | context: nil, parent: nil}
  end

  def render_snapshot(%__MODULE__{source: source} = state) when source in @attachment_sources do
    %{
      state
      | context: nil,
        parent: nil,
        picker: Picker.attachment_display(state.picker),
        activation_offer: ActivationOffer.attachment_display(state.activation_offer)
    }
  end

  def render_snapshot(%__MODULE__{parent: nil} = state), do: state

  def render_snapshot(%__MODULE__{parent: parent} = state),
    do: %{state | parent: render_snapshot(parent)}

  @doc "True while the open picker has nothing to filter, so it takes list keys instead of text (`MingaEditor.UI.Picker.list_keys?/1`)."
  @spec list_keys?(t()) :: boolean()
  def list_keys?(%__MODULE__{picker: %Picker{} = picker}), do: Picker.list_keys?(picker)
  def list_keys?(%__MODULE__{}), do: false

  @doc "Builds the semantic state for an asynchronous picker before fetching starts."
  @spec loading(
          MingaEditor.UI.Picker.t(),
          module(),
          callback_source(),
          origin() | nil,
          MingaEditor.UI.Theme.t() | nil,
          map() | nil,
          MingaEditor.UI.Picker.Source.layout()
        ) :: t()
  def loading(picker, source, callback_source, restore, restore_theme, context, layout)
      when is_atom(source) do
    %__MODULE__{
      picker: picker,
      source: source,
      callback_source: callback_source,
      restore: restore,
      restore_theme: restore_theme,
      context: context,
      layout: layout,
      load_status: :loading
    }
    |> begin_query_session()
  end

  @doc """
  Opens a child picker in place of `parent` and keeps `parent` to return to.

  The child starts a fresh query session so frontends show its empty query. The parent keeps its rows, query, and selection unchanged.
  """
  @spec nest(t(), MingaEditor.UI.Picker.t(), source_target(), map() | nil) :: t()
  def nest(%__MODULE__{} = parent, picker, {source, callback_source, layout}, context)
      when is_atom(source) do
    %__MODULE__{
      picker: picker,
      source: source,
      callback_source: callback_source,
      restore: parent.restore,
      restore_theme: parent.restore_theme,
      context: context,
      layout: layout,
      parent: parent
    }
    |> begin_query_session()
  end

  @doc """
  Returns the parent of a child picker with its query and selection.

  The parent starts a fresh query session so frontends show its query again.
  """
  @spec return_to_parent(t()) :: t()
  def return_to_parent(%__MODULE__{parent: %__MODULE__{} = parent}),
    do: begin_query_session(parent)

  @doc "Builds a picker session with immutable callback arguments and no built-in context."
  @spec extension_loading(
          Picker.t(),
          module(),
          PublicSource.owner(),
          Extension.t(),
          origin() | nil
        ) ::
          t()
  def extension_loading(picker, source, owner, %Extension{} = extension, origin) do
    %__MODULE__{
      picker: picker,
      source: source,
      callback_source: owner,
      extension: extension,
      restore: origin
    }
    |> begin_query_session()
  end

  @doc "Starts a fresh native query-editing generation."
  @spec begin_query_session(t()) :: t()
  def begin_query_session(%__MODULE__{} = ps) do
    generation = Integer.mod(System.unique_integer([:positive, :monotonic]), 4_294_967_295) + 1

    %{ps | query_generation: generation, acknowledged_query_edit_seq: 0}
    |> refresh_activation_offer()
  end

  @doc "Replaces native query input with a completion authored by the editor."
  @spec complete_query(t(), Picker.t()) :: t()
  def complete_query(%__MODULE__{} = ps, %Picker{} = picker) do
    begin_query_session(%{ps | picker: picker})
  end

  @doc """
  Returns the keymap context of this picker for the `:picker` scope.

  `⌃V` is bound only when the source shows its selection in the focused window, `⌃T` only when its rows are files that can be pinned, and `⌃.` only when the selected item offers secondary or match-set actions. Project search sends its query to the search producer, so it does not complete from candidates. Key dispatch and the movement keys sent to frontends both resolve with this context, so they cannot disagree.
  """
  @spec keymap_context(t(), Minga.Keymap.server()) :: keyword()
  def keymap_context(%__MODULE__{source: source, callback_source: owner} = ps, keymap_server) do
    [
      keymap_server: keymap_server,
      picker_split: Source.opens_in_window?(source, owner),
      picker_pin: Source.pins?(source),
      picker_complete: source != ProjectSearchSource,
      picker_act_menu: has_act_menu?(ps)
    ]
  end

  @doc "Returns the source-defined actions available for `item` in this picker."
  @spec item_actions(t(), Item.t()) :: [Source.action_entry()]
  def item_actions(
        %__MODULE__{
          source: source,
          callback_source: owner,
          extension: %Extension{args: args}
        },
        %Item{meta: %{extension_item: public_item}}
      ) do
    PublicSource.actions(owner, source, public_item, args)
  end

  def item_actions(%__MODULE__{extension: %Extension{}}, _item), do: []

  def item_actions(%__MODULE__{source: source, callback_source: owner}, item)
      when is_atom(source) and not is_nil(source) do
    Source.actions(source, item, owner)
  end

  def item_actions(%__MODULE__{}, _item), do: []

  @doc "Returns the bulk match-set offer for `item` in this picker, or `nil` when none applies."
  @spec match_offer(t(), Item.t()) :: MatchEffect.offer() | nil
  def match_offer(%__MODULE__{picker: %Picker{match_count: 0}}, _item), do: nil

  def match_offer(%__MODULE__{source: source, picker: %Picker{} = picker}, %Item{
        id: %ProjectFileCandidate{}
      })
      when source in [FileSource, RecentFileSource],
      do: {:project_files, picker, picker.match_count}

  def match_offer(%__MODULE__{source: DirectorySource, picker: %Picker{} = picker}, _item) do
    case Picker.count_matching(picker, &match?(%Item{id: %FilesystemCandidate{kind: :file}}, &1)) do
      0 -> nil
      count -> {:directory_files, picker, count}
    end
  end

  def match_offer(%__MODULE__{source: source, picker: %Picker{} = picker}, _item)
      when source in [
             ProjectSearchSource,
             LocationSource,
             TodoSearchSource,
             WorkspaceSymbolSource
           ],
      do: {:locations, picker, picker.match_count}

  def match_offer(%__MODULE__{source: source, picker: %Picker{} = picker}, _item)
      when source in [BufferSource, BufferAllSource] do
    case Picker.count_matching(
           picker,
           &match?(%Item{id: {tag, pid}} when tag in [:buffer, :pid] and is_pid(pid), &1)
         ) do
      0 -> nil
      count -> {:buffers, picker, count}
    end
  end

  def match_offer(_ps, _item), do: nil

  @doc "Returns whether `item` in this picker offers at least one action beyond confirm."
  @spec item_has_act_menu?(t(), Item.t()) :: boolean()
  def item_has_act_menu?(_ps, %Item{id: {:next_step, _step}}), do: false

  # Extension pickers keep Return selection separate from their `actions/2` list,
  # so even a single declared action is a real secondary action.
  def item_has_act_menu?(
        %__MODULE__{extension: %Extension{}, source: source} = ps,
        %Item{} = item
      )
      when is_atom(source) and not is_nil(source) do
    item_actions(ps, item) != [] or match_offer(ps, item) != nil
  end

  def item_has_act_menu?(%__MODULE__{source: source} = ps, %Item{} = item)
      when is_atom(source) and not is_nil(source) do
    match?([_, _ | _], item_actions(ps, item)) or match_offer(ps, item) != nil
  end

  def item_has_act_menu?(_ps, _item), do: false

  @doc "Returns whether the currently selected picker item offers an Act Menu."
  @spec has_act_menu?(t()) :: boolean()
  def has_act_menu?(%__MODULE__{picker: %Picker{} = picker, source: source} = ps)
      when is_atom(source) and not is_nil(source) do
    case Picker.selected_item(picker) do
      %Item{} = item -> item_has_act_menu?(ps, item)
      nil -> false
    end
  end

  def has_act_menu?(%__MODULE__{}), do: false

  @keymap_scope :picker

  # A picker takes text, so its keys resolve in the `:picker` scope's insert state.
  # One with nothing to filter takes no text: its list keys (j and k move, q closes) are the scope's normal state.
  @spec keymap_vim_state(t()) :: :insert | :normal
  defp keymap_vim_state(%__MODULE__{} = picker_state),
    do: if(list_keys?(picker_state), do: :normal, else: :insert)

  @doc "Returns this picker's keys as one trie, in the same scope, vim state and context as `resolve_key/3`."
  @spec keymap_node(t(), Minga.Keymap.server()) :: Minga.Keymap.Bindings.node_t()
  def keymap_node(%__MODULE__{} = picker_state, keymap_server) do
    Minga.Keymap.Scope.keymap_node(
      @keymap_scope,
      keymap_vim_state(picker_state),
      keymap_context(picker_state, keymap_server)
    )
  end

  @doc "Resolves a key press for this picker through the `:picker` keymap scope."
  @spec resolve_key(t(), Minga.Keymap.Bindings.key(), Minga.Keymap.server()) ::
          Minga.Keymap.Scope.resolve_result()
  def resolve_key(%__MODULE__{} = picker_state, key, keymap_server) do
    Minga.Keymap.Scope.resolve_key(
      @keymap_scope,
      keymap_vim_state(picker_state),
      key,
      keymap_context(picker_state, keymap_server)
    )
  end

  @doc "Returns the single-key commands in the same picker scope and state used by `resolve_key/3`."
  @spec single_key_bindings(t(), Minga.Keymap.server()) :: [{Minga.Keymap.Bindings.key(), atom()}]
  def single_key_bindings(%__MODULE__{} = picker_state, keymap_server) do
    bindings =
      Minga.Keymap.Scope.single_key_bindings(
        @keymap_scope,
        keymap_vim_state(picker_state),
        keymap_context(picker_state, keymap_server)
      )

    case picker_state do
      %{
        source: MingaEditor.UI.Picker.RemoteFileSource,
        picker: %{filtered: [%Item{id: {:retained, _}} | _]}
      } ->
        Enum.reject(bindings, &match?({_, :picker_select}, &1))

      _ ->
        bindings
    end
  end

  @doc "Returns whether `generation` names the picker session a frontend was shown, as sent in its activation generation."
  @spec shown_as?(t(), ActivationOffer.generation()) :: boolean()
  def shown_as?(
        %__MODULE__{
          picker: %Picker{},
          activation_offer: %ActivationOffer{generation: generation}
        },
        generation
      ),
      do: true

  def shown_as?(%__MODULE__{}, _generation), do: false

  @doc "Returns whether a native query edit belongs to this picker and is newer than its acknowledgement."
  @spec current_query_edit?(t(), query_generation(), query_edit_seq()) :: boolean()
  def current_query_edit?(
        %__MODULE__{
          query_generation: generation,
          acknowledged_query_edit_seq: acknowledged_edit_seq
        },
        generation,
        edit_seq
      )
      when edit_seq > acknowledged_edit_seq,
      do: true

  def current_query_edit?(%__MODULE__{}, _generation, _edit_seq), do: false

  @doc "Installs an accepted native query and advances its acknowledgement."
  @spec accept_query_edit(t(), MingaEditor.UI.Picker.t(), query_edit_seq()) :: t()
  def accept_query_edit(
        %__MODULE__{acknowledged_query_edit_seq: acknowledged_edit_seq} = ps,
        picker,
        edit_seq
      )
      when edit_seq > acknowledged_edit_seq do
    %{ps | picker: picker, acknowledged_query_edit_seq: edit_seq}
    |> refresh_activation_offer()
  end

  def accept_query_edit(%__MODULE__{} = ps, _picker, _edit_seq), do: ps

  @doc "Returns true if a picker is currently open."
  @spec open?(t()) :: boolean()
  def open?(%__MODULE__{picker: nil}), do: false
  def open?(%__MODULE__{}), do: true

  @doc "Returns whether this picker is semantically owned by a contribution source."
  @spec owned_by?(t(), callback_source()) :: boolean()
  def owned_by?(%__MODULE__{callback_source: nil}, _source), do: false
  def owned_by?(%__MODULE__{callback_source: source}, source), do: true
  def owned_by?(%__MODULE__{}, _source), do: false

  @doc "Returns a picker state with updated source context."
  @spec put_context(t(), map() | nil) :: t()
  def put_context(%__MODULE__{} = ps, context) do
    %{ps | context: context}
  end

  @doc "Updates the parent that a child picker returns to."
  @spec update_parent(t(), (t() -> t())) :: t()
  def update_parent(%__MODULE__{parent: %__MODULE__{} = parent} = ps, fun),
    do: %{ps | parent: fun.(parent)}

  @doc "Updates the inner `MingaEditor.UI.Picker` instance."
  @spec update_picker(t(), MingaEditor.UI.Picker.t()) :: t()
  def update_picker(%__MODULE__{} = ps, picker) do
    %{ps | picker: picker}
    |> refresh_activation_offer()
  end

  @doc "Replaces the activation offer after a picker result transition."
  @spec refresh_activation_offer(t()) :: t()
  def refresh_activation_offer(
        %__MODULE__{
          picker: picker,
          query_generation: generation,
          activation_offer: offer
        } = ps
      ) do
    %{ps | activation_offer: ActivationOffer.refresh(offer, picker, generation)}
  end

  @doc "Resolves an exact item identity from the current activation offer."
  @spec resolve_item_activation(t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer(), MingaEditor.UI.Picker.Item.t()} | :error
  def resolve_item_activation(%__MODULE__{activation_offer: offer}, generation, activation_id) do
    ActivationOffer.resolve_item(offer, generation, activation_id)
  end

  @doc "Returns the visible prefix for a switched source."
  @spec mode_prefix(t()) :: String.t()
  def mode_prefix(%__MODULE__{source_switch: {:switched, _original_source, prefix}}), do: prefix
  def mode_prefix(%__MODULE__{}), do: ""

  @doc "Retargets an open picker while retaining its session-owned fields."
  @spec retarget(t(), MingaEditor.UI.Picker.t(), source_target(), source_transition()) :: t()
  def retarget(
        %__MODULE__{source: original_source, source_switch: :original} = ps,
        picker,
        target,
        {:switch, prefix}
      )
      when is_atom(original_source) and is_binary(prefix),
      do: put_source(ps, picker, target, {:switched, original_source, prefix})

  def retarget(
        %__MODULE__{source_switch: {:switched, original_source, _old_prefix}} = ps,
        picker,
        target,
        {:switch, prefix}
      )
      when is_binary(prefix),
      do: put_source(ps, picker, target, {:switched, original_source, prefix})

  def retarget(
        %__MODULE__{source_switch: {:switched, original_source, _prefix}} = ps,
        picker,
        {original_source, _callback_source, _layout} = target,
        :restore
      ),
      do: put_source(ps, picker, target, :original)

  @spec put_source(t(), MingaEditor.UI.Picker.t(), source_target(), source_switch()) :: t()
  defp put_source(ps, picker, {source, callback_source, layout}, source_switch) do
    %{
      ps
      | picker: picker,
        source: source,
        callback_source: callback_source,
        layout: layout,
        source_switch: source_switch,
        load_status: :ready,
        fetch_revision: nil,
        fetch_identity: nil
    }
    |> refresh_activation_offer()
  end

  @doc "Retargets an open picker and replaces its immutable source context atomically."
  @spec retarget_with_context(t(), MingaEditor.UI.Picker.t(), source_target(), term()) :: t()
  def retarget_with_context(%__MODULE__{} = ps, picker, target, context) do
    ps
    |> put_source(picker, target, ps.source_switch)
    |> put_context(context)
  end

  @doc """
  Mints a fresh fetch revision and marks the picker as loading.

  Call this when starting an async candidate fetch. The returned `{ps, revision}`
  tuple lets the caller tag the off-path fetch with `revision` so a stale result
  (one whose revision no longer matches the live picker) can be dropped.
  """
  @spec begin_fetch(t(), fetch_identity()) :: {t(), reference()}
  def begin_fetch(%__MODULE__{} = ps, identity \\ nil) do
    revision = make_ref()

    state =
      %{
        ps
        | fetch_revision: revision,
          fetch_identity: identity,
          fetch_selection: :position,
          load_status: :loading
      }
      |> refresh_activation_offer()

    {state, revision}
  end

  @doc """
  Starts a fetch that reloads the same rows, like `begin_fetch/2`, but keeps the item that is selected when the result lands, wherever it moves.
  """
  @spec begin_refresh(t(), fetch_identity()) :: {t(), reference()}
  def begin_refresh(%__MODULE__{} = ps, identity \\ nil) do
    {state, revision} = begin_fetch(ps, identity)
    {%{state | fetch_selection: :item}, revision}
  end

  @doc "Accepts normalized candidates for the current asynchronous fetch."
  @spec complete_fetch(t(), MingaEditor.UI.Picker.t()) :: t()
  def complete_fetch(%__MODULE__{} = ps, picker) do
    %{ps | picker: place_selection(ps, picker), load_status: :ready}
    |> refresh_activation_offer()
  end

  @spec place_selection(t(), MingaEditor.UI.Picker.t()) :: MingaEditor.UI.Picker.t()
  defp place_selection(%__MODULE__{fetch_selection: :item, picker: %Picker{} = previous}, picker),
    do: Picker.select_id(picker, Picker.selected_id(previous))

  defp place_selection(%__MODULE__{}, picker), do: picker

  @doc "Commits a page, replacing only the previous continuation row."
  @spec commit_extension_page(t(), [Item.t()], [Candidate.t()], PublicSource.page()) :: t()
  def commit_extension_page(
        %__MODULE__{extension: %Extension{} = extension} = ps,
        items,
        candidates,
        page
      ) do
    case Extension.accept_page(extension, items, page) do
      {:ok, extension} ->
        picker = install_page(ps, items, candidates)

        updated = %{ps | extension: extension}
        updated |> complete_fetch(picker) |> invalidate_fetch()

      :duplicate ->
        ps |> fail_fetch("Picker source returned duplicate item ids") |> invalidate_fetch()
    end
  end

  @spec install_page(t(), [Item.t()], [Candidate.t()]) :: Picker.t()
  defp install_page(%__MODULE__{fetch_identity: :start, picker: picker}, items, candidates) do
    Picker.put_candidates(picker, items, candidates)
  end

  defp install_page(
         %__MODULE__{fetch_identity: {:continue, _cursor}, picker: picker},
         items,
         candidates
       ) do
    Picker.put_candidates(
      picker,
      replace_continuation(picker.items, items),
      replace_continuation(picker.candidates, candidates)
    )
  end

  @spec replace_continuation([value], [value]) :: [value] when value: var
  defp replace_continuation([_continuation], page), do: page
  defp replace_continuation([item | rest], page), do: [item | replace_continuation(rest, page)]

  @doc "Records the preview request or clears the preview when no item is selected."
  @spec put_extension_preview(t(), Extension.preview()) :: t()
  def put_extension_preview(%__MODULE__{extension: %Extension{} = extension} = ps, preview) do
    %{ps | extension: Extension.put_preview(extension, preview)}
  end

  @doc "Records the async disk file preview state for the selected picker item."
  @spec put_file_preview(t(), file_preview()) :: t()
  def put_file_preview(%__MODULE__{} = ps, preview), do: %{ps | file_preview: preview}

  @doc "Returns a compact revision key for chrome fingerprinting without hashing candidate lists."
  @spec chrome_key(t()) :: tuple()
  def chrome_key(%__MODULE__{} = ps) do
    picker_key =
      case ps.picker do
        %Picker{} = p ->
          {p.title, p.query, p.match_query, p.selected, length(p.filtered), length(p.items),
           p.empty != nil}

        nil ->
          nil
      end

    preview_key =
      case ps.file_preview do
        {:resolved, path, lines} -> {:resolved, path, lines != nil}
        {:pending, ref, path} -> {:pending, ref, path}
        nil -> nil
      end

    ext_preview_key =
      case ps.extension do
        %Extension{preview: {:resolved, id, _}} -> {:resolved, id}
        %Extension{preview: {:pending, ref, id}} -> {:pending, ref, id}
        _other -> nil
      end

    {ps.source, ps.load_status, ps.query_generation, ps.acknowledged_query_edit_seq,
     ps.activation_offer.generation, ps.activation_offer.list_revision,
     ps.activation_offer.content_revision, picker_key, preview_key, ext_preview_key}
  end

  @doc "Records a user-visible failure for the current asynchronous fetch."
  @spec fail_fetch(t(), String.t()) :: t()
  def fail_fetch(%__MODULE__{} = ps, reason) when is_binary(reason) do
    %{ps | load_status: {:error, reason}}
  end

  @doc "Invalidates any prior asynchronous result after a ready-state context-only edit."
  @spec invalidate_fetch(t()) :: t()
  def invalidate_fetch(%__MODULE__{} = ps) do
    %{ps | fetch_revision: nil, fetch_identity: nil}
  end

  @doc "Returns whether `revision` is the picker's current (live) fetch revision."
  @spec current_fetch?(t(), fetch_revision(), fetch_identity()) :: boolean()
  def current_fetch?(
        %__MODULE__{fetch_revision: revision, fetch_identity: identity},
        revision,
        identity
      )
      when is_reference(revision),
      do: true

  def current_fetch?(%__MODULE__{}, _revision, _identity), do: false

  @doc "Returns whether `revision` is current for a source without an additional identity."
  @spec current_fetch?(t(), fetch_revision()) :: boolean()
  def current_fetch?(%__MODULE__{} = ps, revision), do: current_fetch?(ps, revision, nil)
end
