defmodule Minga.Test.Storyboard.Scenarios.Start do
  @moduledoc """
  Registry entries for the `start` journey: launch, opening a project, quitting.

  `start.open_dir.home` is the factory's cold start: `minga .` in a project with no saved session.
  """

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Render

  @doc "Every `start` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("start.new_project",
        reach: "",
        start: [place: :outside, new_project_modal: true],
        recognize: &new_project_modal_open?/1,
        click_reach: [],
        checks: [
          Check.new("window-level New project modal displays title and path", fn model ->
            modal = model.ui.new_project_modal
            assert modal.visible?
            assert modal.title == "New project"
            assert String.ends_with?(modal.path_text, "/pulse-cli")
            assert modal.submit_label == "Create project"
            assert modal.cancel_label == "Cancel"
            assert modal.cancel_key == "Esc"
            model
          end)
        ]
      ),
      Entry.built("start.empty.cua",
        reach: "",
        start: [place: :outside, editing_model: :cua, home_fixture: :outside],
        recognize: fn model ->
          cua_home?(model, :outside) and action_chord(model, "Switch project") == ""
        end,
        click_reach: [],
        checks: [
          Check.new("composer is focused on launch in CUA", fn model ->
            assert model.ui.empty_state.composer_focused?
            assert model.ui.empty_state.composer_focus_hint == ""
            model
          end),
          Check.new("Switch project stays blank in CUA mode", fn model ->
            actions = section(model, :next).items
            assert Enum.find(actions, &(&1.label == "Switch project")).chord == ""
            model
          end)
        ]
      ),
      Entry.built("start.empty.composer",
        reach: "iExplain SPC this SPC project",
        start: [place: :outside, home_fixture: :outside, new_task?: true],
        recognize: fn model ->
          cua_home?(model, :outside) and action_chord(model, "Switch project") != "" and
            model.ui.empty_state.composer_images == []
        end,
        click_reach: [{:gui_action, {:surface_action, 192, 1, "composer_focus", 1}}],
        checks: [
          Check.new("Vim i focuses the composer", fn model ->
            assert model.ui.empty_state.composer_focused?
            assert model.ui.empty_state.composer_focus_hint == ""
            model
          end)
        ]
      ),
      Entry.built("start.empty.composer_image",
        reach: "iExplain SPC this SPC screenshot",
        start: [place: :outside, home_fixture: :outside, home_composer_image: true],
        recognize: fn model ->
          cua_home?(model, :outside) and model.ui.empty_state.composer_images != []
        end,
        click_reach: [{:gui_action, {:surface_action, 192, 1, "composer_focus", 1}}],
        checks: [
          Check.new("Home shows one unsent screenshot", fn model ->
            assert [{_id, "Screenshot.png"}] = model.ui.empty_state.composer_images
            model
          end)
        ]
      ),
      Entry.built("start.empty.fresh",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          home_overrides: [
            provider_status: :installing,
            installing_label: "Installing 2 extensions…"
          ]
        ],
        recognize: fn model ->
          home_view?(model, :outside) and model.ui.empty_state.provider_status == :installing and
            model.ui.empty_state.installing_label == "Installing 2 extensions…"
        end,
        click_reach: [],
        checks: [
          Check.new("fresh home shows calm empty-card copy and installing status", fn model ->
            home = model.ui.empty_state
            assert home.provider_status == :installing
            assert home.installing_label == "Installing 2 extensions…"

            assert_empty(
              model,
              :projects,
              "No projects opened yet. Create or switch to a project above."
            )

            chats = section(model, :recent_chats)
            assert chats.empty == "No conversations yet. Type a prompt to start in Scratch."

            assert [%{id: "action-agent_session_history", kind: :action, label: "All sessions"}] =
                     chats.items

            model
          end)
        ]
      ),
      Entry.built("start.empty.checking_models",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          native_models?: true,
          home_overrides: [provider_status: :installing]
        ],
        recognize: fn model ->
          home_view?(model, :outside) and model.ui.empty_state.provider_status == :installing and
            model.ui.empty_state.installing_label == "Checking models…"
        end,
        click_reach: [],
        checks: [
          Check.new("cold launch home shows Checking models… loading status", fn model ->
            home = model.ui.empty_state
            assert home.provider_status == :installing
            assert home.installing_label == "Checking models…"
            assert home.model_label == ""
            assert home.thinking_label == ""
            model
          end)
        ]
      ),
      Entry.built("start.empty.model_picker",
        reach: "SPC : agent_pick_model ↩",
        start: [
          place: :outside,
          no_projects: true,
          native_models?: true,
          unavailable_model?: true,
          options: [agent_model: "anthropic:claude-sonnet-4-5"],
          home_overrides: [provider_status: :connected]
        ],
        recognize: fn model ->
          Model.open?(model, :empty_state) and Model.open?(model, :picker) and
            model.picker_title == "Models and connections"
        end,
        click_reach: [{:gui_action, {:surface_action, 192, 1, "pick_model", 0}}],
        checks: [
          Check.new(
            "Home model picker marks the current model and badges only the unavailable route",
            fn model ->
              home = model.ui.empty_state
              assert home.provider_status == :connected
              assert home.installing_label == ""
              assert model.picker_title == "Models and connections"
              rows = Map.new(model.ui.picker.items, &{&1.label, &1})

              assert %{group: "Anthropic API", flags: 0x08, status: "", status_tone: :none} =
                       rows["Claude Sonnet 4.5"]

              assert %{group: "OpenAI API", status: "", status_tone: :none} = rows["GPT-4o"]

              assert %{
                       group: "Offline Route",
                       status: "",
                       status_tone: :none,
                       activation_id: 0
                     } = rows["Offline Model"]

              assert Enum.any?(model.ui.picker.item_columns, fn col ->
                       col.primary != "" and col.secondary != "" and col.tertiary != ""
                     end)

              assert [
                       %{
                         group: "Offline Route",
                         status: "Unavailable",
                         status_tone: :error,
                         message: msg
                       }
                     ] = model.ui.picker.group_notices

              assert msg =~ "Temporarily unreachable."

              assert %{
                       group: "Connections",
                       status: "Not signed in",
                       status_tone: :error,
                       description: conn_desc
                     } = rows["Claude (subscription)"]

              assert conn_desc =~ "claude auth login"
              assert conn_desc =~ "Select to re-check."
              refute Enum.any?(model.ui.picker.items, &(&1.group == "Claude (subscription)"))
              assert_focus(model, :picker)
            end
          )
        ]
      ),
      Entry.built("start.empty.no_provider",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          home_overrides: [provider_status: :none, model_label: "", thinking_label: ""]
        ],
        recognize: fn model ->
          home_view?(model, :outside) and model.ui.empty_state.provider_status == :none
        end,
        click_reach: [],
        checks: [
          Check.new("no provider hides model label and shows connect placeholder", fn model ->
            home = model.ui.empty_state
            assert home.provider_status == :none
            assert home.model_label == ""
            assert home.composer_placeholder =~ "connects a provider"
            model
          end)
        ]
      ),
      Entry.built("start.empty",
        reach: "",
        # The recent project has a saved session, so opening it picks up where you left off.
        start: [place: :outside, restored: true, home_fixture: :outside],
        recognize: fn model ->
          home_view?(model, :outside) and not model.ui.empty_state.composer_focused? and
            model.ui.empty_state.provider_status == :connected
        end,
        click_reach: [],
        checks: [
          Check.new(
            "the home shows Outside Home without 'No project here.'",
            &assert_header(&1, "Minga", "")
          ),
          Check.new("recent projects are numbered from 1", &assert_numbered(&1, :projects)),
          Check.new("project rows name actual visit ages and associated work", fn model ->
            assert [%{meta: "today · ◐ 1 working"}, %{meta: "yesterday"}, %{meta: "last week"}] =
                     section(model, :projects).items

            model
          end),
          Check.new("the recent project is preselected", &assert_focused(&1, "project-1")),
          Check.new(
            "the next actions are New project, Switch project and Find a file, with their keys",
            &assert_actions(&1, [
              {"SPC p n", "New project"},
              {"SPC p p", "Switch project"},
              {"SPC f f", "Find a file"}
            ])
          ),
          Check.new("the modeline names the home", &assert_buffer_name/1)
        ]
      ),
      Entry.built("start.open_dir.home.review_unavailable",
        reach: "SPC a r",
        start: [home_fixture: true],
        click_reach: [{:gui_action, {:execute_command, "task_review"}}],
        recognize: fn model ->
          home_view?(model, :project) and
            model.echo == "Open a task and a file to review its changes"
        end,
        checks: [
          Check.new("Review explains what is missing without leaving Project Home", fn model ->
            assert model.focus.surface == :empty_state
            assert is_nil(model.review_text)
            model
          end)
        ]
      ),
      Entry.built("start.open_dir.home.cua",
        reach: "",
        start: [home_fixture: true, editing_model: :cua],
        recognize: &cua_home?(&1, :project),
        click_reach: [],
        checks: [
          Check.new("Project Home in CUA focuses composer and blanks unbound actions", fn model ->
            home = model.ui.empty_state
            assert home.composer_focused?
            actions = section(model, :next).items
            refute Enum.any?(actions, &(&1.label == "Git status"))
            assert Enum.find(actions, &(&1.label == "Switch project")).chord == ""
            model
          end)
        ]
      ),
      Entry.built("start.open_dir.home",
        reach: "",
        start: [home_fixture: true],
        recognize: fn model ->
          home_view?(model, :project) and not model.ui.empty_state.composer_focused?
        end,
        click_reach: [],
        checks: [
          Check.new("the home names the project and its path", &assert_names_root/1),
          Check.new(
            "recent files in the project are numbered from 1",
            &assert_numbered(&1, :recent)
          ),
          Check.new("the repository and recent visit facts are present", fn model ->
            assert_status(model, ~r/^main · 1 changed · last commit 2 h ago$/)

            assert section(model, :recent).title == "Recent files"

            assert Enum.all?(
                     section(model, :recent).items,
                     &Regex.match?(
                       ~r/^(just now|\d+ min ago|\d+ h ago|yesterday|\d+ d ago)$/,
                       &1.meta
                     )
                   )

            model
          end),
          Check.new("the associated local task sits in Recent chats", fn model ->
            chats = section(model, :recent_chats)

            assert [
                     %{label: "Update the project notes", live_state: :working},
                     %{label: "All sessions", kind: :action}
                   ] = chats.items

            assert Enum.map(model.ui.empty_state.sections, & &1.id) == [
                     :next,
                     :recent,
                     :recent_chats
                   ]

            model
          end),
          Check.new(
            "the next actions with their keys, the first one a file search",
            &assert_actions(&1, [
              {"SPC SPC", "Find a file"},
              {"SPC o p", "File tree"},
              {"SPC p p", "Switch project"}
            ])
          ),
          Check.new("the first row is preselected", &assert_focused(&1, "recent-1")),
          Check.new("the modeline names Home without source coordinates", fn model ->
            ids = Enum.map(Model.modeline_segments(model), & &1.id)
            assert :mode in ids
            refute :filetype in ids
            refute :position in ids
            assert_buffer_name(model)
          end)
        ]
      ),
      Entry.built("start.open_dir.restored",
        reach: "",
        start: [restored: true],
        recognize: &restored?/1,
        click_reach: [],
        checks: [
          Check.new(
            "the echo says what came back and names a clean start and the project home",
            &assert_notice(&1, "Restored 1 file from last time", [
              {"SPC q n", "start fresh"},
              {"SPC p h", "project home"}
            ])
          ),
          Check.new("the restored split is back", &assert_split/1)
        ]
      ),
      Entry.pending(
        "start.open_dir.subdir",
        4056,
        "opening a subdirectory goes to the project root"
      ),
      Entry.built("start.onboarding.keys",
        reach: "esc : setup ↩",
        start: [place: :outside, no_projects: true, capabilities: Render.capabilities(:macos)],
        recognize: &onboarding_step?(&1, "keys"),
        click_reach: {:pending, 6096},
        checks: [
          Check.new("Servus. onboarding step 1 shows Keys options and live preview", fn model ->
            onb = model.ui.onboarding
            assert onb.visible?
            assert onb.step_index == 0
            assert Enum.map(onb.steps, & &1.id) == expected_onboarding_steps(onb)
            assert onb.nav.next_label == "Next: Appearance"
            model
          end)
        ]
      ),
      Entry.built("start.onboarding.appearance",
        reach: "esc : setup ↩ ↩",
        start: [place: :outside, no_projects: true, capabilities: Render.capabilities(:macos)],
        recognize: &onboarding_step?(&1, "appearance"),
        click_reach: {:pending, 6096},
        checks: [
          Check.new("Servus. onboarding step 2 shows Appearance and expected CTA", fn model ->
            onb = model.ui.onboarding
            assert onb.visible?
            assert onb.step_index == 1
            assert Enum.map(onb.steps, & &1.id) == expected_onboarding_steps(onb)
            assert onb.nav.next_label == expected_appearance_next_label(onb)
            assert onb.nav.can_back?
            model
          end)
        ]
      ),
      Entry.built("start.onboarding.ai",
        reach: "esc : setup ↩ ↩ ↩",
        start: [place: :outside, no_projects: true, capabilities: Render.capabilities(:macos)],
        recognize: fn model ->
          onboarding_step?(model, "ai") and
            model.ui.onboarding.ai.oauth.status == :idle and
            model.ui.onboarding.ai.gateway.verify_status == :idle
        end,
        click_reach: {:pending, 6173},
        checks: [
          Check.new(
            "Servus. onboarding step 3 shows AI and models, expected CTA, and truthful footnotes",
            fn model ->
              onb = model.ui.onboarding
              assert onb.visible?
              assert onb.step_index == 2
              assert Enum.map(onb.steps, & &1.id) == expected_onboarding_steps(onb)
              assert onb.nav.next_label == expected_ai_next_label(onb)
              assert onb.nav.can_back?
              assert onb.ai.credentials_note != ""
              assert onb.ai.config_preview_footnote =~ "credentials.json"
              assert onb.ai.config_preview_footnote =~ "oauth.json"
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.ai.oauth_waiting",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_ai: :oauth_waiting
        ],
        recognize: fn model ->
          onboarding_step?(model, "ai") and model.ui.onboarding.ai.oauth.status == :waiting
        end,
        click_reach: {:pending, 6173},
        checks: [
          Check.new(
            "Step 3 OAuth waiting shows live waiting status and Cancel action",
            fn model ->
              oauth = model.ui.onboarding.ai.oauth
              assert oauth.status == :waiting
              assert oauth.action_label == "Cancel"
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.ai.oauth_failed",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_ai: :oauth_failed
        ],
        recognize: fn model ->
          onboarding_step?(model, "ai") and model.ui.onboarding.ai.oauth.status == :failed
        end,
        click_reach: {:pending, 6173},
        checks: [
          Check.new("Step 3 OAuth failed shows inline error and Retry sign-in", fn model ->
            oauth = model.ui.onboarding.ai.oauth
            assert oauth.status == :failed
            assert oauth.error != ""
            assert oauth.action_label == "Retry sign-in"
            model
          end)
        ]
      ),
      Entry.built("start.onboarding.ai.gateway_verifying",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_ai: :gateway_verifying
        ],
        recognize: fn model ->
          onboarding_step?(model, "ai") and
            model.ui.onboarding.ai.gateway.verify_status == :verifying
        end,
        click_reach: {:pending, 6173},
        checks: [
          Check.new("Step 3 gateway verifying expands card and disables Verify", fn model ->
            gw = model.ui.onboarding.ai.gateway
            assert gw.expanded?
            assert gw.verify_status == :verifying
            refute gw.can_verify?
            model
          end)
        ]
      ),
      Entry.built("start.onboarding.ai.gateway_failed",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_ai: :gateway_failed
        ],
        recognize: fn model ->
          onboarding_step?(model, "ai") and
            model.ui.onboarding.ai.gateway.verify_status == :failed
        end,
        click_reach: {:pending, 6173},
        checks: [
          Check.new(
            "Step 3 gateway failed shows inline error and Retry verify for HTTPS endpoint",
            fn model ->
              gw = model.ui.onboarding.ai.gateway
              assert gw.expanded?
              assert String.starts_with?(gw.base_url, "https://")
              assert gw.verify_status == :failed
              assert gw.can_verify?
              assert gw.verify_error =~ "HTTP 401"
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.integrations",
        reach: "esc : setup ↩ ↩ ↩ ↩",
        start: [place: :outside, no_projects: true, capabilities: Render.capabilities(:macos)],
        recognize: fn model ->
          onboarding_step?(model, "integrations") and
            model.ui.onboarding.integrations.remote_error == "" and
            model.ui.onboarding.integrations.mcp_mode == :off
        end,
        click_reach: {:pending, 6176},
        checks: [
          Check.new(
            "Servus. onboarding step 4 shows Integrations, Next: Extras CTA, and MCP summary",
            fn model ->
              onb = model.ui.onboarding
              assert onb.visible?
              assert onb.step_index == 3
              assert Enum.map(onb.steps, & &1.id) == expected_onboarding_steps(onb)
              assert onb.nav.next_label == "Next: Extras"
              assert onb.nav.can_back?
              assert onb.integrations.mcp_summary != ""
              assert length(onb.integrations.harnesses) == 4
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.integrations.no_harnesses",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_integrations: :no_harnesses
        ],
        recognize: fn model ->
          onboarding_step?(model, "integrations") and
            model.ui.onboarding.integrations.remote_error == "" and
            model.ui.onboarding.integrations.mcp_mode == :read_only and
            Enum.all?(model.ui.onboarding.integrations.harnesses, &(not &1.detected?))
        end,
        click_reach: {:pending, 6176},
        checks: [
          Check.new(
            "Step 4 with 0 detected harnesses keeps file-backed targets selectable and CLI-backed blocked with install hints",
            fn model ->
              harnesses = model.ui.onboarding.integrations.harnesses
              assert Enum.count(harnesses, & &1.detected?) == 0

              file_backed = Enum.filter(harnesses, &(&1.id in ["antigravity", "cursor"]))
              cli_backed = Enum.filter(harnesses, &(&1.id in ["claude", "codex"]))

              assert length(file_backed) == 2
              assert Enum.all?(file_backed, &(&1.selectable? and not &1.detected?))

              assert length(cli_backed) == 2
              assert Enum.all?(cli_backed, &(not &1.selectable? and &1.install_hint != ""))
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.integrations.invalid_ssh",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_integrations: :invalid_ssh
        ],
        recognize: fn model ->
          onboarding_step?(model, "integrations") and
            model.ui.onboarding.integrations.remote_error != ""
        end,
        click_reach: {:pending, 6176},
        checks: [
          Check.new(
            "Step 4 invalid SSH target disables Add server and shows inline failure text",
            fn model ->
              int = model.ui.onboarding.integrations
              assert int.remote_draft == "not a valid host!!"
              refute int.can_add_remote?
              assert int.remote_error =~ "valid SSH target"
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.extras",
        reach: "esc : setup ↩ ↩ ↩ ↩ ↩",
        start: [place: :outside, no_projects: true, capabilities: Render.capabilities(:macos)],
        recognize: fn model ->
          onboarding_step?(model, "extras") and
            model.ui.onboarding.finish.phase == :idle
        end,
        click_reach: {:pending, 6179},
        checks: [
          Check.new(
            "Servus. onboarding step 5 shows Extras, Finish CTA, and pending ON FINISH checklist",
            fn model ->
              onb = model.ui.onboarding
              assert onb.visible?
              assert onb.step_index == 4
              assert Enum.map(onb.steps, & &1.id) == expected_onboarding_steps(onb)
              assert onb.nav.next_label == "Finish"
              assert onb.nav.can_back?
              assert onb.finish.phase == :idle
              assert length(onb.extras.extensions) == 3
              assert Enum.any?(onb.extras.finish_tasks, &(&1.id == "save_config"))
              assert Enum.any?(onb.extras.finish_tasks, &(&1.id == "apply_config"))
              assert Enum.all?(onb.extras.finish_tasks, &(&1.status == :pending))
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.extras.running",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_extras: :running
        ],
        recognize: fn model ->
          onboarding_step?(model, "extras") and
            model.ui.onboarding.finish.phase == :running
        end,
        click_reach: {:pending, 6179},
        checks: [
          Check.new(
            "Step 5 running locks navigation and shows running ON FINISH task",
            fn model ->
              onb = model.ui.onboarding
              assert onb.finish.phase == :running
              refute onb.nav.can_back?
              refute onb.nav.can_next?
              assert Enum.any?(onb.extras.finish_tasks, &(&1.id == "save_config"))
              assert Enum.any?(onb.extras.finish_tasks, &(&1.id == "apply_config"))
              assert Enum.any?(onb.extras.finish_tasks, &(&1.status == :running))
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.extras.failed",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_extras: :failed
        ],
        recognize: fn model ->
          onboarding_step?(model, "extras") and
            model.ui.onboarding.finish.phase == :failed
        end,
        click_reach: {:pending, 6179},
        checks: [
          Check.new(
            "Step 5 failed shows Retry failed, Continue to Home, and inline task error",
            fn model ->
              onb = model.ui.onboarding
              assert onb.finish.phase == :failed
              assert onb.finish.can_retry?
              assert onb.finish.can_continue_to_home?

              assert Enum.any?(onb.extras.finish_tasks, &(&1.id == "save_config"))
              assert Enum.any?(onb.extras.finish_tasks, &(&1.id == "apply_config"))

              assert Enum.any?(
                       onb.extras.finish_tasks,
                       &(&1.status == :failed and &1.detail != "")
                     )

              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.extras.saved_for_next_launch",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_extras: :saved_for_next_launch
        ],
        recognize: fn model ->
          onboarding_step?(model, "extras") and
            model.ui.onboarding.finish.phase == :completed and
            model.ui.onboarding.finish.apply_outcome == :saved_for_next_launch
        end,
        click_reach: {:pending, 6179},
        checks: [
          Check.new(
            "Step 5 restart-required shows Saved for next launch, restart summary, and Open Home",
            fn model ->
              onb = model.ui.onboarding
              assert onb.finish.phase == :completed
              assert onb.finish.apply_outcome == :saved_for_next_launch
              assert onb.finish.restart_summary != ""
              assert onb.finish.can_open_home?
              assert Enum.any?(onb.extras.finish_tasks, &(&1.status == :saved_for_next_launch))
              model
            end
          )
        ]
      ),
      Entry.built("start.onboarding.extras.success",
        reach: "",
        start: [
          place: :outside,
          no_projects: true,
          capabilities: Render.capabilities(:macos),
          onboarding_extras: :success
        ],
        recognize: fn model ->
          onboarding_step?(model, "extras") and
            model.ui.onboarding.finish.phase == :completed and
            model.ui.onboarding.finish.apply_outcome != :saved_for_next_launch
        end,
        click_reach: {:pending, 6179},
        checks: [
          Check.new(
            "Step 5 success shows completed tasks and Open Home CTA",
            fn model ->
              onb = model.ui.onboarding
              assert onb.finish.phase == :completed
              assert onb.finish.can_open_home?
              assert Enum.all?(onb.extras.finish_tasks, &(&1.status == :done))
              model
            end
          )
        ]
      ),
      Entry.built("start.open_dir.not_project",
        reach: "",
        start: [place: :folder],
        recognize: &home_view?(&1, :folder),
        click_reach: [],
        checks: [
          Check.new(
            "the home says the folder is not a project, in one line",
            &assert_status(&1, ~r/^Not a project/)
          ),
          Check.new(
            "nothing recent yet, said in words",
            &assert_empty(&1, :recent, "Nothing opened here yet.")
          ),
          Check.new(
            "the file tree is the first action",
            &assert_focused(&1, "action-toggle_file_tree")
          )
        ]
      ),
      Entry.built("start.project_switcher.empty",
        reach: "SPC p p",
        # A profile that has never opened a project: no project here, no recent projects, and a project service that knows none.
        start: [place: :outside, no_projects: true],
        recognize: &Model.empty_picker?(&1, ~r/switch project/i, ~r/^No projects yet/),
        checks: [
          Check.new(
            "no known projects says how Minga learns them and offers the next steps",
            fn model ->
              assert_empty_state(model,
                title: "No projects yet.",
                description: "Minga remembers folders you open.",
                actions: [{"SPC p a", "Add a folder"}, {"SPC f f", "Open a file"}]
              )
            end
          ),
          Check.new(
            "the list keys move and run, and esc closes the transient picker",
            fn model ->
              assert model.ui.picker.hints == [{"j k", "move"}, {"↩", "run"}, {"esc", "close"}]
              assert_focus(model, :picker)
            end
          )
        ]
      ),
      Entry.built("start.quit.remote_save",
        start: [remote_scene: :saving],
        reach: "1 SPC q q s",
        recognize: &(&1.minibuffer_prompt == "Saving remote changes…"),
        checks: [
          Check.new("only Cancel quit is available until the write is acknowledged", fn model ->
            assert model.minibuffer_prompt == "Saving remote changes…"
            assert [%{id: "Cancel quit", annotation: "esc"}] = model.ui.minibuffer.candidates
            model
          end)
        ]
      ),
      Entry.built("start.quit.confirm",
        # Open the recent file, leave it unsaved, then quit.
        reach: "1 x SPC q q",
        recognize: &quit_prompt?/1,
        checks: [
          Check.new("the prompt says what is at stake", fn model ->
            assert model.minibuffer_prompt == "Quit Minga? 1 unsaved file"
            model
          end),
          Check.new("s, d and esc name their actions, with no y/n", fn model ->
            choices = Enum.map(model.ui.minibuffer.candidates, &{&1.id, &1.annotation})

            assert choices == [
                     {"Save all and quit", "s"},
                     {"Discard and quit", "d"},
                     {"Cancel", "esc"}
                   ]

            model
          end),
          Check.new("the prompt owns the keyboard", &assert_focus(&1, :prompt))
        ]
      ),
      Entry.pending("start.quit.farewell", 4056, "the one-line farewell")
    ]
  end

  @spec quit_prompt?(Model.t()) :: boolean()
  defp quit_prompt?(%Model{minibuffer_prompt: "Quit Minga?" <> _}), do: true
  defp quit_prompt?(%Model{}), do: false

  @spec new_project_modal_open?(Model.t()) :: boolean()
  defp new_project_modal_open?(%Model{ui: %{new_project_modal: %{visible?: true}}}), do: true
  defp new_project_modal_open?(%Model{}), do: false

  @spec onboarding_open?(Model.t()) :: boolean()
  defp onboarding_open?(%Model{ui: %{onboarding: %{visible?: true}}}), do: true
  defp onboarding_open?(%Model{}), do: false

  @spec onboarding_step?(Model.t(), String.t()) :: boolean()
  defp onboarding_step?(%Model{ui: %{onboarding: %{visible?: true} = onb}}, step_id) do
    case Enum.at(onb.steps, onb.step_index) do
      %{id: ^step_id} -> true
      _other -> false
    end
  end

  defp onboarding_step?(%Model{}, _step_id), do: false

  @spec expected_onboarding_steps(map()) :: [String.t()]
  defp expected_onboarding_steps(_onb),
    do: ["keys", "appearance", "ai", "integrations", "extras"]

  @spec expected_appearance_next_label(map()) :: String.t()
  defp expected_appearance_next_label(_onb), do: "Next: AI and models"

  @spec expected_ai_next_label(map()) :: String.t()
  defp expected_ai_next_label(_onb), do: "Next: Integrations"

  @doc "True when the frame shows the project home for `place`: a project, a folder without markers, or no project."
  @spec home_view?(Model.t(), :project | :folder | :outside) :: boolean()
  def home_view?(%Model{ui: %{empty_state: %{visible?: true, place: place}}} = model, expected) do
    place == expected and not new_project_modal_open?(model) and
      not onboarding_open?(model) and not Model.transient_open?(model)
  end

  def home_view?(%Model{}, _place), do: false

  @spec cua_home?(Model.t(), :project | :folder | :outside) :: boolean()
  defp cua_home?(%Model{ui: %{empty_state: %{composer_focused?: true}}} = model, place) do
    home_view?(model, place)
  end

  defp cua_home?(%Model{}, _place), do: false

  @spec action_chord(Model.t(), String.t()) :: String.t()
  defp action_chord(%Model{} = model, label) do
    case Enum.find(section(model, :next).items, &(&1.label == label)) do
      %{chord: chord} -> chord
      nil -> ""
    end
  end

  # The restored session is plain editing in a split, with the echo saying what came back.
  @spec restored?(Model.t()) :: boolean()
  defp restored?(%Model{echo: echo} = model) when is_binary(echo) do
    String.starts_with?(echo, "Restored ") and model.mode == :normal and
      model.focus.surface == :editor and
      not Model.transient_open?(model)
  end

  defp restored?(%Model{}), do: false

  @spec assert_header(Model.t(), String.t(), String.t()) :: Model.t()
  defp assert_header(%Model{ui: %{empty_state: home}} = model, title, status) do
    assert {home.title, home.status} == {title, status}
    model
  end

  @spec assert_names_root(Model.t()) :: Model.t()
  defp assert_names_root(%Model{ui: %{empty_state: home}} = model) do
    assert home.title != "" and home.title == Path.basename(home.path)
    model
  end

  @spec assert_status(Model.t(), Regex.t()) :: Model.t()
  defp assert_status(%Model{ui: %{empty_state: home}} = model, pattern) do
    assert home.status =~ pattern
    model
  end

  @spec assert_numbered(Model.t(), atom()) :: Model.t()
  defp assert_numbered(%Model{} = model, section_id) do
    keys = model |> section(section_id) |> Map.fetch!(:items) |> Enum.map(& &1.jump_key)
    assert keys != [] and keys == Enum.map(1..length(keys), &Integer.to_string/1)
    model
  end

  @spec assert_actions(Model.t(), [{String.t(), String.t()}]) :: Model.t()
  defp assert_actions(%Model{} = model, expected) do
    actions = model |> section(:next) |> Map.fetch!(:items) |> Enum.map(&{&1.chord, &1.label})
    assert actions == expected
    model
  end

  @spec assert_empty(Model.t(), atom(), String.t()) :: Model.t()
  defp assert_empty(%Model{} = model, section_id, text) do
    assert %{items: [], empty: ^text} = section(model, section_id)
    model
  end

  @spec assert_focused(Model.t(), String.t()) :: Model.t()
  defp assert_focused(%Model{ui: %{empty_state: home}} = model, id) do
    assert home.focused_id == id
    model
  end

  @spec assert_buffer_name(Model.t()) :: Model.t()
  defp assert_buffer_name(%Model{} = model) do
    names = for %{id: :filename, text: text} <- Model.modeline_segments(model), do: text
    assert names == ["*home*"]
    model
  end

  @spec assert_split(Model.t()) :: Model.t()
  defp assert_split(%Model{ui: ui} = model) do
    assert [_one] = ui.split_separators.verticals
    model
  end

  @spec section(Model.t(), atom()) :: map()
  defp section(%Model{ui: %{empty_state: home}}, id) do
    Enum.find(home.sections, &(&1.id == id)) || flunk("no #{id} section in the home")
  end
end
