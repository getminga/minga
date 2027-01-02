defmodule MingaEditor.UI.Prompt.Handler do
  @moduledoc """
  Behaviour for prompt handlers.

  A prompt handler provides a text input prompt to the user. Unlike the
  picker (which selects from a list), the prompt collects free-form text
  input. This is the Minga equivalent of Emacs's `read-from-minibuffer`.

  ## Callbacks

  - `label/0` — the prompt label shown before the input field (e.g., "Title: ")
  - `on_submit/2` or `on_submit/3` — called when the user presses Enter; receives the input text and editor state, plus stored context for `/3`
  - `on_cancel/1` or `on_cancel/2` — optional; called when the user presses Escape; receives stored context for `/2` and defaults to returning state unchanged

  ## Example

      defmodule MyCapturePrompt do
        @behaviour MingaEditor.UI.Prompt.Handler

        @impl true
        def label, do: "Capture title: "

        @impl true
        def on_submit(text, state) do
          # Do something with the text
          state
        end
      end

  Then open it from a command:

      PromptUI.open(state, MyCapturePrompt)
      PromptUI.open(state, MyCapturePrompt, default: "pre-filled text")
  """

  alias MingaEditor.State, as: EditorState

  @doc "Returns the label string displayed before the text input."
  @callback label() :: String.t()

  @doc "Called when the user presses Enter. Receives the input text and editor state."
  @callback on_submit(text :: String.t(), state :: EditorState.t()) :: EditorState.t()

  @doc "Optional context-aware submit callback. Preferred over `on_submit/2` when implemented."
  @callback on_submit(text :: String.t(), state :: EditorState.t(), context :: map() | nil) ::
              EditorState.t()

  @doc "Optional. Called when the user presses Escape. Defaults to leaving the editor state unchanged."
  @callback on_cancel(state :: EditorState.t()) :: EditorState.t()

  @doc "Optional context-aware cancel callback. Preferred over `on_cancel/1` when implemented."
  @callback on_cancel(state :: EditorState.t(), context :: map() | nil) :: EditorState.t()

  @doc """
  Called when the user presses Tab. Returns the completed text.

  Optional. When not implemented, Tab is a no-op. Use for shell-style
  path completion, symbol completion, etc.
  """
  @callback on_tab(text :: String.t()) :: String.t()

  @optional_callbacks [on_submit: 3, on_cancel: 1, on_cancel: 2, on_tab: 1]

  @max_title_graphemes 60
  @ellipsis "…"

  @doc "Truncates `title` at #{@max_title_graphemes} graphemes for prompt notices."
  @spec short_title(String.t(), pos_integer()) :: String.t()
  def short_title(title, max_graphemes \\ @max_title_graphemes) when is_binary(title) do
    if String.length(title) > max_graphemes,
      do: String.slice(title, 0, max_graphemes) <> @ellipsis,
      else: title
  end

  @doc "Fits `text` inside `max_bytes` UTF-8 bytes after grapheme truncation."
  @spec fit_title(String.t(), non_neg_integer(), pos_integer()) :: String.t()
  def fit_title(text, max_bytes, max_graphemes \\ @max_title_graphemes) when is_binary(text) do
    short = short_title(text, max_graphemes)

    if byte_size(short) <= max_bytes,
      do: short,
      else: take_bytes(short, max(0, max_bytes - byte_size(@ellipsis))) <> @ellipsis
  end

  @spec take_bytes(String.t(), non_neg_integer()) :: String.t()
  defp take_bytes(text, budget) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({"", 0}, fn grapheme, {acc, bytes} ->
      next = bytes + byte_size(grapheme)
      if next <= budget, do: {:cont, {acc <> grapheme, next}}, else: {:halt, {acc, bytes}}
    end)
    |> elem(0)
  end
end
