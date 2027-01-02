defmodule MingaEditor.Commands.Launchpad do
  @moduledoc """
  Commands and activation semantics for the project home, `*home*` (#4056, #6093), and the window-level New project modal.

  Both frontends funnel here: keys via `MingaEditor.Input.EmptyState` and `MingaEditor.Input.NewProjectModal`, and GUI actions via `GuiActionHandler`, so activation, composer submission, and New project modal behaviour cannot drift between them.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Commands
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.EffectScheduler
  alias MingaAgent.ImageInput
  alias MingaEditor.Effects.HomeImageDrop
  alias MingaEditor.Frontend
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.SessionRestore
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.Windows
  alias MingaEditor.WindowTree

  @type state :: EditorState.t()

  command(:resume_session, "Resume the previous session", requires_buffer: false)
  command(:project_home, "Project home", requires_buffer: false)

  command(:session_start_fresh, "Start fresh instead of the restored session",
    requires_buffer: false
  )

  command(:unsaved_text, "List unsaved text kept after a crash, to recover or discard it",
    requires_buffer: false
  )

  @spec execute(state(), :resume_session | :project_home | :session_start_fresh | :unsaved_text) ::
          state()
  def execute(state, :unsaved_text) do
    MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.UnsavedTextSource, %{
      swap_opts: MingaEditor.State.Session.swap_opts(state.session)
    })
  end

  def execute(state, :resume_session) do
    SessionRestore.restore_session(state)
  end

  # The active tab steps aside with its own snapshot (splits and conversations included); opening it again restores it.
  def execute(state, :project_home), do: MingaEditor.TabWorkflow.leave_to_home(state)

  # Closes every file without unsaved edits, one at a time, after dropping the restored splits.
  # Unsaved files stay open, and Minga's unreviewed changes live in the review, so nothing is lost.
  def execute(state, :session_start_fresh) do
    state = close_splits(state)
    budget = length(BufferRegistry.buffer_inventory(state))
    state = close_clean_files(state, budget)

    unsaved =
      state
      |> BufferRegistry.buffer_inventory()
      |> Enum.count(&(observe_file(&1) == :dirty))

    state
    |> MingaEditor.TabWorkflow.leave_to_home()
    |> kept_notice(unsaved)
  end

  @doc """
  Activates a launchpad item by id.

  No-op when the workspace is not in the empty state or the id is unknown,
  so a stale GUI click echo cannot corrupt state.
  """
  @spec activate(state(), String.t()) :: state()
  def activate(%{workspace: %{launchpad: %Launchpad{} = lp}} = state, item_id) do
    if chat_row_id?(item_id) and item_id not in EmptyStateBuilder.retained_chat_ids(state) do
      state
    else
      lp = Launchpad.put_git_status_available(lp, Launchpad.git_status_available?(state))
      run_activation(state, Launchpad.activation(lp, item_id))
    end
  end

  def activate(state, _item_id), do: state

  @spec chat_row_id?(String.t()) :: boolean()
  defp chat_row_id?("task-" <> id), do: byte_size(id) > 0
  defp chat_row_id?("chat-" <> id), do: byte_size(id) > 0
  defp chat_row_id?(_id), do: false

  @doc "Activates a numbered recent file, project, or chat without constructing a wire item ID."
  @spec activate_number(state(), pos_integer()) :: state()
  def activate_number(%{workspace: %{launchpad: %Launchpad{} = lp}} = state, number) do
    lp = Launchpad.put_git_status_available(lp, Launchpad.git_status_available?(state))
    chat_ids = EmptyStateBuilder.retained_chat_ids(state)
    run_activation(state, Launchpad.numbered_activation_for_chat_ids(lp, number, chat_ids))
  end

  def activate_number(state, _number), do: state

  @doc "Focuses an actionable `*home*` row (if still present) and opens its Act Menu."
  @spec open_act_menu(state(), String.t()) :: state()
  def open_act_menu(%{workspace: %{launchpad: %Launchpad{} = home}} = state, item_id)
      when is_binary(item_id) do
    if ActMenuWorkflow.home_row_actionable?(state, item_id) do
      chat_ids = EmptyStateBuilder.retained_chat_ids(state)
      home = Launchpad.put_git_status_available(home, Launchpad.git_status_available?(state))

      state
      |> put_home(Launchpad.focus(home, item_id, chat_ids))
      |> ActMenuWorkflow.open_target({:home, item_id})
    else
      state
    end
  end

  def open_act_menu(state, _item_id), do: state

  @doc "Refreshes `*home*`'s Recent Projects list in place when a known project is removed."
  @spec refresh_projects(state(), String.t() | nil) :: state()
  def refresh_projects(state, removed_path \\ nil)

  def refresh_projects(
        %{workspace: %{launchpad: %Launchpad{place: :outside} = home}} = state,
        removed_path
      ) do
    chat_ids = EmptyStateBuilder.retained_chat_ids(state)
    home = Launchpad.put_git_status_available(home, Launchpad.git_status_available?(state))

    updated =
      Launchpad.refresh_projects(home, state.interaction.project_server, removed_path, chat_ids)

    put_home(state, updated)
  end

  def refresh_projects(state, _removed_path), do: state

  @doc "Focuses the `*home*` prompt composer."
  @spec focus_composer(state()) :: state()
  def focus_composer(%{workspace: %{launchpad: %Launchpad{} = home}} = state) do
    put_home(state, Launchpad.focus_composer(home))
  end

  def focus_composer(state), do: state

  @doc "Blurs the `*home*` prompt composer back to list navigation."
  @spec blur_composer(state()) :: state()
  def blur_composer(%{workspace: %{launchpad: %Launchpad{} = home}} = state) do
    ids = EmptyStateBuilder.retained_chat_ids(state)
    put_home(state, Launchpad.blur_composer(home, ids))
  end

  def blur_composer(state), do: state

  @doc "Toggles focus between the `*home*` prompt composer and list navigation."
  @spec toggle_composer_focus(state()) :: state()
  def toggle_composer_focus(%{workspace: %{launchpad: %Launchpad{} = home}} = state) do
    ids = EmptyStateBuilder.retained_chat_ids(state)
    put_home(state, Launchpad.toggle_composer_focus(home, ids))
  end

  def toggle_composer_focus(state), do: state

  @doc "Replaces the `*home*` prompt composer draft text."
  @spec change_composer(state(), String.t(), non_neg_integer()) :: state()
  def change_composer(state, text, edit_seq \\ 0)

  def change_composer(%{workspace: %{launchpad: %Launchpad{} = home}} = state, text, edit_seq)
      when is_binary(text) and is_integer(edit_seq) and edit_seq in 0..0xFFFF_FFFF do
    case Launchpad.set_composer_text_checked(home, text, edit_seq) do
      {:ok, updated} ->
        put_home(state, updated)

      {:error, :composer_limit_exceeded} ->
        state
        |> put_home(Launchpad.bump_composer_generation(home))
        |> NoticeWorkflow.publish(Launchpad.composer_limit_notice())
        |> EditorState.reset_frontend_render_state()
    end
  end

  def change_composer(state, _text, _edit_seq), do: state

  @doc "Appends a newline to the `*home*` prompt composer draft text."
  @spec insert_composer_newline(state()) :: state()
  def insert_composer_newline(%{workspace: %{launchpad: %Launchpad{} = home}} = state) do
    case Launchpad.append_composer_text_checked(home, "\n") do
      {:ok, updated} ->
        put_home(state, updated)

      {:error, :composer_limit_exceeded} ->
        NoticeWorkflow.publish(state, Launchpad.composer_limit_notice())
    end
  end

  def insert_composer_newline(state), do: state

  @doc "Records a native file promise before its paths arrive, so Send cannot overtake it."
  @spec reserve_composer_image(state(), non_neg_integer(), non_neg_integer()) :: state()
  def reserve_composer_image(state, offer, drop_id) do
    if EmptyStateBuilder.home_actionable?(state) do
      case Launchpad.reserve_composer_image(state.workspace.launchpad, offer, drop_id) do
        {:ok, pending} ->
          Process.send_after(self(), {:home_image_promise_expired, offer, drop_id}, 30_000)
          put_home(state, pending)

        {:error, reason} ->
          answer_image_drop(state, drop_id, :refused, reason)
      end
    else
      answer_image_drop(state, drop_id, :refused, "The Home draft changed. Drop the files again.")
    end
  end

  @doc "Releases Send if an outstanding native promise is canceled or expires."
  @spec cancel_composer_image(state(), non_neg_integer(), non_neg_integer()) :: state()
  def cancel_composer_image(
        %{workspace: %{launchpad: %Launchpad{} = home}} = state,
        offer,
        drop_id
      ),
      do: put_home(state, Launchpad.cancel_composer_image(home, offer, drop_id))

  def cancel_composer_image(state, _offer, _drop_id), do: state

  @doc "Captures image bytes from a drop onto the currently offered Home composer."
  @spec drop_composer_images(state(), non_neg_integer(), non_neg_integer(), [String.t(), ...]) ::
          state()
  def drop_composer_images(state, offer, drop_id, paths) do
    schedule_composer_image_drop(
      state,
      offer,
      drop_id,
      length(paths),
      HomeImageDrop.request(offer, drop_id, paths),
      :files
    )
  end

  @doc "Captures raw dropped image bytes onto the currently offered Home composer."
  @spec drop_composer_image_data(
          state(),
          non_neg_integer(),
          non_neg_integer(),
          ImageInput.drop_or_paste_payload()
        ) :: state()
  def drop_composer_image_data(
        state,
        offer,
        drop_id,
        %{ref: ref, pending: true} = image_data
      )
      when is_reference(ref) do
    display_name = ImageInput.raw_display_name(image_data)
    provenance = {:data, display_name, image_data.source_label}

    if EmptyStateBuilder.home_actionable?(state) do
      home = state.workspace.launchpad

      case Launchpad.begin_composer_image_drop(home, offer, 1, drop_id) do
        {:ok, pending} ->
          state
          |> put_home(pending)
          |> MingaEditor.State.put_pending_home_drop(ref, {offer, drop_id, provenance})

        {:error, message} when is_binary(message) ->
          notice = home_drop_notice(message, provenance)
          log_home_data_refusal(provenance, notice)

          state
          |> cancel_composer_image(offer, drop_id)
          |> answer_image_drop(drop_id, :refused, notice)
      end
    else
      state |> cancel_composer_image(offer, drop_id) |> refuse_stale_drop(drop_id, provenance)
    end
  end

  def drop_composer_image_data(state, offer, drop_id, image_data) do
    display_name = ImageInput.raw_display_name(image_data)

    provenance = {:data, display_name, image_data.source_label}

    schedule_composer_image_drop(
      state,
      offer,
      drop_id,
      1,
      HomeImageDrop.request_data(offer, drop_id, image_data),
      provenance
    )
  end

  @doc "Settles a pending Home composer raw image drop once off-Editor preparation completes."
  @spec data_prepared(state(), reference(), ImageInput.prepared_payload()) :: state()
  def data_prepared(state, ref, %{result: result}) when is_reference(ref) do
    case MingaEditor.State.take_pending_home_drop(state, ref) do
      {:ok, {offer, drop_id, provenance}, next_state} ->
        home_result =
          case result do
            {:ok, image} -> {:ok, [image]}
            {:error, reason} -> {:error, {:refusal, reason}}
          end

        composer_images_read(next_state, offer, drop_id, home_result, provenance)

      :none ->
        state
    end
  end

  @spec schedule_composer_image_drop(
          state(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          MingaEditor.Effect.Request.t(),
          HomeImageDrop.provenance()
        ) :: state()
  defp schedule_composer_image_drop(state, offer, drop_id, count, request, provenance) do
    if EmptyStateBuilder.home_actionable?(state) do
      home = state.workspace.launchpad

      with {:ok, pending} <-
             Launchpad.begin_composer_image_drop(home, offer, count, drop_id),
           {:ok, _, _} <-
             EffectScheduler.schedule(state.effect_scheduler, request) do
        put_home(state, pending)
      else
        {:error, message} when is_binary(message) ->
          notice = home_drop_notice(message, provenance)
          log_home_data_refusal(provenance, notice)

          state
          |> cancel_composer_image(offer, drop_id)
          |> answer_image_drop(drop_id, :refused, notice)

        {:error, _reason} ->
          notice = "The dropped images could not be read."
          log_home_data_refusal(provenance, notice)

          state
          |> cancel_composer_image(offer, drop_id)
          |> answer_image_drop(drop_id, :refused, notice)
      end
    else
      state |> cancel_composer_image(offer, drop_id) |> refuse_stale_drop(drop_id, provenance)
    end
  end

  @doc "Settles a file read or raw-data check and acknowledges the drop after taking ownership of its bytes."
  @spec composer_images_read(
          state(),
          non_neg_integer(),
          non_neg_integer(),
          HomeImageDrop.result(),
          HomeImageDrop.provenance()
        ) ::
          state()
  def composer_images_read(state, offer, drop_id, result, provenance \\ :files)

  def composer_images_read(
        %{workspace: %{launchpad: %Launchpad{} = home}} = state,
        offer,
        drop_id,
        result,
        provenance
      ) do
    images =
      case result do
        {:ok, images} -> images
        {:error, _reason} -> []
      end

    case Launchpad.finish_composer_image_drop(home, offer, images) do
      {:ok, updated} ->
        report_image_drop(
          put_home(state, updated),
          drop_id,
          result,
          provenance,
          length(updated.composer_images)
        )

      {:refused, updated} ->
        notice = "The Home draft has too many images."
        log_home_data_refusal(provenance, notice)
        answer_image_drop(put_home(state, updated), drop_id, :refused, notice)

      :stale ->
        refuse_stale_drop(state, drop_id, provenance)
    end
  end

  def composer_images_read(state, _offer, drop_id, _result, provenance),
    do: refuse_stale_drop(state, drop_id, provenance)

  @spec refuse_stale_drop(state(), non_neg_integer(), HomeImageDrop.provenance()) :: state()
  defp refuse_stale_drop(state, drop_id, {:data, _display_name, _source_label} = provenance) do
    notice = "The Home draft changed. Drop the image again."
    log_home_data_refusal(provenance, notice)
    answer_image_drop(state, drop_id, :refused, notice)
  end

  defp refuse_stale_drop(state, drop_id, :files) do
    notice = "The Home draft changed. Drop the files again."
    log_home_data_refusal(:files, notice)
    answer_image_drop(state, drop_id, :refused, notice)
  end

  @spec report_image_drop(
          state(),
          non_neg_integer(),
          HomeImageDrop.result(),
          HomeImageDrop.provenance(),
          non_neg_integer()
        ) :: state()
  defp report_image_drop(
         state,
         drop_id,
         {:ok, [image]},
         {:data, _display_name, source_label},
         number
       ) do
    provenance_name = ImageInput.raw_provenance_name(image.path, source_label)

    Minga.Log.message(
      :info,
      :agent,
      "Attached #{provenance_name} as Image #{number} · #{ImageInput.attachment_details(image)}"
    )

    answer_image_drop(state, drop_id, :attached, "Attached #{Path.basename(image.path)}")
  end

  defp report_image_drop(state, drop_id, {:ok, [image]}, :files, number) do
    Minga.Log.message(
      :info,
      :agent,
      "Attached #{image.path} as Image #{number} · #{ImageInput.attachment_details(image)}"
    )

    answer_image_drop(state, drop_id, :attached, "Attached #{Path.basename(image.path)}")
  end

  defp report_image_drop(state, drop_id, {:ok, images}, :files, total) do
    start_number = total - length(images) + 1

    images
    |> Enum.with_index(start_number)
    |> Enum.each(fn {image, number} ->
      Minga.Log.message(
        :info,
        :agent,
        "Attached #{image.path} as Image #{number} · #{ImageInput.attachment_details(image)}"
      )
    end)

    answer_image_drop(state, drop_id, :attached, "Attached #{length(images)} images")
  end

  defp report_image_drop(state, drop_id, {:ok, images}, _provenance, _count),
    do: answer_image_drop(state, drop_id, :attached, "Attached #{length(images)} images")

  defp report_image_drop(
         state,
         drop_id,
         {:error, {:refusal, reason}},
         {:data, display_name, source_label},
         _count
       ) do
    provenance_name = ImageInput.raw_provenance_name(display_name, source_label)
    Minga.Log.message(:warning, :agent, ImageInput.refusal_message(provenance_name, reason))
    answer_image_drop(state, drop_id, :refused, ImageInput.refusal_message(display_name, reason))
  end

  defp report_image_drop(state, drop_id, {:error, {:refusal, reason}}, :files, _count) do
    message = ImageInput.refusal_message("the dropped file", reason)
    Minga.Log.message(:warning, :agent, message)
    answer_image_drop(state, drop_id, :refused, message)
  end

  defp report_image_drop(state, drop_id, {:error, message}, provenance, _count)
       when is_binary(message) do
    log_home_data_refusal(provenance, message)
    answer_image_drop(state, drop_id, :refused, message)
  end

  @spec home_drop_notice(String.t(), HomeImageDrop.provenance()) :: String.t()
  defp home_drop_notice("The Home draft changed. Drop the files again.", {:data, _, _}),
    do: "The Home draft changed. Drop the image again."

  defp home_drop_notice(message, _provenance), do: message

  @spec log_home_data_refusal(HomeImageDrop.provenance(), String.t()) :: :ok
  defp log_home_data_refusal({:data, display_name, source_label}, reason) do
    provenance_name = ImageInput.raw_provenance_name(display_name, source_label)
    why = format_home_reason(reason)
    Minga.Log.message(:warning, :agent, "Not attached: #{provenance_name}, because #{why}")
  end

  defp log_home_data_refusal(:files, "Not attached:" <> _ = reason) do
    Minga.Log.message(:warning, :agent, reason)
  end

  defp log_home_data_refusal(:files, reason) do
    why = format_home_reason(reason)
    Minga.Log.message(:warning, :agent, "Not attached: dropped files, because #{why}")
  end

  @spec format_home_reason(String.t()) :: String.t()
  defp format_home_reason("The " <> rest), do: "the " <> String.trim_trailing(rest, ".")
  defp format_home_reason("Wait " <> rest), do: "wait " <> String.trim_trailing(rest, ".")
  defp format_home_reason(reason), do: String.trim_trailing(reason, ".")

  @spec answer_image_drop(state(), non_neg_integer(), :attached | :refused, String.t()) :: state()
  defp answer_image_drop(state, drop_id, outcome, message) do
    :ok = Frontend.send_drop_result(state.frontend, drop_id, outcome, message)
    if outcome == :refused, do: NoticeWorkflow.publish(state, message), else: state
  end

  @doc "Removes a captured image from the offered Home draft."
  @spec remove_composer_image(state(), non_neg_integer()) :: state()
  def remove_composer_image(state, id) do
    if EmptyStateBuilder.home_actionable?(state) do
      put_home(state, Launchpad.remove_composer_image(state.workspace.launchpad, id))
    else
      state
    end
  end

  @doc "Restores an image prompt to Home when the conversation could not start or send it."
  @spec restore_image_prompt(state(), Launchpad.image_prompt()) :: state()
  def restore_image_prompt(state, %{root: root} = draft) do
    if MingaEditor.Session.State.project_root(state.workspace) == root do
      home =
        state.workspace.launchpad ||
          Launchpad.new(
            project_root: root,
            project_server: state.interaction.project_server,
            events_registry: state.extension_surfaces.events_registry,
            editing_model: state.interaction.editing_model
          )

      put_home(state, Launchpad.restore_image_prompt(home, draft))
    else
      state
    end
  end

  @doc """
  Submits the BEAM-owned `*home*` prompt composer draft.

  A draft with neither text nor images is a no-op. When no provider is connected, preserves the draft and opens provider setup. Otherwise starts a conversation with the chosen model and submits the draft once the session binds.
  """
  @spec submit_composer(state()) :: state()
  def submit_composer(%{workspace: %{launchpad: %Launchpad{}}} = state) do
    state = Launchpad.refresh_readiness(state)
    home = state.workspace.launchpad
    trimmed = String.trim(home.composer_text)

    cond do
      home.composer_image_reading? or home.composer_image_promise != nil ->
        NoticeWorkflow.publish(state, "Wait for the images to attach before sending.")

      trimmed == "" and home.composer_images == [] ->
        state

      Launchpad.discovery_loading?(state, home) ->
        state
        |> put_home(Launchpad.mark_pending_submit(home))
        |> NoticeWorkflow.publish("Checking available models…")

      Launchpad.shared_discovery_unstarted?(state, home) and
          not Launchpad.send_ready?(state, home) ->
        :ok = MingaAgent.ModelDiscovery.request_shared()

        state
        |> put_home(Launchpad.mark_pending_submit(home))
        |> NoticeWorkflow.publish("Checking available models…")

      not Launchpad.send_ready?(state, home) ->
        reason = Launchpad.unavailable_reason(state)

        state
        |> NoticeWorkflow.publish(reason)
        |> open_unavailable_picker(home, reason)

      true ->
        draft = Launchpad.composer_submission(home)
        model_opts = selected_model_opts(state)

        if model_opts == [] and Launchpad.requires_resolved_choice?(state) do
          reason = "Choose a model in /model before sending."

          state
          |> NoticeWorkflow.publish(reason)
          |> open_unavailable_picker(home, reason)
        else
          start_opts = [{:follow_up, {:home_prompt, draft}} | model_opts]

          state
          |> put_home(Launchpad.clear_composer(home))
          |> AgentSession.start_conversation(start_opts)
        end
    end
  end

  def submit_composer(state), do: state

  @doc "Resumes a Home submit that waited for initial shared model discovery to settle."
  @spec resume_pending_submit(state()) :: state()
  def resume_pending_submit(
        %{
          shell_runtime: %Runtime{state: %{modal: :none}},
          workspace: %{launchpad: %Launchpad{pending_submit?: true} = home}
        } = state
      ) do
    if MingaEditor.Input.EmptyState.showing_home?(state) and
         not Launchpad.discovery_loading?(state, home) do
      state
      |> put_home(Launchpad.clear_pending_submit(home))
      |> submit_composer()
    else
      state
    end
  end

  def resume_pending_submit(state), do: state

  @doc "Records the explicit model or provider choice selected on `*home*`."
  @spec select_model(state(), Launchpad.model_choice() | nil) :: state()
  def select_model(%{workspace: %{launchpad: %Launchpad{} = home}} = state, choice) do
    state
    |> put_home(Launchpad.select_model(home, choice))
    |> Launchpad.refresh_readiness()
  end

  def select_model(state, _choice), do: state

  @doc "Resolves session start options for `New Chat` from Home, or returns why Home's explicit choice is unavailable."
  @spec new_chat_start_opts(state()) :: {:ok, keyword()} | {:error, String.t()}
  def new_chat_start_opts(%{workspace: %{launchpad: %Launchpad{}}} = state) do
    state = Launchpad.refresh_readiness(state)
    home = state.workspace.launchpad

    cond do
      Launchpad.send_ready?(state, home) ->
        {:ok, selected_model_opts(state)}

      Launchpad.discovery_loading?(state, home) and not is_nil(home.model_choice) ->
        {:error, "Checking available models…"}

      not is_nil(home.model_choice) ->
        {:error, Launchpad.unavailable_reason(state)}

      true ->
        {:ok, []}
    end
  end

  def new_chat_start_opts(_state), do: {:ok, []}

  @doc "Returns `AgentSession.start_conversation/2` options for the model chosen on `*home*`."
  @spec selected_model_opts(state()) :: keyword()
  def selected_model_opts(%{workspace: %{launchpad: %Launchpad{}}} = state) do
    case Launchpad.resolved_model_choice(state) do
      %MingaAgent.ModelSelection{} = selection ->
        [model: selection, provider_id: "native"]

      {:provider, provider_id, label} ->
        [provider_id: provider_id, provider_label: label]

      {:provider_model, provider_id, model_id, _label} ->
        [provider_id: provider_id, model_name: model_id]

      nil ->
        []
    end
  end

  def selected_model_opts(_state), do: []

  @doc "Handles the Home model selector click (`AgentModelSource`, or provider setup when `:none`)."
  @spec pick_model(state()) :: state()
  def pick_model(%{workspace: %{launchpad: %Launchpad{} = home}} = state) do
    state =
      state
      |> put_home(Launchpad.clear_pending_submit(home))
      |> Launchpad.refresh_readiness()

    home = state.workspace.launchpad

    cond do
      Launchpad.any_provider_ready?(state) or Launchpad.discovery_loading?(state, home) or
          Launchpad.send_ready?(state, home) ->
        MingaEditor.UI.Picker.AgentModelSource.open_home(state)

      Launchpad.shared_discovery_unstarted?(state, home) ->
        :ok = MingaAgent.ModelDiscovery.request_shared()
        MingaEditor.UI.Picker.AgentModelSource.open_home(state)

      true ->
        open_provider_setup(state, home.composer_text)
    end
  end

  def pick_model(state), do: Commands.execute(state, :agent_pick_model)

  @doc "Handles the Home `Review N files` button click."
  @spec review(state()) :: state()
  def review(state), do: Commands.execute(state, :task_review)

  @doc "Updates `path_text` on the open window-level New project modal while not submitting."
  @spec new_project_modal_change(state(), String.t(), non_neg_integer()) :: state()
  def new_project_modal_change(state, path_text, edit_seq \\ 0)

  def new_project_modal_change(
        %{
          shell_runtime: %Runtime{
            state: %{modal: {:new_project, %NewProjectPayload{submitting?: false} = payload}}
          }
        } = state,
        path_text,
        edit_seq
      )
      when is_binary(path_text) and is_integer(edit_seq) and edit_seq in 0..0xFFFF_FFFF do
    ModalWorkflow.transition(
      state,
      {:new_project, NewProjectPayload.update_path(payload, path_text, edit_seq)}
    )
  end

  def new_project_modal_change(state, _path_text, _edit_seq), do: state

  @doc "Submits the open window-level New project modal via `ProjectMove.start_create_project/2`."
  @spec new_project_modal_submit(state()) :: state()
  def new_project_modal_submit(
        %{
          shell_runtime: %Runtime{
            state: %{modal: {:new_project, %NewProjectPayload{submitting?: false} = payload}}
          }
        } = state
      ) do
    updated = NewProjectPayload.update_path(payload, payload.path_text)

    if updated.can_submit? do
      state
      |> ModalWorkflow.transition({:new_project, NewProjectPayload.submitting(updated)})
      |> ProjectMove.start_create_project(updated.path_text)
    else
      ModalWorkflow.transition(state, {:new_project, updated})
    end
  end

  def new_project_modal_submit(state), do: state

  @doc "Cancels and closes the open window-level New project modal."
  @spec new_project_modal_cancel(state()) :: state()
  def new_project_modal_cancel(
        %{
          shell_runtime: %Runtime{
            state: %{modal: {:new_project, %NewProjectPayload{}}}
          }
        } = state
      ) do
    ModalWorkflow.dismiss(state)
  end

  def new_project_modal_cancel(state), do: state

  @doc """
  Creates an `Untitled-N` buffer and enters insert mode.

  Available for explicit callers; `*home*` no longer binds `i`/`a`/`o`/`O` here (#6093).
  """
  @spec materialize_and_insert(state()) :: state()
  def materialize_and_insert(state) do
    state = Commands.execute(state, :new_buffer)

    if state.workspace.buffers.active do
      %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :insert)}
    else
      state
    end
  end

  # ── Private helpers ──────────────────────────────────────────────────

  @spec open_unavailable_picker(state(), Launchpad.t(), String.t()) :: state()
  defp open_unavailable_picker(state, home, reason) do
    if Launchpad.any_provider_ready?(state) do
      picker_opts =
        if preserve_unavailable_reason?(reason),
          do: [status: reason],
          else: []

      MingaEditor.UI.Picker.AgentModelSource.open_home(state, picker_opts)
    else
      open_provider_setup(state, home.composer_text)
    end
  end

  @spec preserve_unavailable_reason?(String.t()) :: boolean()
  defp preserve_unavailable_reason?("Choose a model in /model before sending."), do: false
  defp preserve_unavailable_reason?(_reason), do: true

  @spec open_provider_setup(state(), String.t()) :: state()
  defp open_provider_setup(state, draft) do
    MingaEditor.UI.Picker.AgentConnectionSource.open_standalone(state, draft: draft)
  end

  @spec put_home(state(), Launchpad.t()) :: state()
  defp put_home(state, home) do
    %{state | workspace: MingaEditor.Session.State.set_launchpad(state.workspace, home)}
  end

  # The restored splits go first, keeping the focused window, so each file closes with its own tab.
  @spec close_splits(state()) :: state()
  defp close_splits(%{workspace: %{windows: %{tree: nil}}} = state), do: state

  defp close_splits(state) do
    windows = state.workspace.windows

    windows =
      windows.tree
      |> WindowTree.leaves()
      |> List.delete(windows.active)
      |> Enum.reduce(windows, fn id, acc ->
        case Windows.remove_window(acc, id) do
          {:ok, removed} -> removed
          :error -> acc
        end
      end)

    workspace = MingaEditor.Session.State.set_windows(state.workspace, windows)
    MingaEditor.Layout.fit_windows(%{state | workspace: workspace})
  end

  # Each pass shows one clean file and kills it, so the budget (the files open at the start) bounds the loop.
  @spec close_clean_files(state(), non_neg_integer()) :: state()
  defp close_clean_files(state, 0), do: state

  defp close_clean_files(state, budget) do
    clean =
      state
      |> BufferRegistry.buffer_inventory()
      |> Enum.reduce(nil, fn pid, first ->
        case observe_file(pid) do
          {:clean, _, _} = clean when is_nil(first) -> clean
          _other -> first
        end
      end)

    case clean do
      nil ->
        state

      {:clean, pid, path} ->
        state |> show_buffer(pid, path) |> kill_shown(pid) |> close_clean_files(budget - 1)
    end
  end

  @spec show_buffer(state(), pid(), String.t()) :: state()
  defp show_buffer(%{workspace: %{buffers: %{active: pid}}} = state, pid, _path), do: state

  defp show_buffer(state, _pid, path) do
    case BufferRegistry.open_or_activate_path(state, path, existing_target: :tab) do
      {:ok, state, _pid, _status} -> state
      {:error, _reason} -> state
    end
  end

  @spec kill_shown(state(), pid()) :: state()
  defp kill_shown(%{workspace: %{buffers: %{active: pid}}} = state, pid),
    do: BufferManagement.execute(state, :kill_buffer)

  defp kill_shown(state, _pid), do: state

  @spec observe_file(pid()) :: {:clean, pid(), String.t()} | :dirty | :skip
  defp observe_file(pid) do
    case Buffer.file_path(pid) do
      path when is_binary(path) ->
        if Buffer.dirty?(pid), do: :dirty, else: {:clean, pid, path}

      nil ->
        :skip
    end
  catch
    :exit, _ -> :skip
  end

  @spec kept_notice(state(), non_neg_integer()) :: state()
  defp kept_notice(state, 0), do: state
  defp kept_notice(state, 1), do: NoticeWorkflow.publish(state, "Kept 1 unsaved file open")
  defp kept_notice(state, n), do: NoticeWorkflow.publish(state, "Kept #{n} unsaved files open")

  @spec run_activation(state(), Launchpad.activation() | nil) :: state()
  defp run_activation(state, {:edit, path}),
    do: Commands.execute(state, {:execute_ex_command, {:edit, path}})

  defp run_activation(state, {:open_project, root}), do: open_project(state, root)

  defp run_activation(state, {:conversation, id}) do
    %{
      agent_connection: %{tasks: tasks},
      conversations: conversations,
      workspace: %{launchpad: home}
    } =
      state

    if Enum.any?(Launchpad.tasks(tasks, conversations, home), &match?({^id, _entry, _root}, &1)),
      do: MingaEditor.State.Conversations.open_in_split(state, id),
      else: state
  end

  defp run_activation(state, {:command, :agent_new_task}) do
    prompt = MingaEditor.UI.Prompt.NewTask
    prompt.open(state, prompt.context(state, true))
  end

  defp run_activation(state, {:command, :agent_pick_model}), do: pick_model(state)
  defp run_activation(state, {:command, :task_review}), do: review(state)

  defp run_activation(state, {:command, command}), do: Commands.execute(state, command)
  defp run_activation(state, nil), do: state

  # Opening a recent project makes it the root, then picks up its saved session; without one its home shows.
  @doc "Opens a recent project root, restoring its saved session or showing its `*home*`."
  @spec open_project(state(), String.t()) :: state()
  def open_project(state, root) do
    case Minga.Project.Root.directory(root) do
      {:ok, dir} -> activate_project(state, dir)
      {:error, _reason} -> NoticeWorkflow.publish(state, "Cannot open #{root}")
    end
  end

  @spec activate_project(state(), Minga.Project.Root.t()) :: state()
  defp activate_project(state, dir) do
    case Minga.Project.activate(state.interaction.project_server, dir) do
      {:ok, %{root: installed}} ->
        state = MingaEditor.FileTree.Freshness.update_project_root(state, installed.path)
        before = BufferRegistry.buffer_inventory(state)

        state
        |> SessionRestore.restore_session()
        |> show_home_unless_restored(before)

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Cannot open #{dir.path}: #{inspect(reason)}")
    end
  catch
    :exit, _ -> NoticeWorkflow.publish(state, "Cannot open #{dir.path}")
  end

  # Without a saved session the new project's own home replaces the old one.
  @spec show_home_unless_restored(state(), [pid()]) :: state()
  defp show_home_unless_restored(state, before) do
    if BufferRegistry.buffer_inventory(state) == before,
      do: MingaEditor.TabWorkflow.leave_to_home(state),
      else: state
  end
end
