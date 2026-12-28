defmodule Minga.SearchPath do
  @moduledoc """
  The folders Minga searches for a program given by name, and the sentence a "not found" message uses to name them.

  Every program lookup reads the same `PATH`, which `Minga.LoginShellPath` settles at startup, so a message that names these folders tells the user exactly where to install a program, or which folder their shell does not add.
  """

  @doc "The absolute folders of a `PATH` value, in search order and without repeats."
  @spec folders(String.t()) :: [String.t()]
  def folders(path) when is_binary(path) do
    path
    |> String.split(":")
    |> Enum.filter(&(Path.type(&1) == :absolute))
    |> Enum.uniq()
  end

  @doc "The folders of this process's `PATH`."
  @spec folders() :: [String.t()]
  def folders, do: folders(System.get_env("PATH", ""))

  @doc """
  A sentence naming the folders that were searched, with the home folder shortened to `~`.

      iex> Minga.SearchPath.looked_in(["/usr/bin", "/bin"])
      "Minga looked in /usr/bin and /bin."
  """
  @spec looked_in([String.t()]) :: String.t()
  def looked_in([]), do: "Minga had no folders to look in, because PATH names none."

  def looked_in(folders) when is_list(folders) do
    "Minga looked in #{folders |> Enum.map(&Minga.UserPaths.collapse_home/1) |> join()}."
  end

  @doc "The sentence for this process's `PATH`."
  @spec looked_in() :: String.t()
  def looked_in, do: looked_in(folders())

  @spec join([String.t()]) :: String.t()
  defp join([only]), do: only

  defp join(folders) do
    {init, [last]} = Enum.split(folders, -1)
    Enum.join(init, ", ") <> " and " <> last
  end
end
