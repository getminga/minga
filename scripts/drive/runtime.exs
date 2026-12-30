defmodule Drive.Runtime do
  @moduledoc """
  Owns the debug apps for one driver invocation. An instance is tracked before its launcher can spawn, but isn't reachable by MCP until its first frame arrives.
  """
  alias Drive.{Actions, Instance, Profile}

  @type server :: Agent.agent()

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    Agent.start_link(
      fn -> %{owned: %{}, ready: %{}, closing: false, next: 1, captures: :atomics.new(1, [])} end,
      opts
    )
  end

  @spec temp_dir!(String.t()) :: String.t()
  def temp_dir!(prefix), do: private_dir!(System.tmp_dir!(), prefix)

  @spec private_dir!(String.t(), String.t()) :: String.t()
  def private_dir!(parent, prefix) do
    File.mkdir_p!(parent)

    case System.cmd("mktemp", ["-d", Path.join(parent, prefix <> "XXXXXXXX")],
           stderr_to_stdout: true
         ) do
      {path, 0} -> String.trim_trailing(path, "\n")
      {message, _status} -> raise String.trim_trailing(message)
    end
  end

  @spec new_instance(String.t(), String.t(), String.t(), timeout(), server()) :: pid()
  def new_instance(root, workspace, out, timeout, runtime \\ __MODULE__) do
    Agent.get_and_update(runtime, fn
      %{closing: true} = state ->
        {:closed, state}

      state ->
        pid = Instance.new(root, workspace, out, timeout)
        {pid, put_in(state.owned[pid], :launching)}
    end)
    |> ensure_open!()
  end

  @spec stop_instance(pid(), boolean(), server()) :: :ok
  def stop_instance(pid, force \\ false, runtime \\ __MODULE__) do
    Instance.stop(pid, force)
    Agent.update(runtime, fn state -> %{state | owned: Map.delete(state.owned, pid)} end)
  end

  @spec close_launches(server()) :: :ok
  def close_launches(runtime) do
    launching =
      Agent.get_and_update(runtime, fn state ->
        launching = for {pid, :launching} <- state.owned, do: pid
        {launching, %{state | closing: true}}
      end)

    Enum.each(launching, &Instance.stop(&1, true))
  end

  @spec shutdown(server(), boolean()) :: :ok
  def shutdown(runtime, force) do
    owned =
      Agent.get_and_update(runtime, fn state ->
        {state.owned, %{state | closing: true, ready: %{}}}
      end)

    owned
    |> Task.async_stream(fn {pid, phase} -> Instance.stop(pid, force or phase == :launching) end,
      timeout: :infinity
    )
    |> Stream.run()

    Agent.stop(runtime)
  end

  @spec ensure_built!(server(), String.t()) :: :ok
  def ensure_built!(runtime, root) do
    ensure_built!(runtime, root, fn checkout ->
      Profile.build!(checkout, &build_step(runtime, checkout, &1, &2))
    end)
  end

  defp build_step(runtime, root, command, args) do
    env = Map.delete(System.get_env(), "MINGA_DRIVER_SOCKET")
    workspace = temp_dir!("md-build-")

    try do
      owner = new_instance(root, workspace, workspace, :infinity, runtime)

      try do
        case Instance.await_external!(owner, env, command, args, :infinity) do
          0 -> :ok
          _status -> {:error, build_error(Path.join(workspace, "launcher.log"))}
        end
      after
        stop_instance(owner, true, runtime)
      end
    after
      # If shutdown prevented registration, the empty directory has no owner to remove it.
      File.rmdir(workspace)
    end
  end

  defp build_error(path) do
    File.open!(path, [:read, :binary, :raw], fn log ->
      {:ok, size} = :file.position(log, :eof)

      case :file.pread(log, max(0, size - 4_000), 4_000) do
        {:ok, output} -> output
        :eof -> ""
      end
    end)
  end

  @spec ensure_built!(server(), String.t(), (String.t() -> term())) :: :ok
  def ensure_built!(runtime, root, build) do
    :global.trans(
      {{runtime, :build, root}, self()},
      fn ->
        build.(root)
        Profile.check_built!(root)
      end,
      [node()]
    )
  end

  @spec call(map(), String.t(), map()) :: map()
  def call(opts, "launch", args) do
    {checkout, launch} = Map.pop(args, "checkout")
    root = Profile.resolve_checkout(checkout, opts.root)
    Profile.check_launch!(launch)

    if opts.build,
      do: ensure_built!(opts.runtime, root),
      else: Profile.check_built!(root)

    {id, counter} =
      Agent.get_and_update(opts.runtime, fn state ->
        {{Integer.to_string(state.next), state.captures}, %{state | next: state.next + 1}}
      end)

    workspace = Path.join(opts.workspace, "instance-#{id}")
    out = Path.join(opts.out, "instance-#{id}")
    pid = new_instance(root, workspace, out, opts.timeout, opts.runtime)

    try do
      frame = Instance.start(pid, launch)

      details = %{
        "instance" => id,
        "checkout" => root,
        "project" => Path.join(workspace, "project"),
        "output" => out
      }

      publish!(opts.runtime, id, pid, details, counter)
      Actions.reply(Map.merge(details, %{"ok" => true, "frameSeq" => frame["frameSeq"]}))
    rescue
      error ->
        stop_instance(pid, true, opts.runtime)
        reraise error, __STACKTRACE__
    end
  end

  def call(opts, "list_instances", _args) do
    entries = Agent.get(opts.runtime, &Map.values(&1.ready))

    instances =
      for {pid, details, _evidence} <- entries,
          do: Map.put(details, "running", Instance.running?(pid))

    Actions.reply(%{"ok" => true, "instances" => instances})
  end

  def call(%{runtime: runtime}, name, %{"instance" => id} = args) do
    # Keep a pointer action and its following waitFrame together, including when a quit races them.
    :global.trans(
      {{runtime, :instance, id}, self()},
      fn ->
        case Agent.get(runtime, &Map.get(&1.ready, id)) do
          nil ->
            raise ArgumentError, "no instance '#{id}'; launch one, or list_instances"

          {pid, details, evidence} when name == "quit" ->
            Agent.update(runtime, fn state -> %{state | ready: Map.delete(state.ready, id)} end)
            stop_instance(pid, false, runtime)
            Agent.stop(evidence)
            Actions.reply(%{"ok" => true, "output" => details["output"]})

          {pid, details, evidence} ->
            Actions.call(name, args, pid, details["output"], evidence)
        end
      end,
      [node()]
    )
  end

  defp publish!(runtime, id, pid, details, counter) do
    Agent.get_and_update(runtime, fn
      %{closing: true} = state ->
        {:closed, state}

      state ->
        {:ok, evidence} = Agent.start_link(fn -> %{capture_sequence: counter} end)
        ready = Map.put(state.ready, id, {pid, details, evidence})
        {:ok, %{state | ready: ready, owned: Map.put(state.owned, pid, :ready)}}
    end)
    |> ensure_open!()
  end

  defp ensure_open!(:closed), do: raise("the server is shutting down")
  defp ensure_open!(value), do: value
end
