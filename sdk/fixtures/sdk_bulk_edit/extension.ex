defmodule Minga.TestExtensions.SdkBulkEdit do
  @moduledoc false
  use Minga.Extension

  alias Minga.Buffer
  alias MingaEditor.Extension.EditorAPI

  command(:sdk_bulk_edit_replace, "Replace a multibyte character",
    execute: {__MODULE__, :replace}
  )

  command(:sdk_bulk_edit_batch, "Replace two headings", execute: {__MODULE__, :batch})
  keybind(:normal, "SPC z e", :sdk_bulk_edit_replace, "Replace character")
  keybind(:normal, "SPC z b", :sdk_bulk_edit_batch, "Replace headings")

  @impl true
  def name, do: :sdk_bulk_edit

  @impl true
  def description, do: "Exercises SDK editing commands"

  @impl true
  def version, do: "1.0.0"

  @impl true
  def init(_config), do: {:ok, %{}}

  @spec replace(EditorAPI.state()) :: EditorAPI.state()
  def replace(state) do
    edit(state, &Buffer.apply_edit(&1, 0, 4, 0, 4, "字"))
  end

  @spec batch(EditorAPI.state()) :: EditorAPI.state()
  def batch(state) do
    edit(state, &Buffer.apply_edits(&1, [{{0, 0}, {0, 0}, "+"}, {{1, 0}, {1, 0}, "+"}]))
  end

  @spec edit(EditorAPI.state(), (pid() -> :ok | {:error, term()})) :: EditorAPI.state()
  defp edit(state, apply) do
    case EditorAPI.active_buffer(state) do
      nil -> EditorAPI.notice(state, "No active buffer")
      buffer -> report(state, apply.(buffer))
    end
  end

  @spec report(EditorAPI.state(), :ok | {:error, term()}) :: EditorAPI.state()
  defp report(state, :ok), do: state

  defp report(state, {:error, reason}),
    do: EditorAPI.notice(state, "Edit refused: #{inspect(reason)}")
end
