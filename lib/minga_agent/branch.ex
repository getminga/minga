defmodule MingaAgent.Branch do
  @moduledoc """
  An immutable snapshot of identified transcript entries.

  Branch creation and switching are aggregate transcript transitions owned by
  `MingaAgent.Session.Transcript`. This value stores only the frozen snapshot
  and its presentation metadata.
  """

  alias MingaAgent.TranscriptEntry
  alias Minga.Core.Plural

  @typedoc "A named conversation branch snapshot."
  @type t :: %__MODULE__{
          name: String.t(),
          entries: [TranscriptEntry.t()],
          created_at: DateTime.t()
        }

  @enforce_keys [:name, :entries, :created_at]
  defstruct [:name, :entries, :created_at]

  @doc "Creates a branch snapshot from identified entries."
  @spec new(String.t(), [TranscriptEntry.t()], DateTime.t()) :: t()
  def new(name, entries, %DateTime{} = created_at) when is_binary(name) and is_list(entries) do
    %__MODULE__{name: name, entries: entries, created_at: created_at}
  end

  @doc "Returns the branch messages in transcript order."
  @spec messages(t()) :: [MingaAgent.Message.t()]
  def messages(%__MODULE__{} = branch), do: Enum.map(branch.entries, & &1.message)

  @doc "Returns the stable entry IDs in branch order."
  @spec entry_ids(t()) :: [pos_integer()]
  def entry_ids(%__MODULE__{} = branch), do: Enum.map(branch.entries, & &1.id)

  @history_only_notice "Rewinds conversation history only; edits stay on disk. Review: SPC a r / SPC a u."
  @stale_notice "This conversation changed. Reopen /branch to pick a turn."

  @doc "Warns that branching rewinds conversation history without reverting file edits on disk."
  @spec history_only_notice() :: String.t()
  def history_only_notice, do: @history_only_notice

  @doc "Explains that a pending `/branch` selection no longer matches the active conversation."
  @spec stale_notice() :: String.t()
  def stale_notice, do: @stale_notice

  @doc "Lists branches with their names, message counts and creation times in the user's local time."
  @spec list([t()], Minga.Log.LocalTime.zone()) :: String.t()
  def list(branches, zone \\ Minga.Log.LocalTime.zone())

  def list([], _zone), do: "No branches. Use /branch <turn_number> to create one."

  def list(branches, zone) do
    branches
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {branch, index} ->
      time = Minga.Log.LocalTime.format_hms(branch.created_at, zone)

      "  #{index}. #{branch.name} (#{Plural.count(Enum.count(branch.entries), "message", "messages")}, created #{time})"
    end)
  end
end
