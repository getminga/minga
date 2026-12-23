defmodule MingaEditor.Extension.VirtualBuffer.Spec do
  @moduledoc """
  Declarative specification for opening or replacing an extension-owned virtual buffer.

  A non-nil `key` scopes buffer reuse to the calling extension source. When `activate?` is `false`, the buffer is registered and monitored in the background without stealing focus from the active window.
  """

  alias MingaEditor.Extension.VirtualBuffer.Decoration

  @enforce_keys [:title, :content]
  defstruct [
    :title,
    :content,
    key: nil,
    filetype: nil,
    filename_hint: nil,
    decorations: [],
    cursor: nil,
    activate?: true,
    meta: nil
  ]

  @type cursor :: {non_neg_integer(), non_neg_integer()}

  @type t :: %__MODULE__{
          title: String.t(),
          content: String.t(),
          key: term(),
          filetype: atom() | nil,
          filename_hint: String.t() | nil,
          decorations: [Decoration.t()],
          cursor: cursor() | nil,
          activate?: boolean(),
          meta: term()
        }
end
