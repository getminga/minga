defmodule Minga.Config.Options do
  @moduledoc """
  Central registry for typed editor options.

  Stores global option values and per-filetype overrides. Other modules
  read options via `get/1` (global) or `get_for_filetype/2` (merged with
  filetype overrides).

  Backed by ETS with `read_concurrency: true` for lock-free reads on
  every render frame and keystroke. The GenServer exists only to own
  the ETS table lifecycle. Reads go directly to ETS; writes validate
  and then insert directly (no GenServer round-trip needed since ETS
  writes are atomic per-key).

  ## Supported options

  Option metadata lives in `@option_specs`, including each option's type, default value, and user-facing description. Use `option_specs/0` for the full list, `describe/1` for one built-in option, and `extension_option_specs/1` for extension-registered options.

  Log level options control per-subsystem verbosity. Subsystem options default to `:default` (inherit from `:log_level`). See `Minga.Log` for the filtering API.

  ## Per-filetype overrides

  Per-filetype settings override globals for buffers of that type:

      Minga.Config.Options.set_for_filetype(:go, :tab_width, 8)
      Minga.Config.Options.get_for_filetype(:tab_width, :go)
      #=> 8

  ## Example

      Minga.Config.Options.set(:tab_width, 4)
      Minga.Config.Options.get(:tab_width)
      #=> 4
  """

  use GenServer

  alias Minga.Config.ThemeRegistry

  @typedoc "Valid option names."
  @type option_name ::
          :editing_model
          | :space_leader
          | :chat_enter_sends
          | :tab_width
          | :line_numbers
          | :show_gutter_separator
          | :autopair
          | :autopair_block
          | :scroll_margin
          | :scroll_lines
          | :hover_delay_ms
          | :theme
          | :indent_with
          | :indent_guides
          | :show_invisible
          | :trim_trailing_whitespace
          | :insert_final_newline
          | :format_on_save
          | :auto_save_delay_ms
          | :lsp_auto_start
          | :lsp_idle_timeout_ms
          | :formatter
          | :title_format
          | :modeline_left_segments
          | :modeline_right_segments
          | :modeline_separator
          | :recent_files_limit
          | :persist_recent_files
          | :persist_known_projects
          | :clipboard
          | :wrap
          | :linebreak
          | :breakindent
          | :agent_provider
          | :agent_model
          | :agent_thinking_level
          | :agent_thinking_level_model_overrides
          | :agent_model_favorites
          | :agent_tool_approval
          | :agent_destructive_tools
          | :agent_tool_permissions
          | :agent_sandbox_enabled
          | :agent_sandbox_fail_if_unavailable
          | :agent_allow_unsandboxed_commands
          | :agent_sandbox_allow_all_unix_sockets
          | :agent_sandbox_allow_local_binding
          | :agent_sandbox_deny_read
          | :agent_sandbox_allow_read
          | :agent_sandbox_allow_write
          | :agent_sandbox_deny_write
          | :agent_sandbox_allow_mach_lookup
          | :agent_sandbox_allow_unix_sockets
          | :agent_sandbox_excluded_commands
          | :agent_sandbox_credential_env_vars
          | :terminal_features
          | :agent_hooks
          | :agent_session_retention_days
          | :agent_session_idle_timeout_ms
          | :agent_panel_split
          | :agent_auto_context
          | :agent_max_tokens
          | :agent_max_retries
          | :agent_models
          | :agent_prompt_cache
          | :agent_notifications
          | :agent_notify_terminal
          | :agent_system_prompt
          | :agent_append_system_prompt
          | :agent_diff_size_threshold
          | :agent_status_command
          | :agent_status_interval_ms
          | :agent_max_turns
          | :agent_max_cost
          | :agent_mcp_servers
          | :agent_compaction
          | :agent_compaction_reserve_tokens
          | :agent_compaction_keep_recent_tokens
          | :agent_compaction_model_overrides
          | :agent_approval_timeout
          | :agent_subagent_timeout
          | :agent_mention_max_file_size
          | :agent_diagnostic_feedback
          | :agent_react_to_lsp_errors_on_save
          | :agent_artifact_root_bytes
          | :agent_artifact_session_bytes
          | :agent_artifact_capture_bytes
          | :agent_artifact_image_bytes
          | :confirm_quit
          | :quit_last_tab
          | :line_spacing
          | :font_family
          | :font_size
          | :font_weight
          | :font_ligatures
          | :font_fallback
          | :prettify_symbols
          | :whichkey_layout
          | :log_level
          | :log_level_render
          | :log_level_lsp
          | :log_level_agent
          | :log_level_editor
          | :cursorline
          | :cursor_animate
          | :cursor_blink
          | :nav_flash
          | :nav_flash_threshold
          | :log_level_config
          | :log_level_port
          | :log_level_distribution
          | :log_level_ext
          | :parser_tree_ttl
          | :event_retention_days
          | :event_persist_all
          | :event_size_cap_mb
          | :default_shell
          | :file_find_excludes
          | :picker_backdrop
          | :resident_store_max_lines
          | :resident_store_max_bytes
          | :agent_transcript_resident_max_bytes
          | :max_file_size
          | :mcp_server
          | :mcp_commands
          | :update_check
          | :remote_auto_upgrade
          | :remote_repo_roots

  @typedoc "Line number display style."
  @type line_number_style :: :hybrid | :absolute | :relative | :none

  @typedoc "Option spec: `{name, type_descriptor, default_value, description}`."
  @type option_spec :: {option_name(), type_descriptor(), term(), String.t()}

  @typedoc "Human-readable metadata for one option."
  @type option_metadata :: %{
          name: option_name(),
          type: type_descriptor(),
          default: term(),
          description: String.t()
        }

  @typedoc "Human-readable metadata for an extension option."
  @type extension_option_metadata :: %{
          extension: atom(),
          name: atom(),
          type: type_descriptor(),
          default: term(),
          description: String.t()
        }

  @type type_descriptor ::
          :pos_integer
          | :non_neg_integer
          | :integer
          | :boolean
          | :atom
          | {:enum, [atom()]}
          | :theme_atom
          | :string
          | :string_or_nil
          | :string_list
          | :atom_list
          | :map_or_nil
          | {:atom_map, keys :: [atom()], values :: [atom()]}
          | :map_list
          | :float_or_nil
          | :any

  @typedoc "ETS table reference used for reads and writes."
  @type table :: :ets.table()

  @typedoc "Reference to a Config.Options GenServer (registered name or pid)."
  @type server :: GenServer.server()

  @typedoc "Options server state."
  @type state :: %{
          table: :ets.table(),
          source: server(),
          events_registry: Minga.Events.registry()
        }

  # Single source of truth for the default registered Options server. Other
  # modules call `default_server/0` rather than referencing `__MODULE__`
  # directly so future renames or alternate defaults stay localized here.
  @default_server __MODULE__

  @doc "Returns the registered name of the default options server."
  @spec default_server() :: server()
  def default_server, do: @default_server

  @doc """
  Asserts that `server` is a valid `server/0` reference (pid or non-nil atom).

  Raises `ArgumentError` otherwise. Use at boundaries that accept a caller-
  supplied `:options_server` opt — bad values would otherwise silently
  short-circuit later (e.g. `Process.get(:minga_config_options, default)`
  returns `nil` if the key is set to `nil`, defeating the fallback).
  """
  @spec validate_server!(term()) :: server()
  def validate_server!(server) when is_pid(server), do: server
  def validate_server!(server) when is_atom(server) and not is_nil(server), do: server

  def validate_server!(invalid) do
    raise ArgumentError,
          "expected Minga.Config.Options server (pid or non-nil atom), got: #{inspect(invalid)}"
  end

  @option_specs [
    {:editing_model, {:enum, [:vim, :cua]}, :vim,
     "Editing model used for text input and selection."},
    {:space_leader, {:enum, [:chord, :off]}, :chord,
     "How the Space key enters leader-key sequences in normal mode."},
    {:chat_enter_sends, :boolean, true,
     "Whether Enter sends from Insert mode in the Vim agent composer (Alt+Enter adds a new line). Set false for Enter to add a new line in Insert and send from Normal mode."},
    {:tab_width, :pos_integer, 2, "Number of spaces per tab stop."},
    {:line_numbers, {:enum, [:hybrid, :absolute, :relative, :none]}, :hybrid,
     "Line number style shown in the editor gutter."},
    {:show_gutter_separator, :boolean, false,
     "Whether to draw a separator between the gutter and buffer text. Off by default to match the flat neovim-style visual hierarchy; set true to restore the divider."},
    {:autopair, :boolean, true, "Whether insert mode automatically inserts matching delimiters."},
    {:autopair_block, :boolean, true,
     "Whether Insert mode Enter automatically inserts language-aware block-closing keywords."},
    {:scroll_margin, :non_neg_integer, 5,
     "Minimum number of context lines kept around the cursor while scrolling."},
    {:scroll_lines, :pos_integer, 3, "Number of lines moved for each wheel-scroll step."},
    {:hover_delay_ms, :pos_integer, 300,
     "Milliseconds the pointer rests on code before Minga offers a hover for it."},
    {:theme, :theme_atom, :catppuccin_frappe, "Active color theme."},
    {:indent_with, {:enum, [:spaces, :tabs]}, :spaces,
     "Whether indentation inserts spaces or tab characters."},
    {:indent_guides, :boolean, true, "Whether indentation guide decorations are shown."},
    {:show_invisible, :boolean, false,
     "Whether invisible characters (tabs, trailing whitespace) are shown with visible markers."},
    {:trim_trailing_whitespace, :boolean, false,
     "Whether trailing whitespace is removed before saving."},
    {:insert_final_newline, :boolean, false, "Whether files are saved with a final newline."},
    {:format_on_save, :boolean, false, "Whether the configured formatter runs before saving."},
    {:auto_save_delay_ms, :non_neg_integer, 1000,
     "Delay before automatic save work runs; zero disables the timer."},
    {:lsp_auto_start, :boolean, false,
     "Whether opening a file automatically starts its configured language servers."},
    {:lsp_idle_timeout_ms, :non_neg_integer, 300_000,
     "Milliseconds before stopping an unused language server; zero disables idle shutdown."},
    {:formatter, :string_or_nil, nil, "External formatter command for the current buffer."},
    {:title_format, :string, "{filename} {dirty}({directory}) - Minga",
     "Window title template with placeholder tokens."},
    {:modeline_left_segments, :atom_list,
     [
       :mode,
       :filename,
       :change,
       :git,
       :needs_you,
       :minga,
       :diagnostics,
       :config,
       :lsp,
       :parser,
       :background_agent,
       :plan_limit,
       :merge_conflict,
       :remote_hosts
     ], "Modeline segments shown on the left, in render order."},
    {:modeline_right_segments, :atom_list, [:mcp, :filetype, :position],
     "Modeline segments shown on the right, in render order."},
    {:modeline_separator, {:enum, [:powerline, :round, :slant, :none]}, :powerline,
     "Separator style between modeline color zones."},
    {:recent_files_limit, :pos_integer, 200, "Maximum number of recent files to keep."},
    {:persist_recent_files, :boolean, true,
     "Whether recent files are written to disk between sessions."},
    {:persist_known_projects, :boolean, true,
     "Whether known projects are written to disk between sessions."},
    {:clipboard, {:enum, [:unnamedplus, :unnamed, :none]}, :unnamedplus,
     "Clipboard register integration mode."},
    {:wrap, :boolean, false, "Whether long visual lines wrap in editor windows."},
    {:linebreak, :boolean, true, "Whether wrapped lines break at word boundaries when possible."},
    {:breakindent, :boolean, true,
     "Whether wrapped line continuations align with the original indentation."},
    {:agent_provider, {:enum, [:auto, :native]}, :auto,
     "Agent provider backend selection. Accepts :auto, :native, or a registered provider id string."},
    {:agent_model, :string_or_nil, nil, "Default model used by new agent sessions."},
    {:agent_thinking_level, :string_or_nil, nil,
     "Default thinking level used by new agent sessions."},
    {:agent_thinking_level_model_overrides, :map_or_nil, nil,
     "Per-model thinking levels keyed by \"provider/model\"; switching to that model starts at its level."},
    {:agent_model_favorites, :string_list, [],
     "Stable model-route ids or legacy provider:model ids pinned to the top of the picker."},
    {:agent_tool_approval, {:enum, [:destructive, :all, :none]}, :none,
     "When agent tool calls require user approval."},
    {:agent_destructive_tools, :string_list,
     [
       "write_file",
       "edit_file",
       "delete_file",
       "shell",
       "git_stage",
       "git_commit",
       "rename",
       "set_worktree",
       "move_to_project"
     ], "Tool names treated as destructive for approval prompts."},
    {:agent_tool_permissions, :map_or_nil, nil, "Per-tool permission overrides for agent tools."},
    {:agent_sandbox_enabled, :boolean, false,
     "Run agent commands inside an OS sandbox (Claude Code's sandbox.enabled). Off runs them unconfined, as before."},
    {:agent_sandbox_fail_if_unavailable, :boolean, false,
     "With the sandbox on, refuse agent commands when it cannot start instead of warning once and running them unconfined through approval (Claude Code's sandbox.failIfUnavailable)."},
    {:agent_allow_unsandboxed_commands, :boolean, true,
     "With the sandbox on, let an agent command ask to run without the sandbox, through approval (Claude Code's sandbox.allowUnsandboxedCommands). False refuses those requests."},
    {:agent_sandbox_deny_read, :string_list, [],
     "Paths sandboxed commands cannot read (Claude Code's sandbox.filesystem.denyRead). Prefixes: / absolute, ~/ home, ./ project."},
    {:agent_sandbox_allow_read, :string_list, [],
     "Paths re-allowed for reading inside a denied region (sandbox.filesystem.allowRead)."},
    {:agent_sandbox_allow_write, :string_list, [],
     "Extra paths sandboxed commands can write, beyond the project and the per-user temp directory (sandbox.filesystem.allowWrite)."},
    {:agent_sandbox_deny_write, :string_list, [],
     "Paths sandboxed commands cannot write even inside a writable directory (sandbox.filesystem.denyWrite)."},
    {:agent_sandbox_allow_mach_lookup, :string_list, [],
     "macOS only: extra XPC/Mach service names sandboxed commands may look up (sandbox.network.allowMachLookup). Linux ignores it."},
    {:agent_sandbox_allow_unix_sockets, :string_list, [],
     "Unix socket paths sandboxed commands may connect to, such as the Docker socket (sandbox.network.allowUnixSockets). Commands cannot reach any other Unix socket. macOS only: Linux cannot filter sockets by path, so it ignores this list."},
    {:agent_sandbox_allow_all_unix_sockets, :boolean, false,
     "Let sandboxed commands use every Unix socket (sandbox.network.allowAllUnixSockets). On Linux this is the only way to open any."},
    {:agent_sandbox_allow_local_binding, :boolean, false,
     "macOS only: let sandboxed commands listen on localhost ports while network access is off (sandbox.network.allowLocalBinding). They still cannot connect to anything on localhost. Mix's compile lock (Elixir 1.18+) needs it. Linux ignores it: each command gets a private loopback where listening already works."},
    {:agent_sandbox_excluded_commands, :string_list, [],
     "Command patterns that run outside the sandbox through the normal approval flow, such as \"docker *\" (sandbox.excludedCommands)."},
    {:agent_sandbox_credential_env_vars, :string_list, [],
     "Environment variable names removed from sandboxed commands (sandbox.credentials.envVars with mode deny)."},
    {:terminal_features,
     {:atom_map, [:true_color, :styled_underlines, :underline_color], [:on, :off]}, %{},
     "Terminal features forced on or off, for a terminal Minga detects wrongly. Applies when Minga starts. See `:checkhealth terminal`."},
    {:agent_hooks, :any, [], "Agent lifecycle hook declarations loaded from config."},
    {:agent_session_retention_days, :pos_integer, 30,
     "Number of days to retain persisted agent sessions."},
    {:agent_session_idle_timeout_ms, :non_neg_integer, 14_400_000,
     "Milliseconds before an idle detached agent session is reclaimed; 0 disables idle reclamation."},
    {:agent_panel_split, :pos_integer, 65,
     "Percentage of available width assigned to the agent panel."},
    {:agent_auto_context, :boolean, true,
     "Whether the active buffer is automatically included in agent context."},
    {:agent_max_tokens, :pos_integer, 16_384, "Maximum token budget sent to the agent provider."},
    {:agent_max_retries, :non_neg_integer, 3,
     "Maximum retry attempts for failed agent provider requests."},
    {:agent_models, :string_list, [],
     "Additional model identifiers shown in agent model pickers."},
    {:agent_prompt_cache, :boolean, true,
     "Whether prompt caching hints are enabled for supported providers."},
    {:agent_notifications, :boolean, true,
     "Whether a task that starts needing you while Minga is in the background alerts you."},
    {:agent_notify_terminal, {:enum, [:off, :bell, :desktop, :bell_and_desktop]}, :off,
     "How the terminal alerts you when a task starts needing you in the background: off, the bell, a desktop notification on supported terminals, or both. Reload applies to the next new wait."},
    {:agent_system_prompt, :string, "", "Replacement system prompt text for agent sessions."},
    {:agent_append_system_prompt, :string, "",
     "Additional text appended to the default agent system prompt."},
    {:agent_diff_size_threshold, :pos_integer, 1_048_576,
     "Maximum diff size shown inline before truncation or summarization."},
    {:agent_status_command, :string_or_nil, nil,
     "Shell command whose stdout replaces the built-in agent modeline status."},
    {:agent_status_interval_ms, :pos_integer, 5_000,
     "Milliseconds between agent status command runs. Values below 1000 are treated as 1000."},
    {:agent_max_turns, :pos_integer, 100, "Maximum number of turns allowed in an agent session."},
    {:agent_max_cost, :float_or_nil, nil, "Optional cost ceiling for an agent session."},
    {:agent_mcp_servers, :map_list, [], "MCP server definitions made available to the agent."},
    {:agent_compaction, :boolean, true,
     "Compact the agent conversation automatically when its context estimate exceeds the model's window minus the reserve. /compact works either way."},
    {:agent_compaction_reserve_tokens, :non_neg_integer, 16_384,
     "Tokens kept free below the context window; automatic compaction runs when the estimate crosses into them."},
    {:agent_compaction_keep_recent_tokens, :non_neg_integer, 20_000,
     "About how many tokens of the most recent conversation compaction keeps verbatim."},
    {:agent_compaction_model_overrides, :map_or_nil, nil,
     "Per-model compaction settings keyed by \"provider/model\", each a map of reserve_tokens and keep_recent_tokens."},
    {:agent_approval_timeout, :pos_integer, 300_000,
     "Milliseconds before an agent approval prompt times out."},
    {:agent_subagent_timeout, :pos_integer, 300_000,
     "Milliseconds before a delegated subagent task times out."},
    {:agent_mention_max_file_size, :pos_integer, 262_144,
     "Maximum file size in bytes that can be inlined from an agent mention."},
    {:agent_diagnostic_feedback, :boolean, true,
     "Whether diagnostics are fed back into agent context."},
    {:agent_react_to_lsp_errors_on_save, :boolean, false,
     "Whether the agent posts a chat suggestion when saving introduces a new LSP error."},
    {:agent_artifact_root_bytes, :pos_integer, 1_073_741_824,
     "Logical disk budget in bytes for all retained agent tool output, including storage metadata."},
    {:agent_artifact_session_bytes, :pos_integer, 134_217_728,
     "Logical disk budget in bytes for retained tool output belonging to one agent record."},
    {:agent_artifact_capture_bytes, :pos_integer, 16_777_216,
     "Maximum retained byte count for one non-image tool output capture."},
    {:agent_artifact_image_bytes, :pos_integer, 5_242_880,
     "Maximum retained byte count for one image output capture."},
    {:confirm_quit, :boolean, true,
     "Whether quitting with unsaved changes asks for confirmation."},
    {:quit_last_tab, {:enum, [:quit, :empty_state]}, :quit,
     "What :q does on the last open tab: quit the editor (vim behavior) or close into the launchpad."},
    {:cursorline, :boolean, true, "Whether the current cursor line is highlighted."},
    {:cursor_animate, :boolean, true,
     "Whether cursor movement is smoothly animated in GUI frontends."},
    {:cursor_blink, :boolean, true, "Whether GUI frontends blink the editor cursor."},
    {:nav_flash, :boolean, true, "Whether large cursor jumps briefly highlight the destination."},
    {:nav_flash_threshold, :pos_integer, 5,
     "Minimum jump distance that triggers navigation flash."},
    {:yank_flash, :boolean, true,
     "Whether yanked text briefly highlights after yank operations."},
    {:whichkey_layout, {:enum, [:bottom, :float]}, :bottom, "Layout used for which-key popups."},
    {:line_spacing, :float_or_nil, 1.0, "Additional line spacing multiplier for GUI frontends."},
    {:font_family, :string, "Menlo", "Primary editor font family used by GUI frontends."},
    {:font_size, :pos_integer, 13, "Editor font size in points for GUI frontends."},
    {:font_weight, {:enum, [:thin, :light, :regular, :medium, :semibold, :bold, :heavy, :black]},
     :regular, "Editor font weight used by GUI frontends."},
    {:font_ligatures, :boolean, true, "Whether GUI frontends enable font ligatures."},
    {:font_fallback, :string_list, [],
     "Fallback font families used when the primary font lacks a glyph."},
    {:prettify_symbols, :boolean, false,
     "Whether symbolic text substitutions are rendered in buffers."},
    {:log_level, {:enum, [:debug, :info, :warning, :error, :none]}, :info,
     "Default log verbosity for all subsystems."},
    {:log_level_render, {:enum, [:default, :debug, :info, :warning, :error, :none]}, :default,
     "Render subsystem log verbosity override."},
    {:log_level_lsp, {:enum, [:default, :debug, :info, :warning, :error, :none]}, :default,
     "LSP subsystem log verbosity override."},
    {:log_level_agent, {:enum, [:default, :debug, :info, :warning, :error, :none]}, :default,
     "Agent subsystem log verbosity override."},
    {:log_level_editor, {:enum, [:default, :debug, :info, :warning, :error, :none]}, :default,
     "Editor subsystem log verbosity override."},
    {:log_level_config, {:enum, [:default, :debug, :info, :warning, :error, :none]}, :default,
     "Config subsystem log verbosity override."},
    {:log_level_port, {:enum, [:default, :debug, :info, :warning, :error, :none]}, :default,
     "Port protocol subsystem log verbosity override."},
    {:log_level_distribution, {:enum, [:default, :debug, :info, :warning, :error, :none]},
     :default, "Distribution subsystem log verbosity override."},
    {:log_level_ext, {:enum, [:default, :debug, :info, :warning, :error, :none]}, :default,
     "Extension subsystem log verbosity override."},
    {:parser_tree_ttl, :integer, 300, "Seconds to keep cached parser trees alive."},
    {:event_retention_days, :pos_integer, 90,
     "Number of days to keep persisted event log entries."},
    {:event_persist_all, :boolean, false,
     "Whether all event types are persisted, including high-volume buffer and mode changes."},
    {:event_size_cap_mb, :pos_integer, 128,
     "Hard size cap in MiB for the event database including WAL and shared-memory files."},
    {:default_shell, {:enum, [:traditional]}, :traditional,
     "Shell implementation opened by default."},
    {:file_find_excludes, :string_list,
     [
       ".git",
       "tmp",
       "temp",
       "log",
       "dist",
       ".cache",
       ".elixir_ls",
       ".expert",
       "node_modules",
       ".venv",
       "__pycache__",
       ".mypy_cache",
       "vendor",
       "target",
       "build",
       "out",
       "_build",
       "deps",
       ".DS_Store"
     ], "Directory names excluded from the file finder (SPC f f). Stacks with .gitignore."},
    {:picker_backdrop, :boolean, true,
     "Whether centered floating pickers render a dimmed backdrop overlay."},
    {:resident_store_max_lines, :non_neg_integer, 65_536,
     "Maximum laid-out row count that receives full-document row residence. Soft-wrap continuations count toward the limit. The byte gate also applies, and folded buffers remain windowed. Set to 0 to disable full residence."},
    {:resident_store_max_bytes, :pos_integer, 10_485_760,
     "Maximum buffer byte size that still receives full-document row residence. Residence is gated by both this and :resident_store_max_lines; set :resident_store_max_lines to 0 to disable residence regardless of byte size."},
    {:agent_transcript_resident_max_bytes, :pos_integer, 8_388_608,
     "Maximum encoded byte size of the resident agent-chat transcript (gui_agent_transcript 0x86). The semantic model builder selects a contiguous newest suffix above this cap, preserving every retained message whole and marking the stream truncated when older messages are omitted. A p95 code-heavy session is ~1-2 MB, well under the 8 MB default. Set higher only if very long sessions truncate."},
    {:max_file_size, :pos_integer, 10_485_760,
     "Maximum file size in bytes Minga will open. Files larger than this show a text-only \"file too large\" surface instead of loading a buffer; the size is checked with a pre-read stat, so the gap buffer and tree-sitter parser never touch the content. Default 10 MB."},
    {:mcp_server, {:enum, [:off, :read_only, :sessions]}, :off,
     "Opt-in BEAM MCP server mode (:off, :read_only, or :sessions). Always disabled in --minimal."},
    {:mcp_commands, :boolean, false,
     "Lets a tool connected to the MCP server run Minga's allowlisted named commands (run_command). Off by default; separate from :mcp_server's mode. The modeline shows MCP control while it is on."},
    {:update_check, :boolean, true,
     "Whether installed Minga builds check periodically in the background for a newer release."},
    {:remote_auto_upgrade, {:enum, [:prompt, :when_idle, :off]}, :prompt,
     "How to handle version drift on connected remote hosts (:prompt, :when_idle, or :off)."},
    {:remote_repo_roots, :string_list, [],
     "Repository roots or workspace directories advertised by this host when acting as a remote Minga worker."}
  ]
  @valid_names Enum.map(@option_specs, &elem(&1, 0))

  @defaults Map.new(@option_specs, fn {name, _type, default, _description} -> {name, default} end)

  @filetype_defaults [
    {{:filetype, :markdown, :wrap}, true},
    {{:filetype, :gitcommit, :wrap}, true},
    {{:filetype, :text, :wrap}, true}
  ]

  @types Map.new(@option_specs, fn {name, type, _default, _description} -> {name, type} end)

  @descriptions Map.new(@option_specs, fn {name, _type, _default, description} ->
                  {name, description}
                end)

  # ── GenServer (table lifecycle only) ────────────────────────────────────────

  @doc """
  Starts the options registry and creates the backing ETS table.

  Pass `name: nil` to start anonymously (no registered name, unnamed ETS table). A separate runtime can supply its own `:theme_registry` for theme validation.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @default_server)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @impl GenServer
  def init(opts) do
    {table, source} =
      case Keyword.get(opts, :name, @default_server) do
        nil ->
          {:ets.new(:config_options, [:set, :public, read_concurrency: true]), self()}

        name ->
          {:ets.new(table_name(name), [:set, :public, :named_table, read_concurrency: true]),
           name}
      end

    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())
    themes = Keyword.get(opts, :theme_registry, ThemeRegistry)

    seed_defaults(table)
    seed_runtime_metadata(table, source, events_registry, themes)
    :ok = Minga.EtsTableRegistry.register(__MODULE__, table)
    {:ok, %{table: table, source: source, events_registry: events_registry}}
  end

  # ── Extension Option Registration ──────────────────────────────────────────

  @doc """
  Registers a typed option for use by an extension.

  Registers a full option schema for an extension and validates user
  config against it. Called by `Extension.Supervisor` at load time,
  not by extensions directly.

  Each spec in the schema is stored under `{:extension, ext_name, opt_name}`
  in ETS, with type metadata under `{:extension_schema, ext_name}`.

  User config values that match a schema entry are validated and stored.
  Unknown keys produce a warning log. Type mismatches return an error.
  """
  @spec register_extension_schema(
          server(),
          atom(),
          [Minga.Extension.option_spec()],
          keyword()
        ) ::
          :ok | {:error, String.t()}
  def register_extension_schema(server \\ @default_server, ext_name, schema, user_config)
      when is_atom(ext_name) and is_list(schema) and is_list(user_config) do
    table = table_name(server)

    :ets.insert(table, {{:extension_schema, ext_name}, schema})

    # Register each option with its type, default, and doc
    for {opt_name, type, default, description} <- schema do
      :ets.insert(table, {{:extension_type, ext_name, opt_name}, type})
      :ets.insert(table, {{:extension_default, ext_name, opt_name}, default})
      :ets.insert(table, {{:extension_description, ext_name, opt_name}, description})

      # Seed the default value
      key = {:extension, ext_name, opt_name}

      case :ets.lookup(table, key) do
        [{^key, _}] -> :ok
        [] -> :ets.insert(table, {key, default})
      end
    end

    # Validate and apply user config values
    schema_names = MapSet.new(schema, &elem(&1, 0))
    validate_and_apply_user_config(table, ext_name, user_config, schema_names)
  end

  @spec validate_and_apply_user_config(:ets.table(), atom(), keyword(), MapSet.t()) ::
          :ok | {:error, String.t()}
  defp validate_and_apply_user_config(table, ext_name, user_config, schema_names) do
    errors =
      Enum.reduce(user_config, [], fn {key, value}, errs ->
        validate_user_config_entry(table, ext_name, key, value, schema_names, errs)
      end)

    case Enum.reverse(errors) do
      [] -> :ok
      [first | _] -> {:error, first}
    end
  end

  @spec validate_user_config_entry(:ets.table(), atom(), atom(), term(), MapSet.t(), [String.t()]) ::
          [String.t()]
  defp validate_user_config_entry(table, ext_name, key, value, schema_names, errors) do
    if MapSet.member?(schema_names, key) do
      apply_validated_config_entry(table, ext_name, key, value, errors)
    else
      Minga.Log.warning(
        :config,
        "Extension #{ext_name}: unknown option #{inspect(key)} (ignored)"
      )

      errors
    end
  end

  @spec apply_validated_config_entry(:ets.table(), atom(), atom(), term(), [String.t()]) ::
          [String.t()]
  defp apply_validated_config_entry(table, ext_name, key, value, errors) do
    case validate_extension_value(table, ext_name, key, value) do
      :ok ->
        :ets.insert(table, {{:extension, ext_name, key}, value})
        errors

      {:error, msg} ->
        [msg | errors]
    end
  end

  @doc """
  Gets an extension option value, falling back to its registered default.

  ## Examples

      Config.Options.get_extension_option(:minga_org, :conceal)
      # => true
  """
  @spec get_extension_option(server(), atom(), atom()) :: term()
  def get_extension_option(server \\ @default_server, ext_name, opt_name)
      when is_atom(ext_name) and is_atom(opt_name) do
    table = table_name(server)
    key = {:extension, ext_name, opt_name}

    case :ets.lookup(table, key) do
      [{^key, value}] -> value
      [] -> extension_default(table, ext_name, opt_name)
    end
  end

  @doc """
  Sets an extension option value after type validation.

  ## Examples

      Config.Options.set_extension_option(:minga_org, :conceal, false)
      # => {:ok, false}
  """
  @spec set_extension_option(server(), atom(), atom(), term()) ::
          {:ok, term()} | {:error, String.t()}
  def set_extension_option(server \\ @default_server, ext_name, opt_name, value)
      when is_atom(ext_name) and is_atom(opt_name) do
    table = table_name(server)

    case validate_extension_value(table, ext_name, opt_name, value) do
      :ok ->
        :ets.insert(table, {{:extension, ext_name, opt_name}, value})
        {:ok, value}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Sets an extension option override for a specific filetype.

  The value is validated against the extension's registered schema.

  ## Examples

      Config.Options.set_extension_option_for_filetype(:minga_org, :org, :conceal, false)
  """
  @spec set_extension_option_for_filetype(server(), atom(), atom(), atom(), term()) ::
          {:ok, term()} | {:error, String.t()}
  def set_extension_option_for_filetype(
        server \\ @default_server,
        ext_name,
        filetype,
        opt_name,
        value
      )
      when is_atom(ext_name) and is_atom(filetype) and is_atom(opt_name) do
    table = table_name(server)

    case validate_extension_value(table, ext_name, opt_name, value) do
      :ok ->
        :ets.insert(table, {{:filetype, filetype, {:extension, ext_name, opt_name}}, value})
        {:ok, value}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Gets an extension option with filetype override applied.

  Checks filetype-specific override first, then falls back to the
  global extension option value.
  """
  @spec get_extension_option_for_filetype(server(), atom(), atom(), atom() | nil) :: term()
  def get_extension_option_for_filetype(server \\ @default_server, ext_name, opt_name, filetype)

  def get_extension_option_for_filetype(server, ext_name, opt_name, nil),
    do: get_extension_option(server, ext_name, opt_name)

  def get_extension_option_for_filetype(server, ext_name, opt_name, filetype)
      when is_atom(ext_name) and is_atom(opt_name) and is_atom(filetype) do
    table = table_name(server)
    ft_key = {:filetype, filetype, {:extension, ext_name, opt_name}}

    case :ets.lookup(table, ft_key) do
      [{^ft_key, value}] -> value
      [] -> get_extension_option(server, ext_name, opt_name)
    end
  end

  @doc """
  Returns the registered option schema for an extension, or `nil` if
  the extension has no schema.
  """
  @spec extension_schema(server(), atom()) :: [Minga.Extension.option_spec()] | nil
  def extension_schema(server \\ @default_server, ext_name) when is_atom(ext_name) do
    table = table_name(server)

    case :ets.lookup(table, {:extension_schema, ext_name}) do
      [{_, schema}] -> schema
      [] -> nil
    end
  end

  @doc """
  Returns the description string for an extension option, or `nil` if
  not found.

  Used by `SPC h v` (describe option) and other introspection features.
  """
  @spec extension_option_description(server(), atom(), atom()) :: String.t() | nil
  def extension_option_description(server \\ @default_server, ext_name, opt_name)
      when is_atom(ext_name) and is_atom(opt_name) do
    table = table_name(server)

    case :ets.lookup(table, {:extension_description, ext_name, opt_name}) do
      [{_, description}] -> description
      [] -> nil
    end
  end

  # ── Client API (reads go directly to ETS) ───────────────────────────────────

  @doc """
  Sets a global option value after type validation.

  Returns `{:ok, value}` on success or `{:error, reason}` if the option
  name is unknown or the value has the wrong type.
  """
  @spec set(server(), option_name(), term()) :: {:ok, term()} | {:error, String.t()}
  def set(server \\ @default_server, name, value) when is_atom(name) do
    table = table_name(server)

    case validate_for_table(name, value, table) do
      :ok ->
        :ets.insert(table, [
          option_row(name, value),
          {{:changed_seq, name}, System.unique_integer([:monotonic, :positive])}
        ])

        Minga.Events.broadcast(
          :option_changed,
          %Minga.Events.OptionChangedEvent{
            source: option_source(table, server),
            name: name,
            value: value
          },
          option_events_registry(table)
        )

        {:ok, value}

      {:error, _} = err ->
        err
    end
  end

  @doc "Sets an option without validation. For test setup of intentionally invalid configurations."
  @spec set_unchecked(server(), option_name(), term()) :: :ok
  def set_unchecked(server \\ @default_server, name, value) when is_atom(name) do
    :ets.insert(table_name(server), [
      option_row(name, value),
      {{:changed_seq, name}, System.unique_integer([:monotonic, :positive])}
    ])

    :ok
  end

  @doc "Marks an option as explicitly set by the GUI settings overlay."
  @spec mark_explicit(server(), option_name()) :: :ok
  def mark_explicit(server \\ @default_server, name) when is_atom(name) do
    :ets.insert(table_name(server), {{:explicit, name}, true})
    :ok
  end

  @doc "Returns whether an option was explicitly set by the GUI settings overlay."
  @spec explicitly_set?(server(), option_name()) :: boolean()
  def explicitly_set?(server \\ @default_server, name) when is_atom(name) do
    case :ets.lookup(table_name(server), {:explicit, name}) do
      [{{:explicit, ^name}, true}] -> true
      _ -> false
    end
  end

  @doc """
  Gets the current global value of an option, falling back to its default.
  """
  @spec get(server(), option_name()) :: term()
  def get(server \\ @default_server, name) when is_atom(name) do
    table = table_name(server)

    case :ets.lookup(table, name) do
      [{^name, value, _revision}] -> value
      [{^name, value}] -> value
      [] -> Map.get(@defaults, name)
    end
  end

  @doc """
  Gets an option value with filetype override applied.

  Checks filetype-specific settings first, then falls back to the global
  value. If `filetype` is `nil`, returns the global value.
  """
  @spec get_for_filetype(server(), option_name(), atom() | nil) :: term()
  def get_for_filetype(server \\ @default_server, name, filetype)

  def get_for_filetype(server, name, nil), do: get(server, name)

  def get_for_filetype(server, name, filetype) when is_atom(name) and is_atom(filetype) do
    table = table_name(server)

    case :ets.lookup(table, {:filetype, filetype, name}) do
      [{_key, value}] -> value
      [] -> get(server, name)
    end
  end

  @doc """
  Sets an option override for a specific filetype.

  The value is validated the same way as global options.
  """
  @spec set_for_filetype(server(), atom(), option_name(), term()) ::
          {:ok, term()} | {:error, String.t()}
  def set_for_filetype(server \\ @default_server, filetype, name, value)
      when is_atom(filetype) and is_atom(name) do
    table = table_name(server)

    case validate_for_table(name, value, table) do
      :ok ->
        :ets.insert(table, {{:filetype, filetype, name}, value})
        {:ok, value}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Returns all current global option values as a map.
  """
  @spec all(server()) :: %{option_name() => term()}
  def all(server \\ @default_server) do
    table = table_name(server)

    :ets.foldl(
      fn
        {name, value, _revision}, acc when is_atom(name) -> Map.put(acc, name, value)
        {name, value}, acc when is_atom(name) -> Map.put(acc, name, value)
        _filetype_entry, acc -> acc
      end,
      %{},
      table
    )
  end

  @doc "Returns true when `name` was updated after monotonic `since_seq`."
  @spec changed_since?(server(), option_name(), integer()) :: boolean()
  def changed_since?(server \\ @default_server, name, since_seq)
      when is_atom(name) and is_integer(since_seq) do
    case :ets.lookup(table_name(server), {:changed_seq, name}) do
      [{{:changed_seq, ^name}, seq}] when is_integer(seq) -> seq > since_seq
      _other -> false
    end
  rescue
    ArgumentError -> false
  catch
    :exit, _reason -> false
  end

  @typedoc "Transient evidence of exact option publications in one ETS incarnation."
  @type version_stamp :: {:option_versions, :ets.tid(), %{atom() => reference()}}

  @doc "Reads authority values without default fallback, together with their publication revisions."
  @spec read_versioned(server(), [option_name()]) ::
          {:ok, map(), version_stamp()} | {:error, :options_unavailable}
  def read_versioned(server \\ @default_server, names) when is_list(names) do
    table = table_name(server)
    incarnation = option_incarnation(table)
    read_versioned_rows(incarnation, names)
  rescue
    ArgumentError -> {:error, :options_unavailable}
  catch
    :exit, _reason -> {:error, :options_unavailable}
  end

  @doc "Validates that every publication and the table incarnation still match."
  @spec validate_version(server(), version_stamp()) ::
          :ok | {:error, :options_changed | :options_unavailable}
  def validate_version(server \\ @default_server, {:option_versions, incarnation, revisions}) do
    case read_versioned(server, Map.keys(revisions)) do
      {:ok, _values, {:option_versions, ^incarnation, ^revisions}} -> :ok
      {:ok, _values, _different} -> {:error, :options_changed}
      {:error, _reason} = error -> error
    end
  end

  @spec read_versioned_rows(:ets.tid() | :undefined, [option_name()]) ::
          {:ok, map(), version_stamp()} | {:error, :options_unavailable}
  defp read_versioned_rows(:undefined, _names), do: {:error, :options_unavailable}

  defp read_versioned_rows(incarnation, names) do
    Enum.reduce_while(names, {:ok, %{}, %{}}, fn name, {:ok, values, revisions} ->
      case :ets.lookup(incarnation, name) do
        [{^name, value, revision}] when is_reference(revision) ->
          {:cont, {:ok, Map.put(values, name, value), Map.put(revisions, name, revision)}}

        _missing_or_unversioned ->
          {:halt, {:error, :options_unavailable}}
      end
    end)
    |> case do
      {:ok, values, revisions} ->
        {:ok, values, {:option_versions, incarnation, revisions}}

      {:error, _reason} = error ->
        error
    end
  end

  @spec option_incarnation(:ets.table()) :: :ets.tid() | :undefined
  defp option_incarnation(table) when is_atom(table), do: :ets.whereis(table)
  defp option_incarnation(table), do: table

  @doc """
  Resets all options (global and per-filetype) to defaults.
  """
  @spec reset(server()) :: :ok
  def reset(server \\ @default_server) do
    table = table_name(server)
    source = option_source(table, server)
    events_registry = option_events_registry(table)
    previous_cursor_animate = get(server, :cursor_animate)
    reset_table(table, source, events_registry)

    broadcast_reset_option(
      :cursor_animate,
      previous_cursor_animate,
      get(server, :cursor_animate),
      source,
      events_registry
    )

    :ok
  end

  @typedoc """
  What a config reload reset: each global option's value before the reset, and the revision of the default it was reset to.
  """
  @type reload_baseline :: %{
          values: %{option_name() => term()},
          revisions: %{option_name() => reference()}
        }

  @doc """
  Resets all options to defaults for a config reload and returns the baseline `publish_reload_changes/2` compares with.

  It publishes nothing. An option the reloaded config sets again announces itself through `set/3`; one the config no longer sets is announced once by `publish_reload_changes/2` after the reload, so no subscriber sees an option flip to its default and back while the config is evaluated.
  """
  @spec reset_for_reload(server()) :: reload_baseline()
  def reset_for_reload(server \\ @default_server) do
    table = table_name(server)
    values = all(server)
    reset_table(table, option_source(table, server), option_events_registry(table))
    %{values: values, revisions: global_revisions(table)}
  end

  @doc """
  Publishes `:option_changed` for each option a reload left at the default `reset_for_reload/1` set, when that default differs from its value before the reload.

  This is how removing a `set` line from the config reaches the subscribers that act on the option: nothing else announces the option going back to its default. An option set again since the reset has already been published by `set/3` and is skipped.
  """
  @spec publish_reload_changes(server(), reload_baseline()) :: :ok
  def publish_reload_changes(server \\ @default_server, %{values: values, revisions: revisions})
      when is_map(values) and is_map(revisions) do
    table = table_name(server)
    source = option_source(table, server)
    events_registry = option_events_registry(table)

    Enum.each(revisions, fn {name, revision} ->
      with [{^name, value, ^revision}] <- :ets.lookup(table, name),
           {:ok, previous_value} <- Map.fetch(values, name) do
        broadcast_reset_option(name, previous_value, value, source, events_registry)
      end
    end)
  end

  @spec reset_table(:ets.table(), server(), Minga.Events.registry()) :: true
  defp reset_table(table, source, events_registry) do
    themes = theme_registry(table)
    :ets.delete_all_objects(table)
    seed_defaults(table)
    seed_runtime_metadata(table, source, events_registry, themes)
  end

  @spec global_revisions(:ets.table()) :: %{option_name() => reference()}
  defp global_revisions(table) do
    :ets.foldl(
      fn
        {name, _value, revision}, acc when is_atom(name) and is_reference(revision) ->
          Map.put(acc, name, revision)

        _other, acc ->
          acc
      end,
      %{},
      table
    )
  end

  @doc """
  Returns the default value for an option.
  """
  @spec default(option_name()) :: term()
  def default(name) when name in @valid_names, do: Map.fetch!(@defaults, name)

  @doc """
  Returns the list of valid option names.
  """
  @spec valid_names() :: [option_name()]
  def valid_names, do: @valid_names

  @doc """
  Returns the type descriptor for an option, or `nil` if unknown.

  Used by `Config.Completion` to determine what value completions
  to offer (enum variants, booleans, etc.).
  """
  @spec type_for(option_name()) :: type_descriptor() | nil
  def type_for(name) when is_atom(name), do: Map.get(@types, name)

  @doc """
  Returns metadata for an option, or `nil` if unknown.
  """
  @spec describe(atom()) :: option_metadata() | nil
  def describe(name) when is_atom(name) do
    with {:ok, type} <- Map.fetch(@types, name),
         {:ok, default} <- Map.fetch(@defaults, name),
         {:ok, description} <- Map.fetch(@descriptions, name) do
      %{name: name, type: type, default: default, description: description}
    else
      :error -> nil
    end
  end

  @doc """
  Returns the config-level provenance chain for an option's effective value.
  """
  @spec provenance(option_name(), atom() | nil) :: [String.t()]
  @spec provenance(server(), option_name(), atom() | nil) :: [String.t()]
  def provenance(name, filetype), do: provenance(@default_server, name, filetype)

  def provenance(server, name, filetype) when is_atom(name) do
    ["default"]
    |> maybe_append(global_override?(server, name), "config.exs")
    |> maybe_append(filetype_override?(server, name, filetype), "filetype #{inspect(filetype)}")
  end

  @doc """
  Returns metadata for all registered extension options.
  """
  @spec extension_option_specs(server()) :: [extension_option_metadata()]
  def extension_option_specs(server \\ @default_server) do
    table = table_name(server)

    :ets.foldl(
      fn
        {{:extension_schema, extension}, schema}, acc
        when is_atom(extension) and is_list(schema) ->
          extension_specs(extension, schema) ++ acc

        _entry, acc ->
          acc
      end,
      [],
      table
    )
    |> Enum.sort_by(&{&1.extension, &1.name})
  end

  @doc """
  Returns metadata for a registered extension option, or `nil` if unknown.
  """
  @spec describe_extension_option(server(), atom(), atom()) :: extension_option_metadata() | nil
  def describe_extension_option(server \\ @default_server, extension, name)
      when is_atom(extension) and is_atom(name) do
    Enum.find(extension_option_specs(server), &(&1.extension == extension and &1.name == name))
  end

  @doc """
  Returns the config-level provenance chain for an extension option's effective value.
  """
  @spec extension_provenance(server(), atom(), atom(), atom() | nil) :: [String.t()]
  def extension_provenance(server \\ @default_server, extension, name, filetype)
      when is_atom(extension) and is_atom(name) do
    ["default"]
    |> maybe_append(extension_global_override?(server, extension, name), "config.exs")
    |> maybe_append(
      extension_filetype_override?(server, extension, name, filetype),
      "filetype #{inspect(filetype)}"
    )
  end

  @doc """
  Returns the full option spec list: `[{name, type, default, description}]`.

  Used by `Config.Completion` to generate completion items with
  type and default information in the detail text.
  """
  @spec option_specs() :: [option_spec()]
  def option_specs, do: @option_specs

  # ── Validation ──────────────────────────────────────────────────────────────

  @doc """
  Validates an option name and value against the type registry.

  Returns `:ok` if valid, or `{:error, reason}` if the name is unknown
  or the value has the wrong type. Used by `Buffer.set_option/3`
  to validate buffer-local option overrides.
  """
  @spec validate_option(atom(), term(), ThemeRegistry.registry()) :: :ok | {:error, String.t()}
  def validate_option(name, value, themes \\ ThemeRegistry)

  def validate_option(:theme, value, themes) when is_atom(value) do
    available = ThemeRegistry.available(themes)

    if value in available do
      :ok
    else
      {:error, "theme must be one of #{inspect(available)}, got: #{inspect(value)}"}
    end
  end

  def validate_option(:theme, value, _themes) do
    {:error, "theme must be a theme name atom, got: #{inspect(value)}"}
  end

  def validate_option(name, value, _themes) do
    case Map.fetch(@types, name) do
      {:ok, type} -> validate_type(type, name, value)
      :error -> {:error, "unknown option: #{inspect(name)}"}
    end
  end

  @spec validate_for_table(atom(), term(), :ets.table()) :: :ok | {:error, String.t()}
  defp validate_for_table(:theme, value, table),
    do: validate_option(:theme, value, theme_registry(table))

  defp validate_for_table(name, value, _table), do: validate_option(name, value)

  @spec validate_type(type_descriptor(), atom(), term()) :: :ok | {:error, String.t()}
  defp validate_type(:pos_integer, _name, value) when is_integer(value) and value > 0, do: :ok

  defp validate_type(:pos_integer, name, value) do
    {:error, "#{name} must be a positive integer, got: #{inspect(value)}"}
  end

  defp validate_type(:non_neg_integer, _name, value) when is_integer(value) and value >= 0,
    do: :ok

  defp validate_type(:non_neg_integer, name, value) do
    {:error, "#{name} must be a non-negative integer, got: #{inspect(value)}"}
  end

  defp validate_type(:integer, _name, value) when is_integer(value), do: :ok

  defp validate_type(:integer, name, value) do
    {:error, "#{name} must be an integer, got: #{inspect(value)}"}
  end

  defp validate_type(:boolean, _name, value) when is_boolean(value), do: :ok

  defp validate_type(:boolean, name, value) do
    {:error, "#{name} must be a boolean, got: #{inspect(value)}"}
  end

  defp validate_type(:atom, _name, value) when is_atom(value), do: :ok

  defp validate_type(:atom, name, value) do
    {:error, "#{name} must be an atom, got: #{inspect(value)}"}
  end

  defp validate_type({:enum, _allowed}, :agent_provider, :pi_rpc) do
    {:error, "agent_provider no longer supports :pi_rpc. Use :native instead."}
  end

  defp validate_type({:enum, _allowed}, :agent_provider, value) when is_binary(value) do
    if String.trim(value) == "" do
      {:error, "agent_provider provider id must be a non-empty string"}
    else
      :ok
    end
  end

  defp validate_type({:enum, allowed}, name, value) when is_atom(value) do
    if value in allowed do
      :ok
    else
      {:error, "#{name} must be one of #{inspect(allowed)}, got: #{inspect(value)}"}
    end
  end

  defp validate_type({:enum, allowed}, name, value) do
    {:error, "#{name} must be one of #{inspect(allowed)}, got: #{inspect(value)}"}
  end

  defp validate_type(:string, _name, value) when is_binary(value), do: :ok

  defp validate_type(:string, name, value) do
    {:error, "#{name} must be a string, got: #{inspect(value)}"}
  end

  defp validate_type(:string_or_nil, _name, nil), do: :ok
  defp validate_type(:string_or_nil, _name, value) when is_binary(value), do: :ok

  defp validate_type(:string_or_nil, name, value) do
    {:error, "#{name} must be a string or nil, got: #{inspect(value)}"}
  end

  defp validate_type(:string_list, _name, value) when is_list(value) do
    if Enum.all?(value, &is_binary/1) do
      :ok
    else
      {:error, "expected a list of strings, got non-string elements"}
    end
  end

  defp validate_type(:string_list, name, value) do
    {:error, "#{name} must be a list of strings, got: #{inspect(value)}"}
  end

  defp validate_type(:atom_list, _name, value) when is_list(value) do
    if Enum.all?(value, &is_atom/1) do
      :ok
    else
      {:error, "expected a list of atoms, got non-atom elements"}
    end
  end

  defp validate_type(:atom_list, name, value) do
    {:error, "#{name} must be a list of atoms, got: #{inspect(value)}"}
  end

  defp validate_type(:map_or_nil, _name, nil), do: :ok
  defp validate_type(:map_or_nil, _name, value) when is_map(value), do: :ok

  defp validate_type(:map_or_nil, name, value) do
    {:error, "#{name} must be a map or nil, got: #{inspect(value)}"}
  end

  # A map whose keys and values each come from a fixed list.
  # An entry outside the lists is an error and never ignored.
  # A mistyped key would otherwise look like a setting that does nothing.
  defp validate_type({:atom_map, keys, values}, name, value) when is_map(value) do
    case Enum.find(value, fn {key, setting} -> key not in keys or setting not in values end) do
      nil ->
        :ok

      {key, setting} ->
        {:error,
         "#{name} maps one of #{inspect(keys)} to one of #{inspect(values)}, got: #{inspect(key)} => #{inspect(setting)}"}
    end
  end

  defp validate_type({:atom_map, keys, values}, name, value) do
    {:error,
     "#{name} must be a map from one of #{inspect(keys)} to one of #{inspect(values)}, got: #{inspect(value)}"}
  end

  defp validate_type(:map_list, _name, value) when is_list(value) do
    if Enum.all?(value, &is_map/1) do
      :ok
    else
      {:error, "expected a list of maps, got non-map elements"}
    end
  end

  defp validate_type(:map_list, name, value) do
    {:error, "#{name} must be a list of maps, got: #{inspect(value)}"}
  end

  defp validate_type(:float_or_nil, _name, nil), do: :ok
  defp validate_type(:float_or_nil, _name, value) when is_float(value) and value > 0, do: :ok
  defp validate_type(:float_or_nil, _name, value) when is_integer(value) and value > 0, do: :ok

  defp validate_type(:float_or_nil, name, value) do
    {:error, "#{name} must be a positive number or nil, got: #{inspect(value)}"}
  end

  # :any is used for options whose values are complex types (lists of atoms,
  # nested keywords) that don't fit the simple type validators. Agent hooks use
  # it because they are normalized by MingaAgent.Config into typed structs.
  defp validate_type(:any, _name, _value), do: :ok

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec maybe_append([String.t()], boolean(), String.t()) :: [String.t()]
  defp maybe_append(chain, true, label), do: Enum.concat(chain, [label])
  defp maybe_append(chain, false, _label), do: chain

  @spec global_override?(server(), atom()) :: boolean()
  defp global_override?(server, name) do
    case Map.fetch(@defaults, name) do
      {:ok, default} -> get(server, name) != default
      :error -> false
    end
  end

  @spec filetype_override?(server(), atom(), atom() | nil) :: boolean()
  defp filetype_override?(_server, _name, nil), do: false

  defp filetype_override?(server, name, filetype) when is_atom(filetype) do
    table = table_name(server)
    :ets.lookup(table, {:filetype, filetype, name}) != []
  rescue
    ArgumentError -> false
  end

  @spec extension_specs(atom(), [Minga.Extension.option_spec()]) :: [extension_option_metadata()]
  defp extension_specs(extension, schema) do
    Enum.map(schema, fn {name, type, default, description} ->
      %{
        extension: extension,
        name: name,
        type: type,
        default: default,
        description: description
      }
    end)
  end

  @spec extension_global_override?(server(), atom(), atom()) :: boolean()
  defp extension_global_override?(server, extension, name) do
    case describe_extension_option(server, extension, name) do
      %{default: default} -> get_extension_option(server, extension, name) != default
      nil -> false
    end
  end

  @spec extension_filetype_override?(server(), atom(), atom(), atom() | nil) :: boolean()
  defp extension_filetype_override?(_server, _extension, _name, nil), do: false

  defp extension_filetype_override?(server, extension, name, filetype) when is_atom(filetype) do
    table = table_name(server)
    :ets.lookup(table, {:filetype, filetype, {:extension, extension, name}}) != []
  rescue
    ArgumentError -> false
  end

  @spec extension_default(:ets.table(), atom(), atom()) :: term() | nil
  defp extension_default(table, ext_name, opt_name) do
    case :ets.lookup(table, {:extension_default, ext_name, opt_name}) do
      [{_, default}] -> default
      [] -> nil
    end
  end

  @spec validate_extension_value(:ets.table(), atom(), atom(), term()) ::
          :ok | {:error, String.t()}
  defp validate_extension_value(table, ext_name, opt_name, value) do
    case :ets.lookup(table, {:extension_type, ext_name, opt_name}) do
      [{_, type}] -> validate_type(type, opt_name, value)
      [] -> {:error, "extension #{ext_name}: unknown option #{inspect(opt_name)}"}
    end
  end

  @default_table :"#{__MODULE__}_ets"

  @spec table_name(GenServer.server()) :: :ets.table()
  defp table_name(__MODULE__), do: @default_table
  defp table_name(server), do: Minga.EtsTableRegistry.table_name(__MODULE__, server)

  @spec seed_defaults(:ets.table()) :: true
  defp seed_defaults(table) do
    entries = Enum.map(@defaults, fn {name, value} -> option_row(name, value) end)
    :ets.insert(table, entries ++ @filetype_defaults)
  end

  @spec option_row(atom(), term()) :: {atom(), term(), reference()}
  defp option_row(name, value), do: {name, value, make_ref()}

  @spec seed_runtime_metadata(
          :ets.table(),
          server(),
          Minga.Events.registry(),
          ThemeRegistry.registry()
        ) ::
          true
  defp seed_runtime_metadata(table, source, events_registry, themes) do
    :ets.insert(table, [
      {{:__metadata__, :source}, source},
      {{:__metadata__, :events_registry}, events_registry},
      {{:__metadata__, :theme_registry}, themes}
    ])
  end

  @spec theme_registry(:ets.table()) :: ThemeRegistry.registry()
  defp theme_registry(table) do
    :ets.lookup_element(table, {:__metadata__, :theme_registry}, 2, ThemeRegistry)
  end

  @spec option_source(:ets.table(), server()) :: server()
  defp option_source(table, fallback) do
    case :ets.lookup(table, {:__metadata__, :source}) do
      [{{:__metadata__, :source}, source}] -> source
      [] -> fallback
    end
  end

  @spec broadcast_reset_option(option_name(), term(), term(), server(), Minga.Events.registry()) ::
          :ok
  defp broadcast_reset_option(_name, value, value, _source, _events_registry), do: :ok

  defp broadcast_reset_option(name, _previous_value, value, source, events_registry) do
    Minga.Events.broadcast(
      :option_changed,
      %Minga.Events.OptionChangedEvent{source: source, name: name, value: value},
      events_registry
    )
  end

  @spec option_events_registry(:ets.table()) :: Minga.Events.registry()
  defp option_events_registry(table) do
    case :ets.lookup(table, {:__metadata__, :events_registry}) do
      [{{:__metadata__, :events_registry}, events_registry}] -> events_registry
      [] -> Minga.Events.default_registry()
    end
  end

  @impl GenServer
  def handle_call(:table_name, _from, %{table: table} = state) do
    {:reply, table, state}
  end
end
