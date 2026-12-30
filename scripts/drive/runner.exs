defmodule Drive.Runner do
  @moduledoc false

  alias Drive.{Assertions, Instance, Profile, Runtime}

  @type action :: {pos_integer(), map()}
  @type playback :: %{
          assertions: non_neg_integer(),
          passed: non_neg_integer(),
          failures: [String.t()]
        }
  @type play_context :: %{
          instance: pid(),
          driver: module(),
          out: Path.t(),
          file_lines: tuple(),
          timeout_ms: non_neg_integer()
        }

  @callback request(pid(), map()) :: map()
  @callback note(pid(), map()) :: :ok
  @callback exited(pid()) :: String.t() | nil

  @capture_poll_ms 100
  @capture_quiet_ms 150
  @capture_timeout_ms 10_000
  @text_newlines ["\r\n", "\n", "\r"]
  @script_newlines @text_newlines ++
                     ["\v", "\f", "\x1C", "\x1D", "\x1E", "\u0085", "\u2028", "\u2029"]

  @spec parse!(Path.t()) :: [action()]
  def parse!(path) do
    actions =
      path
      |> File.read!()
      |> :binary.split(@script_newlines, [:global])
      |> Stream.with_index(1)
      |> Enum.flat_map(fn {raw, number} ->
        case String.trim(raw) do
          "" -> []
          "#" <> _comment -> []
          line -> [{number, parse_action!(line, path, number)}]
        end
      end)

    case actions do
      [{number, %{"action" => "launch"} = launch} | rest] ->
        if Enum.any?(rest, fn {_line, action} -> action["action"] == "launch" end) do
          raise ArgumentError, "#{path}: launch appears once"
        end

        check_launch!(launch, path, number)
        actions

      _ ->
        raise ArgumentError, "#{path}: the first action is launch"
    end
  end

  defp parse_action!(line, path, number) do
    case JSON.decode(line) do
      {:ok, %{"action" => action} = entry} when is_binary(action) ->
        entry

      {:ok, _other} ->
        raise ArgumentError, ~s(#{path}:#{number}: each line is an object with an "action")

      {:error, reason} ->
        raise ArgumentError, "#{path}:#{number}: not JSON: #{inspect(reason)}"
    end
  end

  defp check_launch!(launch, path, number) do
    Profile.check_launch!(launch)
  rescue
    error in ArgumentError ->
      raise ArgumentError, "#{path}:#{number}: #{Exception.message(error)}"
  end

  @spec run(Path.t(), [action()], pos_integer(), Path.t(), non_neg_integer(), Path.t()) ::
          boolean()
  def run(script_path, [{_line, launch} | actions], instances, out_root, timeout_ms, root) do
    name = script_path |> Path.basename() |> Path.rootname()
    out = Path.join(out_root, name)
    workspace = Runtime.temp_dir!("minga-drive-")
    started_at = now()

    runs =
      try do
        1..instances
        |> Task.async_stream(
          fn number ->
            instance_name = "instance-#{number}"

            run_instance(
              name,
              launch,
              actions,
              root,
              Path.join(workspace, instance_name),
              Path.join(out, instance_name),
              timeout_ms
            )
          end,
          max_concurrency: instances,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, run} -> run end)
      after
        File.rm_rf(workspace)
      end

    passed? = Enum.all?(runs, &(&1.failures == []))
    mark = if passed?, do: "PASS", else: "FAIL"

    IO.puts(
      "#{mark} #{name}: #{instances} instances in #{seconds_since(started_at)} s; output in #{out}"
    )

    runs
    |> Enum.with_index(1)
    |> Enum.each(fn {run, number} ->
      mark = if run.failures == [], do: "pass", else: "fail"

      IO.puts(
        "  instance #{number}: #{mark}, #{run.passed}/#{run.assertions} assertions, #{run.seconds} s"
      )

      Enum.each(run.failures, &IO.puts("    #{&1}"))
    end)

    passed?
  end

  defp run_instance(name, launch, actions, root, workspace, out, timeout_ms) do
    started_at = now()

    result =
      try do
        instance = Runtime.new_instance(root, workspace, out, timeout_ms)

        try do
          Instance.start(instance, launch)

          play(name, actions, %{
            instance: instance,
            driver: Instance,
            out: out,
            file_lines: project_lines(workspace, launch["open"]),
            timeout_ms: timeout_ms
          })
        after
          Runtime.stop_instance(instance)
        end
      rescue
        error -> %{assertions: 0, passed: 0, failures: [exception_text(error)]}
      end

    Map.put(result, :seconds, seconds_since(started_at))
  end

  defp project_lines(_workspace, nil), do: {}

  defp project_lines(workspace, opened) do
    [workspace, "project", opened]
    |> Path.join()
    |> File.read!()
    |> :binary.split(@text_newlines, [:global])
    |> List.to_tuple()
  end

  @doc false
  @spec play(String.t(), [action()], play_context()) :: playback()
  def play(name, actions, context) do
    initial = %{assertions: 0, passed: 0, failures: [], captures: %{}}

    run =
      Enum.reduce_while(actions, initial, fn {number, action}, run ->
        run =
          if action["action"] == "assert", do: %{run | assertions: run.assertions + 1}, else: run

        step(action, number, "#{name}:#{number}", run, context)
      end)

    %{assertions: run.assertions, passed: run.passed, failures: Enum.reverse(run.failures)}
  end

  defp step(action, number, where, run, context) do
    case action["action"] do
      "assert" -> assert_step(action, where, run, context)
      "capture" -> capture_step(action, number, where, run, context)
      kind -> request_step(action, kind, where, run, context)
    end
  rescue
    error -> {:halt, fail(run, exception_text(error))}
  end

  defp assert_step(action, where, run, context) do
    that = action["that"]
    {problem, captures} = script_assertion(that, action, run.captures, context)
    context.driver.note(context.instance, %{"assert" => action, "problem" => problem})
    run = %{run | captures: captures}

    if problem == nil do
      {:cont, %{run | passed: run.passed + 1}}
    else
      note = action["message"]
      suffix = if note in [nil, false, ""], do: "", else: " (#{note})"
      {:cont, fail(run, "#{where}: assert #{that}: #{problem}#{suffix}")}
    end
  end

  defp script_assertion("focus.committedResponder", action, captures, context) do
    case request(context, %{"action" => "captureSummary"}) do
      %{"ok" => true} = observation ->
        problem =
          Assertions.compare_capture_values(Map.put(action, "capture", nil), %{nil => observation})[
            "problem"
          ]

        {problem, captures}

      reply ->
        {"captureSummary failed: #{reply_error(reply)}", captures}
    end
  end

  defp script_assertion("exited", _action, captures, context),
    do: {context.driver.exited(context.instance), captures}

  defp script_assertion("staysBehind", _action, captures, context),
    do: {Assertions.stays_behind(request(context, %{"action" => "placement"})), captures}

  defp script_assertion(_that, action, captures, context),
    do: Assertions.check(action, captures, context.file_lines, context.out)

  defp request_step(action, kind, where, run, context) do
    case request(context, action) do
      %{"ok" => true} -> {:cont, run}
      reply -> {:halt, fail(run, "#{where}: #{kind} failed: #{reply_error(reply)}")}
    end
  end

  defp capture_step(action, number, where, run, context) do
    {name, request} = Map.pop(action, "name")
    name = if name in [nil, false, "", 0, [], %{}], do: "capture-#{number}", else: name
    {expect, request} = Map.pop(request, "expect")
    request = Map.put(request, "path", Path.join(context.out, name))

    if expect in [nil, false, "", 0, [], %{}] do
      case request(context, request) do
        %{"ok" => true} = reply -> {:cont, %{run | captures: remember(run.captures, name, reply)}}
        reply -> {:halt, fail(run, "#{where}: capture failed: #{reply_error(reply)}")}
      end
    else
      capture_expected(request, name, expect, where, run, context)
    end
  end

  defp capture_expected(request, name, expect, where, run, context) do
    rules = Enum.map(expect, &Map.put(&1, "capture", name))
    deadline = now() + min(context.timeout_ms, @capture_timeout_ms)

    observe = fn captures ->
      case request(context, request) do
        %{"ok" => true} = reply ->
          Enum.map_reduce(rules, remember(captures, name, reply), fn rule, captures ->
            Assertions.check(rule, captures, context.file_lines, context.out)
          end)

        reply ->
          raise "#{where}: capture failed: #{reply_error(reply)}"
      end
    end

    {matched?, problems, captures} = poll_capture(observe, run.captures, deadline, nil)
    run = %{run | captures: captures, assertions: run.assertions + length(rules)}

    run =
      if not matched? and Enum.all?(problems, &is_nil/1) do
        fail(run, "#{where}: capture #{name} did not stay matched")
      else
        run
      end

    run =
      Enum.zip_reduce(rules, problems, run, fn rule, problem, run ->
        context.driver.note(context.instance, %{"assert" => rule, "problem" => problem})

        if problem == nil do
          %{run | passed: run.passed + 1}
        else
          fail(run, "#{where}: capture #{name} never matched #{rule["that"]}: #{problem}")
        end
      end)

    if matched?, do: {:cont, run}, else: {:halt, run}
  end

  defp poll_capture(observe, captures, deadline, matched_at) do
    {problems, captures} = observe.(captures)
    now = now()
    matched_at = if Enum.all?(problems, &is_nil/1), do: matched_at || now

    cond do
      matched_at != nil and now - matched_at >= @capture_quiet_ms ->
        {true, problems, captures}

      now >= deadline ->
        {false, problems, captures}

      true ->
        :timer.sleep(@capture_poll_ms)
        poll_capture(observe, captures, deadline, matched_at)
    end
  end

  defp remember(captures, name, reply), do: Map.put(captures, name, Map.get(reply, "editor", %{}))
  defp request(context, request), do: context.driver.request(context.instance, request)
  defp reply_error(reply), do: reply["error"] || "None"
  defp fail(run, message), do: %{run | failures: [message | run.failures]}
  defp now, do: System.monotonic_time(:millisecond)
  defp seconds_since(start), do: :erlang.float_to_binary((now() - start) / 1000, decimals: 1)

  defp exception_text(%module{} = error) do
    "#{module |> Module.split() |> List.last()}: #{Exception.message(error)}"
  end
end
