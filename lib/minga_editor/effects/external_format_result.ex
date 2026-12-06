defmodule MingaEditor.Effects.ExternalFormatResult do
  @moduledoc "Typed external formatter worker result awaiting atomic buffer application."

  alias Minga.Buffer.TextSnapshot

  @enforce_keys [:buffer, :identity, :content, :diagnostics]
  defstruct [:buffer, :identity, :content, :diagnostics, file_name: "scratch"]

  @type t :: %__MODULE__{
          buffer: pid(),
          identity: TextSnapshot.identity(),
          content: String.t(),
          diagnostics: String.t(),
          file_name: String.t()
        }

  @doc "Builds a formatter result tied to the exact file snapshot that was formatted."
  @spec new(pid(), TextSnapshot.identity(), String.t(), String.t(), String.t()) :: t()
  def new(buffer, identity, content, file_name \\ "scratch", diagnostics \\ "")
      when is_pid(buffer) and is_binary(content) and is_binary(file_name) and
             is_binary(diagnostics) do
    %__MODULE__{
      buffer: buffer,
      identity: identity,
      content: content,
      diagnostics: diagnostics,
      file_name: file_name
    }
  end
end
