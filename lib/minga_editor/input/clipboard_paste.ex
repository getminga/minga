defmodule MingaEditor.Input.ClipboardPaste do
  @moduledoc "Acquires native clipboard text without blocking the Editor or retargeting the paste."

  alias Minga.Buffer
  alias Minga.Mode.VisualState
  alias MingaAgent.ImageInput
  alias MingaEditor.Agent.ImageAttach
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.Target
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.State
  alias MingaEditor.State.Interaction

  @opaque t :: %__MODULE__{
            ref: reference(),
            request: :gen_server.request_id(),
            target: tuple() | :unavailable
          }
  @enforce_keys [:ref, :request, :target]
  defstruct [:ref, :request, :target]

  @doc "Begins a nonblocking read for the currently focused paste destination."
  @spec begin(State.t()) :: State.t()
  def begin(state) do
    buffer = Target.paste_buffer(state)

    target =
      if InFileReview.document_write_pending?(state, buffer),
        do: {:held, buffer, Target.paste(state)},
        else: target(state)

    read_clipboard(state, target)
  end

  @doc "Whether a held document paste is still acquiring the text it admitted."
  @spec capturing?(State.t(), pid()) :: boolean()
  def capturing?(
        %{interaction: %{clipboard_paste: %__MODULE__{target: {:held, buffer, _}}}},
        buffer
      ),
      do: true

  def capturing?(_state, _buffer), do: false

  @doc "Applies the originally captured native clipboard text at the ordered caret."
  @spec replay(State.t(), tuple(), String.t()) :: State.t()
  def replay(state, source, text) do
    if Target.paste(state) == source, do: Router.route_replay_paste(state, text), else: state
  end

  @spec read_clipboard(State.t(), tuple() | :unavailable) :: State.t()
  defp read_clipboard(state, target) do
    request =
      if FocusOwner.buffer_edit_target(state) == :composer,
        do: Minga.Clipboard.request_read_with_image(state.interaction.clipboard_server),
        else: Minga.Clipboard.request_read(state.interaction.clipboard_server)

    ref = make_ref()

    state
    |> put(%__MODULE__{ref: ref, request: request, target: target})
    |> Ordered.await({:clipboard, ref}, 6_000, fn state, _reason ->
      :gen_server.receive_response(request, 0)
      put(state, nil)
    end)
  end

  @doc "Resolves only the outstanding clipboard read."
  @spec response(State.t(), term()) :: {:handled, State.t()} | :unrelated
  def response(
        %{interaction: %{clipboard_paste: %__MODULE__{request: request} = paste}} = state,
        message
      ) do
    case :gen_server.check_response(message, request) do
      {:reply, text} -> resolve(state, paste, text)
      {:error, _reason} -> resolve(state, paste, nil)
      :no_reply -> :unrelated
    end
  end

  def response(_state, _message), do: :unrelated

  @spec resolve(
          State.t(),
          t(),
          Minga.Clipboard.read_result() | Minga.Clipboard.composer_read_result()
        ) ::
          {:handled, State.t()} | :unrelated
  defp resolve(state, %__MODULE__{ref: ref, target: source}, {:text, text}),
    do: resolve_text(state, ref, source, text)

  defp resolve(state, %__MODULE__{ref: ref, target: source}, {:image, image_data}) do
    Ordered.complete(state, {:clipboard, ref}, fn state ->
      state = put(state, nil)
      {:resume, apply_image(state, source, image_data)}
    end)
  end

  defp resolve(state, %__MODULE__{ref: ref, target: source}, {:image_too_large, size}) do
    Ordered.complete(state, {:clipboard, ref}, fn state ->
      state = put(state, nil)
      {:resume, apply_image_too_large(state, source, size)}
    end)
  end

  defp resolve(state, %__MODULE__{ref: ref, target: source}, {:image_refused, reason}) do
    Ordered.complete(state, {:clipboard, ref}, fn state ->
      state = put(state, nil)
      {:resume, apply_image_refused(state, source, reason)}
    end)
  end

  defp resolve(state, %__MODULE__{ref: ref}, :empty) do
    Ordered.complete(state, {:clipboard, ref}, fn state ->
      {:resume, put(state, nil)}
    end)
  end

  defp resolve(state, %__MODULE__{ref: ref, target: source}, text),
    do: resolve_text(state, ref, source, text)

  @spec resolve_text(
          State.t(),
          reference(),
          tuple() | :unavailable,
          Minga.Clipboard.read_result()
        ) ::
          {:handled, State.t()}
  defp resolve_text(state, ref, source, text) do
    Ordered.complete(state, {:clipboard, ref}, fn state ->
      state = put(state, nil)

      {:resume,
       if(is_binary(text) and text != "", do: apply_text(state, source, text), else: state)}
    end)
  end

  @spec apply_image(State.t(), tuple() | :unavailable, ImageInput.drop_or_paste_payload()) ::
          State.t()
  defp apply_image(state, source, image_data) do
    if source != :unavailable and source == target(state) and
         FocusOwner.buffer_edit_target(state) == :composer,
       do: ImageAttach.paste_data(state, image_data),
       else: state
  end

  @spec apply_image_too_large(State.t(), tuple() | :unavailable, non_neg_integer()) :: State.t()
  defp apply_image_too_large(state, source, size) do
    if source != :unavailable and source == target(state) and
         FocusOwner.buffer_edit_target(state) == :composer,
       do: ImageAttach.refuse_pasted_too_large(state, size),
       else: state
  end

  @spec apply_image_refused(State.t(), tuple() | :unavailable, String.t()) :: State.t()
  defp apply_image_refused(state, source, reason) do
    if source != :unavailable and source == target(state) and
         FocusOwner.buffer_edit_target(state) == :composer,
       do: ImageAttach.refuse_pasted_reason(state, reason),
       else: state
  end

  @spec apply_text(State.t(), tuple() | :unavailable, String.t()) :: State.t()
  defp apply_text(state, {:held, buffer, source}, text) do
    if Target.paste(state) == source do
      case InFileReview.defer_reject_input(state, buffer, {:clipboard, buffer, source, text}) do
        {:held, state} -> state
        :independent -> Router.dispatch_paste(state, text)
      end
    else
      state
    end
  end

  defp apply_text(state, source, text) do
    if source != :unavailable and source == target(state),
      do: Router.dispatch_paste(state, text),
      else: state
  end

  @spec put(State.t(), t() | nil) :: State.t()
  defp put(state, paste),
    do: %{state | interaction: Interaction.put_clipboard_paste(state.interaction, paste)}

  @spec target(State.t()) :: tuple() | :unavailable
  defp target(state) do
    # During the read (unlike while queued), the cursor and selection are
    # already established by all preceding input and must still match.
    buffer = Target.paste_buffer(state)

    if InFileReview.rejecting_buffer?(state, buffer) do
      :unavailable
    else
      cursor = if is_pid(buffer), do: Buffer.cursor_context(buffer)
      {Target.paste(state), cursor, paste_mode(state.workspace.editing)}
    end
  catch
    :exit, _reason -> :unavailable
  end

  # The caret alone does not say which bytes a Visual paste will replace.
  @spec paste_mode(MingaEditor.VimState.t()) ::
          Minga.Mode.mode() | {:char, Minga.Buffer.position()} | {:line, non_neg_integer()}
  defp paste_mode(%{
         mode: :visual,
         mode_state: %VisualState{visual_type: :line, visual_anchor: {row, _col}}
       }),
       do: {:line, row}

  defp paste_mode(%{
         mode: :visual,
         mode_state: %VisualState{visual_type: :char, visual_anchor: anchor}
       }),
       do: {:char, anchor}

  defp paste_mode(%{mode: mode}), do: mode
end
