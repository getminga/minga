defmodule Minga.Frontend.Adapter.GUI.OnboardingEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.OnboardingEncoder
  alias Minga.RenderModel.UI.Onboarding
  alias Minga.RenderModel.UI.Onboarding.AppearanceSection
  alias Minga.RenderModel.UI.Onboarding.AiSection
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.EditingModelOption
  alias Minga.RenderModel.UI.Onboarding.ExtensionOption
  alias Minga.RenderModel.UI.Onboarding.ExtrasSection
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias Minga.RenderModel.UI.Onboarding.FinishTask
  alias Minga.RenderModel.UI.Onboarding.FontOption
  alias Minga.RenderModel.UI.Onboarding.Header
  alias Minga.RenderModel.UI.Onboarding.IntegrationsSection
  alias Minga.RenderModel.UI.Onboarding.KeyHint
  alias Minga.RenderModel.UI.Onboarding.KeysSection
  alias Minga.RenderModel.UI.Onboarding.Nav
  alias Minga.RenderModel.UI.Onboarding.PaletteItem
  alias Minga.RenderModel.UI.Onboarding.PreviewRow
  alias Minga.RenderModel.UI.Onboarding.Step
  alias Minga.RenderModel.UI.Onboarding.ThemeOption
  alias Minga.RenderModel.UI.Onboarding.Token

  @golden_path Path.expand(
                 "../../../../../test/fixtures/protocol_golden/beam_to_frontend.json",
                 __DIR__
               )

  test "hidden onboarding matches the golden fixture byte-for-byte" do
    expected = golden_bytes("gui_onboarding.hidden")
    actual = OnboardingEncoder.encode_command(Onboarding.hidden())
    assert actual == expected
  end

  test "visible onboarding matches the keys_vim_macos golden fixture byte-for-byte" do
    expected = golden_bytes("gui_onboarding.keys_vim_macos")

    model = %Onboarding{
      visible?: true,
      step_index: 0,
      steps: [
        %Step{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed?: false},
        %Step{id: "appearance", label: "Appearance", subtitle: "Up next", completed?: false}
      ],
      header: %Header{
        header_subtitle: "Set up once, edit anytime in ~/.config/minga/config.exs.",
        config_path_display: "~/.config/minga/config.exs",
        save_error: "",
        status_label: "1 of 2"
      },
      keys: %KeysSection{
        editing_model: :vim,
        options: [
          %EditingModelOption{
            id: :vim,
            title: "Vim and Doom leader",
            badge: "Recommended",
            description:
              "Modal editing in buffers, SPC as a discoverable mnemonic leader, and single-letter actions in review and agent lists.",
            selected?: true,
            hints: [
              %KeyHint{key: "SPC", label: "leader", tone: :accent},
              %KeyHint{key: "i", label: "compose", tone: :accent},
              %KeyHint{key: "j/k", label: "navigate", tone: :accent},
              %KeyHint{key: "g.", label: "act menu", tone: :accent}
            ]
          },
          %EditingModelOption{
            id: :cua,
            title: "CUA (standard desktop)",
            badge: "No modes",
            description:
              "Type directly anywhere with native macOS shortcuts. Home focuses the prompt composer immediately on launch.",
            selected?: false,
            hints: [
              %KeyHint{key: "⌘P", label: "files", tone: :none},
              %KeyHint{key: "⇧⌘P", label: "palette", tone: :none},
              %KeyHint{key: "⇧⌘N", label: "new project", tone: :none},
              %KeyHint{key: "⌘↩", label: "keep edit", tone: :none}
            ]
          }
        ],
        preview_title: "Live workflow preview",
        preview_badge: "NORMAL · VIM",
        preview_rows: [
          %PreviewRow{description: "Pause to open which-key with live counts", key: "SPC"},
          %PreviewRow{description: "Focus Home composer or enter Insert in a file", key: "i"},
          %PreviewRow{description: "Create a new project with git init", key: "SPC p n"},
          %PreviewRow{description: "Open Minga review beside your code", key: "SPC a r"}
        ],
        palette_title: "Docked which-key (SPC)",
        palette_crumb: "a agent ›",
        palette_items: [
          %PaletteItem{label: "Agent ›", key: "a", muted?: true},
          %PaletteItem{label: "Project ›", key: "p", muted?: true},
          %PaletteItem{label: "New project", key: "p n", muted?: false},
          %PaletteItem{label: "Review", key: "a r", muted?: false}
        ]
      },
      appearance: %AppearanceSection{
        theme: "catppuccin_frappe",
        theme_options: [
          %ThemeOption{
            id: "catppuccin_frappe",
            label: "Catppuccin Frappé",
            description: "Balanced low-glare dark (default)",
            selected?: true
          },
          %ThemeOption{
            id: "catppuccin_latte",
            label: "Catppuccin Latte",
            description: "Warm daylight theme tuned for light contrast",
            selected?: false
          },
          %ThemeOption{
            id: "astrodark",
            label: "AstroDark",
            description: "High-contrast deep charcoal canvas",
            selected?: false
          }
        ],
        font_family: "JetBrains Mono",
        font_options: [
          %FontOption{name: "JetBrains Mono", bundled?: true, installed?: true, selected?: true},
          %FontOption{name: "SF Mono", bundled?: false, installed?: true, selected?: false},
          %FontOption{
            name: "DejaVu Sans Mono",
            bundled?: false,
            installed?: false,
            selected?: false
          }
        ],
        custom_font_selected?: false,
        custom_font_text: "",
        custom_font_focused?: false,
        custom_font_status: :empty,
        custom_font_status_text: "",
        font_size: 14,
        font_ligatures?: true,
        font_zoom_hint: "⌘+ and ⌘- zoom live anytime",
        ligature_sample: "|> -> != <= >= =>",
        sample_lines: []
      },
      config_preview_lines: [
        %ConfigPreviewLine{
          line_number: 1,
          is_active_step?: false,
          twist_kind: :none,
          tokens: [
            %Token{text: "use", tone: :syntax_keyword},
            %Token{text: " Minga.Config", tone: :syntax_module}
          ]
        },
        %ConfigPreviewLine{
          line_number: 2,
          is_active_step?: true,
          twist_kind: :single,
          tokens: [
            %Token{text: "set", tone: :syntax_keyword},
            %Token{text: " :theme", tone: :syntax_constant},
            %Token{text: ", ", tone: :syntax_punctuation},
            %Token{text: ":catppuccin_frappe", tone: :syntax_constant}
          ]
        }
      ],
      nav: %Nav{
        can_back?: false,
        can_next?: true,
        next_label: "Next: Appearance",
        next_key: "↩",
        back_label: "",
        back_key: "",
        skip_label: "Skip with defaults",
        skip_key: "esc",
        footer_move_key: "j/k",
        footer_move_label: "move",
        footer_next_key: "↩",
        footer_next_label: "next"
      }
    }

    assert OnboardingEncoder.encode_command(model) == expected
  end

  test "encode/2 deduplicates unchanged onboarding models via Caches and distinguishes font_selection_seq" do
    caches = Caches.new()
    model = Onboarding.hidden()

    assert {bytes, caches} = OnboardingEncoder.encode(model, caches)
    assert is_binary(bytes)
    assert {nil, ^caches} = OnboardingEncoder.encode(model, caches)

    visible_seq1 = %Onboarding{visible?: true, step_index: 1, font_selection_seq: 1}
    visible_seq2 = %Onboarding{visible?: true, step_index: 1, font_selection_seq: 2}
    assert {bytes1, caches} = OnboardingEncoder.encode(visible_seq1, caches)
    assert is_binary(bytes1)
    assert {bytes2, _caches} = OnboardingEncoder.encode(visible_seq2, caches)
    assert is_binary(bytes2)
    assert bytes1 != bytes2
  end

  test "to_wire/1 supplies inactive ai, finish, integrations, and extras defaults with zero raw secret keys" do
    for model <- [
          Onboarding.hidden(),
          %Onboarding{visible?: true, step_index: 0}
        ] do
      wire = OnboardingEncoder.to_wire(model)

      assert wire.ai == %{
               plugins: [],
               apple_intelligence: %{
                 visible: 0,
                 status: :checking,
                 reason: "",
                 selected: 0,
                 can_toggle: 0,
                 source_label: "",
                 label: ""
               },
               oauth: %{
                 status: :idle,
                 error: "",
                 status_label: "",
                 action_label: ""
               },
               api_key_providers: [],
               saved_api_keys: [],
               gateway: %{
                 expanded: 0,
                 has_existing: 0,
                 existing_guidance: "",
                 name: "",
                 base_url: "",
                 has_token: 0,
                 verify_status: :idle,
                 verify_error: "",
                 validation_error: "",
                 discovered_models: [],
                 manual_models: [],
                 can_verify: 0,
                 has_draft: 0
               },
               credentials_note: "",
               config_preview_footnote: ""
             }

      assert wire.finish == %{
               phase: :idle,
               apply_outcome: :pending,
               status_text: "",
               recovery_text: "",
               restart_summary: "",
               can_retry: 0,
               can_open_home: 0,
               can_continue_to_home: 0
             }

      assert wire.integrations == %{
               mcp_mode: :off,
               mcp_summary: "",
               harnesses: [],
               remote_hosts: [],
               remote_draft: "",
               can_add_remote: 0,
               remote_error: ""
             }

      assert wire.extras == %{
               install_cli: 0,
               cli_already_installed: 0,
               cli_status_note: "",
               approval_mode: :none,
               sandbox_enabled: 0,
               sandbox_available: 0,
               sandbox_status_note: "",
               sandbox_tooltip: "",
               extension_source: :hex,
               extensions: [],
               finish_tasks: []
             }

      assert_no_raw_secret_keys(wire)
    end
  end

  test "golden Step 3 fixtures cover restart pending and save failure with Home disabled" do
    restart_pending = golden_entry("gui_onboarding.ai_restart_pending")
    assert restart_pending["expected"]["StepIndex"] == 2
    assert [_, _, _] = restart_pending["expected"]["Steps"]
    assert restart_pending["expected"]["Ai"]["Gateway"]["HasToken"] == 1
    assert restart_pending["expected"]["Finish"]["Phase"] == 2
    assert restart_pending["expected"]["Finish"]["ApplyOutcome"] == 4
    assert restart_pending["expected"]["Finish"]["CanOpenHome"] == 1
    assert_no_raw_secret_keys(restart_pending["expected"])

    save_failed = golden_entry("gui_onboarding.ai_save_failed_home_disabled")
    assert save_failed["expected"]["StepIndex"] == 2
    assert save_failed["expected"]["Ai"]["AppleIntelligence"]["Visible"] == 0
    assert save_failed["expected"]["Ai"]["Oauth"]["Status"] == 3
    assert save_failed["expected"]["Finish"]["Phase"] == 3
    assert save_failed["expected"]["Finish"]["ApplyOutcome"] == 0
    assert save_failed["expected"]["Finish"]["CanRetry"] == 1
    assert save_failed["expected"]["Finish"]["CanOpenHome"] == 0
    assert save_failed["expected"]["Finish"]["CanContinueToHome"] == 0
    assert_no_raw_secret_keys(save_failed["expected"])
  end

  test "golden Step 4 fixtures preserve distinct remote host ports and harness states" do
    typical = golden_entry("gui_onboarding.integrations_step4_typical")
    assert typical["expected"]["StepIndex"] == 3
    assert [_, _, _, _] = typical["expected"]["Steps"]

    integrations = typical["expected"]["Integrations"]
    assert integrations["McpMode"] == 2
    assert integrations["CanAddRemote"] == 1
    assert integrations["RemoteError"] == ""

    harnesses = integrations["Harnesses"]
    assert [_, _, _, _] = harnesses

    assert Enum.find(harnesses, &(&1["ID"] == "cursor_mcp")) == %{
             "Detected" => 0,
             "ID" => "cursor_mcp",
             "InstallHint" => "",
             "Label" => "Cursor",
             "Result" => 0,
             "ResultDetail" => "",
             "Selectable" => 1,
             "Selected" => 1
           }

    missing_cli = Enum.find(harnesses, &(&1["ID"] == "missing_cli"))
    assert missing_cli["Detected"] == 0
    assert missing_cli["Selectable"] == 0
    assert missing_cli["InstallHint"] != ""
    assert missing_cli["Result"] == 3

    failed = Enum.find(harnesses, &(&1["ID"] == "broken_harness"))
    assert failed["Result"] == 2
    assert failed["ResultDetail"] != ""

    hosts = integrations["RemoteHosts"]

    assert Enum.map(hosts, &{&1["ID"], &1["HasPort"], &1["Port"]}) == [
             {"dev@box", 0, 0},
             {"dev@box:22", 1, 22},
             {"dev@box:2222", 1, 2222}
           ]

    invalid = golden_entry("gui_onboarding.integrations_step4_invalid_remote")
    assert invalid["expected"]["Integrations"]["McpMode"] == 1
    assert invalid["expected"]["Integrations"]["CanAddRemote"] == 0
    assert invalid["expected"]["Integrations"]["RemoteError"] != ""
    assert_no_raw_secret_keys(typical["expected"])
    assert_no_raw_secret_keys(invalid["expected"])
  end

  test "golden Step 5 fixtures cover CLI state, safety modes, extensions, and all 7 ON FINISH task statuses" do
    running = golden_entry("gui_onboarding.extras_step5_running_and_background")
    assert running["expected"]["StepIndex"] == 4
    assert [_, _, _, _, _] = running["expected"]["Steps"]

    extras = running["expected"]["Extras"]
    assert extras["InstallCli"] == 0
    assert extras["CliAlreadyInstalled"] == 1
    assert extras["CliStatusNote"] != ""
    assert extras["ApprovalMode"] == 2
    assert extras["SandboxEnabled"] == 1
    assert extras["SandboxAvailable"] == 0
    assert extras["SandboxStatusNote"] != ""
    assert extras["SandboxTooltip"] != ""
    assert extras["ExtensionSource"] == 0

    extensions = extras["Extensions"]
    assert [_, _] = extensions
    assert Enum.any?(extensions, &(&1["SupportsHex"] == 1 and &1["Recommended"] == 1))
    assert Enum.any?(extensions, &(&1["SupportsHex"] == 0 and &1["SupportedSourcesNote"] != ""))

    tasks = extras["FinishTasks"]
    assert Enum.map(tasks, & &1["Status"]) == [0, 1, 2, 3, 4, 5, 6]
    assert Enum.all?(tasks, &(&1["ID"] != "" and &1["Label"] != ""))

    git_failed = golden_entry("gui_onboarding.extras_step5_git_failed_retry")
    git_extras = git_failed["expected"]["Extras"]
    assert git_extras["InstallCli"] == 1
    assert git_extras["CliAlreadyInstalled"] == 0
    assert git_extras["ApprovalMode"] == 1
    assert git_extras["SandboxAvailable"] == 1
    assert git_extras["ExtensionSource"] == 1
    assert git_failed["expected"]["Finish"]["Phase"] == 3
    assert git_failed["expected"]["Finish"]["ApplyOutcome"] == 3
    assert git_failed["expected"]["Finish"]["CanRetry"] == 1
    assert git_failed["expected"]["Finish"]["CanOpenHome"] == 0
    assert git_failed["expected"]["Finish"]["CanContinueToHome"] == 1

    assert_no_raw_secret_keys(running["expected"])
    assert_no_raw_secret_keys(git_failed["expected"])
  end

  test "encodes active extras section with extension options and all 7 finish task statuses" do
    model = %Onboarding{
      visible?: true,
      step_index: 4,
      steps: [],
      header: %Header{status_label: "5 of 5"},
      keys: %KeysSection{},
      appearance: %AppearanceSection{},
      config_preview_lines: [],
      nav: %Nav{},
      ai: %AiSection{},
      finish: %FinishResult{phase: :running},
      integrations: %IntegrationsSection{},
      extras: %ExtrasSection{
        install_cli?: true,
        cli_already_installed?: false,
        cli_status_note: "Symlinks minga into ~/.local/bin/minga.",
        approval_mode: :all_preserved,
        sandbox_enabled?: true,
        sandbox_available?: false,
        sandbox_status_note: "Sandbox unavailable; running unconfined with warning.",
        sandbox_tooltip: "Uses Seatbelt or bubblewrap.",
        extension_source: :git,
        extensions: [
          %ExtensionOption{
            id: "git_extended",
            label: "GitExtended",
            recommended?: true,
            selected?: true,
            supports_hex?: false,
            supported_sources_note: "Git only until a compatible Hex release is confirmed."
          }
        ],
        finish_tasks: [
          %FinishTask{
            id: "save_config",
            label: "Save config.exs",
            status: :done,
            detail: "Saved"
          },
          %FinishTask{id: "apply_config", label: "Apply settings", status: :running, detail: ""},
          %FinishTask{
            id: "extensions",
            label: "Save extensions",
            status: :saved_for_next_launch,
            detail: "Saved for next launch"
          },
          %FinishTask{
            id: "ssh_bootstrap",
            label: "Bootstrap remote hosts",
            status: :background,
            detail: "Continuing in background"
          },
          %FinishTask{
            id: "mcp_harnesses",
            label: "Register MCP harnesses",
            status: :blocked,
            detail: "Waiting"
          },
          %FinishTask{
            id: "cli_launcher",
            label: "Install minga CLI",
            status: :failed,
            detail: "EACCES"
          },
          %FinishTask{id: "queued", label: "Pending task", status: :pending, detail: ""}
        ]
      }
    }

    wire = OnboardingEncoder.to_wire(model)
    assert wire.extras.install_cli == 1
    assert wire.extras.cli_already_installed == 0
    assert wire.extras.approval_mode == :all_preserved
    assert wire.extras.sandbox_enabled == 1
    assert wire.extras.sandbox_available == 0
    assert wire.extras.extension_source == :git

    assert [%{id: "git_extended", recommended: 1, selected: 1, supports_hex: 0}] =
             wire.extras.extensions

    assert Enum.map(wire.extras.finish_tasks, & &1.status) == [
             :done,
             :running,
             :saved_for_next_launch,
             :background,
             :blocked,
             :failed,
             :pending
           ]

    encoded = OnboardingEncoder.encode_command(model)
    assert is_binary(encoded) and byte_size(encoded) > 5
    assert_no_raw_secret_keys(wire)
  end

  test "encodes active ai and finish sections without raw secrets" do
    model = %Onboarding{
      visible?: true,
      step_index: 2,
      steps: [
        %Step{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed?: true},
        %Step{
          id: "appearance",
          label: "Appearance",
          subtitle: "Frappé · Menlo 13",
          completed?: true
        },
        %Step{id: "ai", label: "AI and models", subtitle: "Claude · Apple", completed?: false}
      ],
      header: %Header{status_label: "3 of 3"},
      ai: %Minga.RenderModel.UI.Onboarding.AiSection{
        plugins: [
          %Minga.RenderModel.UI.Onboarding.AiPlugin{
            id: "claude_bridge",
            name: "Claude Code",
            cli_name: "claude",
            cli_status: :detected,
            cli_status_text: "claude detected",
            selected?: true,
            restart_hint: "Saved for next launch"
          }
        ],
        apple_intelligence: %Minga.RenderModel.UI.Onboarding.AppleIntelligence{
          visible?: true,
          status: :available,
          selected?: true,
          can_toggle?: true,
          label: "Use Apple Intelligence as default"
        },
        oauth: %Minga.RenderModel.UI.Onboarding.OAuthState{
          status: :signed_in,
          status_label: "Signed in",
          action_label: "Sign out"
        },
        saved_api_keys: [
          %Minga.RenderModel.UI.Onboarding.SavedApiKey{
            provider_id: "anthropic",
            provider_label: "Anthropic",
            masked_value: "sk-a••••123"
          }
        ],
        gateway: %Minga.RenderModel.UI.Onboarding.Gateway{
          expanded?: true,
          has_existing?: true,
          name: "acme",
          base_url: "https://gw.acme.example/v1",
          has_token?: true,
          verify_status: :verified,
          can_verify?: true,
          has_draft?: true
        },
        credentials_note: "Saved API keys and completed OAuth sign-ins survive Cancel.",
        config_preview_footnote:
          "API keys and gateway tokens live in credentials.json. OAuth lives in oauth.json. Immediate saves survive Cancel."
      },
      finish: %Minga.RenderModel.UI.Onboarding.FinishResult{
        phase: :completed,
        apply_outcome: :saved_for_next_launch,
        status_text: "Saved for next launch",
        restart_summary:
          "Restart Minga to activate Claude Code before starting a chat from Home.",
        can_open_home?: true
      }
    }

    wire = OnboardingEncoder.to_wire(model)
    assert wire.ai.gateway.has_token == 1
    assert wire.ai.apple_intelligence.visible == 1
    assert wire.ai.oauth.status == :signed_in
    assert wire.finish.apply_outcome == :saved_for_next_launch
    assert wire.finish.can_open_home == 1
    assert_no_raw_secret_keys(wire)
    assert is_binary(OnboardingEncoder.encode_command(model))
  end

  test "encodes Step 4 integrations section with MCP harnesses and distinct SSH ports" do
    alias Minga.RenderModel.UI.Onboarding.IntegrationsSection
    alias Minga.RenderModel.UI.Onboarding.McpHarness
    alias Minga.RenderModel.UI.Onboarding.RemoteHost

    model = %Onboarding{
      visible?: true,
      step_index: 3,
      steps: [
        %Step{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed?: true},
        %Step{
          id: "appearance",
          label: "Appearance",
          subtitle: "Frappé · Menlo 13",
          completed?: true
        },
        %Step{id: "ai", label: "AI and models", subtitle: "Optional", completed?: true},
        %Step{
          id: "integrations",
          label: "Integrations",
          subtitle: "MCP · Remote",
          completed?: false
        }
      ],
      integrations: %IntegrationsSection{
        mcp_mode: :sessions,
        mcp_summary: "Agents can read open buffers and manage editor sessions over local MCP.",
        harnesses: [
          %McpHarness{
            id: "claude",
            label: "Claude Code",
            detected?: true,
            selectable?: true,
            selected?: true,
            install_hint: "",
            result: :configured,
            result_detail: "Updated ~/.claude.json"
          },
          %McpHarness{
            id: "codex",
            label: "Codex",
            detected?: false,
            selectable?: false,
            selected?: false,
            install_hint: "Install Codex CLI",
            result: :none,
            result_detail: ""
          }
        ],
        remote_hosts: [
          %RemoteHost{
            id: "dev@box",
            display: "dev@box",
            host: "box",
            user: "dev",
            has_port?: false,
            port: 0
          },
          %RemoteHost{
            id: "dev@box:22",
            display: "dev@box:22",
            host: "box",
            user: "dev",
            has_port?: true,
            port: 22
          }
        ],
        remote_draft: "ops@staging:2222",
        can_add_remote?: true,
        remote_error: ""
      }
    }

    wire = OnboardingEncoder.to_wire(model)
    assert wire.integrations.mcp_mode == :sessions
    assert [_, _] = wire.integrations.harnesses

    assert [%{id: "claude", detected: 1, selectable: 1, selected: 1, result: :configured} | _] =
             wire.integrations.harnesses

    assert [
             %{id: "dev@box", has_port: 0, port: 0},
             %{id: "dev@box:22", has_port: 1, port: 22}
           ] = wire.integrations.remote_hosts

    assert wire.integrations.can_add_remote == 1
    assert is_binary(OnboardingEncoder.encode_command(model))
  end

  defp assert_no_raw_secret_keys(map) when is_map(map) do
    forbidden = MapSet.new(["token", "api_key", "secret", "bearer_token", "password"])

    Enum.each(map, fn {k, v} ->
      key = k |> to_string() |> String.downcase()
      refute MapSet.member?(forbidden, key), "unexpected raw secret field key #{inspect(k)}"
      assert_no_raw_secret_keys(v)
    end)
  end

  defp assert_no_raw_secret_keys(list) when is_list(list),
    do: Enum.each(list, &assert_no_raw_secret_keys/1)

  defp assert_no_raw_secret_keys(_other), do: :ok

  defp golden_entry(name) do
    @golden_path
    |> File.read!()
    |> JSON.decode!()
    |> Enum.find(&(&1["name"] == name))
  end

  defp golden_bytes(name) do
    name
    |> golden_entry()
    |> Map.fetch!("payload")
    |> Base.decode64!()
  end
end
