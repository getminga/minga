defmodule MingaEditor.UI.Picker.Sources.McpSetup do
  @moduledoc """
  Async picker source for `:mcp-setup`, letting users connect external MCP harnesses
  (Claude Code, Codex, Antigravity, pi, omp, Cursor, or `.mcp.json`) via `minga-mcp setup`.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Effects.McpSetup, as: McpSetupEffect
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status

  @impl true
  @spec title() :: String.t()
  def title, do: "Connect External Tools (MCP)"

  @impl true
  @spec layout() :: :centered
  def layout, do: :centered

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(_context), do: []

  @impl true
  @spec async_fetch(Context.t()) :: {:ok, [Item.t()], map()} | {:error, String.t()}
  def async_fetch(%Context{} = context) do
    picker_ctx = (context.picker_ui && context.picker_ui.context) || %{}
    project_dir = Map.get(picker_ctx, :project_dir) || context.project_root
    executable = Map.get(picker_ctx, :executable)
    runner = Map.get(picker_ctx, :runner)

    case McpSetupEffect.inspect_setup(
           project_dir: project_dir,
           executable: executable,
           runner: runner
         ) do
      {:ok, report, resolved_exe} ->
        items = build_items(report, project_dir, resolved_exe, runner)
        status_note = build_status_note(report)
        {:ok, items, %{status: status_note}}

      {:error, message} ->
        {:error, message}
    end
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:apply_all, targets, project_dir, exe, runner}, label: label}, state) do
    schedule_apply(state, targets, nil, project_dir, exe, runner, label)
  end

  def on_select(%Item{id: {:apply, id, scope, project_dir, exe, runner}, label: label}, state) do
    schedule_apply(state, [id], scope, project_dir, exe, runner, label)
  end

  def on_select(_item, state), do: state

  @impl true
  @spec empty(Empty.request()) :: Empty.t() | nil
  def empty(%{total: 0}) do
    %Empty{
      title: "No external MCP harnesses detected",
      why: "Run `minga mcp setup --help` in a terminal for manual configuration.",
      rows: [],
      typing?: false
    }
  end

  def empty(%{query: query}) do
    %Empty{
      title: "No harnesses match #{Empty.quoted(query)}",
      why: "Try another filter or clear the query.",
      rows: [],
      typing?: true
    }
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec build_items(map(), String.t() | nil, String.t(), McpSetupEffect.runner() | nil) ::
          [Item.t()]
  defp build_items(report, project_dir, resolved_exe, runner) do
    harnesses = Map.get(report, "harnesses", [])

    # Sort detected harnesses first while keeping canonical order within each group.
    {detected, undetected} = Enum.split_with(harnesses, &(Map.get(&1, "detected") == true))
    ordered = detected ++ undetected

    detected_unregistered_ids =
      for h <- detected,
          Map.get(h, "registered") != true,
          Map.get(h, "kind") != "cli" or Map.get(h, "cli_available") == true do
        Map.fetch!(h, "id")
      end

    connect_all_items =
      case detected_unregistered_ids do
        [_single] ->
          []

        [] ->
          []

        ids ->
          [
            %Item{
              id: {:apply_all, ids, project_dir, resolved_exe, runner},
              label: "Connect all detected tools (#{Enum.join(ids, ", ")})",
              description: "Registers Minga in all detected external harnesses",
              status: Status.new(:ready, "#{length(ids)} ready")
            }
          ]
      end

    harness_items =
      Enum.map(ordered, fn harness ->
        harness_item(harness, project_dir, resolved_exe, runner)
      end)

    connect_all_items ++ harness_items
  end

  @spec harness_item(map(), String.t() | nil, String.t(), McpSetupEffect.runner() | nil) ::
          Item.t()
  defp harness_item(harness, project_dir, resolved_exe, runner) do
    id = Map.fetch!(harness, "id")
    name = Map.get(harness, "name", id)
    scope = Map.get(harness, "selected_scope", "user")
    registered? = Map.get(harness, "registered") == true
    detected? = Map.get(harness, "detected") == true

    %Item{
      id: {:apply, id, scope, project_dir, resolved_exe, runner},
      label: "#{name} (#{scope})",
      description: harness_description(harness),
      status: harness_status(harness, registered?, detected?),
      active: registered?,
      group: if(detected?, do: "Detected", else: "Other")
    }
  end

  @spec harness_description(map()) :: String.t()
  defp harness_description(harness) do
    target = Map.get(harness, "target", "")
    command = Map.get(harness, "command", "")

    case {target, command} do
      {"", ""} -> ""
      {t, ""} -> t
      {"", c} -> c
      {t, c} -> "#{t} (#{c})"
    end
  end

  @spec harness_status(map(), boolean(), boolean()) :: Status.t()
  defp harness_status(_harness, true, _detected?), do: Status.new(:ready, "connected")

  defp harness_status(harness, false, true) do
    if Map.get(harness, "kind") == "cli" and Map.get(harness, "cli_available") != true do
      Status.new(:warn, "CLI missing")
    else
      Status.new(:neutral, "detected")
    end
  end

  defp harness_status(_harness, false, false), do: Status.new(:neutral, "not detected")

  @spec build_status_note(map()) :: String.t()
  defp build_status_note(report) do
    if get_in(report, ["config", "enabled"]) == true do
      "Select an external tool to connect Minga MCP"
    else
      "Select a tool to connect (Note: :mcp_server is currently :off)"
    end
  end

  @spec schedule_apply(
          term(),
          [String.t()],
          String.t() | nil,
          String.t() | nil,
          String.t(),
          McpSetupEffect.runner() | nil,
          String.t()
        ) :: term()
  defp schedule_apply(
         %{effect_scheduler: nil} = state,
         _targets,
         _scope,
         _dir,
         _exe,
         _runner,
         _label
       ) do
    NoticeWorkflow.publish(state, "Cannot run MCP setup: effect scheduler unavailable")
  end

  defp schedule_apply(state, targets, scope, project_dir, exe, runner, label) do
    request =
      McpSetupEffect.apply_request(targets,
        scope: scope,
        project_dir: project_dir,
        executable: exe,
        runner: runner,
        label: label
      )

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _id, _disposition} ->
        NoticeWorkflow.publish(state, "Connecting #{label}...")

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Cannot schedule MCP setup: #{inspect(reason)}")
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish_failure(state, "Cannot schedule MCP setup: #{inspect(reason)}")
  end
end
