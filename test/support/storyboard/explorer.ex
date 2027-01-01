defmodule Minga.Test.Storyboard.Explorer do
  @moduledoc """
  The flow explorer: presses every available key from a built scenario in the real editor and classifies where it lands.

  The keys come from the keymap, never from a hand-written list, so they follow key moves (#4028):

  * from a scenario with `explore: :normal`, every Vim normal binding and every leader binding (`edges/1` presses each full sequence from a fresh editor);
  * from a scenario with `explore: :which_key`, every child of the which-key node the scenario opens, read from the leader trie;
  * the exit table from `docs/design/scenarios.toml` adds the scenario's designed exits.

  Each press starts from a fresh editor driven to the scenario, so one key never leaks into the next. After the press the explorer records the scenario the frame classifies as (or `:unknown` with the frame's signature), then checks the way out: at most three presses of `esc`, or failing that of `q`, must reach a resting view (a `home = true` scenario: plain editing or the project home) with focus back in the window the press started from.

  A handful of leader commands leave the editor's sandbox (quit, spawn test runs, formatters or language servers, touch the global project list or extensions) or block the Editor for seconds (#4101). `skipped_commands/0` lists them with the reason; the explorer reports them as skipped, never as passing.
  """

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Inventory
  alias Minga.Test.Storyboard.Keys
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Scenarios.Edit
  alias Minga.Test.Storyboard.Session

  @skipped %{
    quit_all: "quits the editor",
    reload_config: "reloads the global config for every editor",
    extension_update: "fetches extensions over the network",
    extension_update_all: "fetches extensions over the network",
    test_all: "spawns the project's test runner",
    test_file: "spawns the project's test runner",
    test_at_point: "spawns the project's test runner",
    test_rerun: "spawns the project's test runner",
    lsp_start: "spawns a language server",
    lsp_restart: "spawns a language server",
    project_add: "writes the global known-projects list",
    project_remove: "writes the global known-projects list",
    project_invalidate: "clears the global project cache",
    format_buffer: "spawns the external formatter (mix format)",
    describe_function:
      "blocks the Editor while it loads every module and writes :persistent_term (#4101)"
  }

  @typedoc "Where one key path from a scenario lands."
  @type edge :: %{
          from: String.t(),
          keys: String.t(),
          command: term(),
          to: String.t() | :unknown | :crashed | :skipped,
          signature: String.t(),
          changed?: boolean(),
          silent_errors: [String.t()],
          way_out: :ok | {:stranded, String.t()} | :not_checked
        }

  @typedoc "One key path to press, with the associated command when needed to identify a binding or a skipped action."
  @type probe :: {String.t(), term()}

  @doc "Commands the explorer does not run, with the reason."
  @spec skipped_commands() :: %{atom() => String.t()}
  def skipped_commands, do: @skipped

  @doc "Every key path the explorer presses from the scenario: keymap bindings plus designed exits."
  @spec probes(Entry.t()) :: [probe()]
  def probes(%Entry{} = entry) do
    (keymap_probes(entry) ++ exit_probes(entry))
    |> Enum.uniq_by(fn {keys, _command} -> keys end)
  end

  @doc "Presses every probe from the scenario and returns where each one lands."
  @spec edges(Entry.t()) :: [edge()]
  def edges(%Entry{} = entry), do: edges(entry, Registry.built())

  @doc "Presses each probe, reusing the built registry for classification."
  @spec edges(Entry.t(), [Entry.t()]) :: [edge()]
  def edges(%Entry{} = entry, built) do
    classify = &Registry.classify(&1, built)

    {edges, _baseline} =
      Enum.map_reduce(probes(entry), nil, fn probe, baseline ->
        observe_edge(entry, probe, baseline, classify)
      end)

    edges
  end

  @doc """
  Presses one key path from the scenario and records the edge.

  `baseline` is the scenario's frame before the press (`changed?` compares against it). When absent, use the starting frame of the session that will press the key.
  """
  @spec edge(Entry.t(), probe(), Model.t() | nil) :: edge()
  def edge(%Entry{} = entry, probe, baseline \\ nil) do
    {edge, _baseline} = observe_edge(entry, probe, baseline, &Registry.classify/1)
    edge
  end

  @spec observe_edge(Entry.t(), probe(), Model.t() | nil, (Model.t() -> String.t() | :unknown)) ::
          {edge(), Model.t() | nil}
  defp observe_edge(%Entry{id: id} = entry, {keys, command}, baseline, classify) do
    base = %{
      from: id,
      keys: keys,
      command: command,
      to: :skipped,
      signature: "",
      changed?: false,
      silent_errors: [],
      way_out: :not_checked
    }

    case Map.fetch(@skipped, command) do
      {:ok, reason} -> {%{base | signature: reason}, baseline}
      :error -> press_edge(entry, keys, base, baseline, classify)
    end
  end

  @doc """
  Checks the way out from the session's current state: at most three presses return to a resting view with focus in the starting window. Escape can leave an input field before `q` closes its surface. An open composer completion popup takes one Escape of its own first, as an open question card does.

  `replay` rebuilds the same state for each alternative, since an attempt consumes it; the replayed sessions are stopped afterwards. The caller owns `session`, and may pass its current `model` to save building it again.
  """
  @spec way_out(Session.t(), (-> Session.t()), Model.t() | nil) :: :ok | {:stranded, String.t()}
  def way_out(%Session{} = session, replay, model \\ nil) when is_function(replay, 0) do
    built = Registry.built()
    check_way_out(session, replay, model || Session.model(session), &Registry.classify(&1, built))
  end

  @spec check_way_out(Session.t(), (-> Session.t()), Model.t(), (Model.t() ->
                                                                   String.t() | :unknown)) ::
          :ok | {:stranded, String.t()}
  # Finish deliberately locks navigation while writing. Observe the running frame before
  # waiting for this save to answer, then count every key from the resulting wizard.
  defp check_way_out(
         session,
         replay,
         %Model{ui: %{onboarding: %{visible?: true, finish: %{phase: :running}}}},
         classify
       ) do
    state =
      EditorCase.wait_until(session.ctx, fn state ->
        not match?({:onboarding, %{finish: %{phase: :running}}}, state.shell_runtime.state.modal)
      end)

    check_way_out(session, replay, Session.model(session, state), classify)
  end

  defp check_way_out(session, replay, model, classify) do
    with {:error, by_esc} <- escape(session, "esc", 3, model, classify),
         {:error, by_q} <- with_session(replay, &escape(&1, "q", 3, nil, classify)) do
      case model do
        %Model{
          focus: %{surface: :conflict},
          ui: %{minibuffer: %{candidates: [_, %{id: "Keep edits", annotation: "k"} | _]}}
        } ->
          with_session(replay, fn fresh ->
            returned = fresh |> Session.press("k") |> Session.model()

            if resting_in_home_window?(fresh, returned, classify) do
              :ok
            else
              {:stranded, "k left #{Model.signature(returned)}"}
            end
          end)

        %Model{ui: %{subagent_peek: %{pane: %{editing?: true}}}} ->
          with_session(replay, fn fresh ->
            case fresh |> Session.press("esc") |> escape("q", 2, nil, classify) do
              :ok -> :ok
              {:error, signature} -> {:stranded, "esc q q left #{signature}"}
            end
          end)

        # Escape first closes the composer's completion popup and keeps Insert mode, as slash
        # completion relies on, so the composer's own way out follows that one extra press.
        %Model{
          ui: %{
            agent_chat: %{prompt_completion: %Minga.RenderModel.UI.AgentChat.PromptCompletion{}}
          }
        } ->
          with_session(replay, fn fresh ->
            case fresh |> Session.press("esc") |> escape("esc", 3, nil, classify) do
              :ok -> :ok
              {:error, signature} -> {:stranded, "esc then esc ×3 left #{signature}"}
            end
          end)

        %Model{ui: %{agent_chat: %{pending_question: %Minga.RenderModel.UI.QuestionCard{}}}} ->
          with_session(replay, fn fresh ->
            case fresh |> Session.press("esc esc") |> escape("q", 1, nil, classify) do
              :ok -> :ok
              {:error, signature} -> {:stranded, "esc esc q left #{signature}"}
            end
          end)

        %Model{} ->
          {:stranded, "esc ×3 left #{by_esc}; q ×3 left #{by_q}"}
      end
    end
  end

  @doc "Whether the current model is already a resting view with focus in the session's starting window."
  @spec resting_in_home_window?(Session.t(), Model.t()) :: boolean()
  def resting_in_home_window?(session, model) do
    resting_in_home_window?(session, model, &Registry.classify/1)
  end

  @spec resting_in_home_window?(Session.t(), Model.t(), (Model.t() -> String.t() | :unknown)) ::
          boolean()
  defp resting_in_home_window?(session, model, classify) do
    Registry.resting?(classify.(model)) and
      match?(%{window_id: window} when window == session.home_window, model.focus)
  end

  @doc "Runs `fun` on a fresh session from `start`, then stops that session."
  @spec with_session((-> Session.t()), (Session.t() -> result)) :: result when result: term()
  def with_session(start, fun) when is_function(start, 0) and is_function(fun, 1) do
    session = start.()

    try do
      fun.(session)
    after
      Session.stop(session)
    end
  end

  @spec press_edge(Entry.t(), String.t(), map(), Model.t() | nil, (Model.t() ->
                                                                     String.t() | :unknown)) ::
          {edge(), Model.t() | nil}
  defp press_edge(entry, keys, base, baseline, classify) do
    replay = fn -> entry |> Registry.drive() |> Session.press(keys) end

    with_session(fn -> Registry.drive(entry) end, fn session ->
      baseline = baseline || Session.model(session)
      session = Session.press(session, keys)
      model = Session.model(session)

      edge =
        Map.merge(base, %{
          changed?: baseline.ui != model.ui,
          silent_errors: silent_errors(model),
          to: classify.(model),
          signature: Model.signature(model),
          way_out: edge_way_out(session, replay, baseline, model, classify)
        })

      {edge, baseline}
    end)
  rescue
    error -> {Map.merge(base, %{to: :crashed, signature: Exception.message(error)}), baseline}
  catch
    :exit, reason ->
      {Map.merge(base, %{to: :crashed, signature: Exception.format_exit(reason)}), baseline}
  end

  # A file picker can open a durable split. Only a new file window gets this inverse:
  # neither a transient pane nor focus moving to an existing split qualifies.
  defp edge_way_out(
         session,
         _replay,
         %Model{focus: %{surface: :picker}, ui: %{split_separators: %{verticals: []}}},
         %Model{
           focus: %{surface: :editor, window_id: id},
           ui: %{split_separators: %{verticals: [_]}}
         } = model,
         classify
       )
       when id != session.home_window do
    exits = Inventory.exits(Inventory.fetch!("windows.split"))
    back = Enum.find(exits, &(&1["to"] == "edit.plain" and Inventory.back?(&1)))

    with true <- Edit.home?(model),
         %{"key" => keys} <- back,
         {:ok, steps} when length(steps) <= 3 <- Keys.parse(keys),
         returned <- session |> Session.press(steps) |> Session.model(),
         true <- returned.ui.split_separators.verticals == [],
         true <- resting_in_home_window?(session, returned, classify) do
      :ok
    else
      _ ->
        {:stranded,
         "windows.split did not close back to window #{session.home_window} in three keys"}
    end
  end

  defp edge_way_out(session, replay, _baseline, model, classify),
    do: check_way_out(session, replay, model, classify)

  @spec silent_errors(Model.t()) :: [String.t()]
  defp silent_errors(%Model{ui: %{notifications: %{items: items}}}),
    do: for(%{level: :error, actions: [], title: title} <- items, do: title)

  defp silent_errors(%Model{}), do: []

  @spec escape(Session.t(), String.t(), non_neg_integer(), Model.t() | nil, (Model.t() ->
                                                                               String.t()
                                                                               | :unknown)) ::
          :ok | {:error, String.t()}
  defp escape(session, key, presses, model, classify) do
    model = model || Session.model(session)

    cond do
      resting_in_home_window?(session, model, classify) -> :ok
      presses == 0 -> {:error, Model.signature(model)}
      true -> session |> Session.press(key) |> escape(key, presses - 1, nil, classify)
    end
  end

  @spec keymap_probes(Entry.t()) :: [probe()]
  defp keymap_probes(%Entry{explore: :normal}) do
    normal =
      for {keys, command} <- normal_bindings(), do: {format(keys), command}

    leader =
      for {keys, command} <- leader_bindings(Defaults.leader_trie(), [{32, 0}]),
          do: {format(keys), command}

    [{"SPC (pause)", nil} | normal ++ leader]
  end

  defp keymap_probes(%Entry{explore: :which_key, reach: reach}) do
    # The leader trie is the node after SPC, so the walk starts below the first key.
    # The reach opens the file first (`1` on the home); the which-key path starts at SPC.
    [{:key, 32, 0} | prefix] =
      reach
      |> Keys.parse!()
      |> Enum.reject(&(&1 == :pause))
      |> Enum.drop_while(&(&1 != {:key, 32, 0}))

    node = Enum.reduce(prefix, Defaults.leader_trie(), &child(&2, &1))

    for {key, target} <- children(node) do
      case target do
        {:command, command} -> {format([key]), command}
        {:prefix, _node} -> {format([key]) <> " (pause)", nil}
      end
    end
  end

  defp keymap_probes(%Entry{}), do: []

  @spec exit_probes(Entry.t()) :: [probe()]
  defp exit_probes(%Entry{id: id}) do
    for exit <- id |> Inventory.fetch!() |> Inventory.exits(),
        {:ok, steps} <- [Keys.parse(Map.get(exit, "key", ""))],
        do: {String.trim(exit["key"]), exit_leader_command(steps)}
  end

  @spec exit_leader_command([Keys.step()]) :: atom() | nil
  defp exit_leader_command([{:key, 32, 0} | rest]) do
    keys = for {:key, codepoint, modifiers} <- rest, do: {codepoint, modifiers}

    case Bindings.lookup_sequence(Defaults.leader_trie(), keys) do
      {:command, command, _description} when is_map_key(@skipped, command) -> command
      _other -> nil
    end
  end

  defp exit_leader_command(_steps), do: nil

  @spec normal_bindings() :: [{[Keys.step()], term()}]
  defp normal_bindings do
    for %{scope: :editor, state: :normal, origin: :effective, keys: keys, command: command} <-
          Minga.Test.KeyGrammar.inventory(),
        do: {Enum.map(keys, fn {codepoint, mods} -> {:key, codepoint, mods} end), command}
  end

  @spec leader_bindings(Bindings.node_t(), [{non_neg_integer(), non_neg_integer()}]) ::
          [{[Keys.step()], term()}]
  defp leader_bindings(node, path) do
    Enum.flat_map(children(node), fn
      {{:key, codepoint, mods}, {:command, command}} ->
        [{Enum.map(path, &to_step/1) ++ [{:key, codepoint, mods}], command}]

      {{:key, codepoint, mods}, {:prefix, child}} ->
        leader_bindings(child, path ++ [{codepoint, mods}])
    end)
  end

  @spec to_step({non_neg_integer(), non_neg_integer()}) :: Keys.step()
  defp to_step({codepoint, mods}), do: {:key, codepoint, mods}

  @spec children(Bindings.node_t()) :: [
          {Keys.step(), {:command, term()} | {:prefix, Bindings.node_t()}}
        ]
  defp children(node) do
    for {{codepoint, mods} = key, _label, _kind} <- Bindings.children(node) do
      target =
        case Bindings.lookup(node, key) do
          {:command, command} -> {:command, command}
          {:prefix, child} -> {:prefix, child}
        end

      {{:key, codepoint, mods}, target}
    end
  end

  @spec child(Bindings.node_t(), Keys.step()) :: Bindings.node_t()
  defp child(node, {:key, codepoint, mods}) do
    {:prefix, child} = Bindings.lookup(node, {codepoint, mods})
    child
  end

  @spec format([Keys.step()]) :: String.t()
  defp format(steps), do: Keys.format(steps)
end
