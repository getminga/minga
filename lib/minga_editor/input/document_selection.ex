defmodule MingaEditor.Input.DocumentSelection do
  @moduledoc "The document range a deferred input may replace. A later pane, selection or text revision cannot inherit the edit."

  alias Minga.Buffer
  alias Minga.Mode.VisualState
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Paste
  alias MingaEditor.State

  @enforce_keys [:window, :buffer, :kind, :anchor, :checkpoint]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          window: non_neg_integer(),
          buffer: pid(),
          kind: :char | :line,
          anchor: Buffer.position(),
          checkpoint: Minga.Buffer.Cursor.checkpoint()
        }

  @doc "Captures the focused document's active selection, or nil when the keystroke belongs elsewhere."
  @spec capture(State.t()) :: t() | nil
  def capture(state) do
    case owner(state) do
      {window, buffer, kind, anchor} ->
        %__MODULE__{
          window: window,
          buffer: buffer,
          kind: kind,
          anchor: anchor,
          checkpoint: Buffer.cursor_checkpoint(buffer)
        }

      nil ->
        nil
    end
  end

  @doc "Whether this gesture can still act on its original selection."
  @spec current?(State.t(), t()) :: boolean()
  def current?(state, %__MODULE__{} = selection) do
    same_owner?(state, selection) and
      Buffer.cursor_checkpoint(selection.buffer) == selection.checkpoint
  end

  @doc "Replaces the selection only if both its editor owner and buffer checkpoint still match."
  @spec replace(State.t(), t(), String.t()) :: State.t()
  def replace(state, %__MODULE__{} = selection, text) do
    if same_owner?(state, selection),
      do: Paste.replace_selection(state, text, selection.checkpoint),
      else: state
  end

  defp same_owner?(state, selection),
    do: owner(state) == {selection.window, selection.buffer, selection.kind, selection.anchor}

  defp owner(
         %{workspace: %{editing: %{mode: :visual, mode_state: %VisualState{} = visual}}} = state
       ) do
    if FocusOwner.buffer_edit_target(state) == :document do
      {state.workspace.windows.active, state.workspace.buffers.active, visual.visual_type,
       visual.visual_anchor}
    end
  end

  defp owner(_state), do: nil
end
