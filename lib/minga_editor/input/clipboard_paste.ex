defmodule MingaEditor.Input.ClipboardPaste do
  @moduledoc "Acquires native clipboard text without blocking the Editor or retargeting the paste."

  alias Minga.Buffer
  alias Minga.Mode.VisualState
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.Target
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.State
  alias MingaEditor.State.Interaction

  @opaque t :: %__MODULE__{
            ref: reference(),
            request: :gen_server.request_id(),
            target: tuple() | :unavailable,
            replay?: boolean()
          }
  @enforce_keys [:ref, :request, :target]
  defstruct [:ref, :request, :target, replay?: false]

  @doc "Begins a nonblocking read for the currently focused paste destination."
  @spec begin(State.t()) :: State.t()
  def begin(state) do
    buffer = Target.paste_buffer(state)

    if InFileReview.rejecting_buffer?(state, buffer) do
      {:held, state} =
        InFileReview.defer_reject_input(state, buffer, {:clipboard, buffer, Target.paste(state)})

      state
    else
      read_clipboard(state, false)
    end
  end

  @doc "Replays a native paste only in its admitted input surface, sampling the caret at this point in the stream."
  @spec replay(State.t(), tuple()) :: State.t()
  def replay(state, source) do
    if Target.paste(state) == source, do: read_clipboard(state, true), else: state
  end

  @spec read_clipboard(State.t(), boolean()) :: State.t()
  defp read_clipboard(state, replay?) do
    request = Minga.Clipboard.request_read(state.interaction.clipboard_server)
    ref = make_ref()

    state
    |> put(%__MODULE__{ref: ref, request: request, target: target(state), replay?: replay?})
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

  @spec resolve(State.t(), t(), Minga.Clipboard.read_result()) ::
          {:handled, State.t()} | :unrelated
  defp resolve(state, %__MODULE__{ref: ref, target: source, replay?: replay?}, text) do
    Ordered.complete(state, {:clipboard, ref}, fn state ->
      state = put(state, nil)

      state =
        if is_binary(text) and text != "" and source != :unavailable and source == target(state),
          do: apply_text(state, text, replay?),
          else: state

      {:resume, state}
    end)
  end

  @spec apply_text(State.t(), String.t(), boolean()) :: State.t()
  defp apply_text(state, text, false), do: Router.dispatch_paste(state, text)

  defp apply_text(state, text, true) do
    snapshot = Router.capture_snapshot(state)
    state |> Router.route_replay_paste(text) |> Router.post_action_housekeeping(snapshot)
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
