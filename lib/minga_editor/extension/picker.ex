defmodule MingaEditor.Extension.Picker do
  @moduledoc "Opens source-owned pickers from extension editor callbacks."

  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.PickerUI

  @doc """
  Opens a picker so the user can choose an item in an extension.

  Call this from an admitted extension editor callback, such as a registered extension command. Minga passes the original arguments to the picker source, so capture paths or other inputs when opening the picker.

  Implement the public [`MingaEditor.Extension.Picker.Source`](https://hexdocs.pm/minga_sdk/MingaEditor.Extension.Picker.Source.html) callbacks `title/0`, `candidates/2`, and `on_select/3`. Candidate loading and optional previews run outside the editor process. Selection runs after the picker closes and returns the updated editor state. See the [picker guide](https://github.com/getminga/minga/blob/main/docs/EXTENSION_API.md#picker) for pagination and secondary actions.

  ## Pick a note file

  ```elixir
  defmodule MyExtension.NotesPicker do
    @behaviour MingaEditor.Extension.Picker.Source

    alias MingaEditor.Extension.EditorAPI
    alias MingaEditor.Extension.Picker.Item

    @impl true
    def title, do: "Open note"

    @impl true
    def candidates(paths, :start) do
      items = Enum.map(paths, fn path -> %Item{id: path, label: Path.basename(path)} end)
      {:ok, items, :done}
    end

    @impl true
    def preview(%Item{id: path}, _paths), do: {:file, path}

    @impl true
    def on_select(state, %Item{id: path}, _paths), do: EditorAPI.open_file(state, path)
  end
  ```

  From the command callback, return `MingaEditor.Extension.Picker.open(state, MyExtension.NotesPicker, absolute_paths)`.
  """
  @doc minga_help: :extension,
       minga_search: [
         "offer a list of choices",
         "choose an item from an extension picker",
         "choose from search results"
       ],
       minga_examples: [pick_note_file: "Pick a note file"]
  @spec open(EditorAPI.state(), module(), term()) :: EditorAPI.state()
  def open(state, source_module, args) when is_atom(source_module) do
    case InvocationContext.current_source() do
      {:ok, source} ->
        PickerUI.open_extension(state, source_module, source, args)

      :none ->
        raise ArgumentError, "extension pickers must be opened from an admitted editor callback"
    end
  end
end
