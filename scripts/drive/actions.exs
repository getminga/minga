defmodule Drive.Actions do
  @moduledoc "Minga Drive's MCP tool catalog, argument validation, and instance actions."

  alias Drive.{Assertions, Instance}

  @tools_path Path.join(__DIR__, "tools.json")
  @external_resource @tools_path
  @tools @tools_path |> File.read!() |> JSON.decode!()
  @schemas Map.new(@tools, fn %{"name" => name, "inputSchema" => schema} -> {name, schema} end)

  @instructions String.trim_trailing(
                  """
                  Drives isolated debug Minga.app instances. Each instance has its own profile and project copy and takes input in its own window, so instances never share the pointer, keyboard focus or screen, and several can run at once.

                  To drive an app, call launch and pass the returned instance id to list_targets. Use a target name from that list to click, hover, scroll or drag (or act for keys and text), capture to see the window, and quit. Input tools wait for the editor to settle before they return unless settle is false.

                  Use expect to verify presented state, such as the active buffer, open windows, or a pane size measured against an earlier named capture. A successful tool call can report passed: false.

                  Launch runs the server's own checkout unless "checkout" names another worktree of the repository: a path inside it, its branch name, or a ticket number in its branch or folder name. Instances from different checkouts can run at once.

                  Target names are surface/role:label, such as filetree/row:lib/ledger or picker/item:project_search.ex, with #n added in visual order when several share a label. A target action fails, sending nothing, when no target has the name or something else covers its centre.

                  For a duplicate label, use targetRef in place of the target name when list_targets provides it. The reference fails without clicking if the control changed. Refresh list_targets to get a new reference.

                  An alert, sheet or popover can expose its controls as named targets, such as alert/button:Cancel. While a modal is open, targets behind it cannot be clicked. Native macOS Open and Save panels expose named controls in list_targets.nativeTargets. Use the tool shown in each entry's `action` field: activate a folder or button, select a file and then activate Open, or set_filename before activating Save. Those controls require macOS Accessibility permission. Split dividers are drag targets, not buttons.
                  """,
                  "\n"
                )

  @input_actions ~w(key keyChord text wheel scroll click hover drag dragStart dragMove dragEnd resize activate select set_filename)
  @position_fields ~w(target x y row col)
  @forward_fields %{
    "activate" => ~w(target),
    "select" => ~w(target targets),
    "set_filename" => ~w(target filename),
    "click" => @position_fields ++ ~w(button count modifiers),
    "hover" => @position_fields ++ ~w(modifiers),
    "scroll" => @position_fields ++ ~w(lines device momentumLines),
    "drag" => ~w(from to by button modifiers steps)
  }

  @typep request_fun :: (pid(), map() -> map())

  @spec tools() :: [map()]
  def tools, do: @tools

  @spec instructions() :: String.t()
  def instructions, do: @instructions

  @spec validate!(term(), term()) :: :ok
  def validate!(name, arguments) do
    case Map.fetch(@schemas, name) do
      {:ok, schema} when is_map(arguments) -> validate_value!(arguments, schema, "arguments")
      {:ok, _schema} -> raise ArgumentError, "arguments must be an object"
      :error -> raise ArgumentError, "unknown tool #{inspect(name)}"
    end
  end

  @doc "Runs a validated instance tool. The caller serializes actions for each instance."
  @spec call(String.t(), map(), pid(), Path.t(), pid()) :: map()
  @spec call(String.t(), map(), pid(), Path.t(), pid(), request_fun()) :: map()
  def call(name, arguments, instance, out, evidence, request \\ &Instance.request/2) do
    dispatch(name, arguments, &request.(instance, &1), out, evidence)
  rescue
    error in [ArgumentError, File.Error, RuntimeError] -> error_result(Exception.message(error))
  end

  @spec reply(map()) :: map()
  def reply(%{"ok" => true} = reply) do
    %{
      "isError" => false,
      "content" => [text_content(JSON.encode!(reply))],
      "structuredContent" => reply
    }
  end

  def reply(reply) do
    case reply["error"] do
      message when is_binary(message) and message != "" -> error_result(message)
      _ -> error_result(JSON.encode!(reply))
    end
  end

  defp validate_value!(value, schema, path) do
    if expected = schema["type"] do
      kinds = List.wrap(expected)

      unless Enum.any?(kinds, &json_type?(value, &1)) do
        reject!(path, "expected #{Enum.join(kinds, " or ")}")
      end
    end

    if choices = schema["enum"] do
      unless value in choices do
        choices = Enum.map_join(choices, ", ", &"'#{&1}'")
        reject!(path, "expected one of [#{choices}]")
      end
    end

    validate_bounds!(value, schema["minimum"], schema["maximum"], path, "must be", "")
    validate_children!(value, schema, path)
  end

  defp json_type?(value, "object"), do: is_map(value)
  defp json_type?(value, "array"), do: is_list(value)
  defp json_type?(value, "string"), do: is_binary(value)
  defp json_type?(value, "boolean"), do: is_boolean(value)
  defp json_type?(value, "number"), do: is_number(value)

  defp json_type?(value, "integer"),
    do: is_integer(value) or (is_float(value) and value == trunc(value))

  defp validate_bounds!(value, minimum, maximum, path, prefix, unit) do
    if minimum != nil and value < minimum,
      do: reject!(path, "#{prefix} at least #{minimum}#{unit}")

    if maximum != nil and value > maximum,
      do: reject!(path, "#{prefix} at most #{maximum}#{unit}")
  end

  defp validate_children!(object, schema, path) when is_map(object) do
    for key <- Map.get(schema, "required", []) do
      unless Map.has_key?(object, key), do: reject!(path, "missing required field '#{key}'")
    end

    properties = Map.get(schema, "properties", %{})
    additional = schema["additionalProperties"]

    if map_size(properties) > 0 or additional != nil do
      Enum.each(object, fn {key, value} ->
        if field = Map.get(properties, key, additional),
          do: validate_value!(value, field, "#{path}.#{key}")
      end)
    end

    :ok
  end

  defp validate_children!(items, schema, path) when is_list(items) do
    minimum = schema["minItems"]
    maximum = schema["maxItems"]
    unique? = schema["uniqueItems"] == true
    size = if minimum != nil or maximum != nil or unique?, do: length(items)

    validate_bounds!(size, minimum, maximum, path, "must have", " items")

    if field = schema["items"] do
      Enum.reduce(items, 0, fn value, index ->
        validate_value!(value, field, "#{path}[#{index}]")
        index + 1
      end)
    end

    if unique? and MapSet.size(MapSet.new(items)) != size,
      do: reject!(path, "items must be unique")

    :ok
  end

  defp validate_children!(_value, _schema, _path), do: :ok

  defp reject!(path, reason), do: raise(ArgumentError, "#{path}: #{reason}")

  defp dispatch("list_targets", arguments, request, _out, _evidence) do
    args = if arguments["all"], do: %{"all" => true}, else: %{}
    args |> Map.put("action", "targets") |> request.() |> warn_on_blocked_modal() |> reply()
  end

  defp dispatch("act", arguments, request, _out, _evidence) do
    action = arguments["action"]

    case action do
      %{"action" => "assert"} ->
        raise ArgumentError, "use expect to check a capture or background placement"

      %{"action" => kind} when kind in ~w(launch capture quit) ->
        raise ArgumentError, "use the #{kind} tool for #{kind}"

      %{"action" => kind} when is_binary(kind) ->
        drive(action, arguments, request)

      _ ->
        raise ArgumentError,
              ~s(action is an object with an "action" field, such as {"action": "key", "keys": "gg"})
    end
  end

  defp dispatch("capture", arguments, request, out, evidence) do
    if arguments["format"] == "summary" do
      if Map.has_key?(arguments, "name"),
        do: raise(ArgumentError, "name is only available for full captures")

      reply(request.(%{"action" => "captureSummary"}))
    else
      capture(arguments["name"], request, out, evidence)
    end
  end

  defp dispatch("expect", %{"that" => ""}, _request, _out, _evidence) do
    raise ArgumentError, "expect: give a field name or staysBehind"
  end

  defp dispatch("expect", %{"that" => "staysBehind"} = arguments, request, _out, _evidence) do
    if Enum.any?(~w(capture value baseline op plus), &Map.has_key?(arguments, &1)) do
      raise ArgumentError,
            "expect: staysBehind checks live placement and takes no comparison arguments"
    end

    case request.(%{"action" => "placement"}) do
      %{"ok" => true} = report ->
        problem = Assertions.stays_behind(report)
        outcome = %{"actual" => is_nil(problem), "expected" => true}
        outcome = if problem, do: Map.put(outcome, "problem", problem), else: outcome
        verdict("staysBehind", outcome, %{"placement" => report})

      failure ->
        reply(failure)
    end
  end

  defp dispatch("expect", arguments, request, _out, evidence) do
    expect_comparison(arguments, request, evidence)
  end

  defp dispatch(name, arguments, request, _out, _evidence) do
    fields = Map.fetch!(@forward_fields, name)
    action = arguments |> Map.take(fields) |> Map.put("action", name)
    drive(action, arguments, request)
  end

  defp warn_on_blocked_modal(
         %{"windows" => [%{"kind" => kind} | _], "targets" => targets} = reply
       )
       when kind in ["alert", "sheet"] do
    if reply["nativeTargets"] in [nil, []] and
         not Enum.any?(targets, &(&1["surface"] == kind and &1["unreachable"] != true)) do
      warning =
        "The open #{kind} is blocking editor targets but exposes no reachable named controls."

      Map.update(reply, "warning", warning, fn
        previous when previous in [nil, ""] -> warning
        previous -> previous <> "\n" <> warning
      end)
    else
      reply
    end
  end

  defp warn_on_blocked_modal(reply), do: reply

  defp drive(%{"action" => kind} = action, arguments, request) do
    case request.(action) do
      %{"ok" => true} = sent ->
        if kind in @input_actions and Map.get(arguments, "settle", true) do
          settle(sent, request.(%{"action" => "waitFrame"}))
        else
          reply(sent)
        end

      failure ->
        failure |> warn_on_missed_target() |> reply()
    end
  end

  defp warn_on_missed_target(%{"error" => error} = reply) when is_binary(error) do
    if String.starts_with?(error, "no target named ") or
         String.contains?(error, " is covered at its centre by ") do
      Map.put(
        reply,
        "error",
        error <>
          ". No input was sent. Refresh list_targets without all for the names you can use now."
      )
    else
      reply
    end
  end

  defp warn_on_missed_target(reply), do: reply

  defp settle(sent, %{"ok" => true} = settled), do: reply(Map.put(sent, "settled", settled))

  defp settle(_sent, settled) do
    error_result(
      "the action was sent, but the editor did not settle: #{Map.get(settled, "error", "None")}"
    )
  end

  defp capture(requested_name, request, out, evidence) do
    sequence = Agent.get(evidence, &Map.fetch!(&1, :capture_sequence))
    number = :atomics.add_get(sequence, 1, 1)
    named? = requested_name not in [nil, ""]
    name = if named?, do: requested_name, else: "capture-#{number}"

    if String.contains?(name, "/") or String.starts_with?(name, ".") do
      raise ArgumentError, "name is a plain file name"
    end

    base = Path.join(out, name)
    path = available_capture_path(base, base, number)

    case request.(%{"action" => "capture", "path" => path}) do
      %{"ok" => true} = result ->
        %{"png" => png_path, "json" => json_path} = result
        files = %{"png" => png_path, "json" => json_path}
        png = File.read!(png_path)
        capture = json_path |> File.read!() |> JSON.decode!() |> Map.put("files", files)

        if named? do
          entry = {snapshot(capture), files}
          Agent.update(evidence, &Map.put(&1, name, entry))
        end

        %{
          "content" => [image_content(png), text_content(JSON.encode!(capture))],
          "structuredContent" => capture,
          "isError" => false
        }

      failure ->
        reply(failure)
    end
  end

  # A dangling symlink also occupies the path; never overwrite it or earlier evidence.
  defp available_capture_path(path, base, suffix) do
    if match?({:ok, _}, File.lstat(path <> ".png")) or
         match?({:ok, _}, File.lstat(path <> ".json")) do
      available_capture_path("#{base}-#{suffix}", base, suffix + 1)
    else
      path
    end
  end

  defp snapshot(%{"editor" => editor, "windows" => windows}),
    do: Map.put(editor, "windows", windows)

  defp expect_comparison(arguments, request, evidence) do
    %{"that" => that} = arguments
    name = arguments["capture"]
    baseline = arguments["baseline"]

    cond do
      name == "" ->
        raise ArgumentError, "expect: capture must be the name of an earlier full capture"

      baseline == "" ->
        raise ArgumentError, "expect: baseline must be the name of an earlier full capture"

      Map.has_key?(arguments, "value") == (baseline != nil) ->
        raise ArgumentError, "expect: give value or baseline, not both"

      true ->
        :ok
    end

    captures = Agent.get(evidence, &Map.take(&1, [name, baseline]))

    for entry <- [name, baseline], entry != nil do
      unless Map.has_key?(captures, entry) do
        raise ArgumentError,
              "expect: no capture named #{inspect(entry)} in this instance; make a named full capture first"
      end
    end

    snapshots = Map.new(captures, fn {key, {state, _files}} -> {key, state} end)
    reference = if baseline, do: {baseline, that}

    with {:ok, snapshots} <- comparison_snapshots(name, snapshots, request) do
      outcome =
        Assertions.compare_capture_values(
          Map.put(arguments, "capture", name),
          snapshots,
          reference
        )

      unless Map.has_key?(outcome, "actual"),
        do: raise(ArgumentError, "expect: #{outcome["problem"]}")

      proof = %{"frameSeq" => snapshots[name]["frameSeq"]}
      proof = add_capture_proof(proof, "capture", name, captures)
      proof = add_capture_proof(proof, "baseline", baseline, captures)
      verdict(that, outcome, proof)
    else
      {:error, failure} -> reply(failure)
    end
  end

  defp comparison_snapshots(nil, snapshots, request) do
    case request.(%{"action" => "captureSummary"}) do
      %{"ok" => true} = capture -> {:ok, Map.put(snapshots, nil, snapshot(capture))}
      failure -> {:error, failure}
    end
  end

  defp comparison_snapshots(_name, snapshots, _request), do: {:ok, snapshots}

  defp add_capture_proof(proof, _kind, nil, _captures), do: proof

  defp add_capture_proof(proof, kind, name, captures) do
    {snapshot, files} = Map.fetch!(captures, name)
    entry = Map.put(files, "name", name)

    entry =
      if kind == "baseline", do: Map.put(entry, "frameSeq", snapshot["frameSeq"]), else: entry

    Map.put(proof, kind, entry)
  end

  defp verdict(that, outcome, proof) do
    %{
      "ok" => true,
      "passed" => not Map.has_key?(outcome, "problem"),
      "that" => that,
      "evidence" => proof
    }
    |> Map.merge(outcome)
    |> reply()
  end

  defp error_result(message), do: %{"isError" => true, "content" => [text_content(message)]}
  defp text_content(text), do: %{"type" => "text", "text" => text}

  defp image_content(png),
    do: %{"type" => "image", "data" => Base.encode64(png), "mimeType" => "image/png"}
end
