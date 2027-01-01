defmodule MingaAgent.Hooks.ModuleRunner do
  @moduledoc """
  Executes Elixir-module hooks without linking them to their caller.

  Module hooks receive the payload map as a single argument and return
  `:allow` or `{:veto, reason}`. A `PreCompact` or `PreBranchSwitch` hook may
  also return `{:summary, text}` to supply the summary itself. A separate
  controller kills the hook on timeout or when the caller exits.
  """

  alias Minga.Extension.CodeLease
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.Result

  @doc "Runs a module hook with a payload map."
  @spec run(Hook.t(), map()) :: Result.t()
  def run(%Hook{type: :module, module: mod, function: fun} = hook, payload_map)
      when is_atom(mod) and is_atom(fun) and is_map(payload_map) do
    caller = self()
    tag = make_ref()

    {controller, ref} =
      spawn_monitor(fn ->
        result =
          await_hook(caller, tag, hook, fn ->
            run_leased_module_hook(hook, mod, fun, payload_map)
          end)

        send(caller, {tag, result})
      end)

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^controller, reason} ->
        hook_exit(hook, reason)
    end
  rescue
    e ->
      Result.veto(
        hook,
        "module hook raised: #{Exception.message(e)}",
        {:failed_to_start, e}
      )
  end

  @spec await_hook(pid(), reference(), Hook.t(), (-> term())) :: Result.t()
  defp await_hook(caller, tag, hook, run_hook) do
    caller_ref = Process.monitor(caller)
    controller = self()
    Process.send_after(controller, {:hook_deadline, tag}, hook.timeout_ms)
    {worker, worker_ref} = spawn_monitor(fn -> send(controller, {tag, run_hook.()}) end)

    receive do
      {^tag, value} ->
        hook_result(hook, value)

      {:DOWN, ^worker_ref, :process, ^worker, reason} ->
        hook_exit(hook, reason)

      {:DOWN, ^caller_ref, :process, ^caller, _reason} ->
        Process.exit(worker, :kill)
        exit(:normal)

      {:hook_deadline, ^tag} ->
        Process.exit(worker, :kill)

        Result.veto(
          hook,
          "#{Hook.event_label(hook.event)} module hook timed out after #{hook.timeout_ms}ms",
          :timeout
        )
    end
  end

  @spec hook_result(Hook.t(), term()) :: Result.t()
  defp hook_result(hook, :allow), do: Result.allow(hook)

  defp hook_result(hook, {:veto, reason}) when is_binary(reason),
    do: Result.veto(hook, reason, {:exit, 1})

  defp hook_result(%Hook{event: event} = hook, {:summary, summary})
       when is_binary(summary) and event in [:pre_compact, :pre_branch_switch],
       do: Result.summary(hook, summary)

  defp hook_result(hook, other) do
    Result.veto(
      hook,
      "module hook returned unexpected value: #{inspect(other)}",
      {:failed_to_start, :bad_return}
    )
  end

  @spec hook_exit(Hook.t(), term()) :: Result.t()
  defp hook_exit(hook, :normal) do
    Result.veto(hook, "module hook exited without responding", {:failed_to_start, :no_response})
  end

  defp hook_exit(hook, reason) do
    Result.veto(hook, "module hook crashed: #{format_crash(reason)}", {:failed_to_start, reason})
  end

  @spec run_leased_module_hook(Hook.t(), module(), atom(), map()) :: term()
  defp run_leased_module_hook(%Hook{extension_source: nil}, mod, fun, payload_map) do
    apply(mod, fun, [payload_map])
  end

  defp run_leased_module_hook(%Hook{extension_source: source}, mod, fun, payload_map)
       when is_atom(source) do
    case CodeLease.lease({:extension, source}, mod, :hook) do
      {:ok, lease} ->
        try do
          apply(mod, fun, [payload_map])
        after
          CodeLease.release(lease)
        end

      {:error, reason} ->
        raise "extension #{source} hook module #{inspect(mod)} unavailable: #{inspect(reason)}"
    end
  end

  @spec format_crash(term()) :: String.t()
  defp format_crash({exception, _stacktrace}) when is_exception(exception) do
    Exception.message(exception)
  end

  defp format_crash(reason), do: inspect(reason)
end
