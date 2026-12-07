defmodule MingaEditor.FileTree.EmptyFolder do
  @moduledoc """
  What the file tree says when its folder has nothing in it, and the next steps it offers: a new file or a new folder.

  The builder draws it (`MingaEditor.RenderModel.UI.FileTreeBuilder`), and the file tree's keys run the preselected step (`MingaEditor.Input.FileTreeHandler`), so both read the same steps. Displayed keys come from the active tree scope.
  """

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.PromptKeys
  alias Minga.RenderModel.UI.EmptyList
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder

  @steps [{:tree_new_file, "New file"}, {:tree_new_folder, "New folder"}]

  @doc "The display hint for a command, or an empty string when it has no single-key binding."
  @spec key_hint([{Bindings.key(), atom()}], atom()) :: String.t()
  def key_hint(bindings, command) do
    keys = for {key, ^command} <- bindings, do: key
    PromptKeys.hint_key(keys, true) || ""
  end

  @doc "The empty-state anatomy for the folder at `root`, with `selected` preselected."
  @spec empty_list(String.t() | nil, non_neg_integer(), [{Bindings.key(), atom()}]) ::
          EmptyList.t()
  def empty_list(root, selected, bindings) do
    steps = for {command, label} <- @steps, do: {command, label, key_hint(bindings, command)}

    EmptyStateBuilder.empty_list(
      "#{folder_name(root)} is empty.",
      "Make the first file or folder here.",
      steps,
      selected: selected
    )
  end

  @doc "How many next steps an empty folder offers."
  @spec step_count() :: pos_integer()
  def step_count, do: length(@steps)

  @doc "The command of the step at `index`."
  @spec command_at(non_neg_integer()) :: atom()
  def command_at(index) when is_integer(index) do
    {command, _label} = Enum.at(@steps, index, hd(@steps))
    command
  end

  @doc "Resolves the exact command id echoed by a frontend's empty row."
  @spec fetch_command(String.t()) :: {:ok, atom()} | :error
  def fetch_command(id) do
    Enum.find_value(@steps, :error, fn {command, _label} ->
      if Atom.to_string(command) == id, do: {:ok, command}
    end)
  end

  @spec folder_name(String.t() | nil) :: String.t()
  defp folder_name(nil), do: "This folder"
  defp folder_name(root), do: Path.basename(root) <> "/"
end
