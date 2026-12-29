defmodule MingaEditor.Remote.Viewer do
  @moduledoc """
  One broker subscriber for one background task. Until the Editor installs the
  exact task and accepts its snapshot, live events wait in this process, not
  in the shared Ingest mailbox. A failed handoff drops the subscription.
  """
  alias Minga.Distribution.Work

  @spec start(pid(), pid(), Work.target()) :: {:ok, pid()} | {:error, term()}
  def start(session, recipient, target) do
    editor = self()

    Task.Supervisor.start_child(Minga.Distribution.Tasks, fn ->
      Process.monitor(editor)
      if editor != recipient, do: Process.monitor(recipient)
      Process.monitor(session)
      if is_map(target), do: Process.monitor(target.owner)

      receive do
        {:installed, ^editor} -> forward(session, recipient, target)
        :retire -> :ok
        {:DOWN, _, :process, _, _} -> :ok
      after
        18_000 -> :ok
      end
    end)
  end

  @spec commit(pid()) :: :ok
  def commit(pid) do
    send(pid, {:installed, self()})
    :ok
  end

  @spec retire(pid()) :: :ok
  def retire(pid) do
    send(pid, :retire)
    :ok
  end

  defp forward(session, recipient, target) do
    receive do
      {:agent_event, ^session, _} = event ->
        if Work.current?(target) do
          send(recipient, event)
          forward(session, recipient, target)
        end

      :retire ->
        :ok

      {:DOWN, _, :process, _, _} ->
        :ok
    end
  end
end
