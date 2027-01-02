defmodule MingaEditor.PickerUI do
  @moduledoc """
  Picker orchestration and modal state: open, key handling, close, and refresh.

  This is the live picker state layer used by the command palette, file finder,
  buffer list, LSP actions, and agent pickers. All functions are pure
  `state → state` or `state → {state, action}` transformations; the GenServer
  dispatches any returned action tuple.

  The modal `picker_ui` state these functions produce is read directly by the
  semantic render-model builder (`RenderModel.UI.PickerBuilder`), which emits the
  `gui_picker` command consumed by the GUI and Go TUI frontends. This module no
  longer renders the picker itself; the cell-grid renderer that previously lived
  here was deleted with the rest of the cell paradigm.

  ## Action tuples

  `handle_key/3` may return `{state, {:execute_command, cmd}}` when the user
  confirms a selection that triggers a command (e.g. command palette → `:save`).
  The caller (`Editor`) is responsible for dispatching that action.
  """

  alias Minga.Editing.LineEdit
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Extension.Picker.Source, as: PublicContract
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.ModalOverlay.Prompt, as: PromptPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Picker.Extension, as: ExtensionPicker
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.AgentHistorySource
  alias MingaEditor.UI.Picker.AgentRetainedOutputSource
  alias MingaEditor.UI.Picker.AproposSource
  alias MingaEditor.UI.Picker.CommandHelpSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.AgentModelSource
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FetchEffect
  alias MingaEditor.UI.Picker.FileAttachmentSource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.FilesystemQuery
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.HelpSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.UI.Picker.NoticeSource
  alias MingaEditor.UI.Picker.ProjectSearchSource
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.RecentFileSource
  alias MingaEditor.UI.Picker.SwitcherSource
  alias MingaEditor.UI.Picker.PublicSource
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.UI.Picker.TodoSearchSource
  alias MingaEditor.UI.Picker.WorkspaceSymbolSource

  @typedoc "Internal editor state."
  @type state :: EditorState.t()

  @typedoc "Action the GenServer should dispatch after handle_key/3."
  @type action :: {:execute_command, term()}

  @typedoc "Normalized asynchronous candidate result returned by a picker effect."
  @type fetch_result ::
          {:ok, [Picker.item()], [MingaEditor.UI.Picker.Candidate.t()], Source.fetch_meta()}
          | {:error, String.t()}

  @typep source_target :: PickerState.source_target()
  @typep source_transition :: PickerState.source_transition()

  # Mode-switching prefix map: first character → source module.
  # When a prefix character is typed as the first query char in a switchable
  # source (file picker, recent files), the picker swaps to the mapped source
  # and strips the prefix from the fuzzy query.
  # Git log no longer uses a single-letter switch, so fuzzy search input like
  # "fix" stays in the query instead of changing picker modes.
  @file_mode_prefixes %{
    ">" => MingaEditor.UI.Picker.CommandSource,
    "#" => MingaEditor.UI.Picker.ProjectSearchSource,
    "@" => MingaEditor.UI.Picker.BufferSource
  }

  @mode_prefixes %{
    MingaEditor.UI.Picker.FileSource => @file_mode_prefixes,
    MingaEditor.UI.Picker.RecentFileSource => @file_mode_prefixes
  }

  @doc """
  Opens the picker for the given source module, returning a tagged outcome.

  See `open/3` for context handling and callback lifecycle.
  """
  @spec open_result(state(), module(), map() | nil) ::
          {:ok, state()} | {:error, :modal_busy | :empty, state()}
  def open_result(state, source_module, context \\ nil) do
    with {:ok, admitted, return_prompt} <- admit_picker_open(state, context),
         {:ok, opened} <- open_source(admitted, source_module, context, return_prompt) do
      {:ok, opened}
    else
      {:error, :modal_busy} -> {:error, :modal_busy, state}
      :empty -> {:error, :empty, state}
    end
  end

  @doc """
  Opens the picker for the given source module.

  An optional context map can be passed; it is threaded into the
  `Context` struct passed to `candidates/1` so sources can use it to
  build items. Sources that need the context inside `on_select/2` must
  carry it in the item at candidate-build time, because the picker is
  closed (modal reset to `:none`) before `on_select/2` runs. `Item.meta`
  carries private data alongside a stable item ID.
  """
  @spec open(state(), module(), map() | nil) :: state()
  def open(state, source_module, context \\ nil) do
    case open_result(state, source_module, context) do
      {:ok, opened} -> opened
      {:error, :modal_busy, unchanged} -> unchanged
      {:error, :empty, unchanged} -> MingaEditor.Input.Ordered.picker_failed(unchanged)
    end
  end

  @doc "Opens the extension-owned picker and starts its first result page."
  @spec open_extension(state(), module(), PublicSource.owner(), term()) :: state()
  def open_extension(state, source, owner, args) do
    case ModalWorkflow.admit_open(state, :picker) do
      :ok -> do_open_extension(state, source, owner, args)
      {:error, :modal_busy} -> MingaEditor.Input.Ordered.picker_failed(state)
    end
  end

  @spec do_open_extension(state(), module(), PublicSource.owner(), term()) :: state()
  defp do_open_extension(state, source, owner, args) do
    case PublicSource.presentation(owner, source) do
      {:ok, title, preview?, live_file_preview?} ->
        state = MingaEditor.KeyDispatch.cancel_pending(state)

        origin = if live_file_preview?, do: Source.capture_origin(state)

        extension = ExtensionPicker.new(args, preview?)
        max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
        picker = Picker.new([], title: title, max_visible: max_vis, results: :all)
        picker_state = PickerState.extension_loading(picker, source, owner, extension, origin)

        state
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})
        |> schedule_extension_page(picker_state, :start)

      {:error, message} ->
        state
        |> NoticeWorkflow.publish(message)
        |> MingaEditor.Input.Ordered.picker_failed()
    end
  end

  @spec schedule_extension_page(state(), PickerState.t(), PublicContract.page_request()) ::
          state()
  defp schedule_extension_page(state, %PickerState{extension: extension} = picker_state, page) do
    {loading, revision} = PickerState.begin_fetch(picker_state, page)
    state = update_picker(state, fn _current -> loading end)

    request =
      FetchEffect.request(
        loading.source,
        loading.callback_source,
        {:page, extension.args, page},
        revision
      )

    schedule_fetch(state, request, loading.source, revision)
  end

  @spec open_source(state(), module(), map() | nil, PromptPayload.t() | nil) ::
          {:ok, state()} | :empty
  defp open_source(state, source_module, context, return_prompt) do
    callback_source = Source.source_identity(source_module)

    if Source.async?(source_module, callback_source) do
      {opened, revision} =
        build_loading_picker(state, source_module, context, callback_source, return_prompt)

      {:ok, schedule_current_fetch(opened, source_module, revision)}
    else
      open_sync(state, source_module, context, callback_source, return_prompt)
    end
  end

  @spec open_sync(
          state(),
          module(),
          map() | nil,
          PickerState.callback_source(),
          PromptPayload.t() | nil
        ) :: {:ok, state()} | :empty
  defp open_sync(state, source_module, context, callback_source, return_prompt) do
    ctx = Context.from_editor_state(state, context)
    {items, search_mode} = sync_candidates(source_module, ctx, callback_source)
    notice = opening_notice(source_module, ctx)

    # A source with next steps opens even when empty, so the picker can say what to do; others stay closed.
    if items == [] and is_nil(notice) and not Source.offers_next_steps?(source_module) do
      :empty
    else
      opened =
        state
        |> MingaEditor.KeyDispatch.cancel_pending()
        |> open_with_items(
          source_module,
          {items, search_mode, notice},
          context,
          ctx,
          callback_source,
          return_prompt
        )

      {:ok, opened}
    end
  end

  @spec sync_candidates(module(), Context.t(), PickerState.callback_source()) ::
          {[Picker.item()], Picker.search_mode()}
  defp sync_candidates(AproposSource, ctx, _callback_source), do: AproposSource.prepare(ctx)
  defp sync_candidates(HelpSource, ctx, _callback_source), do: HelpSource.prepare(ctx)

  defp sync_candidates(source_module, ctx, callback_source),
    do: {Source.candidates(source_module, ctx, callback_source), :fuzzy}

  @spec opening_notice(module(), Context.t()) :: String.t() | nil
  defp opening_notice(source, ctx) when source in [CommandHelpSource, AproposSource],
    do: CommandHelpSource.notice(ctx)

  defp opening_notice(_source, _ctx), do: nil

  @spec opening_group_notices(module(), Context.t()) :: [MingaEditor.UI.Picker.GroupNotice.t()]
  defp opening_group_notices(MingaEditor.UI.Picker.AgentBranchTurnSource, ctx),
    do: MingaEditor.UI.Picker.AgentBranchTurnSource.group_notices(ctx)

  defp opening_group_notices(_source, _ctx), do: []

  @spec schedule_current_fetch(state(), module(), reference()) :: state()
  defp schedule_current_fetch(state, source_module, revision) do
    picker_state = picker_state(state)

    request =
      FetchEffect.request(
        source_module,
        picker_state.callback_source,
        Context.from_editor_state(state),
        revision
      )

    schedule_fetch(state, request, source_module, revision)
  end

  @doc "Opens an async picker without starting a fetch, returning a revision only if admitted."
  @spec open_loading(state(), module(), map() | nil) ::
          {:ok, state(), reference()} | {:error, :modal_busy}
  def open_loading(state, source_module, context \\ nil) do
    with {:ok, admitted, return_prompt} <- admit_picker_open(state, context) do
      callback_source = Source.source_identity(source_module)

      {opened, revision} =
        build_loading_picker(admitted, source_module, context, callback_source, return_prompt)

      {:ok, opened, revision}
    end
  end

  @spec build_loading_picker(
          state(),
          module(),
          map() | nil,
          PickerState.callback_source(),
          PromptPayload.t() | nil
        ) :: {state(), reference()}
  defp build_loading_picker(state, source_module, context, callback_source, return_prompt) do
    state = MingaEditor.KeyDispatch.cancel_pending(state)
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    source_context = Context.from_editor_state(state, context)

    picker =
      Picker.new([],
        title: Source.title(source_module, callback_source, fn -> source_context end),
        max_visible: max_vis
      )
      |> filter_initial_query(source_module, context)

    layout = Source.layout(source_module, callback_source)
    # The switcher never previews a file, so selection has no preview origin to restore.
    restore = if source_module == SwitcherSource, do: nil, else: Source.capture_origin(state)

    picker_state =
      PickerState.loading(
        picker,
        source_module,
        callback_source,
        restore,
        state.appearance.theme,
        context,
        layout
      )

    {picker_state, revision} =
      PickerState.begin_fetch(picker_state, fetch_identity(source_module, source_context))

    opened =
      state
      |> clear_whichkey()
      |> ModalWorkflow.open(
        {:picker, PickerPayload.new(picker_state, return_prompt: return_prompt)}
      )

    {opened, revision}
  end

  @spec schedule_fetch(state(), Request.t(), module(), reference()) :: state()
  defp schedule_fetch(%{effect_scheduler: nil} = state, _request, source, revision) do
    fetch_admission_failure(state, source, revision, :scheduler_unavailable)
  end

  defp schedule_fetch(state, request, source, revision) do
    request =
      case request do
        %{
          peer: peer,
          effect: %{context: %{picker_ui: %{context: %{target: %{session: session}}}}}
        }
        when peer != nil and is_pid(session) ->
          Request.for_session(
            request,
            session,
            MingaEditor.Remote.SessionClient.driver(state, session)
          )

        _ ->
          request
      end

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _request_id, _disposition} -> state
      {:error, reason} -> fetch_admission_failure(state, source, revision, reason)
    end
  catch
    :exit, reason -> fetch_admission_failure(state, source, revision, reason)
  end

  @spec fetch_admission_failure(state(), module(), reference(), term()) :: state()
  defp fetch_admission_failure(state, source, revision, reason) do
    message = "Picker fetch not scheduled: #{inspect(reason)}"
    identity = picker_state(state).fetch_identity

    case apply_fetch_result(state, source, revision, identity, {:error, message}) do
      {:ok, next} -> next
      :stale -> DirectorySource.dismiss_if_stale(state)
    end
  end

  @spec picker_state(state()) :: PickerState.t()
  defp picker_state(%{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{} = payload}}}}),
    do: payload.picker_ui

  @doc "Applies a scheduler-owned candidate result when its picker revision is live."
  @spec apply_fetch_result(state(), module(), reference(), fetch_result()) ::
          {:ok, state()} | :stale
  def apply_fetch_result(state, source_module, revision, {:ok, items, candidates, meta}) do
    apply_fetch_result(state, source_module, revision, nil, {:ok, items, candidates, meta})
  end

  def apply_fetch_result(state, source_module, revision, {:error, reason}) do
    apply_fetch_result(state, source_module, revision, nil, {:error, reason})
  end

  @doc "Applies a fetch result guarded by both scheduler revision and source identity."
  @spec apply_fetch_result(state(), module(), reference(), term() | nil, fetch_result()) ::
          {:ok, state()} | :stale
  def apply_fetch_result(
        state,
        source_module,
        revision,
        fetch_identity,
        {:ok, _items, _candidates, meta} = result
      ) do
    case live_fetch(state, source_module, revision, fetch_identity, meta) do
      {:ok, payload} ->
        {:ok, items, candidates, meta} = project_fetch_result(source_module, state, result)
        picker_state = payload.picker_ui

        new_picker_state =
          picker_state
          |> commit_fetch(items, candidates, meta)
          |> refresh_dynamic_title(state)
          |> offer_fallback_when_empty()

        new_state =
          state
          |> MingaEditor.Shell.Traditional.ModalWorkflow.transition(
            {:picker, PickerPayload.put_picker_ui(payload, new_picker_state)}
          )
          |> maybe_request_extension_preview()
          |> apply_fetch_status(meta)
          |> after_fetch(source_module, meta)

        {:ok, new_state}

      :stale ->
        :stale
    end
  end

  def apply_fetch_result(state, source_module, revision, fetch_identity, {:error, reason}) do
    case live_fetch_error(state, source_module, revision, fetch_identity) do
      {:ok, payload} ->
        picker_state = payload.picker_ui

        new_picker_state =
          picker_state
          |> PickerState.fail_fetch(reason)
          |> maybe_invalidate_error_fetch(source_module)

        next =
          state
          |> MingaEditor.Shell.Traditional.ModalWorkflow.transition(
            {:picker, PickerPayload.put_picker_ui(payload, new_picker_state)}
          )
          |> after_fetch(source_module)

        {:ok, next}

      :stale ->
        :stale
    end
  end

  @spec maybe_invalidate_error_fetch(PickerState.t(), module()) :: PickerState.t()
  defp maybe_invalidate_error_fetch(%PickerState{extension: %ExtensionPicker{}} = ps, _source),
    do: PickerState.invalidate_fetch(ps)

  defp maybe_invalidate_error_fetch(ps, AgentHistorySource),
    do: PickerState.invalidate_fetch(ps)

  defp maybe_invalidate_error_fetch(ps, _source), do: ps

  @spec commit_fetch(PickerState.t(), [Item.t()], [Picker.Candidate.t()], Source.fetch_meta()) ::
          PickerState.t()
  defp commit_fetch(
         %PickerState{extension: %ExtensionPicker{}} = ps,
         items,
         candidates,
         %{extension_page: page}
       ) do
    PickerState.commit_extension_page(ps, items, candidates, page)
  end

  defp commit_fetch(ps, items, candidates, %{project_search: result}) do
    ps
    |> PickerState.put_context(Map.put(ps.context || %{}, :project_search, result))
    |> PickerState.complete_fetch(Picker.put_candidates(ps.picker, items, candidates))
  end

  # The switcher's scope, or why its scan failed, belongs to the fetch that read it.
  defp commit_fetch(%PickerState{source: SwitcherSource} = ps, items, candidates, meta) do
    context =
      ps.context
      |> Kernel.||(%{})
      |> Map.drop([:file_scope, :file_scope_error])
      |> Map.merge(Map.take(meta, [:file_scope, :file_scope_error]))

    ps
    |> PickerState.put_context(context)
    |> PickerState.complete_fetch(Picker.put_candidates(ps.picker, items, candidates))
  end

  defp commit_fetch(ps, items, candidates, meta) do
    picker =
      ps.picker
      |> Picker.put_candidates(items, candidates)
      |> maybe_put_group_notices(meta)

    PickerState.complete_fetch(ps, picker)
  end

  @spec maybe_put_group_notices(Picker.t(), Source.fetch_meta()) :: Picker.t()
  defp maybe_put_group_notices(picker, %{group_notices: notices}) when is_list(notices),
    do: Picker.put_group_notices(picker, notices)

  defp maybe_put_group_notices(picker, _meta), do: picker

  @spec project_fetch_result(module(), state(), fetch_result()) :: fetch_result()
  defp project_fetch_result(AgentModelSource, state, result) do
    picker = picker_state(state)

    AgentModelSource.for_publication(
      result,
      MingaEditor.State.Conversations.session(state),
      picker.picker,
      Map.get(picker.context || %{}, :remote_revision)
    )
  end

  defp project_fetch_result(_source, _state, result), do: result

  # A discovery or route status change during this fetch may postdate the rows it read.
  @spec after_fetch(state(), module(), Source.fetch_meta()) :: state()
  defp after_fetch(state, source, meta \\ %{})

  defp after_fetch(state, AgentModelSource, meta),
    do: AgentModelSource.relist_after_fetch(state, meta)

  defp after_fetch(state, _source, _meta), do: state

  @spec live_fetch(state(), module(), reference(), term() | nil, Source.fetch_meta() | nil) ::
          {:ok, PickerPayload.t()} | :stale
  defp live_fetch(
         %{shell_runtime: %{state: %{modal: modal}}} = state,
         source_module,
         revision,
         fetch_identity,
         meta
       ) do
    case modal do
      {:picker, %PickerPayload{picker_ui: %{source: ^source_module} = picker_ui} = payload} ->
        if PickerState.current_fetch?(picker_ui, revision, fetch_identity) and
             current_source_fetch?(state, picker_ui, fetch_identity, meta),
           do: {:ok, payload},
           else: :stale

      _ ->
        :stale
    end
  end

  defp live_fetch(_state, _source_module, _revision, _fetch_identity, _meta), do: :stale

  @spec live_fetch_error(state(), module(), reference(), term() | nil) ::
          {:ok, PickerPayload.t()} | :stale
  defp live_fetch_error(
         %{shell_runtime: %{state: %{modal: modal}}} = state,
         AgentHistorySource,
         revision,
         fetch_identity
       ) do
    case modal do
      {:picker, %PickerPayload{picker_ui: %{source: AgentHistorySource} = picker_ui} = payload} ->
        if PickerState.current_fetch?(picker_ui, revision, fetch_identity) and
             AgentHistorySource.current_error_fetch?(state, picker_ui.context),
           do: {:ok, payload},
           else: :stale

      _ ->
        :stale
    end
  end

  defp live_fetch_error(state, source_module, revision, fetch_identity),
    do: live_fetch(state, source_module, revision, fetch_identity, nil)

  @spec current_source_fetch?(state(), PickerState.t(), term() | nil, Source.fetch_meta() | nil) ::
          boolean()
  defp current_source_fetch?(state, %{source: source}, fetch_identity, meta)
       when source in [FileSource, FileAttachmentSource],
       do: FileSource.current_fetch?(fetch_identity, meta, state.interaction.project_server)

  defp current_source_fetch?(state, %{source: SwitcherSource}, fetch_identity, meta),
    do: SwitcherSource.current_fetch?(fetch_identity, meta, state.interaction.project_server)

  defp current_source_fetch?(
         state,
         %{source: AgentRetainedOutputSource, context: context},
         _identity,
         _meta
       ),
       do: AgentRetainedOutputSource.current_fetch?(state, context)

  defp current_source_fetch?(
         state,
         %{source: AgentHistorySource, context: context},
         _identity,
         _meta
       ),
       do: AgentHistorySource.current_fetch?(state, context)

  defp current_source_fetch?(
         state,
         %{source: DirectorySource, context: context},
         _identity,
         _meta
       ),
       do: DirectorySource.origin_current?(context, state)

  defp current_source_fetch?(_state, _picker, _fetch_identity, _meta), do: true

  defp apply_fetch_status(state, %{status: status}) when is_binary(status) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, status)
  end

  defp apply_fetch_status(state, _meta), do: state

  @spec open_with_items(
          state(),
          module(),
          {[Picker.item()], Picker.search_mode(), String.t() | nil},
          map() | nil,
          Context.t(),
          PickerState.callback_source(),
          PromptPayload.t() | nil
        ) :: state()
  defp open_with_items(
         state,
         source_module,
         {items, search_mode, notice},
         context,
         ctx,
         callback_source,
         return_prompt
       ) do
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)

    picker =
      Picker.new(items,
        title: Source.title(source_module, callback_source, fn -> ctx end),
        max_visible: max_vis,
        results: picker_results(source_module),
        search_mode: search_mode,
        source_notice: notice,
        group_notices: opening_group_notices(source_module, ctx)
      )

    layout = Source.layout(source_module, callback_source)

    picker_state =
      %PickerState{
        picker: picker,
        source: source_module,
        callback_source: callback_source,
        # Notice inspection never previews a file. Restoring its opening cursor would make a stale offer current again.
        restore: if(source_module == NoticeSource, do: nil, else: Source.capture_origin(state)),
        restore_theme: state.appearance.theme,
        context: context,
        layout: layout
      }
      |> PickerState.begin_query_session()
      |> offer_fallback_when_empty()

    state
    |> clear_whichkey()
    |> ModalWorkflow.open(
      {:picker, PickerPayload.new(picker_state, return_prompt: return_prompt)}
    )
  end

  @spec admit_picker_open(state(), map() | nil) ::
          {:ok, state(), PromptPayload.t() | nil} | {:error, :modal_busy}
  defp admit_picker_open(state, context) do
    return_prompt = task_return_prompt(state, context)
    state = release_modal_for_picker(state, return_prompt)

    with :ok <- ModalWorkflow.admit_open(state, :picker) do
      {:ok, state, return_prompt}
    end
  end

  @spec release_modal_for_picker(state(), PromptPayload.t() | nil) :: state()
  defp release_modal_for_picker(state, %PromptPayload{}), do: ModalWorkflow.close(state)

  defp release_modal_for_picker(
         %{session: %{pending_quit: nil}, shell_runtime: %{state: %{modal: {:completion, _}}}} =
           state,
         nil
       ),
       do: ModalWorkflow.dismiss(state)

  defp release_modal_for_picker(state, nil), do: state

  @spec task_return_prompt(state(), map() | nil) :: PromptPayload.t() | nil
  defp task_return_prompt(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:prompt,
                  %{prompt_ui: %{kind: :new_task, context: %{opening: opening}}} = payload}
             }
           }
         },
         %{origin: {:new_task, opening}}
       ),
       do: payload

  defp task_return_prompt(_state, _context), do: nil

  @spec picker_results(module()) :: :bounded | :all
  defp picker_results(MingaEditor.UI.Picker.CommandHelpSource), do: :all
  defp picker_results(_source), do: :bounded

  @spec clear_whichkey(state()) :: state()
  defp clear_whichkey(state),
    do: MingaEditor.Shell.Traditional.WhichKeyWorkflow.dismiss(state)

  @doc """
  Records how many result rows the frontend's picker list shows.

  The report counts only when it names the open picker. A report from a picker that has closed or been replaced is dropped.
  """
  @spec report_fit(state(), non_neg_integer(), pos_integer()) :: state()
  def report_fit(
        %{
          shell_runtime: %{
            state: %{modal: {:picker, %{picker_ui: %PickerState{} = picker_state}}}
          }
        } =
          state,
        generation,
        rows
      )
      when is_integer(rows) and rows > 0 do
    if PickerState.shown_as?(picker_state, generation) do
      EditorState.report_picker_rows(state, rows)
    else
      state
    end
  end

  def report_fit(state, _generation, _rows), do: state

  @doc "Replaces the native picker's complete query when the correlated edit is current."
  @spec replace_query(state(), non_neg_integer(), non_neg_integer(), String.t()) :: state()
  def replace_query(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:picker,
                 %{
                   picker_ui: %PickerState{picker: %Picker{}} = picker_state
                 }}
            }
          }
        } = state,
        generation,
        edit_seq,
        query
      )
      when is_binary(query) do
    # A picker with nothing to filter takes no text, so a late native edit changes nothing.
    if PickerState.current_query_edit?(picker_state, generation, edit_seq) and
         not PickerState.list_keys?(picker_state) do
      replace_current_query(state, picker_state, query, edit_seq)
    else
      state
    end
  end

  def replace_query(state, _generation, _edit_seq, _query), do: state

  @doc "Appends decoded paste text to the current picker query."
  @spec append_query(state(), String.t()) :: state()
  def append_query(state, ""), do: state

  def append_query(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:picker,
                 %{
                   picker_ui:
                     %PickerState{
                       picker: %Picker{} = picker,
                       acknowledged_query_edit_seq: edit_seq
                     } = picker_state
                 }}
            }
          }
        } = state,
        text
      ) do
    # A picker with nothing to filter takes no text, pasted or typed.
    if Picker.list_keys?(picker) do
      state
    else
      query = PickerState.mode_prefix(picker_state) <> picker.query <> text
      replace_current_query(state, picker_state, query, edit_seq + 1)
    end
  end

  def append_query(state, _text), do: state

  @spec replace_current_query(state(), PickerState.t(), String.t(), non_neg_integer()) ::
          state()
  defp replace_current_query(
         state,
         %PickerState{source: DirectorySource, context: %FilesystemContext{} = context} =
           picker_state,
         query,
         edit_seq
       ) do
    if DirectorySource.origin_current?(context, state) do
      update_filesystem_query(state, picker_state, context, query, edit_seq)
    else
      DirectorySource.dismiss_if_stale(state)
    end
  end

  defp replace_current_query(
         state,
         %PickerState{
           source: FileSource,
           context: %{find_file_session: %FindFileSession{} = session}
         } = picker_state,
         query,
         edit_seq
       ) do
    if FilesystemQuery.explicit_path_intent?(query) do
      switch_to_directory_query(
        state,
        picker_state,
        FilesystemQuery.parse(session, query),
        edit_seq
      )
    else
      replace_project_query(state, picker_state, query, edit_seq)
    end
  end

  defp replace_current_query(
         state,
         %PickerState{source: ProjectSearchSource, context: context} = picker_state,
         query,
         edit_seq
       ) do
    query = String.replace_prefix(query, PickerState.mode_prefix(picker_state), "")
    context = context |> Map.put(:project_query, query) |> Map.delete(:project_search)
    picker_state = PickerState.put_context(picker_state, context)

    state =
      if picker_state.picker.match_count > 0,
        do: Source.restore_origin(state, picker_state.restore, notify_shell?: false),
        else: state

    state = %{
      state
      | workspace:
          MingaEditor.Session.State.set_search(
            state.workspace,
            MingaEditor.State.Search.set_project_query(state.workspace.search, query)
          )
    }

    requery_server_filtered(state, picker_state, query, edit_seq)
  end

  defp replace_current_query(
         state,
         %PickerState{source: WorkspaceSymbolSource} = picker_state,
         query,
         edit_seq
       ) do
    requery_server_filtered(state, picker_state, query, edit_seq)
  end

  defp replace_current_query(
         state,
         %PickerState{
           picker: %Picker{} = picker,
           source_switch: {:switched, _original_source, mode_prefix}
         },
         query,
         edit_seq
       ) do
    normalized_query = String.replace_prefix(query, mode_prefix, "")
    install_query_edit(state, picker, normalized_query, edit_seq)
  end

  defp replace_current_query(
         state,
         %PickerState{picker: %Picker{} = picker} = picker_state,
         query,
         edit_seq
       ) do
    case String.next_grapheme(query) do
      {prefix, remaining_query} ->
        case maybe_switch_mode(state, picker_state, prefix) do
          {:switched, new_state} ->
            install_switched_query_edit(new_state, remaining_query, edit_seq)

          :no_switch ->
            install_query_edit(state, picker, query, edit_seq)
        end

      nil ->
        install_query_edit(state, picker, query, edit_seq)
    end
  end

  # Project search and workspace symbols filter their own results.
  # Every edit stops the superseded fetch and starts another tagged with the query.
  # The local match query stays empty so it never hides a row the producer returned.
  @spec requery_server_filtered(state(), PickerState.t(), String.t(), non_neg_integer()) ::
          state()
  defp requery_server_filtered(
         state,
         %PickerState{picker: picker, source: source, callback_source: callback_source} =
           picker_state,
         query,
         edit_seq
       ) do
    state = cancel_current_fetch(state)
    picker = picker |> Picker.replace_items([]) |> Picker.filter_with_match_query(query, "")

    {loading_picker_state, revision} =
      picker_state
      |> PickerState.accept_query_edit(picker, edit_seq)
      |> PickerState.begin_fetch(query)

    loading_state = update_picker(state, fn _current -> loading_picker_state end)
    context = Context.from_editor_state(loading_state)
    request = FetchEffect.request(source, callback_source, context, revision)
    schedule_fetch(loading_state, request, source, revision)
  end

  @spec replace_project_query(state(), PickerState.t(), String.t(), non_neg_integer()) :: state()
  defp replace_project_query(state, %PickerState{picker: picker} = picker_state, query, edit_seq) do
    case String.next_grapheme(query) do
      {prefix, remaining_query} ->
        case maybe_switch_mode(state, picker_state, prefix) do
          {:switched, new_state} ->
            install_switched_query_edit(new_state, remaining_query, edit_seq)

          :no_switch ->
            install_query_edit(state, picker, query, edit_seq)
        end

      nil ->
        install_query_edit(state, picker, query, edit_seq)
    end
  end

  @spec update_filesystem_query(
          state(),
          PickerState.t(),
          FilesystemContext.t(),
          String.t(),
          non_neg_integer()
        ) :: state()
  defp update_filesystem_query(state, picker_state, context, query, edit_seq) do
    session = context.query.session

    if FindFileSession.project_backed?(session) and
         not FilesystemQuery.explicit_path_intent?(query) do
      restore_project_query(state, picker_state, session, query, edit_seq)
    else
      next_query = filesystem_query(session, query)

      if listing_reusable?(picker_state, next_query) do
        reuse_directory_listing(state, picker_state, next_query, edit_seq)
      else
        switch_to_directory_query(state, picker_state, next_query, edit_seq)
      end
    end
  end

  @spec filesystem_query(FindFileSession.t(), String.t()) :: FilesystemQuery.t()
  defp filesystem_query(%FindFileSession{project_root: nil} = session, ""),
    do: FilesystemQuery.initial(session)

  defp filesystem_query(%FindFileSession{} = session, query),
    do: FilesystemQuery.parse(session, query)

  @spec reuse_directory_listing(
          state(),
          PickerState.t(),
          FilesystemQuery.t(),
          non_neg_integer()
        ) :: state()
  defp reuse_directory_listing(
         state,
         %PickerState{picker: picker} = picker_state,
         next_query,
         edit_seq
       ) do
    rebound = rebind_directory_listing(picker, next_query)
    next_context = FilesystemContext.new(next_query)

    update_picker(state, fn _current ->
      picker_state
      |> PickerState.put_context(next_context)
      |> PickerState.accept_query_edit(rebound, edit_seq)
      |> PickerState.invalidate_fetch()
      |> offer_fallback_when_empty()
    end)
  end

  @spec listing_reusable?(PickerState.t(), FilesystemQuery.t()) :: boolean()
  defp listing_reusable?(
         %PickerState{load_status: :ready, context: %FilesystemContext{query: current}},
         next_query
       ) do
    not String.starts_with?(FilesystemQuery.filter_text(next_query), ".") and
      FilesystemQuery.same_directory?(current, next_query)
  end

  defp listing_reusable?(%PickerState{}, _next_query), do: false

  @spec rebind_directory_listing(Picker.t(), FilesystemQuery.t()) :: Picker.t()
  defp rebind_directory_listing(picker, query) do
    picker
    |> Picker.replace_items(DirectorySource.rebind(picker.items, query))
    |> Picker.filter_with_match_query(query.text, FilesystemQuery.filter_text(query))
  end

  @spec switch_to_directory_query(
          state(),
          PickerState.t(),
          FilesystemQuery.t(),
          non_neg_integer()
        ) :: state()
  defp switch_to_directory_query(state, picker_state, query, edit_seq) do
    state = cancel_current_fetch(state)
    callback_source = Source.source_identity(DirectorySource)
    target = {DirectorySource, callback_source, Source.layout(DirectorySource, callback_source)}
    picker = empty_query_picker(state, DirectorySource, callback_source, query)
    context = FilesystemContext.new(query)

    loading =
      picker_state
      |> PickerState.retarget_with_context(picker, target, context)
      |> PickerState.accept_query_edit(picker, edit_seq)
      |> PickerState.begin_fetch(query.identity)

    {loading_picker_state, revision} = loading
    loading_state = update_picker(state, fn _current -> loading_picker_state end)

    request =
      FetchEffect.request(
        DirectorySource,
        callback_source,
        Context.from_editor_state(loading_state),
        revision
      )

    schedule_fetch(loading_state, request, DirectorySource, revision)
  end

  @spec restore_project_query(
          state(),
          PickerState.t(),
          FindFileSession.t(),
          String.t(),
          non_neg_integer()
        ) :: state()
  defp restore_project_query(state, picker_state, session, query, edit_seq) do
    state = cancel_current_fetch(state)
    callback_source = Source.source_identity(FileSource)
    target = {FileSource, callback_source, Source.layout(FileSource, callback_source)}
    picker = empty_query_picker(state, FileSource, callback_source, query)
    context = FindFileSession.project_context(session)

    {loading_picker_state, revision} =
      picker_state
      |> PickerState.retarget_with_context(picker, target, context)
      |> PickerState.accept_query_edit(picker, edit_seq)
      |> PickerState.begin_fetch()

    loading_state = update_picker(state, fn _current -> loading_picker_state end)

    request =
      FetchEffect.request(
        FileSource,
        callback_source,
        Context.from_editor_state(loading_state),
        revision
      )

    schedule_fetch(loading_state, request, FileSource, revision)
  end

  @spec empty_query_picker(
          state(),
          module(),
          PickerState.callback_source(),
          String.t() | FilesystemQuery.t()
        ) ::
          Picker.t()
  defp empty_query_picker(state, source, callback_source, query) do
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    title = Source.title(source, callback_source, fn -> Context.from_editor_state(state) end)

    picker = Picker.new([], title: title, max_visible: max_vis)
    filter_empty_picker(picker, query)
  end

  @spec filter_empty_picker(Picker.t(), String.t() | FilesystemQuery.t()) :: Picker.t()
  defp filter_empty_picker(picker, %FilesystemQuery{} = query) do
    Picker.filter_with_match_query(picker, query.text, FilesystemQuery.filter_text(query))
  end

  defp filter_empty_picker(picker, query) when is_binary(query), do: Picker.filter(picker, query)

  @spec install_switched_query_edit(state(), String.t(), non_neg_integer()) :: state()
  defp install_switched_query_edit(state, "", edit_seq),
    do: acknowledge_query_edit(state, edit_seq)

  defp install_switched_query_edit(
         %{
           shell_runtime: %{
             state: %{
               modal: {:picker, %{picker_ui: %PickerState{source: ProjectSearchSource} = ps}}
             }
           }
         } = state,
         query,
         edit_seq
       ) do
    replace_current_query(state, ps, PickerState.mode_prefix(ps) <> query, edit_seq)
  end

  defp install_switched_query_edit(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %PickerState{picker: %Picker{} = picker}}}}
           }
         } = state,
         query,
         edit_seq
       ) do
    install_query_edit(state, picker, query, edit_seq)
  end

  @spec install_query_edit(state(), Picker.t(), String.t(), non_neg_integer()) :: state()
  defp install_query_edit(state, picker, query, edit_seq) do
    filtered = Picker.filter(picker, query)

    state =
      update_picker(state, fn ps ->
        PickerState.accept_query_edit(ps, picker_fallback(ps, filtered), edit_seq)
      end)

    maybe_preview_selection(state)
  end

  @spec acknowledge_query_edit(state(), non_neg_integer()) :: state()
  defp acknowledge_query_edit(state, edit_seq) do
    update_picker(state, fn picker_state ->
      PickerState.accept_query_edit(picker_state, picker_state.picker, edit_seq)
    end)
  end

  @doc """
  Handles a key event while the picker is open.

  The key resolves through the `:picker` keymap scope (`Minga.Keymap.Scope.Picker`) first; a bound key runs its picker command. Any other key edits the query: printable keys insert, backspace and `⌃H` delete, `⌃W` deletes a word and `⌃U` clears the query. While the act menu is open, the same commands move through and run its actions, and typing does nothing.

  Returns either `state` or `{state, action}` when the caller must dispatch
  a command (e.g. command-palette selection).
  """
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          state() | {state(), action()}
  def handle_key(
        %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: picker_state}}}}} =
          state,
        codepoint,
        mods
      ) do
    result =
      case PickerState.resolve_key(
             picker_state,
             {codepoint, mods},
             state.interaction.keymap_server
           ) do
        {:command, command} -> run_command(state, picker_state, command)
        _unbound -> unbound_key(state, picker_state, codepoint, mods)
      end

    case result do
      %EditorState{} = updated ->
        MingaEditor.Agent.ProjectMove.resume_pending_confirm(updated, notify_if_blocked?: false)

      other ->
        other
    end
  end

  def handle_key(state, _cp, _mods), do: state

  # A picker with nothing to filter takes no text, so a key it does not bind does nothing.
  @spec unbound_key(state(), PickerState.t(), non_neg_integer(), non_neg_integer()) ::
          state() | {state(), action()}
  defp unbound_key(state, picker_state, codepoint, mods) do
    if PickerState.list_keys?(picker_state),
      do: state,
      else: edit_query(state, picker_state, codepoint, mods)
  end

  @doc "Returns the keymap context for the open picker: `⌃V` is bound only when its source shows the selection in the focused window."
  @spec picker_keymap_context(state(), PickerState.t()) :: keyword()
  def picker_keymap_context(state, %PickerState{} = picker_state),
    do: PickerState.keymap_context(picker_state, state.interaction.keymap_server)

  # ── Picker commands ─────────────────────────────────────────────────────────

  @typedoc "A command bound in the `:picker` keymap scope."
  @type picker_command ::
          :picker_next
          | :picker_prev
          | :picker_select
          | :picker_cancel
          | :picker_complete
          | :picker_page_down
          | :picker_page_up
          | :picker_act_menu
          | :picker_open_split
          | :picker_quickfix
          | :picker_toggle_pin

  @spec run_command(state(), PickerState.t(), picker_command() | atom()) ::
          state() | {state(), action()}

  defp run_command(state, %PickerState{}, :picker_cancel), do: cancel(state)

  defp run_command(
         state,
         %PickerState{picker: picker, source: source, callback_source: callback_source},
         :picker_select
       ) do
    case Picker.selected_item(picker) do
      nil ->
        state |> restore_picker_origin() |> close() |> MingaEditor.Input.Ordered.picker_failed()

      item ->
        select_item(state, item, source, callback_source)
    end
  end

  defp run_command(state, %PickerState{picker: picker}, :picker_next),
    do: move_selection(state, Picker.move_down(picker))

  defp run_command(state, %PickerState{picker: picker}, :picker_prev),
    do: move_selection(state, Picker.move_up(picker))

  defp run_command(state, %PickerState{picker: picker}, :picker_page_down),
    do: move_selection(state, Picker.page_down(picker, page_rows(state)))

  defp run_command(state, %PickerState{picker: picker}, :picker_page_up),
    do: move_selection(state, Picker.page_up(picker, page_rows(state)))

  # Empty states and derived rows are actions, not suggestions to complete.
  defp run_command(
         state,
         %PickerState{picker: %Picker{match_count: 0}},
         :picker_complete
       ),
       do: state

  defp run_command(state, %PickerState{picker: %Picker{}, source: source} = ps, :picker_complete) do
    if Source.completes?(source),
      do: complete_selected_item(state),
      else: complete_selected_query(state, ps)
  end

  defp run_command(state, %PickerState{activation_offer: offer} = ps, :picker_act_menu) do
    case selected_offer(ps) do
      {id, _, _} -> open_act_menu(state, offer.generation, id)
      nil -> state
    end
  end

  defp run_command(state, %PickerState{} = ps, :picker_quickfix),
    do: send_matches_to_quickfix(state, ps)

  defp run_command(
         state,
         %PickerState{picker: picker, source: source, callback_source: callback_source},
         :picker_open_split
       ) do
    case Picker.selected_item(picker) do
      nil ->
        state

      %Item{id: {:next_step, _step}} = item ->
        select_item(state, item, source, callback_source)

      item ->
        open_in_split(state, item, source, callback_source)
    end
  end

  # `⌃T` pins or unpins the highlighted file and keeps the picker open, so the row shows its new place at once.
  defp run_command(state, %PickerState{picker: picker, source: source}, :picker_toggle_pin) do
    with %Item{} = item <- Picker.selected_item(picker),
         path when is_binary(path) <- Source.pin_path(source, item) do
      state |> MingaEditor.PinWorkflow.toggle(path) |> refresh_items()
    else
      _no_file_row -> state
    end
  end

  # A user override may bind a picker key to a command this scope does not run.
  defp run_command(state, %PickerState{}, _command), do: state

  @spec selected_offer(PickerState.t()) :: {pos_integer(), non_neg_integer(), Item.t()} | nil
  defp selected_offer(%PickerState{picker: picker, activation_offer: offer}) do
    Enum.find(ActivationOffer.offered_items(offer), fn {_id, index, _item} ->
      index == picker.selected
    end)
  end

  @spec send_matches_to_quickfix(state(), PickerState.t()) :: state()
  defp send_matches_to_quickfix(state, %PickerState{load_status: :ready} = ps) do
    with {id, _index, %Item{} = item} <- selected_offer(ps),
         {kind, _, _} = batch when kind in [:project_files, :directory_files, :locations] <-
           match_offer(ps, item),
         source =
           {ps.activation_offer.generation, id, ps.acknowledged_query_edit_seq, item, batch},
         {:pending, next, effect} <- act_on_item(state, source, {:matches, :quickfix}),
         :ok <- MatchEffect.start(next, effect) do
      next
    else
      {:error, :picker_action_unavailable} ->
        NoticeWorkflow.publish_failure(state, "Could not send the matches to Quickfix")

      {:error, :choice_not_found} ->
        stale_activation(state)

      _unavailable ->
        NoticeWorkflow.publish(state, "No file locations to send to Quickfix")
    end
  end

  defp send_matches_to_quickfix(state, %PickerState{load_status: :loading}),
    do:
      NoticeWorkflow.publish(
        state,
        "Wait for the current matches before sending them to Quickfix"
      )

  defp send_matches_to_quickfix(state, %PickerState{}), do: state

  # A page is the rows the frontend reported it shows, never a count derived here.
  @spec page_rows(state()) :: pos_integer()
  defp page_rows(state), do: EditorState.picker_page_rows(state)

  @spec move_selection(state(), Picker.t()) :: state()
  defp move_selection(state, new_picker) do
    state
    |> update_picker(&PickerState.update_picker(&1, new_picker))
    |> maybe_preview_selection()
  end

  # Opens the item in a vertical split.
  # The picker closes and the window splits.
  # The source then shows the item in the focused window, and the other window keeps what it showed.
  # A selection the source keeps open or rejects behaves as it does on Enter.
  @spec open_in_split(state(), Picker.item(), module(), PickerState.callback_source()) ::
          state() | {state(), action()}
  defp open_in_split(state, item, DirectorySource, callback_source) do
    context = picker_state(state).context

    if DirectorySource.origin_current?(context, state) do
      do_open_in_split(state, item, DirectorySource, callback_source, context)
    else
      reject_stale_origin(state)
    end
  end

  defp open_in_split(state, item, source, callback_source) do
    context = selection_context(state, source)
    do_open_in_split(state, item, source, callback_source, context)
  end

  @spec do_open_in_split(
          state(),
          Picker.item(),
          module(),
          PickerState.callback_source(),
          term()
        ) :: state() | {state(), action()}
  defp do_open_in_split(state, item, DirectorySource, callback_source, context) do
    case DirectorySource.selection_disposition(item, context) do
      :accept ->
        split_state =
          state
          |> restore_picker_origin()
          |> close()
          |> Source.split_vertical_focused()

        case DirectorySource.open_split(item, split_state, context) do
          {:ok, opened} -> opened
          {:error, preserved, _message} -> preserved
        end

      _stay_open_or_reject ->
        select_single_item(state, item, DirectorySource, callback_source)
    end
  end

  defp do_open_in_split(state, item, source, callback_source, context) do
    case Source.selection_disposition(source, item, context, callback_source) do
      :accept ->
        state
        |> restore_picker_origin()
        |> close()
        |> Source.split_vertical_focused()
        |> then(&Source.on_open_split(source, item, &1, callback_source))

      _stay_open_or_reject ->
        select_single_item(state, item, source, callback_source)
    end
  end

  # ── Query editing ───────────────────────────────────────────────────────────

  @spec edit_query(state(), PickerState.t(), non_neg_integer(), non_neg_integer()) :: state()
  defp edit_query(state, %PickerState{} = picker_state, cp, _mods) when cp in [8, 127],
    do: delete_backward(state, picker_state)

  defp edit_query(state, %PickerState{} = picker_state, codepoint, 0)
       when codepoint >= 32 and codepoint <= 0x10FFFF do
    case printable_char(codepoint) do
      nil -> state
      char -> type_printable_char(state, picker_state, char)
    end
  end

  defp edit_query(state, %PickerState{} = picker_state, codepoint, mods) do
    case LineEdit.edit_for_key({codepoint, mods}) do
      :delete_backward ->
        delete_backward(state, picker_state)

      edit when edit in [:delete_word_backward, :delete_to_start] ->
        line_edit(state, picker_state, edit)

      # The query has no cursor of its own, so ⌃A and ⌃E have nothing to move.
      _no_query_edit ->
        state
    end
  end

  @spec printable_char(non_neg_integer()) :: String.t() | nil
  defp printable_char(codepoint) do
    <<codepoint::utf8>>
  rescue
    ArgumentError -> nil
  end

  # Backspace returns to the original source when it empties a switched picker.
  # Sources whose query drives a fetch take the edit through replace_current_query.
  @spec delete_backward(state(), PickerState.t()) :: state()
  defp delete_backward(
         state,
         %PickerState{
           source: ProjectSearchSource,
           source_switch: {:switched, _, _},
           picker: %Picker{query: query}
         } = ps
       ) do
    if String.length(query) <= 1 do
      switch_back_to_original(state)
    else
      next_query = PickerState.mode_prefix(ps) <> String.slice(query, 0, String.length(query) - 1)
      replace_current_query(state, ps, next_query, ps.acknowledged_query_edit_seq + 1)
    end
  end

  defp delete_backward(
         state,
         %PickerState{
           picker: %Picker{} = picker,
           source: source,
           acknowledged_query_edit_seq: edit_seq
         } = picker_state
       )
       when source in [DirectorySource, WorkspaceSymbolSource, ProjectSearchSource] do
    next_query = String.slice(picker.query, 0, max(String.length(picker.query) - 1, 0))
    replace_current_query(state, picker_state, next_query, edit_seq + 1)
  end

  defp delete_backward(state, %PickerState{picker: %Picker{} = picker} = picker_state) do
    case {Picker.backspace(picker), picker_state.source_switch} do
      {%Picker{query: ""}, {:switched, _original_source, _prefix}} ->
        switch_back_to_original(state)

      {%Picker{} = new_picker, _source_switch} ->
        state =
          update_picker(state, &PickerState.update_picker(&1, picker_fallback(&1, new_picker)))

        maybe_preview_selection(state)
    end
  end

  defp delete_backward(state, %PickerState{}), do: state

  # ⌃W and ⌃U edit the query after any mode prefix, so a switched source stays switched.
  @spec line_edit(state(), PickerState.t(), LineEdit.edit()) :: state()
  defp line_edit(
         state,
         %PickerState{picker: %Picker{query: query}, acknowledged_query_edit_seq: edit_seq} =
           picker_state,
         edit
       ) do
    {next_query, _cursor} = LineEdit.apply(edit, query, String.length(query))

    case next_query do
      ^query ->
        state

      _changed ->
        query = PickerState.mode_prefix(picker_state) <> next_query
        replace_current_query(state, picker_state, query, edit_seq + 1)
    end
  end

  defp line_edit(state, %PickerState{}, _edit), do: state

  @doc "Activates an item resolved by `MingaEditor.Target` in the same editor snapshot."
  @spec activate_item(state(), non_neg_integer(), Item.t()) :: state() | {state(), action()}
  def activate_item(state, index, %Item{} = item) do
    select_resolved_item(state, picker_state(state), index, item)
  end

  @spec select_resolved_item(state(), PickerState.t(), non_neg_integer(), Item.t()) ::
          state() | {state(), action()}
  defp select_resolved_item(state, picker_state, index, item) do
    selected_picker = Picker.select_index(picker_state.picker, index)
    state = install_picker(state, PickerState.update_picker(picker_state, selected_picker))
    select_item(state, item, picker_state.source, picker_state.callback_source)
  end

  @type act_source ::
          {non_neg_integer(), pos_integer(), non_neg_integer(), Item.t(),
           MatchEffect.offer() | nil}

  @type menu_action :: :default | {:source, term()} | {:matches, MatchEffect.action()}
  @type action_result ::
          {:ok, state()} | {:pending, state(), MatchEffect.t()} | {:error, :choice_not_found}

  @doc "Opens on the exact item offered by this picker, including an item under the pointer."
  @spec open_act_menu(state(), non_neg_integer(), pos_integer()) :: state()
  def open_act_menu(
        %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state,
        generation,
        id
      ) do
    case PickerState.resolve_item_activation(ps, generation, id) do
      {:ok, _index, %Item{id: {:next_step, _step}}} ->
        state

      {:ok, _index, %Item{} = item} ->
        if PickerState.item_has_act_menu?(ps, item) do
          {lead, choices} = menu_choices(ps, item)
          batch = PickerState.match_offer(ps, item)
          source = {generation, id, ps.acknowledged_query_edit_seq, item, batch}

          menu =
            ActMenu.new(
              item.label,
              :neutral,
              nil,
              {:picker, source},
              lead,
              choices ++ match_choices(batch)
            )

          ActMenuWorkflow.replace(state, menu)
        else
          state
        end

      :error ->
        stale_activation(state)
    end
  end

  def open_act_menu(state, _generation, _id), do: state

  @doc "Runs an action only on the still-current item and query captured by the menu."
  @spec act_on_item(state(), act_source(), menu_action()) :: action_result()
  def act_on_item(state, source, action) do
    case live_menu_source(state, source) do
      {:ok, ps, index, item} -> perform_menu_action(state, ps, index, item, source, action)
      :stale -> {:error, :choice_not_found}
    end
  end

  @spec live_menu_source(state(), act_source()) ::
          {:ok, PickerState.t(), non_neg_integer(), Item.t()} | :stale
  defp live_menu_source(state, {generation, id, query_edit_seq, item, batch}) do
    target = %MingaEditor.Target{
      surface: :picker,
      intent: :resolve,
      generation: generation,
      item_id: <<id::32>>
    }

    with {:ok, {:picker_item, index, ^item}} <- MingaEditor.Target.resolve(state, target),
         %PickerState{acknowledged_query_edit_seq: ^query_edit_seq} = ps <- picker_state(state),
         :ok <- live_match_query(ps, batch) do
      {:ok, ps, index, item}
    else
      _stale -> :stale
    end
  end

  @spec live_match_query(PickerState.t(), MatchEffect.offer() | nil) :: :ok | :stale
  defp live_match_query(_ps, nil), do: :ok

  defp live_match_query(
         %PickerState{picker: %Picker{query: query, match_query: matched_query}},
         {_, %Picker{query: query, match_query: matched_query}, _count}
       ),
       do: :ok

  defp live_match_query(_ps, _offer), do: :stale

  @spec perform_menu_action(
          state(),
          PickerState.t(),
          non_neg_integer(),
          Item.t(),
          act_source(),
          menu_action()
        ) :: action_result()
  defp perform_menu_action(state, ps, index, item, _source, :default) do
    case select_resolved_item(state, ps, index, item) do
      {next, {:execute_command, command}} -> {:ok, MingaEditor.dispatch_command(next, command)}
      next -> {:ok, next}
    end
  end

  defp perform_menu_action(state, ps, _index, item, _source, {:source, action}) do
    actions = current_item_actions(ps, item)

    case Enum.find(actions, fn {_label, id} -> id == action end) do
      nil -> {:error, :choice_not_found}
      _current -> {:ok, run_source_action(state, ps, action, item)}
    end
  end

  defp perform_menu_action(
         state,
         %PickerState{load_status: load_status},
         _index,
         item,
         {_, _, _, _, {kind, _, _count}} = source,
         {:matches, action}
       )
       when action != :quickfix or load_status == :ready do
    case current_match_context(state, item, kind) do
      :ok -> {:pending, state, MatchEffect.new(source, action)}
      :stale -> {:error, :choice_not_found}
    end
  end

  defp perform_menu_action(_state, _ps, _index, _item, _source, {:matches, _action}),
    do: {:error, :choice_not_found}

  @doc "Applies a background match result only to the live picker session that requested it."
  @spec finish_match_action(
          state(),
          act_source(),
          MatchEffect.action(),
          MatchEffect.result(),
          MingaEditor.Effect.Outcome.t()
        ) ::
          ResultListWorkflow.applied() | {:pending_open, state()} | :stale
  def finish_match_action(state, source, action, value, outcome) do
    if current_match_offer?(state, source) do
      apply_match_action(state |> restore_picker_origin() |> close(), action, value, outcome)
    else
      :stale
    end
  end

  @doc "Tests whether the exact picker offer can still receive a terminal outcome."
  @spec current_match_offer?(state(), act_source()) :: boolean()
  def current_match_offer?(state, {_, _, _, item, {kind, _, _count}} = source) do
    case live_menu_source(state, source) do
      {:ok, _, _, ^item} -> current_match_context(state, item, kind) == :ok
      _stale -> false
    end
  end

  @spec apply_match_action(
          state(),
          MatchEffect.action(),
          MatchEffect.result(),
          MingaEditor.Effect.Outcome.t()
        ) ::
          ResultListWorkflow.applied() | {:pending_open, state()}
  defp apply_match_action(state, :export, {:result_list, list, content}, _outcome),
    do: ResultListWorkflow.export(state, list, content)

  defp apply_match_action(state, :quickfix, {:result_list, list, nil}, _outcome),
    do: {ResultListWorkflow.send_to_quickfix(state, list), :ok}

  defp apply_match_action(state, :open, {:result_list, list, nil}, outcome),
    do: {:pending_open, ResultListWorkflow.open_all(state, list, outcome)}

  defp apply_match_action(state, :close_buffers, {:close_buffers, items}, _outcome),
    do: BufferSource.close_matches(items, state)

  @spec match_offer(PickerState.t(), Item.t()) :: MatchEffect.offer() | nil
  defp match_offer(ps, item), do: PickerState.match_offer(ps, item)

  @spec match_choices(MatchEffect.offer() | nil) :: [ActMenu.choice()]
  defp match_choices(nil), do: []

  defp match_choices({:buffers, _picker, count}) do
    [
      {"Matches", "X", "Close #{count} matching buffers", "", "", true,
       {:picker, {:matches, :close_buffers}}}
    ]
  end

  defp match_choices({kind, _picker, count}) do
    [
      {"Matches", "A", "Open all #{count} matches", "", "", false, {:picker, {:matches, :open}}},
      {"Matches", "E", "Export #{count} to a buffer", "", "", false,
       {:picker, {:matches, :export}}}
    ] ++ quickfix_choice(kind)
  end

  @spec quickfix_choice(MatchEffect.kind()) :: [ActMenu.choice()]
  defp quickfix_choice(kind) when kind in [:project_files, :directory_files] do
    [
      {"Matches", "Q", "Send matches to Quickfix", "", "", false,
       {:picker, {:matches, :quickfix}}}
    ]
  end

  defp quickfix_choice(_kind), do: []

  @spec current_match_context(state(), Item.t(), MatchEffect.kind()) :: :ok | :stale
  defp current_match_context(
         state,
         %Item{id: %ProjectFileCandidate{} = candidate},
         :project_files
       ) do
    if FileSource.current_candidate?(candidate, state.interaction.project_server),
      do: :ok,
      else: :stale
  end

  defp current_match_context(
         state,
         %Item{id: %FilesystemCandidate{} = candidate},
         :directory_files
       ) do
    %PickerState{context: %FilesystemContext{} = context} = picker_state(state)

    if DirectorySource.origin_current?(context, state) and
         DirectorySource.current_candidate?(candidate, context),
       do: :ok,
       else: :stale
  end

  defp current_match_context(_state, _item, _kind), do: :ok

  @spec menu_choices(PickerState.t(), Item.t()) :: {[ActMenu.choice()], [ActMenu.choice()]}
  defp menu_choices(ps, item) do
    case current_item_actions(ps, item) do
      [] -> {[], []}
      actions -> project_source_actions(actions)
    end
  end

  @spec project_source_actions([Source.action_entry()]) ::
          {[ActMenu.choice()], [ActMenu.choice()]}
  defp project_source_actions(actions) do
    {lead, rest} =
      case Enum.split_while(actions, fn {_label, id} -> destructive_picker_action?(id) end) do
        {prefix, [{label, id} | suffix]} ->
          {[{"This item", "↩", label, "↩", "", false, {:picker, {:source, id}}}],
           prefix ++ suffix}

        {destructive, []} ->
          {[], destructive}
      end

    choices =
      rest
      |> Enum.with_index(?a)
      |> Enum.map(fn {{label, id}, cp} ->
        key = if cp <= ?z, do: <<cp>>, else: ""

        {"This item", key, label, "", "", destructive_picker_action?(id),
         {:picker, {:source, id}}}
      end)

    {lead, choices}
  end

  @spec destructive_picker_action?(term()) :: boolean()
  defp destructive_picker_action?(id), do: id in [:delete, :discard, :remove, :kill, :uninstall]

  @spec stale_activation(state()) :: state()
  defp stale_activation(state) do
    state
    |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      "Picker choice changed; select it again"
    )
    |> EditorState.reset_frontend_render_state()
  end

  @spec run_source_action(state(), PickerState.t(), term(), Item.t()) :: state()
  defp run_source_action(
         state,
         %PickerState{source: DirectorySource, callback_source: owner},
         :open,
         item
       ) do
    select_single_item(state, item, DirectorySource, owner)
  end

  defp run_source_action(
         state,
         %PickerState{source: AgentRetainedOutputSource, callback_source: owner},
         :copy,
         item
       ) do
    select_single_item(state, item, AgentRetainedOutputSource, owner)
  end

  defp run_source_action(
         state,
         %PickerState{
           source: source,
           callback_source: owner,
           extension: %ExtensionPicker{args: args}
         },
         action,
         %Item{meta: %{extension_item: public_item}}
       ) do
    PublicSource.on_action(owner, source, close(state), action, public_item, args)
  end

  defp run_source_action(state, %PickerState{extension: %ExtensionPicker{}}, _action, _item),
    do: state

  defp run_source_action(
         state,
         %PickerState{source: source, callback_source: owner},
         action,
         item
       ) do
    case Source.action_disposition(source, action, item, owner) do
      :stay_open ->
        Source.on_action(source, action, item, state, owner)

      :refresh ->
        state
        |> then(&Source.on_action(source, action, item, &1, owner))
        |> refresh_items()
        |> maybe_preview_selection()

      :close ->
        next = state |> restore_picker_origin() |> close()
        Source.on_action(source, action, item, next, owner)
    end
  end

  @spec type_printable_char(EditorState.t(), PickerState.t(), String.t()) :: EditorState.t()
  defp type_printable_char(
         state,
         %PickerState{
           picker: picker,
           source: source,
           acknowledged_query_edit_seq: edit_seq
         } = picker_state,
         char
       )
       when source in [DirectorySource, FileSource, WorkspaceSymbolSource, ProjectSearchSource] do
    query = PickerState.mode_prefix(picker_state) <> picker.query <> char
    replace_current_query(state, picker_state, query, edit_seq + 1)
  end

  defp type_printable_char(state, %PickerState{picker: picker} = picker_state, char) do
    case maybe_switch_mode(state, picker_state, char) do
      {:switched, new_state} ->
        new_state

      :no_switch ->
        new_picker = Picker.type_char(picker, char)

        state =
          update_picker(state, &PickerState.update_picker(&1, picker_fallback(&1, new_picker)))

        maybe_preview_selection(state)
    end
  end

  @spec offer_fallback_when_empty(PickerState.t()) :: PickerState.t()
  defp offer_fallback_when_empty(%PickerState{picker: picker} = state) do
    case picker_fallback(state, picker) do
      ^picker -> state
      updated -> PickerState.update_picker(state, updated)
    end
  end

  @spec picker_fallback(PickerState.t(), Picker.t()) :: Picker.t()
  defp picker_fallback(
         %PickerState{extension: %ExtensionPicker{args: args, page: :done}, load_status: :ready} =
           state,
         %Picker{query: query, filtered: []} = picker
       )
       when query != "" do
    item = PublicSource.fallback(state.callback_source, state.source, query, args)
    Picker.offer_fallback(picker, item)
  end

  defp picker_fallback(
         %PickerState{extension: nil, load_status: :ready, source: source} = state,
         %Picker{filtered: []} = picker
       )
       when is_atom(source) and not is_nil(source) do
    request = %{query: picker.query, total: length(picker.items), context: state.context}

    case Source.empty(source, request, state.callback_source) do
      nil -> picker
      empty -> Picker.offer_empty(picker, empty)
    end
  end

  defp picker_fallback(_state, picker), do: picker

  @spec select_item(
          EditorState.t(),
          Picker.item(),
          module(),
          PickerState.callback_source()
        ) :: EditorState.t() | {EditorState.t(), {:execute_command, atom()}}
  defp select_item(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
           }
         } = state,
         item,
         _source,
         _callback_source
       ),
       do: select_extension_item(state, item)

  defp select_item(state, item, source, callback_source),
    do: select_single_item(state, item, source, callback_source)

  @doc "Loads a continuation page or activates the selected extension item."
  @spec select_extension_item(state(), Item.t()) :: state()
  def select_extension_item(state, %Item{id: {:extension_more, _ref} = id}) do
    case picker_state(state) do
      %PickerState{load_status: :loading} ->
        state

      %PickerState{extension: %ExtensionPicker{page: {:more, cursor}}, picker: picker} = ps ->
        case Enum.find_index(picker.filtered, &(&1.id == id)) do
          nil ->
            state

          index ->
            ps = PickerState.update_picker(ps, Picker.select_index(picker, index))
            schedule_extension_page(state, ps, {:continue, cursor})
        end

      %PickerState{} ->
        state
    end
  end

  def select_extension_item(state, %Item{meta: %{extension_item: item}}) do
    %PickerState{source: source, callback_source: owner, extension: %ExtensionPicker{args: args}} =
      picker_state(state)

    PublicSource.on_select(owner, source, close(state), item, args)
  end

  @spec current_item_actions(PickerState.t(), Item.t()) :: [Source.action_entry()]
  defp current_item_actions(ps, item), do: PickerState.item_actions(ps, item)

  @spec complete_selected_item(EditorState.t()) :: EditorState.t()
  defp complete_selected_item(state) do
    %PickerState{
      picker: picker,
      source: source,
      callback_source: callback_source,
      context: context
    } = picker_state(state)

    if source == DirectorySource and not DirectorySource.origin_current?(context, state) do
      reject_stale_origin(state)
    else
      do_complete_selected_item(state, picker, source, callback_source, context)
    end
  end

  @spec do_complete_selected_item(
          EditorState.t(),
          Picker.t(),
          module(),
          PickerState.callback_source(),
          term()
        ) :: EditorState.t()
  defp do_complete_selected_item(state, picker, source, callback_source, context) do
    case Picker.selected_item(picker) do
      nil ->
        state

      item ->
        case Source.complete(source, item, context, callback_source) do
          {:ok, next_context} -> stay_open_selection(state, source, next_context)
          {:error, message} -> NoticeWorkflow.publish(state, message)
        end
    end
  end

  @spec complete_selected_query(state(), PickerState.t()) :: state()
  defp complete_selected_query(state, %PickerState{picker: picker, source: source}) do
    case Picker.selected_item(picker) do
      nil ->
        state

      item ->
        completed = Picker.complete(picker, completion_text(item, source), item)

        update_picker(state, &PickerState.complete_query(&1, completed))
    end
  end

  @spec completion_text(Item.t(), module()) :: String.t()
  defp completion_text(%Item{id: %ProjectFileCandidate{path: path}}, source)
       when source in [FileSource, RecentFileSource, SwitcherSource],
       do: path

  defp completion_text(item, _source), do: Candidate.label_text(item)

  @spec select_single_item(
          EditorState.t(),
          Picker.item(),
          module(),
          PickerState.callback_source()
        ) :: EditorState.t() | {EditorState.t(), {:execute_command, atom()}}
  defp select_single_item(state, item, DirectorySource, callback_source) do
    context = picker_state(state).context

    if DirectorySource.origin_current?(context, state) do
      do_select_single_item(state, item, DirectorySource, callback_source, context)
    else
      reject_stale_origin(state)
    end
  end

  defp select_single_item(state, item, source, callback_source) do
    context = selection_context(state, source)
    do_select_single_item(state, item, source, callback_source, context)
  end

  @spec do_select_single_item(
          EditorState.t(),
          Picker.item(),
          module(),
          PickerState.callback_source(),
          term()
        ) :: EditorState.t() | {EditorState.t(), {:execute_command, atom()}}
  defp do_select_single_item(state, %Item{disabled: true}, _source, _callback_source, _context),
    do: MingaEditor.Input.Ordered.picker_failed(state)

  defp do_select_single_item(state, item, source, callback_source, context) do
    case Source.selection_disposition(source, item, context, callback_source) do
      :accept ->
        if Picker.Source.keep_open_on_select?(source, callback_source) do
          new_state = Source.on_select(source, item, state, callback_source)
          refresh_items(new_state)
        else
          run_select_and_close(state, item, source, callback_source)
        end

      {:stay_open, next_context} ->
        stay_open_selection(state, source, next_context)

      {:reject, message} ->
        state
        |> MingaEditor.Input.Ordered.picker_failed()
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(message)
    end
  end

  @spec reject_stale_origin(state()) :: state()
  defp reject_stale_origin(state) do
    state
    |> close()
    |> MingaEditor.Input.Ordered.picker_failed()
    |> NoticeWorkflow.publish("Conversation is no longer available")
  end

  @spec selection_context(state(), module()) :: term()
  defp selection_context(state, source)
       when source in [FileSource, FileAttachmentSource, RecentFileSource, SwitcherSource],
       do: state.interaction.project_server

  defp selection_context(state, _source), do: picker_state(state).context

  @spec stay_open_selection(EditorState.t(), module(), term()) :: EditorState.t()
  defp stay_open_selection(
         state,
         DirectorySource,
         %FilesystemContext{query: query} = next_context
       ) do
    picker_state = picker_state(state)

    if listing_reusable?(picker_state, query) do
      update_picker(state, fn _current ->
        picker_state
        |> PickerState.put_context(next_context)
        |> PickerState.update_picker(rebind_directory_listing(picker_state.picker, query))
        |> PickerState.invalidate_fetch()
      end)
    else
      switch_to_directory_query(
        state,
        picker_state,
        query,
        picker_state.acknowledged_query_edit_seq
      )
    end
  end

  defp stay_open_selection(state, AgentRetainedOutputSource, %Item{} = item),
    do: AgentRetainedOutputSource.on_select(item, state)

  defp stay_open_selection(state, AgentHistorySource, %Item{} = item),
    do: AgentHistorySource.on_select(item, state)

  defp stay_open_selection(state, _source, {:nested, child_source, child_context})
       when is_atom(child_source),
       do: open_nested(state, child_source, child_context)

  defp stay_open_selection(state, AgentModelSource, {:check_shared_route, route_id, short_name}) do
    MingaAgent.ModelDiscovery.check_shared_route(route_id)
    NoticeWorkflow.publish(state, "Checking #{short_name}…")
  end

  defp stay_open_selection(
         state,
         AgentModelSource,
         {:check_route, target, route_id, short_name}
       ) do
    MingaEditor.Agent.ConnectionAction.schedule(
      state,
      target,
      {:check_route, route_id, short_name}
    )
  end

  defp stay_open_selection(state, _source, _context) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Picker source cannot keep this selection open"
    )
  end

  @doc "Reads another retained range without replacing the committed page until it succeeds."
  @spec reload_retained_output(state(), map()) :: state()
  def reload_retained_output(state, context),
    do: reload_in_place(state, AgentRetainedOutputSource, context)

  @doc "Reads an earlier retained history page without replacing the committed page until it succeeds."
  @spec reload_history_page(state(), map()) :: state()
  def reload_history_page(state, context),
    do: reload_in_place(state, AgentHistorySource, context)

  @spec reload_in_place(state(), module(), map()) :: state()
  defp reload_in_place(state, source_module, context) do
    state = cancel_current_fetch(state)
    picker_state = picker_state(state)
    picker = picker_state.picker |> Picker.filter("") |> Picker.select_index(0)

    {loading, revision} =
      picker_state
      |> PickerState.update_picker(picker)
      |> PickerState.put_context(context)
      |> PickerState.begin_fetch()

    state
    |> update_picker(fn _current -> loading end)
    |> schedule_current_fetch(source_module, revision)
  end

  @spec run_select_and_close(
          EditorState.t(),
          Picker.item(),
          module(),
          PickerState.callback_source()
        ) :: EditorState.t() | {EditorState.t(), {:execute_command, atom()}}
  defp run_select_and_close(
         state,
         %Item{id: {:next_step, _step}} = item,
         DirectorySource,
         callback_source
       ) do
    new_state = state |> restore_picker_origin() |> close()
    Source.on_select(DirectorySource, item, new_state, callback_source)
  end

  defp run_select_and_close(state, item, DirectorySource, _callback_source) do
    case DirectorySource.open(item, state) do
      {:ok, new_state} ->
        close(new_state)

      {:error, new_state, message} ->
        new_state
        |> MingaEditor.Input.Ordered.picker_failed()
        |> update_picker(&PickerState.fail_fetch(&1, message))
    end
  end

  defp run_select_and_close(state, item, source, callback_source) do
    new_state = state |> restore_picker_origin() |> close()
    new_state = Source.on_select(source, item, new_state, callback_source)

    case Map.get(new_state, :pending_command) do
      nil ->
        new_state

      cmd ->
        record_command_execution(source, cmd)
        {Map.delete(new_state, :pending_command), {:execute_command, cmd}}
    end
  end

  @spec record_command_execution(module(), term()) :: :ok
  defp record_command_execution(MingaEditor.UI.Picker.CommandSource, command_name)
       when is_atom(command_name) do
    Minga.Project.record_command(command_name)
  catch
    :exit, _ -> :ok
  end

  defp record_command_execution(_source, _command_name), do: :ok

  @spec cancel_current_fetch(state()) :: state()
  defp cancel_current_fetch(
         %{
           effect_scheduler: scheduler,
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %{source: source} = picker_ui}}}
           }
         } = state
       )
       when is_atom(source) do
    _result = EffectScheduler.cancel_resource(scheduler, {:picker_fetch, source})
    maybe_cancel_todo_search(scheduler, picker_ui)
    state
  end

  defp cancel_current_fetch(state), do: state

  @spec maybe_cancel_todo_search(pid() | nil, PickerState.t()) :: :ok
  defp maybe_cancel_todo_search(scheduler, %{
         source: TodoSearchSource,
         context: %{todo_root: %Minga.Project.Root{} = root}
       }) do
    _result = EffectScheduler.cancel_resource(scheduler, {:todo_search, root})
    :ok
  end

  defp maybe_cancel_todo_search(scheduler, %{source: TodoSearchSource}) do
    case active_todo_root() do
      %Minga.Project.Root{} = root ->
        _result = EffectScheduler.cancel_resource(scheduler, {:todo_search, root})
        :ok

      nil ->
        :ok
    end
  end

  defp maybe_cancel_todo_search(_scheduler, _picker_ui), do: :ok

  @spec active_todo_root() :: Minga.Project.Root.t() | nil
  defp active_todo_root do
    case Minga.Project.snapshot() do
      %Minga.Project.WorkspaceSnapshot{root: %Minga.Project.Root{} = root} -> root
      _snapshot -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec cancel_current_preview(state()) :: state()
  defp cancel_current_preview(
         %{
           effect_scheduler: scheduler,
           shell_runtime: %{
             state: %{
               modal:
                 {:picker,
                  %{
                    picker_ui: %{
                      source: source,
                      extension: %ExtensionPicker{preview: {:pending, _, _}}
                    }
                  }}
             }
           }
         } = state
       ) do
    _result = EffectScheduler.cancel_resource(scheduler, {:picker_preview, source})
    state
  end

  defp cancel_current_preview(
         %{
           effect_scheduler: scheduler,
           shell_runtime: %{
             state: %{
               modal:
                 {:picker,
                  %{
                    picker_ui: %{
                      source: source,
                      file_preview: {:pending, _, _}
                    }
                  }}
             }
           }
         } = state
       ) do
    _result = EffectScheduler.cancel_resource(scheduler, {:picker_preview, source})
    state
  end

  defp cancel_current_preview(state), do: state

  @doc "Cancels the open picker, restoring its origin rather than accepting a preview."
  @spec cancel(state()) :: state()
  def cancel(state) do
    case picker_state(state) do
      %PickerState{extension: %ExtensionPicker{}} ->
        close(state)

      %PickerState{parent: %PickerState{}} ->
        return_to_parent(state)

      %PickerState{source: source, callback_source: owner} ->
        state
        |> restore_picker_origin()
        |> then(&Source.on_cancel(source, &1, owner))
        |> close()
        |> MingaEditor.Agent.ProjectMove.resume_pending_confirm(notify_if_blocked?: false)
    end
  end

  # A child picker replaces its parent in the same modal; the parent keeps its rows, query, and
  # selection. A parent whose fetch was in flight fetches again when the child returns to it; a
  # settled parent runs its source's after-fetch hook, which lists rows again only for a change that
  # arrived while the child was open.
  @spec open_nested(state(), module(), map() | nil) :: state()
  defp open_nested(state, source, context) do
    state = state |> cancel_current_preview() |> cancel_current_fetch()
    callback_source = Source.source_identity(source)
    target = {source, callback_source, Source.layout(source, callback_source)}
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    source_context = Context.from_editor_state(state, context)
    title = Source.title(source, callback_source, fn -> source_context end)

    if Source.async?(source, callback_source) do
      picker = Picker.new([], title: title, max_visible: max_vis)
      state = update_picker(state, &PickerState.nest(&1, picker, target, context))
      nested_context = Context.from_editor_state(state)

      {loading, revision} =
        state |> picker_state() |> PickerState.begin_fetch(fetch_identity(source, nested_context))

      state
      |> update_picker(fn _child -> loading end)
      |> schedule_current_fetch(source, revision)
    else
      items = Source.candidates(source, source_context, callback_source)

      picker = Picker.new(items, title: title, max_visible: max_vis)
      update_picker(state, &PickerState.nest(&1, picker, target, context))
    end
  end

  @spec return_to_parent(state()) :: state()
  defp return_to_parent(state) do
    state = state |> cancel_current_preview() |> cancel_current_fetch()
    parent = state |> picker_state() |> PickerState.return_to_parent()
    state = update_picker(state, fn _child -> parent end)

    case parent do
      %PickerState{load_status: :loading, source: source, callback_source: callback_source} ->
        refresh_async_items(state, source, callback_source)

      %PickerState{source: source} ->
        after_fetch(state, source)
    end
  end

  @doc "Tears down an open picker, its live preview, async fetch, and origin before preemption."
  @spec teardown_for_preemption(state()) :: state()
  def teardown_for_preemption(
        %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %PickerState{}}}}}} = state
      ) do
    state = state |> cancel_current_preview() |> cancel_current_fetch()

    state =
      case picker_state(state) do
        %PickerState{extension: %ExtensionPicker{}, restore: origin} ->
          Source.restore_origin(state, origin, notify_shell?: false)

        %PickerState{} = current ->
          root = root_picker(current)

          state
          |> Source.restore_origin(root.restore)
          |> then(&Source.on_cancel(current.source, &1, current.callback_source))
          |> cancel_parent_picker_source(current, root)
      end

    %{state | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :open)}
  end

  def teardown_for_preemption(state), do: state

  @spec root_picker(PickerState.t()) :: PickerState.t()
  defp root_picker(%PickerState{parent: %PickerState{} = parent}), do: root_picker(parent)
  defp root_picker(%PickerState{} = picker), do: picker

  @spec cancel_parent_picker_source(state(), PickerState.t(), PickerState.t()) :: state()
  defp cancel_parent_picker_source(state, current, root) when current == root, do: state

  defp cancel_parent_picker_source(state, _current, %PickerState{
         source: source,
         callback_source: owner
       }),
       do: Source.on_cancel(source, state, owner)

  @doc "Closes the picker and resets picker-related state."
  @spec close(state()) :: state()
  def close(state) do
    state
    |> restore_live_origin()
    |> cancel_current_preview()
    |> cancel_current_fetch()
    |> dismiss()
  end

  @doc "Removes a live picker owned by a finalized contribution source."
  @spec remove_source(state(), PickerState.callback_source()) :: state()
  def remove_source(
        %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %PickerState{} = picker}}}}} =
          state,
        source
      ) do
    if PickerState.owned_by?(picker, source) do
      state |> restore_live_origin() |> dismiss()
    else
      state
    end
  end

  def remove_source(state, _source), do: state

  @spec dismiss(state()) :: state()
  defp dismiss(state) do
    state = %{
      state
      | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :open)
    }

    case state.shell_runtime.state.modal do
      {:picker, %PickerPayload{return_prompt: %MingaEditor.State.ModalOverlay.Prompt{} = prompt}} ->
        state
        |> ModalWorkflow.close()
        |> ModalWorkflow.open({:prompt, prompt})

      _other ->
        MingaEditor.Shell.Traditional.ModalWorkflow.dismiss(state)
    end
  end

  @doc """
  Refreshes the picker items from the source while preserving the query
  and selection. A synchronous source keeps the selection position; an
  asynchronous source keeps the selected item when its result lands. Used by
  keep-open pickers (e.g., tool manager) and live sources to update item status.
  """
  @spec refresh_items(state()) :: state()
  def refresh_items(
        %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %{picker: nil}}}}}} = state
      ),
      do: state

  def refresh_items(
        %{
          shell_runtime: %{
            state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
          }
        } = state
      ),
      do: state

  def refresh_items(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:picker,
                 %{
                   picker_ui: %{
                     picker: picker,
                     source: source,
                     callback_source: callback_source
                   }
                 }}
            }
          }
        } = state
      ) do
    if Source.async?(source, callback_source) do
      refresh_async_items(state, source, callback_source)
    else
      refresh_sync_items(state, picker, source, callback_source)
    end
  end

  def refresh_items(state), do: state

  @spec refresh_sync_items(state(), Picker.t(), module(), PickerState.callback_source()) ::
          state()
  defp refresh_sync_items(state, picker, source, callback_source) do
    ctx = Context.from_editor_state(state)
    title = Source.title(source, callback_source, fn -> ctx end)

    refreshed =
      picker
      |> Picker.replace_items(Source.candidates(source, ctx, callback_source))
      |> Picker.retitle(title)

    updated =
      state
      |> picker_state()
      |> PickerState.update_picker(refreshed)
      |> offer_fallback_when_empty()

    if updated.picker.items == [] and updated.picker.empty == nil do
      close(state)
    else
      update_picker(state, fn _current -> updated end)
    end
  end

  @doc "Refreshes the open picker only when its active source matches `source_module`."
  @spec refresh_source(state(), module()) :: state()
  def refresh_source(
        %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %{source: source}}}}}} = state,
        source
      ),
      do: refresh_items(state)

  def refresh_source(state, _source), do: state

  @spec refresh_dynamic_title(PickerState.t(), state()) :: PickerState.t()
  defp refresh_dynamic_title(
         %PickerState{picker: %Picker{} = picker, source: source, callback_source: cb} = ps,
         state
       ) do
    if Source.dynamic_title?(source) do
      title = Source.title(source, cb, fn -> Context.from_editor_state(state) end)
      PickerState.update_picker(ps, Picker.retitle(picker, title))
    else
      ps
    end
  end

  defp refresh_dynamic_title(ps, _state), do: ps

  @spec refresh_async_items(state(), module(), PickerState.callback_source()) :: state()
  defp refresh_async_items(state, source, callback_source) do
    state = cancel_current_fetch(state)
    current = picker_state(state)
    context = Context.from_editor_state(state)
    {loading, revision} = PickerState.begin_refresh(current, fetch_identity(source, context))
    loading_state = update_picker(state, fn _current -> loading end)
    request = FetchEffect.request(source, callback_source, context, revision)
    schedule_fetch(loading_state, request, source, revision)
  end

  @doc """
  Applies `fun` to the current PickerState inside the modal and writes back
  via MingaEditor.Shell.Traditional.ModalWorkflow.transition, keeping the modal sum type and consistency
  check in sync.

  Public so that `Input.Picker` (mouse handler) can update scroll position
  without going through the full key-handling path.
  """
  @spec update_picker(state(), (PickerState.t() -> PickerState.t())) :: state()
  def update_picker(state, fun) do
    state
    |> install_picker(fun.(picker_state(state)))
    |> maybe_request_extension_preview()
  end

  @spec install_picker(state(), PickerState.t()) :: state()
  defp install_picker(state, new_pui) do
    {:picker, payload} = state.shell_runtime.state.modal

    MingaEditor.Shell.Traditional.ModalWorkflow.transition(
      state,
      {:picker, PickerPayload.put_picker_ui(payload, new_pui)}
    )
  end

  # ── Mode switching ──────────────────────────────────────────────────────────

  # Check whether the first character in an empty query retargets the picker.
  @spec maybe_switch_mode(state(), PickerState.t(), String.t()) ::
          {:switched, state()} | :no_switch
  defp maybe_switch_mode(
         state,
         %PickerState{picker: %Picker{query: ""}, source: source},
         char
       ) do
    case @mode_prefixes do
      %{^source => %{^char => target_source}} ->
        {:switched, switch_to_source(state, target_source, char)}

      _prefixes ->
        :no_switch
    end
  end

  defp maybe_switch_mode(_state, %PickerState{}, _char), do: :no_switch

  @spec switch_to_source(state(), module(), String.t()) :: state()
  defp switch_to_source(state, new_source, prefix) do
    current = picker_state(state)
    switch_source(state, current, new_source, {:switch, prefix})
  end

  @spec switch_back_to_original(state()) :: state()
  defp switch_back_to_original(state) do
    %PickerState{source_switch: {:switched, original_source, _prefix}} =
      current =
      picker_state(state)

    switch_source(state, current, original_source, :restore)
  end

  @spec switch_source(state(), PickerState.t(), module(), source_transition()) :: state()
  defp switch_source(state, current, source, transition) do
    callback_source = Source.source_identity(source)
    target = {source, callback_source, Source.layout(source, callback_source)}

    if Source.async?(source, callback_source) do
      switch_async_source(state, current, target, transition)
    else
      switch_sync_source(state, current, target, transition)
    end
  end

  @spec switch_async_source(state(), PickerState.t(), source_target(), source_transition()) ::
          state()
  defp switch_async_source(
         state,
         current,
         {source, callback_source, _layout} = target,
         transition
       ) do
    state = cancel_current_fetch(state)
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    title = Source.title(source, callback_source, fn -> Context.from_editor_state(state) end)
    picker = Picker.new([], title: title, max_visible: max_vis)
    switched = PickerState.retarget(current, picker, target, transition)

    {switched, identity} =
      if source == ProjectSearchSource do
        context = Map.merge(switched.context || %{}, ProjectSearchSource.query_context(state, ""))
        {PickerState.put_context(switched, Map.delete(context, :project_search)), ""}
      else
        {switched, nil}
      end

    {loading, revision} = PickerState.begin_fetch(switched, identity)
    loading_state = update_picker(state, fn _current -> loading end)

    request =
      FetchEffect.request(
        source,
        callback_source,
        Context.from_editor_state(loading_state),
        revision
      )

    schedule_fetch(loading_state, request, source, revision)
  end

  @spec switch_sync_source(state(), PickerState.t(), source_target(), source_transition()) ::
          state()
  defp switch_sync_source(state, current, {source, callback_source, _layout} = target, transition) do
    state = cancel_current_fetch(state)
    ctx = Context.from_editor_state(state)
    items = Source.candidates(source, ctx, callback_source)
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    title = Source.title(source, callback_source, fn -> ctx end)
    picker = Picker.new(items, title: title, max_visible: max_vis)
    switched = PickerState.retarget(current, picker, target, transition)

    update_picker(state, fn _current -> switched end)
  end

  # ── Private helpers ──────────────────────────────────────────────────────────

  # Restores the buffer that was active when the picker opened before promoting a preview.
  # Preview leaves the tab bar unchanged, so the outgoing tab must be snapshotted from
  # the original buffer, not the preview buffer currently shown in the window.
  @spec restore_picker_origin(state()) :: state()
  defp restore_picker_origin(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
           }
         } = state
       ),
       do: restore_live_origin(state)

  defp restore_picker_origin(
         %{shell_runtime: %{state: %{modal: {:picker, %{return_prompt: prompt}}}}} = state
       )
       when prompt != nil, do: state

  defp restore_picker_origin(
         %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: picker_ui}}}}} = state
       ) do
    Source.restore_origin(state, picker_ui.restore)
  end

  defp restore_picker_origin(state), do: state

  @spec restore_live_origin(state()) :: state()
  defp restore_live_origin(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:picker,
                  %{picker_ui: %PickerState{extension: %ExtensionPicker{}, restore: origin}}}
             }
           }
         } = state
       ),
       do: Source.restore_origin(state, origin, notify_shell?: false)

  defp restore_live_origin(state), do: state

  @spec maybe_request_extension_preview(state()) :: state()
  defp maybe_request_extension_preview(
         %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state
       ) do
    case ps do
      %PickerState{extension: %ExtensionPicker{preview?: true}, picker: picker} ->
        request_extension_preview(state, ps, Picker.selected_item(picker))

      _picker ->
        state
    end
  end

  @spec request_extension_preview(state(), PickerState.t(), Item.t() | nil) :: state()
  defp request_extension_preview(state, ps, %Item{meta: %{extension_item: item}}) do
    id = item.id

    case ps.extension.preview do
      {:pending, _revision, ^id} ->
        state

      {:resolved, ^id, _result} ->
        state

      _previous ->
        revision = make_ref()

        request =
          FetchEffect.request(
            ps.source,
            ps.callback_source,
            {:preview, item, ps.extension.args},
            revision
          )

        state =
          install_picker(state, PickerState.put_extension_preview(ps, {:pending, revision, id}))

        case submit_preview(state.effect_scheduler, request) do
          :ok ->
            state

          {:error, reason} ->
            message = "Picker preview not scheduled: #{inspect(reason)}"

            install_picker(
              restore_live_origin(state),
              PickerState.put_extension_preview(ps, {:resolved, id, {:error, message}})
            )
        end
    end
  end

  defp request_extension_preview(state, %PickerState{extension: %{preview: nil}}, _no_item),
    do: state

  defp request_extension_preview(state, ps, _no_item) do
    state
    |> cancel_current_preview()
    |> restore_live_origin()
    |> install_picker(PickerState.put_extension_preview(ps, nil))
  end

  @spec submit_preview(pid() | nil, Request.t()) :: :ok | {:error, term()}
  defp submit_preview(nil, _request), do: {:error, :scheduler_unavailable}

  defp submit_preview(scheduler, request) do
    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _id, _disposition} -> :ok
      {:error, _reason} = error -> error
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Installs a preview only while its source, selection, and generation are current."
  @spec apply_preview_result(
          state(),
          module(),
          PickerState.callback_source(),
          reference(),
          term(),
          PublicSource.preview_result()
        ) :: {:ok, state()} | :stale
  def apply_preview_result(
        %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state,
        source,
        owner,
        revision,
        id,
        result
      ) do
    case ps do
      %PickerState{
        source: ^source,
        callback_source: ^owner,
        extension: %ExtensionPicker{preview: {:pending, ^revision, ^id}},
        restore: origin,
        picker: picker
      } ->
        if Picker.selected_id(picker) == {:extension_item, id} do
          state =
            install_picker(state, PickerState.put_extension_preview(ps, {:resolved, id, result}))

          {:ok, preview_file_live(state, origin, result)}
        else
          :stale
        end

      _picker ->
        :stale
    end
  end

  def apply_preview_result(_state, _source, _owner, _revision, _id, _result), do: :stale

  @doc "Installs an async disk file preview only while its source, revision, and selection still match."
  @spec apply_file_preview_result(
          state(),
          module(),
          reference(),
          term(),
          MingaEditor.Extension.Picker.Source.styled_lines() | nil
        ) :: {:ok, state()} | :stale
  def apply_file_preview_result(
        %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state,
        source,
        revision,
        item_id,
        lines
      ) do
    case ps do
      %PickerState{
        source: ^source,
        file_preview: {:pending, ^revision, ^item_id},
        picker: picker
      } ->
        if Picker.selected_id(picker) == item_id do
          {:ok,
           install_picker(state, PickerState.put_file_preview(ps, {:resolved, item_id, lines}))}
        else
          :stale
        end

      _picker ->
        :stale
    end
  end

  def apply_file_preview_result(_state, _source, _revision, _item_id, _lines), do: :stale

  @spec preview_file_live(state(), PickerState.origin() | nil, PublicSource.preview_result()) ::
          state()
  defp preview_file_live(state, %{} = origin, {:file, path, _lines}) do
    if Source.origin_focused?(state, origin) do
      preview_state = %{
        state
        | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :preview)
      }

      case BufferRegistry.open_or_activate_path(preview_state, path, existing_target: :buffer) do
        {:ok, new_state, _pid, _status} -> new_state
        {:error, _reason} -> restore_live_origin(state)
      end
    else
      state
    end
  end

  defp preview_file_live(state, _origin, _result), do: restore_live_origin(state)

  # Live preview: temporarily apply the source's on_select for the highlighted item.
  # Sets buffer_add_context to :preview so add_buffer calls inside on_select update
  # the current tab in-place instead of creating a new tab.
  @spec maybe_preview_selection(state()) :: state()
  defp maybe_preview_selection(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
           }
         } = state
       ),
       do: state

  defp maybe_preview_selection(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:picker,
                  %{
                    picker_ui: %{
                      picker: picker,
                      source: source,
                      callback_source: callback_source
                    }
                  }}
             }
           }
         } = state
       ) do
    # Next-step rows are actions, so moving onto one never runs it.
    if Picker.offering_next_steps?(picker) do
      state
    else
      selected = Picker.selected_item(picker)

      state =
        if Picker.Source.live_preview?(source, callback_source) and selected != nil do
          state = %{
            state
            | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :preview)
          }

          Source.on_select(source, selected, state, callback_source)
        else
          state
        end

      if source != nil and Picker.Source.gui_preview?(source, callback_source) do
        maybe_request_gui_preview(state, selected)
      else
        state
      end
    end
  end

  defp maybe_preview_selection(state), do: state

  @spec maybe_request_gui_preview(state(), Item.t() | nil) :: state()
  defp maybe_request_gui_preview(
         %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state,
         selected
       ),
       do: maybe_request_file_preview(state, ps, selected)

  defp maybe_request_gui_preview(state, _selected), do: state

  @spec maybe_request_file_preview(state(), PickerState.t(), Item.t() | nil) :: state()
  defp maybe_request_file_preview(state, %PickerState{file_preview: nil}, nil), do: state

  defp maybe_request_file_preview(state, ps, nil) do
    state
    |> cancel_current_preview()
    |> install_picker(PickerState.put_file_preview(ps, nil))
  end

  defp maybe_request_file_preview(
         %{effect_scheduler: scheduler} = state,
         ps,
         %Item{id: id}
       )
       when is_pid(scheduler) and
              (is_binary(id) or is_struct(id, MingaEditor.UI.Picker.ProjectFileCandidate)) do
    case ps.file_preview do
      {:pending, _rev, ^id} ->
        state

      {:resolved, ^id, _lines} ->
        state

      _other ->
        revision = make_ref()
        root = MingaEditor.Session.State.project_root(state.workspace)

        request =
          FetchEffect.request(
            ps.source,
            ps.callback_source,
            {:file_preview, id, id, root},
            revision
          )

        state = install_picker(state, PickerState.put_file_preview(ps, {:pending, revision, id}))

        case submit_preview(scheduler, request) do
          :ok -> state
          {:error, _reason} -> install_picker(state, PickerState.put_file_preview(ps, nil))
        end
    end
  end

  defp maybe_request_file_preview(state, _ps, _item), do: state

  @spec initial_query(module(), term()) :: String.t()
  defp initial_query(DirectorySource, %FilesystemContext{query: query}), do: query.text

  # A caller can open a picker already narrowed, for example the file finder at a subdirectory (#4057).
  defp initial_query(_source, %{initial_query: query}) when is_binary(query), do: query
  defp initial_query(_source, _context), do: ""

  @spec filter_initial_query(Picker.t(), module(), term()) :: Picker.t()
  defp filter_initial_query(picker, DirectorySource, %FilesystemContext{query: query}) do
    Picker.filter_with_match_query(picker, query.text, FilesystemQuery.filter_text(query))
  end

  defp filter_initial_query(picker, ProjectSearchSource, %{project_query: query}),
    do: Picker.filter_with_match_query(picker, query, "")

  defp filter_initial_query(picker, source, context) do
    Picker.filter(picker, initial_query(source, context))
  end

  @spec fetch_identity(module(), Context.t()) :: term() | nil
  defp fetch_identity(
         DirectorySource,
         %Context{picker_ui: %{context: %FilesystemContext{query: query}}}
       ),
       do: query.identity

  defp fetch_identity(MingaEditor.UI.Picker.FileAttachmentSource, %Context{} = context),
    do: MingaEditor.UI.Picker.FileAttachmentSource.fetch_identity(context)

  defp fetch_identity(FileSource, %Context{} = context), do: FileSource.fetch_identity(context)

  defp fetch_identity(SwitcherSource, %Context{} = context),
    do: SwitcherSource.fetch_identity(context)

  defp fetch_identity(WorkspaceSymbolSource, %Context{} = context),
    do: WorkspaceSymbolSource.fetch_identity(context)

  defp fetch_identity(ProjectSearchSource, %Context{} = context),
    do: ProjectSearchSource.fetch_identity(context)

  defp fetch_identity(_source, %Context{}), do: nil
end
