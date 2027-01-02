defmodule Minga.Test.Storyboard.Scenarios.Edit do
  @moduledoc """
  Registry entries for the `edit` journey: plain editing, the leader which-key and visual selection.

  The factory's cold start is the project home (`start.open_dir.home`); `1` opens the project's file there, which is `edit.plain`.
  """

  import ExUnit.Assertions, only: [assert: 1, refute: 1]
  import Minga.Test.Storyboard.Assertions

  alias Minga.Buffer.EditSource
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Session
  alias MingaAgent.TodoItem

  @search Session.default_file()
  @rich_file "lib/ledger/search/project_search_retry_timeout_policy.ex"
  @rich_companion "lib/ledger/fallback/project_search_retry_timeout_policy.ex"
  @inspection_file "lib/ledger/distinct_directory_with_a_very_long_identity/project_search_retry_timeout_policy.ex"
  @conflict_file "notes-" <> String.duplicate("外部変更", 19) <> ".txt"
  @rich_source Path.join(Session.fixture_project(), @search)
  @external_resource @rich_source
  @rich_content File.read!(@rich_source)
  @rich_edits [
    Session.fixture_edit(
      @search,
      380,
      ~S'"#{label} timed out"',
      ~S'"#{label} timed out after #{div(@search_timeout_ms, 1000)} s"',
      EditSource.minga("limits", "guard")
    ),
    Session.fixture_edit(@search, 37, "30_000", "20_000", :user)
  ]

  @doc "Every `edit` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("edit.modeline.extensions_installing",
        start: [
          extensions: [minga_org: :hex, minga_tools: :hex, minga_knowledge_graph: :hex],
          extension_installs: [pending: [:minga_org, :minga_tools, :minga_knowledge_graph]]
        ],
        reach: "1",
        recognize: &(home?(&1) and installing_segment(&1) != nil and no_cards?(&1)),
        click_reach: [{:gui_action, {:empty_state_activate, "recent-1"}}],
        checks: [
          Check.new("you edit while extensions install: the editor has the keyboard", fn model ->
            model |> assert_focus(:editor) |> assert_mode(:normal)
          end),
          Check.new(
            "the right cluster leads with Installing 3 extensions, which opens the list",
            fn model ->
              assert %{
                       text: "Installing 3 extensions",
                       compact: "Installing 3",
                       icon: :package,
                       target: :extension_list,
                       key: "SPC h e l",
                       label: "minga_org, minga_tools, minga_knowledge_graph"
                     } = installing_segment(model)

              assert [%{id: :installing} | _rest] =
                       model.ui.status_bar.data.modeline_segments.right

              model
            end
          )
        ]
      ),
      Entry.built("edit.plain",
        # Your config's extensions are all installed, so SPC h e l lists them (settings.extensions).
        start: [extensions: Minga.Test.Storyboard.ExtensionFixtures.installed()],
        reach: "1",
        recognize: &plain?/1,
        click_reach: [{:gui_action, {:empty_state_activate, "recent-1"}}],
        explore: :normal,
        checks: [
          Check.new("a resting view: nothing transient, nothing pending", &assert_resting/1),
          Check.new("the editor owns the keyboard", &assert_focus(&1, :editor)),
          Check.new("the mode pill says NORMAL", &assert_mode(&1, :normal)),
          Check.new(
            "modeline segments in design order: mode, file, filetype, position",
            &assert_modeline_order(&1, [:mode, :file, :filetype, :position])
          ),
          Check.new(
            "a narrow window drops filetype, then position; mode and file never drop",
            &assert_drop_order(&1, [:filetype, :position], [:mode, :file])
          )
        ]
      ),
      Entry.built("edit.whichkey.leader",
        reach: "1 SPC (pause)",
        # The mode pill is the mouse's front door.
        click_reach: [
          {:gui_action, {:empty_state_activate, "recent-1"}},
          {:gui_action, {:execute_command, "which_key_open"}}
        ],
        recognize: &which_key?(&1, "SPC"),
        explore: :which_key,
        checks: [
          Check.new("which-key is open on SPC", &assert_which_key(&1, "SPC")),
          Check.new(
            "the editor keeps the keyboard while which-key is open",
            &assert_focus(&1, :editor)
          ),
          Check.new(
            "the exits a, f and SPC are shown",
            &assert_keys_shown(&1, ["a", "f", "SPC"])
          ),
          Check.new("SPC , switches files", &assert_keys_shown(&1, [","])),
          Check.new(
            "groups read like leaves: Title Case, no +",
            &assert_groups_read_like_leaves/1
          ),
          Check.new("the Agent group reads Agent ›", &assert_group(&1, "a", "Agent")),
          Check.new("the optional Git group is absent with the stock keymap", fn model ->
            refute(Enum.any?(model.which_key.entries, &(&1.key == "g")))
            model
          end),
          Check.new(
            "entries read in the designed sections",
            &assert_sections(&1, ["Core", "Workspace", "Often", "Pinned & App"])
          )
        ]
      ),
      Entry.built("edit.visual.single",
        reach: "1 v",
        recognize: &visual_selection?(&1, :chars, 1),
        checks: [
          Check.new(
            "one source character is selected",
            &assert_visual(&1, "VISUAL", :chars, 1, {293, 21})
          )
        ]
      ),
      Entry.built("edit.visual.line",
        reach: "1 0 V j j $",
        recognize: &visual_selection?(&1, :lines),
        checks: [
          Check.new(
            "three whole source lines are selected",
            &assert_visual(&1, "V-LINE", :lines, 3, {295, 21})
          )
        ]
      ),
      Entry.built("edit.visual",
        # Open and settle the real parser before closing two nearby clauses. Open folds off the caret intentionally have no chevron.
        start: [open: true],
        reach: "300G z c 304G z c 294G 0 21l z z v l l l l",
        # A selection in the agent composer is the composer's scenario, not a file's.
        recognize:
          &(&1.mode in [:visual, :visual_line, :visual_block] and not Model.transient_open?(&1) and
              not match?(%{surface: :agent}, &1.focus)),
        checks: [
          Check.new(
            "five source characters are selected",
            &assert_visual(&1, "VISUAL", :chars, 5, {293, 25})
          ),
          Check.new(
            "modeline segments in design order, position as Ln and Col",
            &(&1
              |> assert_modeline_order([:mode, :file, :filetype, :position])
              |> assert_position_line_col())
          )
        ]
      ),
      Entry.built("edit.working.parallel",
        start: [
          rendering: :enabled,
          minga: {:thinking, :in_file},
          tasks: [{"Add tests for the usage-limit classifier", :needs_you}],
          review_task: [id: "limits", title: "Update the usage limit"],
          extra_review_tasks: [[id: "retry", title: "Add retry handling"]],
          review_edits: [
            Session.fixture_edit(
              @search,
              376,
              ~S'"#{label} exited with code #{status}"',
              ~S'"#{label} failed with exit code #{status}"',
              EditSource.minga("limits", "exit-status")
            ),
            Session.fixture_edit(
              @search,
              380,
              ~S'"#{label} timed out"' <> "}",
              ~S'"#{label} timed out after #{div(@search_timeout_ms, 1000)} s"' <> "}",
              EditSource.minga("retry", "guard")
            )
          ],
          modeline_context: [
            companion:
              {"lib/ledger/search/companion.ex", "defmodule Ledger.Search.Companion do\nend\n"},
            todos: [
              %TodoItem{id: "1", description: "Inspect retry handling", status: :done},
              %TodoItem{
                id: "2",
                description: "Update search error messages",
                status: :in_progress
              },
              %TodoItem{id: "3", description: "Run the tests", status: :pending}
            ]
          ]
        ],
        reach: "esc 3 7 7 G 0 2 7 l z z",
        recognize: &parallel_working?/1,
        checks: [
          Check.new(
            "the editor keeps the keyboard while parallel agents work",
            &assert_focus(&1, :editor)
          ),
          Check.new("each cursor chip shows its owning agent short goal label", fn model ->
            labels =
              model.window.minga_cursors
              |> Enum.map(& &1.label)
              |> Enum.sort()

            assert labels == ["Add retry handling", "Update the usage limit"]
            model
          end)
        ]
      ),
      Entry.built("edit.working",
        start: [
          rendering: :enabled,
          minga: {:thinking, :in_file},
          tasks: [{"Add tests for the usage-limit classifier", :needs_you}],
          review_task: [id: "limits", title: "Update the usage limit"],
          # Two actual Minga changes in this source, and a human timeout edit.
          review_edits: [
            Session.fixture_edit(
              @search,
              376,
              ~S'"#{label} exited with code #{status}"',
              ~S'"#{label} failed with exit code #{status}"',
              EditSource.minga("limits", "exit-status")
            ),
            Session.fixture_edit(
              @search,
              380,
              ~S'"#{label} timed out"' <> "}",
              ~S'"#{label} timed out after #{div(@search_timeout_ms, 1000)} s"' <> "}",
              EditSource.minga("limits", "guard")
            ),
            Session.fixture_edit(@search, 37, "30_000", "20_000", :user)
          ],
          modeline_context: [
            companion:
              {"lib/ledger/search/companion.ex", "defmodule Ledger.Search.Companion do\nend\n"},
            todos: [
              %TodoItem{id: "1", description: "Inspect retry handling", status: :done},
              %TodoItem{
                id: "2",
                description: "Update search error messages",
                status: :in_progress
              },
              %TodoItem{id: "3", description: "Run the tests", status: :pending}
            ]
          ]
        ],
        # The source location is inside this fixture's first edit, but outside the separate review journey's edits.
        reach: "esc 3 7 7 G 0 2 7 l z z",
        recognize: &working?/1,
        checks: [
          Check.new(
            "the editor keeps the keyboard while Minga works",
            &assert_focus(&1, :editor)
          ),
          Check.new(
            "the modeline names the exact task, reported plan and current change",
            fn model ->
              facts = Map.new(Model.modeline_segments(model), &{&1.id, &1})

              assert %{target: :agent_tasks, compact: "1"} = facts.needs_you

              assert %{
                       text: "Minga's edit 1 of 2",
                       target: {:next_minga_change, _, _, _, _, _, _}
                     } =
                       facts.change

              assert %{
                       text: "1 working",
                       state: :working,
                       target: {:open_agent_conversation, "limits"},
                       label: label
                     } = facts.minga

              assert label =~ "Update the usage limit"

              model
            end
          ),
          Check.new("the real edit cursor names the working task", fn model ->
            assert %{minga_cursor: %{title: "Update the usage limit", target: target}} =
                     model.window

            assert String.ends_with?(target, ":limits")
            model
          end)
        ]
      ),
      Entry.frontend("chrome.tooltip", "edit.working"),
      Entry.built("edit.external_conflict",
        start: [file_name: @conflict_file, content: "Original notes
", external_conflict: "External notes
"],
        reach: "j",
        recognize: &match?(%{focus: %{surface: :conflict}}, &1),
        checks: [
          Check.new("an ignored key leaves the question and its two choices visible", fn model ->
            assert String.starts_with?(model.minibuffer_prompt, "Changed on disk: notes-外部変更")

            assert Enum.map(model.ui.minibuffer.candidates, &{&1.id, &1.annotation}) == [
                     {"Reload", "r"},
                     {"Keep edits", "k"}
                   ]

            assert_focus(model, :conflict)
          end)
        ]
      ),
      Entry.built("edit.command_line",
        reach: "1 :",
        recognize: &(&1.mode == :command and not Model.open?(&1, :which_key))
      )
    ]
  end

  @doc "State-rich modelines are more specific than the individual recovery and editing scenarios."
  @spec modeline_entries() :: [Entry.t()]
  def modeline_entries do
    [
      Entry.built("edit.modeline.essential",
        start: rich_start(:config),
        reach: "esc g g ] h z z",
        recognize: &rich_modeline?(&1, "config: defaults"),
        checks: [
          Check.new("the whole rank ladder is authored by the real working editor", fn model ->
            assert_rich(model, "config: defaults", true)
          end)
        ]
      ),
      Entry.built("edit.modeline.notice",
        start: rich_start(:config, @inspection_file),
        reach: "esc g g ] h z z /limit_lable ↩",
        recognize: fn model ->
          Model.notice_with_next_steps?(model) and
            Enum.any?(Model.modeline_segments(model), &(&1.id == :needs_you)) and
            Enum.any?(Model.modeline_segments(model), &(&1.id == :problem))
        end,
        checks: [
          Check.new("recovery and the essential editing facts coexist", fn model ->
            assert Enum.any?(Model.modeline_segments(model), &(&1.id == :change))
            assert Enum.any?(Model.modeline_segments(model), &(&1.id == :errors))

            assert_notice(model, "No matches for “limit_lable” in this buffer", [
              {"SPC s p", "search the project"}
            ])
          end)
        ]
      ),
      Entry.built("edit.modeline.inspect",
        start: rich_start(:config, @inspection_file),
        reach: "esc g g ] h z z SPC h m",
        recognize: fn model ->
          # Selection and scrolling may move the heading off screen. Unlike Show diff, this offer has inline links.
          case Model.popover_card(model, :hover) do
            %{focused?: true, actions: [], offer: offer, blocks: blocks} when offer > 0 ->
              Enum.any?(blocks, fn block -> Enum.any?(block.spans, &(&1.link_id > 0)) end)

            _ ->
              false
          end
        end,
        checks: [
          Check.new("the modeline facts open in the ordinary focused hover", fn model ->
            assert Model.open?(model, :hover_popup)
            assert model.focus.surface == :hover_popup
            assert model.mode == :normal
            card = Model.popover_card(model, :hover)

            assert Enum.any?(card.blocks, fn block ->
                     Enum.any?(block.spans, &(&1.link_id > 0))
                   end)

            model
          end)
        ]
      ),
      Entry.built("edit.modeline.checker_failed",
        start: rich_start(:lsp),
        reach: "esc g g ] h z z",
        recognize: &rich_modeline?(&1, "expert failed"),
        checks: [
          Check.new("the failed checker replaces counts, not the editing facts", fn model ->
            assert_rich(model, "expert failed", false)
          end)
        ]
      ),
      Entry.built("edit.modeline.lsp_starting",
        start: [lsp_phase: :starting],
        reach: "1",
        recognize: &(home?(&1) and match?(%{text: "LSP starting"}, lsp_segment(&1))),
        checks: [
          Check.new("startup has an accessible link to LSP info", fn model ->
            assert %{label: "Language server starting", target: :lsp_info} = lsp_segment(model)
            model
          end)
        ]
      ),
      Entry.built("edit.modeline.lsp_running",
        start: [lsp_phase: :ready],
        reach: "1",
        recognize: &(home?(&1) and match?(%{text: "LSP running"}, lsp_segment(&1))),
        checks: [
          Check.new("the running server has an accessible link to LSP info", fn model ->
            assert %{label: "Language server running", target: :lsp_info} = lsp_segment(model)
            model
          end)
        ]
      ),
      Entry.built("edit.modeline.lsp_stopped",
        start: [lsp_phase: :ready],
        reach: "1 SPC c l s",
        recognize: fn model ->
          home?(model) and
            match?(
              %{data: %{language: %{lsp_status: :none}, message: "Stopping expert"}},
              model.ui.status_bar
            )
        end,
        checks: [
          Check.new("stopping the last server removes its modeline segment", fn model ->
            refute lsp_segment(model)
            model
          end)
        ]
      )
    ]
  end

  @spec lsp_segment(Model.t()) :: Minga.RenderModel.UI.StatusBar.Segment.t() | nil
  defp lsp_segment(model), do: Enum.find(Model.modeline_segments(model), &(&1.id == :lsp))

  @spec rich_start(:config | :lsp, String.t()) :: keyword()
  defp rich_start(problem, file \\ @rich_file) do
    [
      file_name: file,
      content: @rich_content,
      minga: {:thinking, :in_file},
      tasks: [{"Add tests for the usage-limit classifier", :needs_you}],
      review_task: [id: "limits", title: "Update the usage limit"],
      review_edits: @rich_edits,
      modeline_context: [
        companion: {@rich_companion, @rich_content},
        todos: [
          %TodoItem{id: "1", description: "Inspect retry handling", status: :done},
          %TodoItem{id: "2", description: "Update the timeout message", status: :in_progress},
          %TodoItem{id: "3", description: "Run the tests", status: :pending}
        ]
      ],
      diagnostics: [
        {file,
         [
           %Diagnostic{
             range: %{start_line: 295, start_col: 15, end_line: 295, end_col: 21},
             severity: :error,
             source: "Expert",
             message: "Invalid column"
           },
           %Diagnostic{
             range: %{start_line: 314, start_col: 41, end_line: 314, end_col: 46},
             severity: :warning,
             source: "Expert",
             message: "Unused variable"
           }
         ]}
      ],
      recovery_problem: problem
    ]
  end

  @spec rich_modeline?(Model.t(), String.t()) :: boolean()
  defp rich_modeline?(%Model{ui: %{status_bar: %{data: %{file: %{name: name}}}}} = model, problem) do
    segments = Model.modeline_segments(model)

    home?(model) and Enum.any?(segments, &(&1.id == :change)) and
      Enum.any?(segments, &(&1.id == :problem and &1.text == problem)) and
      String.contains?(name, Path.basename(@rich_file))
  end

  defp rich_modeline?(%Model{}, _problem), do: false

  @spec assert_rich(Model.t(), String.t(), boolean()) :: Model.t()
  defp assert_rich(model, problem, checked?) do
    segments = Model.modeline_segments(model)
    facts = Map.new(segments, &{&1.id, &1})
    assert %{drop: 0, target: :which_key_open} = facts.mode
    assert %{drop: 0, compact: "1", target: :agent_tasks} = facts.needs_you

    # TUI keeps :filename in the modeline; native GUI omits it while the persistent 32 pt Jump Bar is active (#6807).
    assert model.ui.status_bar.data.file.name =~ Path.basename(@rich_file)

    if Map.has_key?(facts, :filename) do
      assert %{drop: 0, target: :buffer_list, compact: "project…icy.ex  search ●"} =
               facts.filename

      assert facts.filename.label =~ "lib/ledger/search/project_search_retry_timeout_policy.ex"

      # The name first, then its folder as dimmer detail; the folder tells the two policy files apart.
      assert %{
               text: "project_search_retry_timeout_policy.ex ●",
               detail: "lib/ledger/search",
               icon: :file
             } =
               facts.filename
    end

    assert %{drop: 0, target: {:next_minga_change, _, _, _, _, _, _}, text: "Minga's edit 1 of 1"} =
             facts.change

    assert %{drop: 4, text: "main", icon: :branch} = facts.git
    assert %{drop: 5, state: :working, compact: "1"} = facts.minga
    assert %{drop: 0, text: ^problem} = facts.problem
    assert %{drop: 2} = facts.filetype
    assert %{drop: 3} = facts.position

    if checked? do
      assert %{drop: 0, text: "1", target: :diagnostics_list} = facts.errors
      assert %{drop: 6, text: "1"} = facts.warnings
    else
      refute Map.has_key?(facts, :errors)
      refute Map.has_key?(facts, :warnings)
    end

    model
  end

  @spec visual_selection?(Model.t(), :chars | :lines, pos_integer() | nil) :: boolean()
  defp visual_selection?(model, kind, count \\ nil)

  defp visual_selection?(
         %Model{
           mode: :visual,
           ui: %{status_bar: %{data: %{selection: %{mode: kind, size: size}}}}
         } = model,
         kind,
         count
       ) do
    (is_nil(count) or count == size) and not Model.transient_open?(model)
  end

  defp visual_selection?(_model, _kind, _count), do: false

  @spec assert_visual(
          Model.t(),
          String.t(),
          :chars | :lines,
          pos_integer(),
          {non_neg_integer(), non_neg_integer()}
        ) :: Model.t()
  defp assert_visual(model, badge, kind, count, {line, col}) do
    assert %{selection: %{mode: ^kind, size: ^count}, cursor: %{line: ^line, col: ^col}} =
             model.ui.status_bar.data

    assert %{text: ^badge} = Enum.find(Model.modeline_segments(model), &(&1.id == :mode))
    model |> assert_mode(:visual) |> assert_focus(:editor)
  end

  @spec no_cards?(Model.t()) :: boolean()
  defp no_cards?(%Model{ui: %{notifications: %{items: [_ | _]}}}), do: false
  defp no_cards?(%Model{}), do: true

  @spec installing_segment(Model.t()) :: Minga.RenderModel.UI.StatusBar.Segment.t() | nil
  defp installing_segment(model),
    do: Enum.find(Model.modeline_segments(model), &(&1.id == :installing))

  @doc "True for plain editing: the resting home view without Minga working in the file or a pending change."
  @spec plain?(Model.t()) :: boolean()
  def plain?(%Model{} = model) do
    home?(model) and
      not Enum.any?(Model.modeline_segments(model), fn
        %{id: :minga, state: :working} -> true
        %{id: :change} -> true
        _other -> false
      end)
  end

  @spec parallel_working?(Model.t()) :: boolean()
  defp parallel_working?(%Model{window: %{minga_cursors: [_first, _second | _]}} = model),
    do: working?(model)

  defp parallel_working?(%Model{}), do: false

  @spec working?(Model.t()) :: boolean()
  defp working?(%Model{} = model) do
    segments = Model.modeline_segments(model)

    home?(model) and
      Enum.any?(segments, &match?(%{id: :minga, state: :working}, &1)) and
      working_change?(segments)
  end

  # The authored working fixture rests on the first change; navigating to its next change is the in-file Review scenario.
  # Other journeys can still rest outside a change without this fixture's task or reported plan.
  @spec working_change?([map()]) :: boolean()
  defp working_change?(segments) do
    case Enum.find(segments, &(&1.id == :change)) do
      nil ->
        true

      %{text: "Minga's edit 1 of 2"} ->
        Enum.any?(segments, fn
          %{id: :minga, state: :working, label: label} when is_binary(label) ->
            String.contains?(label, "Update the usage limit")

          _other ->
            false
        end)

      _other ->
        false
    end
  end

  @doc "True for the resting home view: Normal mode, nothing transient, nothing pending, the editor focused, and no notice naming next steps."
  @spec home?(Model.t()) :: boolean()
  def home?(%Model{} = model) do
    is_nil(model.review_text) and is_nil(model.help_text) and model.mode == :normal and
      not Model.transient_open?(model) and not Model.key_pending?(model) and
      match?(%{surface: :editor}, model.focus) and not Model.notice_with_next_steps?(model)
  end

  @doc "True when which-key is open on exactly `prefix`."
  @spec which_key?(Model.t(), String.t()) :: boolean()
  def which_key?(%Model{which_key: %{prefix: prefix}}, prefix), do: true
  def which_key?(%Model{}, _prefix), do: false
end
