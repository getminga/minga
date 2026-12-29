defmodule Minga.Config.CommandInput do
  @moduledoc false

  alias Minga.Buffer.TextSnapshot

  @enforce_keys [:id, :editor, :pane, :buffer, :text]
  defstruct [:id, :editor, :pane, :buffer, :text]

  @opaque t :: %__MODULE__{
            id: reference(),
            editor: pid(),
            pane: non_neg_integer() | nil,
            buffer: pid() | nil,
            text: {TextSnapshot.identity(), String.t()} | :no_buffer
          }

  @doc "Builds the opaque read input for the invoking editor pane."
  @spec new(pid(), non_neg_integer() | nil, pid() | nil, TextSnapshot.t() | :no_buffer) :: t()
  def new(editor, pane, buffer, %TextSnapshot{content: text} = snapshot) do
    %__MODULE__{
      id: make_ref(),
      editor: editor,
      pane: pane,
      buffer: buffer,
      text: {TextSnapshot.identity(snapshot), text}
    }
  end

  def new(editor, pane, buffer, :no_buffer) do
    %__MODULE__{id: make_ref(), editor: editor, pane: pane, buffer: buffer, text: :no_buffer}
  end

  @doc "Reads the captured text, if a buffer was available at dispatch."
  @spec content(t()) :: {:ok, String.t()} | {:error, :no_buffer}
  def content(%__MODULE__{text: {_identity, text}}), do: {:ok, text}
  def content(%__MODULE__{text: :no_buffer}), do: {:error, :no_buffer}

  @doc "Returns the invocation identity only for a command input."
  @spec fetch_id(term()) :: {:ok, reference()} | :error
  def fetch_id(%__MODULE__{id: id}) when is_reference(id), do: {:ok, id}
  def fetch_id(_other), do: :error
end
