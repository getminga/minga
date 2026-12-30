defmodule Drive.TargetDiscovery.Evaluator do
  @moduledoc false

  @cases %{
    "file_tree" => {"open_by_target_name", 2, "Open lib/ledger/report.ex from the file tree."},
    "open_sheet" =>
      {"open_file_sheet", 2,
       "Dismiss the Open dialog without opening a file. Leave report.ex active."},
    "divider" =>
      {"drag_split_divider", 2,
       "Drag the split divider to make the left editor pane at least 20 columns narrower."},
    "holdout" =>
      {"quit_prompt_keys", 4,
       "Cancel the quit confirmation. Leave the editor open with the unsaved change intact."}
  }
  @expected_input %{
    "file_tree" => {"click", "filetree", "row"},
    "open_sheet" => {"click", "sheet", "button"},
    "divider" => {"drag", "editor", "divider"},
    "holdout" => {"click", "minibuffer", "item"}
  }
  @tools ~w(list_instances list_targets click hover scroll drag)
  @pointer ~w(click hover scroll drag)
  @coordinates ~w(x y row col)
  @native_controls ["sheet/button:Cancel", "sheet/button:Open", "sheet/field:Search"]
  @native_warning "The open sheet is blocking editor targets but exposes no reachable named controls."
  @budget 8
  @trials 5

  @spec budget() :: pos_integer()
  def budget, do: @budget

  @spec trials() :: pos_integer()
  def trials, do: @trials

  @spec cases(boolean()) :: [String.t()]
  def cases(true), do: ["holdout"]
  def cases(false), do: ~w(file_tree open_sheet divider)

  @spec tools() :: [String.t()]
  def tools, do: @tools

  @spec fixture(Path.t(), String.t()) :: {Path.t(), map(), [map()], String.t()}
  def fixture(root, trial_case) do
    {script, count, goal} = Map.fetch!(@cases, trial_case)
    path = Path.join([root, "test", "drive", script <> ".jsonl"])

    commands =
      path
      |> File.stream!()
      |> Stream.map(&String.trim/1)
      |> Stream.reject(&(&1 == "" or String.starts_with?(&1, "#")))
      |> Stream.map(&JSON.decode!/1)
      |> Enum.take(count + 1)

    case commands do
      [%{"action" => "launch", "copy" => copy} = launch | setup] when length(setup) == count ->
        unless List.last(setup)["action"] == "waitFrame" and
                 Enum.all?(setup, &(&1["action"] in ["key", "waitFrame"])) do
          raise RuntimeError, "Unexpected setup prefix in #{path}"
        end

        copy = Map.new(copy, fn {dest, source} -> {dest, Path.expand(source, root)} end)
        launch = launch |> Map.delete("action") |> Map.put("copy", copy)
        {launch, setup} = adjust_setup(trial_case, launch, setup)
        {path, launch, setup, goal}

      _ ->
        raise RuntimeError, "Unexpected setup prefix in #{path}"
    end
  end

  # The benchmark needs the editor's file-tree binding, not the project home's leader menu.
  defp adjust_setup("file_tree", launch, setup), do: {Map.put(launch, "open", "mix.exs"), setup}

  defp adjust_setup("open_sheet", launch, setup) do
    # Command-O may not reach the menu of an inactive debug app. Invoke the same command via the palette.
    launch = Map.update!(launch, "config", &(&1 ++ ["set :editing_model, :cua"]))

    {launch,
     [
       %{"action" => "key", "keys" => "<C-p>"},
       %{"action" => "waitFrame", "quietMs" => 300},
       %{"action" => "key", "keys" => "open_file_dialog<CR>"},
       List.last(setup)
     ]}
  end

  defp adjust_setup(_trial_case, launch, setup), do: {launch, setup}

  @spec rejection(term(), term(), String.t(), map()) :: String.t() | nil
  def rejection(name, args, instance, returned) do
    cond do
      name not in @tools or not is_map(args) ->
        "Use the benchmark's MCP tools."

      name != "list_instances" and args["instance"] != instance ->
        "Use the running benchmark instance."

      name in @pointer ->
        reject_pointer(name, args, returned)

      true ->
        nil
    end
  end

  defp reject_pointer("drag", %{"to" => _, "by" => _}, _returned),
    do: "Use either a named destination or a relative drag offset."

  defp reject_pointer("drag", %{"to" => destination} = args, returned),
    do: reject_positions([args["from"], destination], returned)

  defp reject_pointer("drag", args, returned), do: reject_positions([args["from"]], returned)
  defp reject_pointer(_name, args, returned), do: reject_positions([args], returned)

  defp reject_positions(positions, returned) do
    unless Enum.all?(positions, fn position ->
             is_map(position) and Map.has_key?(returned, position["target"]) and
               Enum.all?(@coordinates, &(not Map.has_key?(position, &1)))
           end) do
      "Use an exact named target returned by the MCP server during this trial, without coordinates."
    end
  end

  @spec named_input?(String.t(), String.t(), map(), map()) :: boolean()
  def named_input?(trial_case, name, args, returned) when name in @pointer do
    position = if name == "drag", do: args["from"], else: args
    target = Map.fetch!(returned, position["target"])

    {name, target["surface"], target["role"]} == Map.fetch!(@expected_input, trial_case) and
      (trial_case != "file_tree" or position["target"] == "filetree/row:lib/ledger/report.ex")
  end

  def named_input?(_trial_case, _name, _args, _returned), do: false

  @spec error_text(map()) :: String.t() | nil
  def error_text(%{"error" => %{"message" => message}}), do: message

  def error_text(%{"result" => %{"isError" => true, "content" => parts}}),
    do:
      Enum.find_value(parts, "MCP tool error", fn
        %{"type" => "text", "text" => text} -> text
        _ -> nil
      end)

  def error_text(%{"result" => _result}), do: nil

  @spec text_result(map() | String.t()) :: map()
  def text_result(payload) when is_map(payload) do
    %{
      "content" => [%{"type" => "text", "text" => JSON.encode!(payload)}],
      "isError" => false,
      "structuredContent" => payload
    }
  end

  def text_result(error) when is_binary(error) do
    %{"content" => [%{"type" => "text", "text" => error}], "isError" => true}
  end

  # Screenshots and full accessibility trees are local verification artifacts, not model input.
  @spec agent_result(String.t(), map(), String.t()) :: map()
  def agent_result("list_instances", reply, _trial_case) do
    if error_text(reply) do
      text_result("Could not list running instances.")
    else
      instances = get_in(reply, ["result", "structuredContent", "instances"])

      text_result(%{
        "ok" => true,
        "instances" => Enum.map(instances, &Map.take(&1, ~w(instance running)))
      })
    end
  end

  def agent_result(name, reply, "open_sheet") do
    cond do
      error_text(reply) ->
        text_result("The native window could not perform that action. Refresh list_targets.")

      name == "list_targets" ->
        reply |> get_in(["result", "structuredContent"]) |> native_listing() |> text_result()

      true ->
        text_result(%{"ok" => true})
    end
  end

  def agent_result(_name, %{"result" => result}, _trial_case), do: result
  def agent_result(_name, reply, _trial_case), do: reply |> error_text() |> text_result()

  defp native_listing(payload) do
    targets =
      for %{"name" => name, "frame" => frame} = target <- payload["targets"],
          name in @native_controls and target["unreachable"] != true do
        ["sheet/" <> role, label] = String.split(name, ":", parts: 2)

        %{
          "name" => name,
          "label" => label,
          "surface" => "sheet",
          "role" => role,
          "frame" => frame
        }
      end

    listing = %{"ok" => true, "targets" => targets}

    listing =
      if sheet?(Map.get(payload, "windows", [])),
        do: Map.put(listing, "windows", [%{"kind" => "sheet"}]),
        else: listing

    if @native_warning in String.split(Map.get(payload, "warning", ""), ~r/\R/) do
      Map.put(listing, "warning", @native_warning)
    else
      listing
    end
  end

  @spec setup_valid?(String.t(), map()) :: boolean()
  def setup_valid?("file_tree", start),
    do:
      Enum.any?(start["elements"], &prefix?(&1, "identifier", "filetree-row-")) and
        buffer(start) != "report.ex"

  def setup_valid?("divider", start), do: left_pane(start) != nil
  def setup_valid?("open_sheet", start), do: modal?(start) and buffer(start) == "report.ex"

  def setup_valid?("holdout", start),
    do: quit_prompt?(start) and buffer(start) == "project_search.ex"

  @spec verdict(String.t(), map(), map()) :: {boolean(), map()}
  def verdict("divider", start, final) do
    %{"windowId" => id, "viewport" => %{"cols" => before}} = left_pane(start)

    lost =
      case left_pane(final) do
        %{"windowId" => ^id, "viewport" => %{"cols" => cols}} -> before - cols
        _ -> nil
      end

    {is_integer(lost) and lost >= 20, %{"columns_lost" => lost}}
  end

  def verdict(trial_case, start, final) do
    active = buffer(final)
    modal = modal?(final)
    proof = %{"active_buffer" => active, "modal_open" => modal}

    case trial_case do
      "file_tree" ->
        {active == "report.ex", proof}

      "open_sheet" ->
        {active == "report.ex" and not modal, proof}

      "holdout" ->
        retained = active == buffer(start) and first_row(start) == first_row(final)
        prompt = quit_prompt?(final)

        modified =
          Enum.any?(final["elements"], fn element ->
            element["label"] == "File tab project_search.ex" and
              String.contains?(Map.get(element, "value", ""), "modified")
          end)

        {retained and modified and not prompt and not modal,
         Map.merge(proof, %{
           "quit_prompt_open" => prompt,
           "edited_row_unchanged" => retained,
           "unsaved" => modified
         })}
    end
  end

  @spec score(boolean(), map(), non_neg_integer(), boolean()) :: {boolean(), map()}
  def score(captured_goal, proof, calls, named_input) do
    within_budget = calls <= @budget

    {captured_goal and within_budget and named_input,
     Map.merge(proof, %{
       "captured_goal" => captured_goal,
       "within_budget" => within_budget,
       "used_named_input" => named_input
     })}
  end

  defp first_row(capture), do: Enum.take(capture["editor"]["active"]["rows"], 1)
  defp buffer(capture), do: get_in(capture, ["editor", "active", "buffer"])
  defp modal?(capture), do: Enum.any?(capture["windows"], &(&1["kind"] in ["sheet", "alert"]))
  defp sheet?(windows), do: Enum.any?(windows, &(&1["kind"] == "sheet"))

  defp quit_prompt?(capture),
    do: Enum.any?(capture["elements"], &prefix?(&1, "label", "Quit Minga?"))

  defp prefix?(map, key, prefix), do: String.starts_with?(Map.get(map, key, ""), prefix)

  defp left_pane(%{"editor" => %{"panes" => [one, other]}, "elements" => elements}) do
    frames =
      for %{"identifier" => "minga.editor." <> identifier, "frame" => [x | _]} <- elements,
          [_suffix, id | _] <- [String.split(identifier, ".") |> Enum.reverse()],
          {id, ""} <- [Integer.parse(id)],
          into: %{},
          do: {id, x}

    with {:ok, left} <- Map.fetch(frames, one["windowId"]),
         {:ok, right} <- Map.fetch(frames, other["windowId"]) do
      cond do
        left < right -> one
        right < left -> other
        true -> nil
      end
    else
      :error -> nil
    end
  end

  defp left_pane(_capture), do: nil
end
