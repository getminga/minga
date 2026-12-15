defmodule MingaAgent.Test.NullEventLogBackend do
  @moduledoc """
  In-memory `MingaAgent.EventLog.StoreBackend` for tests that exercise `MingaAgent.EventLog`
  admission without testing SQLite persistence.
  """

  @behaviour MingaAgent.EventLog.StoreBackend

  alias MingaAgent.EventLog.TouchedFiles

  @impl true
  def open_writer(_path, _opts), do: {:ok, :atomics.new(1, [])}

  @impl true
  def close(_db), do: :ok

  @impl true
  def load_touched_files(_db), do: {:ok, TouchedFiles.new()}

  @impl true
  def insert(counter, _record), do: {:ok, :atomics.add_get(counter, 1, 1)}

  @impl true
  def delete_before(_db, _cutoff), do: {:ok, 0}
end
