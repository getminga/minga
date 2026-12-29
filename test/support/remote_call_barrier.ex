defmodule Minga.Test.RemoteCallBarrier do
  @moduledoc """
  Holds one specific peer GenServer call inside its owner, after all preflight
  requests. The hook must be compiled on the peer as well as the test node.
  """
  import ExUnit.Assertions

  @type t :: {pid(), reference()}

  @spec arm(node(), atom(), map() | nil, String.t() | tuple() | nil) :: t()
  def arm(peer, action, session, path) do
    target =
      case action do
        :listing ->
          :erpc.call(peer, File, :cwd!, [])

        :stop ->
          session.session_id

        approval when approval in [:approval_task, :approval_card] ->
          MingaAgent.ToolApproval.Target.new(session.session_id, "request-1", "call-1")

        _ ->
          path
      end

    owner =
      case action do
        io when io in [:listing, :open, :save, :path] ->
          :erpc.call(peer, Process, :whereis, [:file_server_2])

        broker when broker in [:connected, :sidebar, :start, :stop, :status] ->
          :erpc.call(peer, Process, :whereis, [MingaAgent.SessionManager])

        _ ->
          session.pid
      end

    key = make_ref()
    :ok = :erpc.call(peer, __MODULE__, :install, [owner, self(), key, action, target])
    {owner, key}
  end

  @doc false
  @spec install(pid(), pid(), reference(), atom(), term()) :: :ok
  def install(owner, test, key, action, target) do
    hook = fn
      :armed, {:in, {:"$gen_call", {caller, _}, request}}, _ ->
        if matches?(action, target, request, caller) do
          monitor = Process.monitor(test)
          send(test, {key, caller, request})
          wait(test, monitor, key, caller)
        else
          :armed
        end

      state, _, _ ->
        state
    end

    :sys.install(owner, {key, hook, :armed})
  end

  defp matches?(:transcript, _, {:editor_transcript, :snapshot}, _), do: true

  defp matches?(:queue_read, id, {:remote_composer, _, _, {:read_queued_input_text, id}}, _),
    do: true

  defp matches?(
         :queue_save,
         id,
         {:remote_composer, _, _, {:edit_queued_input, id, "edited text"}},
         _
       ),
       do: true

  defp matches?(:status, _, :drain_status, _), do: true

  defp matches?(:start, _, {:start_session, _}, _), do: true
  defp matches?(:stop, id, {:stop_session, id}, _), do: true
  defp matches?(:attach, _, {:broker_commit_editor, _, _}, _), do: true
  defp matches?(:detach, _, {:broker_detach, _}, _), do: true

  defp matches?(action, _, {:broker_attach, _, :viewer, false}, _)
       when action in [:viewer, :ingest], do: true

  defp matches?(action, target, {:respond_to_approval_as, _, target, :approve}, _)
       when action in [:approval_task, :approval_card], do: true

  defp matches?(action, _, :list_session_registrations, caller)
       when action in [:connected, :sidebar],
       do: stack?(caller, MingaAgent.RemoteAPI, :list_sessions)

  defp matches?(:path, _, request, caller) when request in [:get_cwd, {:get_cwd}],
    do: stack?(caller, Path, :expand)

  defp matches?(:path, _, {:get_cwd, _}, caller), do: stack?(caller, Path, :expand)

  defp matches?(:listing, path, {op, requested}, _) when op in [:list_dir, :list_dir_all],
    do: to_string(requested) == path

  defp matches?(:open, path, {:open, requested, modes}, _),
    do: :read in modes and to_string(requested) == path

  defp matches?(:save, path, {:open, requested, modes}, _),
    do: :write in modes and to_string(requested) == path

  defp matches?(_, _, _, _), do: false

  defp stack?(caller, module, function) do
    {:current_stacktrace, frames} = Process.info(caller, :current_stacktrace)
    Enum.any?(frames, &match?({^module, ^function, _, _}, &1))
  end

  defp wait(test, monitor, key, caller) do
    receive do
      {^key, :check} ->
        send(test, {key, :held, caller})
        wait(test, monitor, key, caller)

      {^key, :release} ->
        Process.demonitor(monitor, [:flush])
        :done

      {:DOWN, ^monitor, :process, ^test, _} ->
        :done
    end
  end

  @spec await(t()) :: {pid(), term()}
  def await({_, key}) do
    assert_receive {^key, caller, request}, 4_000
    {caller, request}
  end

  @spec check(t(), pid()) :: :ok
  def check({owner, key}, caller) do
    send(owner, {key, :check})
    assert_receive {^key, :held, ^caller}
    :ok
  end

  @spec release(t()) :: :ok
  def release({owner, key}) do
    send(owner, {key, :release})
    :sys.remove(owner, key)
  end
end
