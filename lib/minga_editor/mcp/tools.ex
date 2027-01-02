defmodule MingaEditor.MCP.Tools do
  @moduledoc """
  Schema validation, closed-set error mapping, and execution for the BEAM MCP read-only and navigation tools.

  Tools that can serve data from Layer 1 (`read_buffer`, `list_diagnostics`, `get_messages`) bypass `MingaEditor`'s mailbox completely. Only `get_context` and `open_location` serialize through the `MingaEditor` generation owner.
  """

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias Minga.Buffer.Selection
  alias Minga.Buffer.Span
  alias Minga.Core.PositionEncoding
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Help.Lookup
  alias Minga.Log.MessagesBuffer
  alias Minga.LSP.SyncServer
  alias Minga.Mode.VisualState
  alias Minga.Project.Root
  alias MingaAgent.SessionManager
  alias MingaEditor.Control.Inspect
  alias MingaEditor.Control.Screen
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.MCP.Commands
  alias MingaEditor.MCP.Identity
  alias MingaEditor.MCP.Operations
  alias MingaEditor.State, as: EditorState

  @max_read_lines 200
  @max_read_bytes 32_768
  @max_diagnostics_limit 200
  @default_diagnostics_limit 100
  @max_messages_limit 200
  @default_messages_limit 100
  @max_selection_bytes 4_096
  @editor_call_timeout 5_000
  @default_open_timeout_ms 2_000
  @start_session_timeout_ms 15_000
  @max_wait_ms 30_000
  @uuid_pattern ~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

  @sensitive_exact_names MapSet.new([
                           "authorized_keys",
                           "known_hosts"
                         ])

  @sensitive_prefixes [".env", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"]
  @sensitive_extensions [".pem", ".key", ".ppk"]

  @error_messages %{
    invalid_request: "invalid request",
    unknown_tool: "unknown tool",
    invalid_arguments: "invalid tool arguments",
    authentication_failed: "authentication failed",
    server_stopped: "mcp server stopped",
    frame_too_large: "request frame too large",
    response_too_large: "response exceeded maximum frame size",
    workspace_required: "workspace root is required",
    path_outside_workspace: "path escapes workspace root",
    sensitive_path_denied: "sensitive file access denied",
    buffer_denied: "non-file buffer access denied",
    not_found: "file or buffer not found",
    buffer_unavailable: "buffer unavailable",
    editor_unavailable: "editor unavailable",
    messages_unavailable: "messages buffer unavailable",
    line_out_of_range: "line out of range",
    column_out_of_range: "column out of range",
    column_not_boundary: "column does not fall on a UTF-16 boundary",
    unsupported_capability: "frontend does not support presented confirmation",
    presentation_timeout: "timed out waiting for frontend presentation",
    navigation_failed: "navigation failed",
    capability_disabled: "session tools require mcp_server mode :sessions",
    not_mcp_session: "session is not owned by the MCP server",
    provider_turn_unconfirmed:
      "The provider has not confirmed that the previous turn ended. The conversation was not cleared. If the provider cannot confirm completion, close this session and start a new one.",
    session_busy: "session already has an active turn",
    session_capacity: "maximum number of active MCP sessions reached",
    session_start_failed: "failed to start agent session",
    session_start_timeout: "timed out waiting for agent session to start",
    session_unavailable: "agent session is unavailable",
    submission_conflict: "submission_id already used with different session or prompt",
    unknown_or_expired: "turn handle is unknown or expired",
    waiter_capacity: "maximum number of concurrent turn waiters reached",
    commands_disabled:
      "MCP commands are off; the user turns them on with Minga.Config.set(:mcp_commands, true)",
    unknown_command: "command is not on Minga's MCP command list",
    not_available: "command is not available where Minga's focus is now",
    composer_not_focused: "the agent composer does not have focus",
    slash_command_not_allowed: "the composer holds a slash command outside the MCP command list",
    picker_not_allowed: "the open picker does not accept MCP commands",
    choice_not_found: "no such choice in the open list",
    choice_not_allowed:
      "that choice acts on an account, a key or a list rather than selecting; it is not on the MCP command list",
    stale_cursor: "discovery cursor is stale; repeat discover_operations without a cursor",
    internal_error: "internal error"
  }

  @help_tool_name Lookup.name()
  @read_only_tool_names [
    @help_tool_name,
    "get_context",
    "discover_operations",
    "invoke_operation",
    "read_buffer",
    "list_diagnostics",
    "get_messages",
    "open_location"
  ]

  @session_tool_names [
    "start_session",
    "send_prompt",
    "read_turn",
    "cancel_turn",
    "clear_session",
    "close_session",
    "list_sessions"
  ]

  @control_tool_names ["read_screen", "run_command"]

  @tool_names @read_only_tool_names ++ @session_tool_names ++ @control_tool_names

  @type error_code ::
          :invalid_request
          | :unknown_tool
          | :invalid_arguments
          | :authentication_failed
          | :server_stopped
          | :frame_too_large
          | :response_too_large
          | :workspace_required
          | :path_outside_workspace
          | :sensitive_path_denied
          | :buffer_denied
          | :not_found
          | :buffer_unavailable
          | :editor_unavailable
          | :messages_unavailable
          | :line_out_of_range
          | :column_out_of_range
          | :column_not_boundary
          | :unsupported_capability
          | :presentation_timeout
          | :navigation_failed
          | :capability_disabled
          | :not_mcp_session
          | :provider_turn_unconfirmed
          | :session_busy
          | :session_capacity
          | :session_start_failed
          | :session_start_timeout
          | :session_unavailable
          | :submission_conflict
          | :unknown_or_expired
          | :waiter_capacity
          | :commands_disabled
          | :stale_cursor
          | Commands.refusal()
          | :internal_error

  @type tool_ctx :: %{
          required(:identity) => Identity.t(),
          required(:editor) => pid(),
          optional(:diagnostics_server) => GenServer.server(),
          optional(:messages_buffer) => pid() | nil
        }

  @doc "Returns the catalog accepted by the authenticated editor socket, without bridge routing fields."
  @spec tool_definitions(Identity.mode()) :: [map()]
  def tool_definitions(mode \\ :read_only) do
    sessions = if mode == :sessions, do: session_tool_definitions(), else: []
    read_only_tool_definitions() ++ sessions ++ control_tool_definitions()
  end

  # `read_screen` only reads. `run_command` is listed in every mode and refused until the user turns on
  # `:mcp_commands`, which can change while a client stays connected.
  @spec control_tool_definitions() :: [map()]
  defp control_tool_definitions do
    [
      %{
        "name" => "read_screen",
        "description" =>
          "Read what Minga shows now, as the macOS app and the terminal both render it: focus, status line segments and message, open popups with their entries (picker, composer completion, completion, minibuffer, which-key), notifications, and the agent conversation (status, model, thinking level, pending model change, composer, queue). Message bodies (composer draft, transcript, notification bodies, queued text) are included only while the user's :mcp_commands opt-in is on; transcript_limit then adds the newest transcript messages.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "transcript_limit" => %{
              "type" => "integer",
              "minimum" => 0,
              "maximum" => Screen.max_transcript()
            }
          }
        }
      },
      %{
        "name" => "run_command",
        "description" =>
          "Run one named command from Minga's MCP command list, through the same path its key takes, and return the screen afterwards. Requires the user's :mcp_commands opt-in. Commands: " <>
            Enum.map_join(Commands.definitions(), "; ", fn d ->
              args =
                if d["arguments"] == %{},
                  do: "",
                  else:
                    " (" <>
                      Enum.map_join(d["arguments"], ", ", fn {k, v} -> "#{k}: #{v}" end) <> ")"

              d["name"] <> args <> ": " <> d["description"]
            end),
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["command"],
          "properties" => %{
            "command" => %{"type" => "string", "enum" => Commands.names()},
            "arguments" => %{"type" => "object"},
            "transcript_limit" => %{
              "type" => "integer",
              "minimum" => 0,
              "maximum" => Screen.max_transcript()
            }
          }
        }
      }
    ]
  end

  @spec read_only_tool_definitions() :: [map()]
  defp read_only_tool_definitions do
    [
      Lookup.descriptor(),
      %{
        "name" => "get_context",
        "description" =>
          "Inspect live Minga editor context including active file, cursor, selection, open tabs/windows, workspace root, mode, and frontend capabilities.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "continuation" => %{"type" => "string"},
            "choice_limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 25}
          }
        }
      },
      %{
        "name" => "discover_operations",
        "description" =>
          "Discover the chosen Minga instance, workspace, visible surfaces, focused pane, document, relevant targets, and live per-target operation availability with bounded pagination. Returns signed offers for invoke_operation without exposing private content or internal session tools.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "query" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
            "purpose" => %{"type" => "string", "enum" => Operations.purposes()},
            "target" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
            "availability" => %{"type" => "string", "enum" => Operations.availabilities()},
            "require_presented" => %{"type" => "boolean"},
            "limit" => %{
              "type" => "integer",
              "minimum" => 1,
              "maximum" => elem(Operations.page_limits(), 1)
            },
            "cursor" => %{"type" => "string", "minLength" => 1, "maxLength" => 512}
          }
        }
      },
      %{
        "name" => "invoke_operation",
        "description" =>
          "Invoke one discovered operation using its exact operation ID and signed offer from discover_operations. Revalidates instance, target, operation registration, eligibility, and authorization at execution time, and returns a structured verification receipt (applied, presented, timeout, refused, stale, or failed).",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["operation", "offer"],
          "properties" => %{
            "operation" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
            "offer" => %{"type" => "string", "minLength" => 1, "maxLength" => 4_096},
            "arguments" => %{"type" => "object"},
            "wait_for" => %{"type" => "string", "enum" => ["applied", "presented"]},
            "require_presented" => %{"type" => "boolean"},
            "timeout_ms" => %{"type" => "integer", "minimum" => 50, "maximum" => 10_000}
          }
        }
      },
      %{
        "name" => "read_buffer",
        "description" =>
          "Read bounded lines from an open (including unsaved) buffer or workspace file pinned inside workspace_root.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["path"],
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1},
            "start_line" => %{"type" => "integer", "minimum" => 1},
            "line_count" => %{
              "type" => "integer",
              "minimum" => 1,
              "maximum" => @max_read_lines
            }
          }
        }
      },
      %{
        "name" => "list_diagnostics",
        "description" =>
          "List warm LSP diagnostics from ETS without blocking the editor mailbox.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1},
            "severity" => %{
              "type" => "string",
              "enum" => ["error", "warning", "info", "hint"]
            },
            "limit" => %{
              "type" => "integer",
              "minimum" => 1,
              "maximum" => @max_diagnostics_limit
            }
          }
        }
      },
      %{
        "name" => "get_messages",
        "description" =>
          "Read bounded recent lines from the *Messages* log buffer with optional since_line pagination and substring filter.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "since_line" => %{"type" => "integer", "minimum" => 0},
            "limit" => %{
              "type" => "integer",
              "minimum" => 1,
              "maximum" => @max_messages_limit
            },
            "filter" => %{"type" => "string"}
          }
        }
      },
      %{
        "name" => "open_location",
        "description" =>
          "Open a workspace file and jump Minga to a 1-based line and 0-based UTF-16 column.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["path", "line"],
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1},
            "line" => %{"type" => "integer", "minimum" => 1},
            "column" => %{"type" => "integer", "minimum" => 0},
            "wait_for" => %{"type" => "string", "enum" => ["applied", "presented"]},
            "require_presented" => %{"type" => "boolean"},
            "timeout_ms" => %{"type" => "integer", "minimum" => 50, "maximum" => 10_000}
          }
        }
      }
    ]
  end

  @spec session_tool_definitions() :: [map()]
  defp session_tool_definitions do
    [
      %{
        "name" => "start_session",
        "description" =>
          "Start a warm MingaAgent.Session in the background, registered in Minga's tasks drawer without changing editor focus or opening splits.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "model" => %{"type" => "string", "minLength" => 1},
            "thinking" => %{"type" => "string", "minLength" => 1},
            "label" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        "name" => "send_prompt",
        "description" =>
          "Send a prompt to an idle MCP-owned session with UUID submission_id idempotency and optional bounded wait_ms.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id", "prompt", "submission_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1},
            "prompt" => %{"type" => "string", "minLength" => 1},
            "submission_id" => %{
              "type" => "string",
              "format" => "uuid",
              "minLength" => 36,
              "maxLength" => 36
            },
            "wait_ms" => %{"type" => "integer", "minimum" => 0, "maximum" => @max_wait_ms}
          }
        }
      },
      %{
        "name" => "read_turn",
        "description" =>
          "Read or await the structured receipt for a turn handle with optional bounded wait_ms.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["turn_handle"],
          "properties" => %{
            "turn_handle" => %{"type" => "string", "minLength" => 1},
            "wait_ms" => %{"type" => "integer", "minimum" => 0, "maximum" => @max_wait_ms}
          }
        }
      },
      %{
        "name" => "cancel_turn",
        "description" => "Cancel the active turn on an MCP-owned session.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        "name" => "clear_session",
        "description" =>
          "Clear conversation history on an idle MCP-owned session while keeping the warm process alive.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        "name" => "close_session",
        "description" => "Close and stop an MCP-owned session.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        "name" => "list_sessions",
        "description" => "List active agent sessions known to Minga.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "owner" => %{"type" => "string", "enum" => ["mcp", "all"]}
          }
        }
      }
    ]
  end

  @doc "Returns the closed-set string error code for an atom error."
  @spec error_code(error_code() | atom()) :: String.t()
  def error_code(code) when is_map_key(@error_messages, code), do: Atom.to_string(code)
  def error_code(_other), do: "internal_error"

  @doc "Returns the closed-set human error message for an atom error without raw inspect terms."
  @spec error_message(error_code() | atom()) :: String.t()
  def error_message(code) when is_map_key(@error_messages, code),
    do: Map.fetch!(@error_messages, code)

  def error_message(_other), do: Map.fetch!(@error_messages, :internal_error)

  @doc "Executes one MCP tool call with strict schema validation and closed-set errors."
  @spec execute(String.t(), term(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  def execute(tool_name, arguments, ctx)
      when is_binary(tool_name) and is_map(ctx) do
    with :ok <- check_tool_name(tool_name),
         :ok <- check_tool_mode(tool_name, ctx.identity.mode),
         {:ok, normalized} <- validate_arguments(tool_name, arguments) do
      dispatch_tool(tool_name, normalized, ctx)
    end
  end

  def execute(_tool_name, _arguments, _ctx), do: {:error, :invalid_request}

  @doc "Validates tool arguments against the tool's `additionalProperties: false` schema."
  @spec validate_arguments(String.t(), term()) ::
          {:ok, map()} | {:error, :unknown_tool | :invalid_arguments}
  def validate_arguments(tool_name, arguments) when is_binary(tool_name) do
    case check_tool_name(tool_name) do
      :ok when is_map(arguments) -> do_validate_arguments(tool_name, arguments)
      :ok -> {:error, :invalid_arguments}
      {:error, _} = err -> err
    end
  end

  def validate_arguments(_tool_name, _arguments), do: {:error, :invalid_request}

  @spec check_tool_name(String.t()) :: :ok | {:error, :unknown_tool}
  defp check_tool_name(name) when name in @tool_names, do: :ok
  defp check_tool_name(_name), do: {:error, :unknown_tool}

  @spec check_tool_mode(String.t(), Identity.mode()) :: :ok | {:error, :capability_disabled}
  defp check_tool_mode(name, :read_only) when name in @session_tool_names,
    do: {:error, :capability_disabled}

  defp check_tool_mode(_name, _mode), do: :ok

  @spec do_validate_arguments(String.t(), map()) :: {:ok, map()} | {:error, :invalid_arguments}
  defp do_validate_arguments(@help_tool_name, args), do: Lookup.validate(args)

  defp do_validate_arguments("get_context", args) do
    with :ok <- allow_only_keys(args, ["continuation", "choice_limit"]),
         {:ok, continuation} <- optional_non_empty_string(args, "continuation"),
         {:ok, choice_limit} <- optional_int_range(args, "choice_limit", 1, 25, 25) do
      {:ok, %{continuation: continuation, choice_limit: choice_limit}}
    end
  end

  defp do_validate_arguments("discover_operations", args) do
    {default_limit, max_limit} = Operations.page_limits()

    purpose_map = Map.new(Operations.purposes(), &{&1, &1})

    availability_map = %{
      "all" => :all,
      "available" => :available,
      "unavailable" => :unavailable
    }

    with :ok <-
           allow_only_keys(args, [
             "query",
             "purpose",
             "target",
             "availability",
             "require_presented",
             "limit",
             "cursor"
           ]),
         {:ok, query} <- optional_bounded_string(args, "query", 1, 256),
         {:ok, purpose} <- optional_enum(args, "purpose", purpose_map),
         {:ok, target} <- optional_bounded_string(args, "target", 1, 256),
         {:ok, availability} <- optional_enum(args, "availability", availability_map, :all),
         {:ok, require_presented} <- optional_boolean(args, "require_presented", false),
         {:ok, limit} <- optional_int_range(args, "limit", 1, max_limit, default_limit),
         {:ok, cursor} <- optional_bounded_string(args, "cursor", 1, 512) do
      {:ok,
       %{
         query: query,
         purpose: purpose,
         target: target,
         availability: availability,
         require_presented: require_presented,
         limit: limit,
         cursor: cursor
       }}
    end
  end

  defp do_validate_arguments("invoke_operation", args) do
    with :ok <-
           allow_only_keys(args, [
             "operation",
             "offer",
             "arguments",
             "wait_for",
             "require_presented",
             "timeout_ms"
           ]),
         {:ok, operation} <- required_bounded_string(args, "operation", 1, 256),
         {:ok, offer} <- required_bounded_string(args, "offer", 1, 4_096),
         {:ok, op_args} <- optional_map(args, "arguments", %{}),
         {:ok, wait_for} <-
           optional_enum(
             args,
             "wait_for",
             %{"applied" => :applied, "presented" => :presented},
             :applied
           ),
         {:ok, require_presented} <- optional_boolean(args, "require_presented", false),
         {:ok, timeout_ms} <-
           optional_int_range(args, "timeout_ms", 50, 10_000, @default_open_timeout_ms) do
      {:ok,
       %{
         operation: operation,
         offer: offer,
         arguments: op_args,
         wait_for: wait_for,
         require_presented: require_presented,
         timeout_ms: timeout_ms
       }}
    end
  end

  defp do_validate_arguments("read_buffer", args) do
    with :ok <- allow_only_keys(args, ["path", "start_line", "line_count"]),
         {:ok, path} <- required_non_empty_string(args, "path"),
         {:ok, start_line} <- optional_int_min(args, "start_line", 1, 1),
         {:ok, line_count} <-
           optional_int_range(args, "line_count", 1, @max_read_lines, @max_read_lines) do
      {:ok, %{path: path, start_line: start_line, line_count: line_count}}
    end
  end

  defp do_validate_arguments("list_diagnostics", args) do
    with :ok <- allow_only_keys(args, ["path", "severity", "limit"]),
         {:ok, path} <- optional_non_empty_string(args, "path"),
         {:ok, severity} <-
           optional_enum(args, "severity", %{
             "error" => :error,
             "warning" => :warning,
             "info" => :info,
             "hint" => :hint
           }),
         {:ok, limit} <-
           optional_int_range(
             args,
             "limit",
             1,
             @max_diagnostics_limit,
             @default_diagnostics_limit
           ) do
      {:ok, %{path: path, severity: severity, limit: limit}}
    end
  end

  defp do_validate_arguments("get_messages", args) do
    with :ok <- allow_only_keys(args, ["since_line", "limit", "filter"]),
         {:ok, since_line} <- optional_int_min(args, "since_line", 0, nil),
         {:ok, limit} <-
           optional_int_range(args, "limit", 1, @max_messages_limit, @default_messages_limit),
         {:ok, filter} <- optional_string(args, "filter") do
      {:ok, %{since_line: since_line, limit: limit, filter: filter}}
    end
  end

  defp do_validate_arguments("open_location", args) do
    with :ok <-
           allow_only_keys(args, [
             "path",
             "line",
             "column",
             "wait_for",
             "require_presented",
             "timeout_ms"
           ]),
         {:ok, path} <- required_non_empty_string(args, "path"),
         {:ok, line} <- required_int_min(args, "line", 1),
         {:ok, column} <- optional_int_min(args, "column", 0, 0),
         {:ok, wait_for} <-
           optional_enum(
             args,
             "wait_for",
             %{"applied" => :applied, "presented" => :presented},
             :applied
           ),
         {:ok, require_presented} <- optional_boolean(args, "require_presented", false),
         {:ok, timeout_ms} <-
           optional_int_range(args, "timeout_ms", 50, 10_000, @default_open_timeout_ms) do
      {:ok,
       %{
         path: path,
         line: line,
         column: column,
         wait_for: wait_for,
         require_presented: require_presented,
         timeout_ms: timeout_ms
       }}
    end
  end

  defp do_validate_arguments("start_session", args) do
    with :ok <- allow_only_keys(args, ["model", "thinking", "label"]),
         {:ok, model} <- optional_non_empty_string(args, "model"),
         {:ok, thinking} <- optional_non_empty_string(args, "thinking"),
         {:ok, label} <- optional_non_empty_string(args, "label") do
      {:ok, %{model: model, thinking: thinking, label: label}}
    end
  end

  defp do_validate_arguments("send_prompt", args) do
    with :ok <- allow_only_keys(args, ["session_id", "prompt", "submission_id", "wait_ms"]),
         {:ok, session_id} <- required_non_empty_string(args, "session_id"),
         {:ok, prompt} <- required_non_blank_string(args, "prompt"),
         {:ok, submission_id} <- required_uuid_string(args, "submission_id"),
         {:ok, wait_ms} <- optional_int_range(args, "wait_ms", 0, @max_wait_ms, 0) do
      {:ok,
       %{
         session_id: session_id,
         prompt: prompt,
         submission_id: submission_id,
         wait_ms: wait_ms
       }}
    end
  end

  defp do_validate_arguments("read_turn", args) do
    with :ok <- allow_only_keys(args, ["turn_handle", "wait_ms"]),
         {:ok, turn_handle} <- required_non_empty_string(args, "turn_handle"),
         {:ok, wait_ms} <- optional_int_range(args, "wait_ms", 0, @max_wait_ms, 0) do
      {:ok, %{turn_handle: turn_handle, wait_ms: wait_ms}}
    end
  end

  defp do_validate_arguments("cancel_turn", args) do
    with :ok <- allow_only_keys(args, ["session_id"]),
         {:ok, session_id} <- required_non_empty_string(args, "session_id") do
      {:ok, %{session_id: session_id}}
    end
  end

  defp do_validate_arguments("clear_session", args) do
    with :ok <- allow_only_keys(args, ["session_id"]),
         {:ok, session_id} <- required_non_empty_string(args, "session_id") do
      {:ok, %{session_id: session_id}}
    end
  end

  defp do_validate_arguments("close_session", args) do
    with :ok <- allow_only_keys(args, ["session_id"]),
         {:ok, session_id} <- required_non_empty_string(args, "session_id") do
      {:ok, %{session_id: session_id}}
    end
  end

  defp do_validate_arguments("read_screen", args) do
    with :ok <- allow_only_keys(args, ["transcript_limit"]),
         {:ok, limit} <-
           optional_int_range(args, "transcript_limit", 0, Screen.max_transcript(), 0) do
      {:ok, %{transcript_limit: limit}}
    end
  end

  defp do_validate_arguments("run_command", args) do
    with :ok <- allow_only_keys(args, ["command", "arguments", "transcript_limit"]),
         {:ok, name} <- required_non_empty_string(args, "command"),
         {:ok, limit} <-
           optional_int_range(args, "transcript_limit", 0, Screen.max_transcript(), 0) do
      {:ok, %{command: name, arguments: Map.get(args, "arguments", %{}), transcript_limit: limit}}
    end
  end

  defp do_validate_arguments("list_sessions", args) do
    with :ok <- allow_only_keys(args, ["owner"]),
         {:ok, owner} <-
           optional_enum(args, "owner", %{"mcp" => :mcp, "all" => :all}, :mcp) do
      {:ok, %{owner: owner}}
    end
  end

  @spec dispatch_tool(String.t(), map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  # An MCP connection permits reading installed Help, not inspecting a command Help pane.
  defp dispatch_tool(@help_tool_name, args, _ctx), do: Lookup.call(args, :host)

  defp dispatch_tool("get_context", args, ctx) do
    GenServer.call(
      ctx.editor,
      {:mcp_get_context, ctx.identity.core_instance_id, args.continuation, args.choice_limit},
      @editor_call_timeout
    )
    |> normalize_inspect_error()
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  defp dispatch_tool("discover_operations", args, ctx) do
    messages_pid = Map.get(ctx, :messages_buffer) || MessagesBuffer.pid()
    deps = %{messages_available?: is_pid(messages_pid)}

    GenServer.call(
      ctx.editor,
      {:mcp_discover_operations, ctx.identity.core_instance_id, args, deps},
      @editor_call_timeout
    )
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  defp dispatch_tool("invoke_operation", args, ctx) do
    invoke_operation_on_editor(args, ctx)
  end

  defp dispatch_tool("read_buffer", args, ctx) do
    read_buffer_off_mailbox(args, ctx.identity.workspace_root)
  end

  defp dispatch_tool("list_diagnostics", args, ctx) do
    list_diagnostics_off_mailbox(
      args,
      ctx.identity.workspace_root,
      Map.get(ctx, :diagnostics_server, Diagnostics)
    )
  end

  defp dispatch_tool("get_messages", args, ctx) do
    messages_pid = Map.get(ctx, :messages_buffer) || MessagesBuffer.pid()
    get_messages_off_mailbox(args, messages_pid)
  end

  defp dispatch_tool("open_location", args, ctx) do
    open_location_on_editor(args, ctx)
  end

  defp dispatch_tool("start_session", args, ctx) do
    start_session_on_editor(args, ctx)
  end

  defp dispatch_tool("send_prompt", args, ctx) do
    send_prompt_on_editor(args, ctx)
  end

  defp dispatch_tool("read_turn", args, ctx) do
    read_turn_on_editor(args, ctx)
  end

  defp dispatch_tool("cancel_turn", args, ctx) do
    cancel_turn_on_editor(args, ctx)
  end

  defp dispatch_tool("clear_session", args, ctx) do
    clear_session_on_editor(args, ctx)
  end

  defp dispatch_tool("close_session", args, ctx) do
    close_session_on_editor(args, ctx)
  end

  defp dispatch_tool("list_sessions", args, ctx) do
    list_sessions_on_editor(args, ctx)
  end

  defp dispatch_tool("read_screen", args, ctx) do
    GenServer.call(ctx.editor, {:mcp_read_screen, args.transcript_limit}, @editor_call_timeout)
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  defp dispatch_tool("run_command", args, ctx) do
    case Commands.validate(args.command, args.arguments) do
      {:ok, command} ->
        GenServer.call(
          ctx.editor,
          {:mcp_run_command, command, args.transcript_limit},
          @editor_call_timeout
        )

      {:error, code} ->
        Minga.Log.message(
          :warning,
          :editor,
          "MCP command refused: #{inspect(String.slice(args.command, 0, 64))} (#{code})"
        )

        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  # ── Editor-Side Context Builder (called inside MingaEditor) ──────────────────

  @doc """
  Builds the `get_context` response inside the serialized `MingaEditor` process.
  """
  @spec build_context(EditorState.t(), String.t(), String.t() | nil, pos_integer()) ::
          {:ok, map()} | {:error, Inspect.inspect_error()}
  def build_context(%EditorState{} = state, scope_id, continuation, choice_limit)
      when is_binary(scope_id) do
    with {:ok, inspection} <- Inspect.inspect(state, scope_id, continuation, choice_limit) do
      workspace_root = resolve_workspace_root(state)
      {active_file, cursor, selection} = active_buffer_context(state)

      {:ok,
       %{
         "workspace_root" => workspace_root,
         "mode" => Atom.to_string(state.workspace.editing.mode),
         "capabilities" => Capabilities.to_map(state.frontend.capabilities),
         "active_file" => active_file,
         "cursor" => cursor,
         "selection" => selection,
         "inspection" => inspection
       }}
    end
  end

  @doc """
  Resolves the editor's workspace root path from tree or project state.
  """
  @spec resolve_workspace_root(EditorState.t()) :: String.t() | nil
  def resolve_workspace_root(%EditorState{} = state) do
    raw_root =
      state.workspace.file_tree.project_root ||
        state.workspace.file_tree.original_root ||
        project_server_root(state.interaction.project_server) ||
        Minga.Project.resolve_root()

    canonical_root(raw_root)
  end

  @spec project_server_root(GenServer.server() | nil) :: String.t() | nil
  defp project_server_root(nil), do: nil

  defp project_server_root(server) do
    case Minga.Project.workspace_root(server) do
      %Root{path: path} when is_binary(path) -> path
      _other -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec canonical_root(String.t() | nil) :: String.t() | nil
  defp canonical_root(nil), do: nil

  defp canonical_root(path) when is_binary(path) do
    case Root.canonical_path(path, allow_missing: false) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> nil
    end
  end

  @spec active_buffer_context(EditorState.t()) :: {map() | nil, map() | nil, map() | nil}
  defp active_buffer_context(%EditorState{workspace: %{buffers: %{active: buf}}} = state)
       when is_pid(buf) do
    if MingaEditor.LiveDefinitionWorkflow.private_buffer?(buf),
      do: {nil, nil, nil},
      else: public_buffer_context(state, buf)
  catch
    :exit, _reason -> {nil, nil, nil}
  end

  defp active_buffer_context(%EditorState{}), do: {nil, nil, nil}

  defp public_buffer_context(state, buf) do
    info = Buffer.listing_info(buf)
    buf_type = Buffer.buffer_type(buf)
    {line, byte_col} = Buffer.cursor(buf)
    {version, _seq} = Buffer.sync_revision(buf)

    active_file = %{
      "name" => info.name,
      "path" => info.file_path,
      "filetype" => Atom.to_string(info.filetype),
      "buffer_type" => Atom.to_string(buf_type),
      "dirty" => info.dirty,
      "read_only" => info.read_only,
      "version" => version
    }

    cursor = %{
      "line" => line + 1,
      "column" => utf16_column_for_line(buf, line, byte_col),
      "byte_column" => byte_col
    }

    selection = selection_context(state, buf, line, byte_col)
    {active_file, cursor, selection}
  catch
    :exit, _reason -> {nil, nil, nil}
  end

  @doc "Converts a buffer line and byte column to a 0-based UTF-16 column."
  @spec utf16_column_for_line(pid(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def utf16_column_for_line(buf, line, byte_col) do
    case Buffer.lines(buf, line, 1) do
      [line_text] ->
        case PositionEncoding.to_lsp({line, byte_col}, line_text, :utf16) do
          %{"character" => utf16_col} -> utf16_col
          _other -> byte_col
        end

      _other ->
        byte_col
    end
  end

  @spec selection_context(EditorState.t(), pid(), non_neg_integer(), non_neg_integer()) ::
          map() | nil
  defp selection_context(
         %EditorState{
           workspace: %{
             editing: %{
               mode: mode,
               mode_state: %VisualState{visual_anchor: {a_line, a_col}, visual_type: kind}
             }
           }
         },
         buf,
         c_line,
         c_col
       )
       when mode == :visual and is_integer(a_line) and is_integer(a_col) do
    doc = Buffer.snapshot(buf)
    text = extract_bounded_selection(doc, kind, {a_line, a_col}, {c_line, c_col})

    %{
      "type" => Atom.to_string(kind),
      "anchor" => %{"line" => a_line + 1, "column" => a_col},
      "cursor" => %{"line" => c_line + 1, "column" => c_col},
      "text" => text
    }
  end

  defp selection_context(_state, _buf, _c_line, _c_col), do: nil

  @spec extract_bounded_selection(
          Document.t(),
          VisualState.selection_type(),
          Document.position(),
          Document.position()
        ) :: String.t()
  defp extract_bounded_selection(doc, :line, {anchor_line, _}, {cursor_line, _}) do
    doc
    |> Selection.linewise(anchor_line, cursor_line)
    |> slice_selection_text(doc)
  end

  defp extract_bounded_selection(doc, :char, anchor, cursor) do
    doc
    |> Selection.characterwise(anchor, cursor)
    |> slice_selection_text(doc)
  end

  @spec slice_selection_text(Selection.t(), Document.t()) :: String.t()
  defp slice_selection_text(%Selection{span: %Span{start: s, stop: s}}, _doc), do: ""

  defp slice_selection_text(%Selection{span: %Span{start: first, stop: last}} = selection, doc)
       when last > first do
    text = :binary.copy(Selection.contents(doc, selection))

    if byte_size(text) <= @max_selection_bytes do
      text
    else
      truncate_utf8(text, @max_selection_bytes)
    end
  end

  defp slice_selection_text(_selection, _doc), do: ""

  # ── Tool 2: read_buffer (Layer 1, off Editor mailbox) ────────────────────────

  @spec read_buffer_off_mailbox(map(), String.t() | nil) :: {:ok, map()} | {:error, error_code()}
  defp read_buffer_off_mailbox(%{path: path} = args, workspace_root) do
    with :ok <- reject_special_buffer_request(path),
         {:ok, canonical_path, canonical_root} <- resolve_pinned_path(path, workspace_root),
         :ok <- reject_sensitive_filename(path, canonical_path) do
      read_open_buffer_or_disk(canonical_path, canonical_root, args.start_line, args.line_count)
    end
  end

  @spec reject_special_buffer_request(String.t()) :: :ok | {:error, :buffer_denied}
  defp reject_special_buffer_request(path) do
    cond do
      String.starts_with?(path, "*") ->
        {:error, :buffer_denied}

      String.starts_with?(path, "terminal://") ->
        {:error, :buffer_denied}

      true ->
        case Buffer.pid_for_path(path) do
          {:ok, pid} -> check_buffer_allowed(pid)
          :not_found -> :ok
        end
    end
  end

  @spec check_buffer_allowed(pid()) :: :ok | {:error, :buffer_denied | :buffer_unavailable}
  defp check_buffer_allowed(pid) do
    info = Buffer.listing_info(pid)
    buf_type = Buffer.buffer_type(pid)

    if buf_type == :file and not denied_buffer_name?(info.name) do
      :ok
    else
      {:error, :buffer_denied}
    end
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @doc "Returns true when `name` is a denied non-file special buffer name."
  @spec denied_buffer_name?(String.t() | nil) :: boolean()
  def denied_buffer_name?(name) when is_binary(name) do
    String.starts_with?(name, "*Agent") or String.starts_with?(name, "*Messages") or
      String.starts_with?(name, "terminal://")
  end

  def denied_buffer_name?(_name), do: false

  @spec read_open_buffer_or_disk(String.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, error_code()}
  defp read_open_buffer_or_disk(canonical_path, canonical_root, start_line, line_count) do
    case Buffer.pid_for_file(canonical_path) do
      {:ok, pid} ->
        read_from_buffer_pid(pid, canonical_path, canonical_root, start_line, line_count)

      :not_found ->
        read_from_disk(canonical_path, canonical_root, start_line, line_count)
    end
  end

  @spec read_from_buffer_pid(pid(), String.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, error_code()}
  defp read_from_buffer_pid(pid, canonical_path, canonical_root, start_line, line_count) do
    with :ok <- check_buffer_allowed(pid) do
      info = Buffer.listing_info(pid)

      {raw_content, selected_count, total_lines, version, complete?} =
        Buffer.content_on_lines_with_version(pid, start_line - 1, line_count, @max_read_bytes)

      {content, returned_lines, complete?} =
        sanitize_bounded_read(raw_content, selected_count, complete?)

      {:ok,
       %{
         "path" => canonical_path,
         "relative_path" => Path.relative_to(canonical_path, canonical_root),
         "source" => "buffer",
         "dirty" => info.dirty,
         "version" => version,
         "start_line" => start_line,
         "line_count" => returned_lines,
         "total_lines" => total_lines,
         "complete" => complete?,
         "content" => content
       }}
    end
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @spec sanitize_bounded_read(binary(), non_neg_integer(), boolean()) ::
          {String.t(), non_neg_integer(), boolean()}
  defp sanitize_bounded_read(raw_content, selected_count, true) do
    {ensure_valid_utf8_prefix(raw_content), selected_count, true}
  end

  defp sanitize_bounded_read(raw_content, _selected_count, false) do
    content =
      raw_content
      |> ensure_valid_utf8_prefix()
      |> String.trim_trailing("\n")

    {content, count_lines_in_text(content), false}
  end

  @spec count_lines_in_text(String.t()) :: non_neg_integer()
  defp count_lines_in_text(""), do: 0
  defp count_lines_in_text(text), do: Enum.count(:binary.matches(text, "\n")) + 1

  @spec read_from_disk(String.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, error_code()}
  defp read_from_disk(canonical_path, canonical_root, start_line, line_count) do
    if File.regular?(canonical_path) do
      read_bounded_file_lines(canonical_path, canonical_root, start_line, line_count)
    else
      {:error, :not_found}
    end
  end

  @spec read_bounded_file_lines(String.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, error_code()}
  defp read_bounded_file_lines(canonical_path, canonical_root, start_line, line_count) do
    stream = File.stream!(canonical_path, :line)

    {total_lines, selected_lines} =
      stream
      |> Stream.with_index(1)
      |> Enum.reduce({0, []}, fn {raw_line, idx}, {total, acc} ->
        stripped = String.trim_trailing(raw_line, "\n") |> String.trim_trailing("\r")

        new_acc =
          if idx >= start_line and idx < start_line + line_count do
            [stripped | acc]
          else
            acc
          end

        {total + 1, new_acc}
      end)

    ordered = Enum.reverse(selected_lines)
    {content, kept_count, complete?} = bound_lines_by_bytes(ordered, @max_read_bytes)

    {:ok,
     %{
       "path" => canonical_path,
       "relative_path" => Path.relative_to(canonical_path, canonical_root),
       "source" => "disk",
       "dirty" => false,
       "version" => nil,
       "start_line" => start_line,
       "line_count" => kept_count,
       "total_lines" => max(total_lines, 1),
       "complete" => complete? and start_line + kept_count - 1 >= total_lines,
       "content" => content
     }}
  rescue
    File.Error -> {:error, :not_found}
  end

  @spec bound_lines_by_bytes([String.t()], pos_integer()) ::
          {String.t(), non_neg_integer(), boolean()}
  defp bound_lines_by_bytes(lines, max_bytes) do
    {kept_rev, _bytes, complete?} =
      Enum.reduce_while(lines, {[], 0, true}, fn line, {acc, used, _complete} ->
        sep = if acc == [], do: 0, else: 1
        needed = sep + byte_size(line)

        if used + needed <= max_bytes do
          {:cont, {[line | acc], used + needed, true}}
        else
          {:halt, {acc, used, false}}
        end
      end)

    kept = Enum.reverse(kept_rev)
    content = Enum.join(kept, "\n")

    if kept == [] and lines != [] do
      first = hd(lines)
      {truncate_utf8(first, max_bytes), 1, false}
    else
      {content, length(kept), complete?}
    end
  end

  # ── Tool 3: list_diagnostics (Layer 1, lock-free ETS) ────────────────────────

  @spec list_diagnostics_off_mailbox(map(), String.t() | nil, GenServer.server()) ::
          {:ok, map()} | {:error, error_code()}
  defp list_diagnostics_off_mailbox(args, workspace_root, diag_server) do
    case resolve_diagnostics_scope(args.path, workspace_root) do
      {:ok, scope_kind, canonical_target, canonical_root} ->
        diagnostics =
          fetch_scoped_diagnostics(diag_server, scope_kind, canonical_target)
          |> filter_by_severity(args.severity)

        total = length(diagnostics)
        bounded = Enum.take(diagnostics, args.limit)

        {:ok,
         %{
           "workspace_root" => canonical_root,
           "total" => total,
           "truncated" => total > args.limit,
           "diagnostics" => Enum.map(bounded, &format_diagnostic/1)
         }}

      {:error, _reason} = err ->
        err
    end
  end

  @spec resolve_diagnostics_scope(String.t() | nil, String.t() | nil) ::
          {:ok, :file | :workspace, String.t(), String.t() | nil} | {:error, error_code()}
  defp resolve_diagnostics_scope(nil, nil), do: {:error, :workspace_required}

  defp resolve_diagnostics_scope(nil, workspace_root) when is_binary(workspace_root) do
    case Root.canonical_path(workspace_root, allow_missing: false) do
      {:ok, canonical_root} -> {:ok, :workspace, canonical_root, canonical_root}
      {:error, _reason} -> {:error, :workspace_required}
    end
  end

  defp resolve_diagnostics_scope(path, workspace_root) when is_binary(path) do
    with {:ok, canonical_path, canonical_root} <- resolve_pinned_path(path, workspace_root) do
      {:ok, :file, canonical_path, canonical_root}
    end
  end

  @spec fetch_scoped_diagnostics(GenServer.server(), :file | :workspace, String.t()) ::
          [{String.t(), Diagnostic.t()}]
  defp fetch_scoped_diagnostics(diag_server, :file, canonical_path) do
    uri = SyncServer.path_to_uri(canonical_path)

    diag_server
    |> Diagnostics.for_uri(uri)
    |> Enum.map(fn diag -> {uri, diag} end)
  end

  defp fetch_scoped_diagnostics(diag_server, :workspace, canonical_root) do
    prefix_uri =
      canonical_root
      |> SyncServer.path_to_uri()
      |> String.trim_trailing("/")
      |> Kernel.<>("/")

    diag_server
    |> Diagnostics.all_for_uri_prefix(prefix_uri)
    |> Enum.flat_map(fn {uri, diags} -> Enum.map(diags, &{uri, &1}) end)
  end

  @spec filter_by_severity([{String.t(), Diagnostic.t()}], Diagnostic.severity() | nil) ::
          [{String.t(), Diagnostic.t()}]
  defp filter_by_severity(items, nil), do: items

  defp filter_by_severity(items, severity) do
    Enum.filter(items, fn {_uri, %Diagnostic{severity: diag_sev}} -> diag_sev == severity end)
  end

  @spec format_diagnostic({String.t(), Diagnostic.t()}) :: map()
  defp format_diagnostic({uri, %Diagnostic{} = diag}) do
    %{
      "path" => SyncServer.uri_to_path(uri),
      "uri" => uri,
      "severity" => Atom.to_string(diag.severity),
      "message" => diag.message,
      "source" => diag.source,
      "code" => diag.code,
      "range" => %{
        "start_line" => diag.range.start_line + 1,
        "start_column" => diag.range.start_col,
        "end_line" => diag.range.end_line + 1,
        "end_column" => diag.range.end_col
      }
    }
  end

  # ── Tool 4: get_messages (Layer 1, off Editor mailbox) ───────────────────────

  @spec get_messages_off_mailbox(map(), pid() | nil) :: {:ok, map()} | {:error, error_code()}
  defp get_messages_off_mailbox(_args, nil), do: {:error, :messages_unavailable}

  defp get_messages_off_mailbox(args, pid) when is_pid(pid) do
    total_lines = Buffer.line_count(pid)

    {start_idx, requested_count} =
      compute_messages_window(total_lines, args.since_line, args.limit, args.filter)

    if requested_count == 0 or start_idx >= total_lines do
      {:ok,
       %{
         "total_lines" => total_lines,
         "next_since_line" => total_lines,
         "has_more" => false,
         "truncated_by_bytes" => false,
         "lines" => []
       }}
    else
      {raw_content, selected_count, actual_total, _version, complete?} =
        Buffer.content_on_lines_with_version(pid, start_idx, requested_count, @max_read_bytes)

      raw_lines = extract_complete_message_lines(raw_content, selected_count, complete?)
      scanned_count = Enum.count(raw_lines)
      numbered = number_lines(raw_lines, start_idx + 1)
      matched = apply_message_filter(numbered, args.filter)
      taken = Enum.take(matched, args.limit)
      more_in_window? = match?([_ | _], Enum.drop(matched, args.limit))
      scanned_end = start_idx + scanned_count

      {next_since_line, has_more} =
        compute_messages_cursor(
          taken,
          more_in_window?,
          start_idx,
          scanned_count,
          scanned_end,
          actual_total,
          complete?
        )

      {:ok,
       %{
         "total_lines" => actual_total,
         "next_since_line" => next_since_line,
         "has_more" => has_more,
         "truncated_by_bytes" => not complete?,
         "lines" => taken
       }}
    end
  catch
    :exit, _reason -> {:error, :messages_unavailable}
  end

  @spec extract_complete_message_lines(binary(), non_neg_integer(), boolean()) :: [String.t()]
  defp extract_complete_message_lines(raw_content, selected_count, true) do
    raw_content
    |> ensure_valid_utf8_prefix()
    |> split_buffer_lines(selected_count)
  end

  defp extract_complete_message_lines(raw_content, _selected_count, false) do
    valid = ensure_valid_utf8_prefix(raw_content)

    case String.split(valid, "\n") do
      [] -> []
      [single_long_line] -> [single_long_line]
      parts -> Enum.slice(parts, 0, Enum.count(parts) - 1)
    end
  end

  @spec compute_messages_cursor(
          [map()],
          boolean(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) :: {non_neg_integer(), boolean()}
  defp compute_messages_cursor(
         taken,
         true,
         start_idx,
         _scanned_count,
         _scanned_end,
         _actual_total,
         _complete?
       ) do
    last_returned = Enum.reduce(taken, start_idx, fn %{"line" => n}, _acc -> n end)
    {last_returned, true}
  end

  defp compute_messages_cursor(
         _taken,
         false,
         start_idx,
         scanned_count,
         scanned_end,
         actual_total,
         complete?
       ) do
    next_since_line =
      if scanned_count > 0 do
        scanned_end
      else
        min(start_idx, actual_total)
      end

    {next_since_line, scanned_end < actual_total or not complete?}
  end

  @spec compute_messages_window(
          non_neg_integer(),
          non_neg_integer() | nil,
          pos_integer(),
          String.t() | nil
        ) :: {non_neg_integer(), non_neg_integer()}
  defp compute_messages_window(total_lines, nil, limit, filter) do
    window = if is_binary(filter) and filter != "", do: @max_messages_limit, else: limit
    count = min(window, total_lines)
    start_idx = max(total_lines - count, 0)
    {start_idx, count}
  end

  defp compute_messages_window(total_lines, since_line, limit, filter)
       when is_integer(since_line) do
    window = if is_binary(filter) and filter != "", do: @max_messages_limit, else: limit
    start_idx = min(since_line, total_lines)
    count = min(window, max(total_lines - start_idx, 0))
    {start_idx, count}
  end

  @spec split_buffer_lines(String.t(), non_neg_integer()) :: [String.t()]
  defp split_buffer_lines(_content, 0), do: []

  defp split_buffer_lines(content, selected_count) do
    content
    |> String.split("\n", parts: selected_count)
    |> Enum.take(selected_count)
  end

  @spec number_lines([String.t()], pos_integer()) :: [map()]
  defp number_lines(lines, first_line_number) do
    lines
    |> Enum.with_index(first_line_number)
    |> Enum.map(fn {text, line_num} ->
      %{"line" => line_num, "text" => text}
    end)
  end

  @spec apply_message_filter([map()], String.t() | nil) :: [map()]
  defp apply_message_filter(lines, nil), do: lines
  defp apply_message_filter(lines, ""), do: lines

  defp apply_message_filter(lines, filter) when is_binary(filter) do
    needle = String.downcase(filter)

    Enum.filter(lines, fn %{"text" => text} -> String.contains?(String.downcase(text), needle) end)
  end

  # ── Operations: discover_operations & invoke_operation ───────────────────────

  @spec invoke_operation_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp invoke_operation_on_editor(args, ctx) do
    messages_pid = Map.get(ctx, :messages_buffer) || MessagesBuffer.pid()
    deps = %{messages_available?: is_pid(messages_pid)}

    case GenServer.call(
           ctx.editor,
           {:mcp_invoke_operation, ctx.identity.core_instance_id, args, deps},
           @editor_call_timeout
         ) do
      {:ok, receipt} ->
        {:ok, receipt}

      {:wait_presented, ref, base_receipt} ->
        await_operation_presentation(ctx.editor, ref, base_receipt, args.timeout_ms)

      {:wait_operation, ref, meta} ->
        await_async_operation(ctx.editor, ref, meta, args.timeout_ms)

      {:dispatch_off_mailbox, tool_name, op_args, meta} ->
        outcome =
          case validate_arguments(tool_name, op_args) do
            {:ok, normalized} -> dispatch_tool(tool_name, normalized, ctx)
            {:error, code} -> {:error, code}
          end

        Operations.finish_off_mailbox(meta, outcome)

      {:dispatch_session_tool, tool_name, op_args, meta} ->
        outcome =
          case validate_arguments(tool_name, op_args) do
            {:ok, normalized} -> dispatch_tool(tool_name, normalized, ctx)
            {:error, code} -> {:error, code}
          end

        Operations.finish_session_tool(meta, outcome)

      {:error, code} ->
        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec await_operation_presentation(pid(), reference(), map(), non_neg_integer()) :: {:ok, map()}
  defp await_operation_presentation(editor, ref, base_receipt, timeout_ms) do
    receive do
      {:mcp_presented, ^ref, observation} ->
        Operations.finish_presented(base_receipt, observation)

      {:mcp_presentation_timeout, ^ref} ->
        Operations.finish_presentation_timeout(base_receipt)
    after
      timeout_ms ->
        GenServer.cast(editor, {:mcp_cancel_presentation_wait, ref})

        receive do
          {:mcp_presented, ^ref, observation} ->
            Operations.finish_presented(base_receipt, observation)

          {:mcp_presentation_timeout, ^ref} ->
            Operations.finish_presentation_timeout(base_receipt)
        after
          0 ->
            Operations.finish_presentation_timeout(base_receipt)
        end
    end
  end

  @spec await_async_operation(pid(), reference(), map(), pos_integer()) :: {:ok, map()}
  defp await_async_operation(editor, ref, meta, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    receive do
      {:mcp_operation_settled, ^ref, {:await_presented, pres_ref, summary}} ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)
        base_receipt = Operations.build_async_pending_presentation_receipt(meta, summary)
        await_operation_presentation(editor, pres_ref, base_receipt, remaining)

      {:mcp_operation_settled, ^ref, outcome} ->
        Operations.finish_async_operation(meta, outcome)
    after
      timeout_ms ->
        GenServer.cast(editor, {:mcp_cancel_operation_wait, ref})

        receive do
          {:mcp_operation_settled, ^ref, {:await_presented, pres_ref, summary}} ->
            base_receipt = Operations.build_async_pending_presentation_receipt(meta, summary)
            await_operation_presentation(editor, pres_ref, base_receipt, 0)

          {:mcp_operation_settled, ^ref, outcome} ->
            Operations.finish_async_operation(meta, outcome)
        after
          0 ->
            Operations.finish_async_timeout(meta)
        end
    end
  end

  # ── Tool 5: open_location (serialized via MingaEditor + Control.Navigate) ───

  @spec open_location_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp open_location_on_editor(args, ctx) do
    with {:ok, canonical_path, _canonical_root} <-
           resolve_pinned_path(args.path, ctx.identity.workspace_root),
         :ok <- reject_sensitive_filename(args.path, canonical_path),
         :ok <- ensure_openable_target(canonical_path) do
      case GenServer.call(
             ctx.editor,
             {:mcp_open_location, ctx.identity.core_instance_id, canonical_path, args.line,
              args.column, args.wait_for, args.require_presented},
             @editor_call_timeout
           ) do
        {:ok, result} ->
          {:ok, result}

        {:wait_presented, ref, base_result} ->
          await_presentation(ctx.editor, ref, base_result, args.timeout_ms)

        {:error, reason} ->
          {:error, normalize_navigation_error(reason)}
      end
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @doc "Returns `:ok` when `canonical_path` is a regular file on disk or already open in a buffer."
  @spec ensure_openable_target(String.t()) :: :ok | {:error, :not_found}
  def ensure_openable_target(canonical_path) do
    if File.regular?(canonical_path) or match?({:ok, _}, Buffer.pid_for_file(canonical_path)) do
      :ok
    else
      {:error, :not_found}
    end
  end

  @spec await_presentation(pid(), reference(), map(), pos_integer()) :: {:ok, map()}
  defp await_presentation(editor, ref, base_result, timeout_ms) do
    receive do
      {:mcp_presented, ^ref, observation} ->
        {:ok, Map.merge(base_result, %{"status" => "presented", "presentation" => observation})}

      {:mcp_presentation_timeout, ^ref} ->
        {:ok, Map.put(base_result, "status", "timeout")}
    after
      timeout_ms ->
        GenServer.cast(editor, {:mcp_cancel_presentation_wait, ref})

        receive do
          {:mcp_presented, ^ref, observation} ->
            {:ok,
             Map.merge(base_result, %{"status" => "presented", "presentation" => observation})}

          {:mcp_presentation_timeout, ^ref} ->
            {:ok, Map.put(base_result, "status", "timeout")}
        after
          0 ->
            {:ok, Map.put(base_result, "status", "timeout")}
        end
    end
  end

  # ── Tools 6..12: Warm Multi-Turn Agent Sessions (mode: :sessions) ───────────

  @spec start_session_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp start_session_on_editor(args, ctx) do
    case GenServer.call(ctx.editor, {:mcp_start_session, args}, @editor_call_timeout) do
      {:wait, ref, _session_id} ->
        await_session_start(ctx.editor, ref, @start_session_timeout_ms)

      {:error, code} ->
        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec await_session_start(pid(), reference(), pos_integer()) ::
          {:ok, map()} | {:error, error_code()}
  defp await_session_start(editor, ref, timeout_ms) do
    receive do
      {:mcp_session_ready, ^ref, {:ok, info}} ->
        {:ok, info}

      {:mcp_session_ready, ^ref, {:error, code}} ->
        {:error, code}
    after
      timeout_ms ->
        GenServer.cast(editor, {:mcp_cancel_start_waiter, ref})

        receive do
          {:mcp_session_ready, ^ref, {:ok, info}} -> {:ok, info}
          {:mcp_session_ready, ^ref, {:error, code}} -> {:error, code}
        after
          0 -> {:error, :session_start_timeout}
        end
    end
  end

  @spec send_prompt_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp send_prompt_on_editor(args, ctx) do
    wait? = args.wait_ms > 0

    case GenServer.call(
           ctx.editor,
           {:mcp_send_prompt, args.session_id, args.prompt, args.submission_id, wait?},
           @editor_call_timeout
         ) do
      {:ok, receipt} ->
        {:ok, receipt}

      {:wait, ref, initial_receipt} ->
        await_turn_ready(ctx.editor, ref, initial_receipt["turn_handle"], args.wait_ms)

      {:error, :not_found} ->
        classify_not_found(args.session_id)

      {:error, code} ->
        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec read_turn_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp read_turn_on_editor(args, ctx) do
    wait? = args.wait_ms > 0

    case GenServer.call(
           ctx.editor,
           {:mcp_read_turn, args.turn_handle, wait?},
           @editor_call_timeout
         ) do
      {:ok, receipt} ->
        {:ok, receipt}

      {:wait, ref, initial_receipt} ->
        await_turn_ready(ctx.editor, ref, initial_receipt["turn_handle"], args.wait_ms)

      {:error, code} ->
        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec await_turn_ready(pid(), reference(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, error_code()}
  defp await_turn_ready(editor, ref, turn_handle, wait_ms) do
    receive do
      {:mcp_turn_ready, ^ref, receipt} ->
        {:ok, receipt}
    after
      wait_ms ->
        GenServer.cast(editor, {:mcp_cancel_turn_waiter, ref})

        receive do
          {:mcp_turn_ready, ^ref, receipt} ->
            {:ok, receipt}
        after
          0 ->
            read_latest_turn_receipt(editor, turn_handle)
        end
    end
  end

  @spec read_latest_turn_receipt(pid(), String.t()) :: {:ok, map()} | {:error, error_code()}
  defp read_latest_turn_receipt(editor, turn_handle) do
    GenServer.call(editor, {:mcp_read_turn, turn_handle, false}, @editor_call_timeout)
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec cancel_turn_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp cancel_turn_on_editor(args, ctx) do
    case GenServer.call(ctx.editor, {:mcp_cancel_turn, args.session_id}, @editor_call_timeout) do
      {:ok, result} ->
        {:ok, result}

      {:wait, ref} ->
        await_cancel_ready(ref, @editor_call_timeout)

      {:error, :not_found} ->
        classify_not_found(args.session_id)

      {:error, code} ->
        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec await_cancel_ready(reference(), pos_integer()) :: {:ok, map()} | {:error, error_code()}
  defp await_cancel_ready(ref, timeout_ms) do
    receive do
      {:mcp_cancel_ready, ^ref, {:ok, result}} -> {:ok, result}
      {:mcp_cancel_ready, ^ref, {:error, code}} -> {:error, code}
    after
      timeout_ms -> {:error, :session_unavailable}
    end
  end

  @spec clear_session_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp clear_session_on_editor(args, ctx) do
    case GenServer.call(ctx.editor, {:mcp_clear_session, args.session_id}, @editor_call_timeout) do
      {:wait, ref} ->
        await_clear_ready(ref, @editor_call_timeout)

      {:error, :not_found} ->
        classify_not_found(args.session_id)

      {:error, code} ->
        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec await_clear_ready(reference(), pos_integer()) :: {:ok, map()} | {:error, error_code()}
  defp await_clear_ready(ref, timeout_ms) do
    receive do
      {:mcp_clear_ready, ^ref, {:ok, result}} -> {:ok, result}
      {:mcp_clear_ready, ^ref, {:error, code}} -> {:error, code}
    after
      timeout_ms -> {:error, :session_unavailable}
    end
  end

  @spec close_session_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp close_session_on_editor(args, ctx) do
    case GenServer.call(ctx.editor, {:mcp_close_session, args.session_id}, @editor_call_timeout) do
      {:ok, session_pid, manager} ->
        stop_closed_session_pid(session_pid, manager)
        {:ok, %{"session_id" => args.session_id, "closed" => true}}

      {:error, :not_found} ->
        classify_not_found(args.session_id)

      {:error, code} ->
        {:error, code}
    end
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec stop_closed_session_pid(pid() | nil, GenServer.server()) :: :ok
  defp stop_closed_session_pid(nil, _manager), do: :ok

  defp stop_closed_session_pid(pid, manager) when is_pid(pid) do
    if Process.alive?(pid) do
      SessionManager.stop_session_by_pid(manager, pid)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec list_sessions_on_editor(map(), tool_ctx()) :: {:ok, map()} | {:error, error_code()}
  defp list_sessions_on_editor(args, ctx) do
    GenServer.call(ctx.editor, {:mcp_list_sessions, args.owner}, @editor_call_timeout)
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec classify_not_found(String.t()) :: {:error, :not_found | :not_mcp_session}
  defp classify_not_found(session_id) do
    case Process.whereis(SessionManager) do
      pid when is_pid(pid) ->
        case SessionManager.get_session(pid, session_id) do
          {:ok, _session} -> {:error, :not_mcp_session}
          _other -> {:error, :not_found}
        end

      nil ->
        {:error, :not_found}
    end
  catch
    :exit, _reason -> {:error, :not_found}
  end

  # ── Path Pinning & Sensitive File Guardrails ─────────────────────────────────

  @doc "Resolves `path` canonically and pins it inside `workspace_root`."
  @spec resolve_pinned_path(String.t(), String.t() | nil) ::
          {:ok, String.t(), String.t()} | {:error, error_code()}
  def resolve_pinned_path(_path, nil), do: {:error, :workspace_required}

  def resolve_pinned_path(path, workspace_root) when is_binary(workspace_root) do
    with {:ok, canonical_root} <- Root.canonical_path(workspace_root, allow_missing: false),
         expanded = expand_within_root(path, canonical_root),
         {:ok, canonical_path} <- Root.canonical_path(expanded, allow_missing: true) do
      if path_within_root?(canonical_path, canonical_root) do
        {:ok, canonical_path, canonical_root}
      else
        {:error, :path_outside_workspace}
      end
    else
      {:error, _reason} -> {:error, :workspace_required}
    end
  end

  @spec expand_within_root(String.t(), String.t()) :: String.t()
  defp expand_within_root(path, canonical_root) do
    if Path.type(path) == :absolute do
      Path.expand(path)
    else
      Path.expand(path, canonical_root)
    end
  end

  @spec path_within_root?(String.t(), String.t()) :: boolean()
  defp path_within_root?(canonical_path, canonical_root) do
    canonical_path == canonical_root or
      String.starts_with?(canonical_path, String.trim_trailing(canonical_root, "/") <> "/")
  end

  @doc "Rejects sensitive filenames (`.env*`, SSH keys, `authorized_keys`, `known_hosts`, `.pem`, `.key`, `.ppk`)."
  @spec reject_sensitive_filename(String.t(), String.t()) ::
          :ok | {:error, :sensitive_path_denied}
  def reject_sensitive_filename(raw_path, canonical_path) do
    if sensitive_basename?(Path.basename(raw_path)) or
         sensitive_basename?(Path.basename(canonical_path)) do
      {:error, :sensitive_path_denied}
    else
      :ok
    end
  end

  @spec sensitive_basename?(String.t()) :: boolean()
  defp sensitive_basename?(name) do
    lower = String.downcase(name)

    MapSet.member?(@sensitive_exact_names, lower) or
      Enum.any?(@sensitive_prefixes, &String.starts_with?(lower, &1)) or
      Enum.any?(@sensitive_extensions, &String.ends_with?(lower, &1))
  end

  # ── Schema Helpers ───────────────────────────────────────────────────────────

  @spec allow_only_keys(map(), [String.t()]) :: :ok | {:error, :invalid_arguments}
  defp allow_only_keys(args, allowed_keys) do
    if Enum.all?(Map.keys(args), fn key -> is_binary(key) and key in allowed_keys end) do
      :ok
    else
      {:error, :invalid_arguments}
    end
  end

  @spec required_non_empty_string(map(), String.t()) ::
          {:ok, String.t()} | {:error, :invalid_arguments}
  defp required_non_empty_string(args, key) do
    case Map.fetch(args, key) do
      {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
      _other -> {:error, :invalid_arguments}
    end
  end

  @spec required_non_blank_string(map(), String.t()) ::
          {:ok, String.t()} | {:error, :invalid_arguments}
  defp required_non_blank_string(args, key) do
    case Map.fetch(args, key) do
      {:ok, value} when is_binary(value) ->
        if String.valid?(value) and String.trim(value) != "",
          do: {:ok, value},
          else: {:error, :invalid_arguments}

      _other ->
        {:error, :invalid_arguments}
    end
  end

  @spec required_uuid_string(map(), String.t()) ::
          {:ok, String.t()} | {:error, :invalid_arguments}
  defp required_uuid_string(args, key) do
    case Map.fetch(args, key) do
      {:ok, value} when is_binary(value) and byte_size(value) == 36 ->
        if Regex.match?(@uuid_pattern, value),
          do: {:ok, String.downcase(value, :ascii)},
          else: {:error, :invalid_arguments}

      _other ->
        {:error, :invalid_arguments}
    end
  end

  @spec optional_non_empty_string(map(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :invalid_arguments}
  defp optional_non_empty_string(args, key) do
    case Map.fetch(args, key) do
      :error -> {:ok, nil}
      {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
      _other -> {:error, :invalid_arguments}
    end
  end

  @spec optional_string(map(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :invalid_arguments}
  defp optional_string(args, key) do
    case Map.fetch(args, key) do
      :error -> {:ok, nil}
      {:ok, value} when is_binary(value) -> {:ok, value}
      _other -> {:error, :invalid_arguments}
    end
  end

  @spec required_int_min(map(), String.t(), integer()) ::
          {:ok, integer()} | {:error, :invalid_arguments}
  defp required_int_min(args, key, min_val) do
    case Map.fetch(args, key) do
      {:ok, value} when is_integer(value) and value >= min_val -> {:ok, value}
      _other -> {:error, :invalid_arguments}
    end
  end

  @spec optional_int_min(map(), String.t(), integer(), integer() | nil) ::
          {:ok, integer() | nil} | {:error, :invalid_arguments}
  defp optional_int_min(args, key, min_val, default) do
    case Map.fetch(args, key) do
      :error -> {:ok, default}
      {:ok, value} when is_integer(value) and value >= min_val -> {:ok, value}
      _other -> {:error, :invalid_arguments}
    end
  end

  @spec optional_int_range(map(), String.t(), integer(), integer(), integer()) ::
          {:ok, integer()} | {:error, :invalid_arguments}
  defp optional_int_range(args, key, min_val, max_val, default) do
    case Map.fetch(args, key) do
      :error ->
        {:ok, default}

      {:ok, value} when is_integer(value) and value >= min_val and value <= max_val ->
        {:ok, value}

      _other ->
        {:error, :invalid_arguments}
    end
  end

  @spec optional_enum(map(), String.t(), %{String.t() => atom()}, atom() | nil) ::
          {:ok, atom() | nil} | {:error, :invalid_arguments}
  defp optional_enum(args, key, mapping, default \\ nil) do
    case Map.fetch(args, key) do
      :error ->
        {:ok, default}

      {:ok, value} when is_binary(value) ->
        case Map.fetch(mapping, value) do
          {:ok, atom} -> {:ok, atom}
          :error -> {:error, :invalid_arguments}
        end

      _other ->
        {:error, :invalid_arguments}
    end
  end

  @spec optional_boolean(map(), String.t(), boolean()) ::
          {:ok, boolean()} | {:error, :invalid_arguments}
  defp optional_boolean(args, key, default) do
    case Map.fetch(args, key) do
      :error -> {:ok, default}
      {:ok, value} when is_boolean(value) -> {:ok, value}
      _other -> {:error, :invalid_arguments}
    end
  end

  @spec required_bounded_string(map(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, String.t()} | {:error, :invalid_arguments}
  defp required_bounded_string(args, key, min_len, max_bytes) do
    case Map.fetch(args, key) do
      {:ok, value}
      when is_binary(value) and byte_size(value) <= max_bytes ->
        if String.valid?(value) and String.length(value) >= min_len,
          do: {:ok, value},
          else: {:error, :invalid_arguments}

      _other ->
        {:error, :invalid_arguments}
    end
  end

  @spec optional_bounded_string(map(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, String.t() | nil} | {:error, :invalid_arguments}
  defp optional_bounded_string(args, key, min_len, max_bytes) do
    case Map.fetch(args, key) do
      :error ->
        {:ok, nil}

      {:ok, value}
      when is_binary(value) and byte_size(value) <= max_bytes ->
        if String.valid?(value) and String.length(value) >= min_len,
          do: {:ok, value},
          else: {:error, :invalid_arguments}

      _other ->
        {:error, :invalid_arguments}
    end
  end

  @spec optional_map(map(), String.t(), map()) :: {:ok, map()} | {:error, :invalid_arguments}
  defp optional_map(args, key, default) do
    case Map.fetch(args, key) do
      :error -> {:ok, default}
      {:ok, value} when is_map(value) -> {:ok, value}
      _other -> {:error, :invalid_arguments}
    end
  end

  @spec normalize_inspect_error({:ok, map()} | {:error, atom()}) ::
          {:ok, map()} | {:error, error_code()}
  defp normalize_inspect_error({:ok, result}), do: {:ok, result}
  defp normalize_inspect_error({:error, _reason}), do: {:error, :invalid_arguments}

  @spec normalize_navigation_error(atom()) :: error_code()
  defp normalize_navigation_error(code)
       when code in [
              :unsupported_capability,
              :line_out_of_range,
              :column_out_of_range,
              :column_not_boundary,
              :buffer_unavailable,
              :not_found
            ],
       do: code

  defp normalize_navigation_error(_other), do: :navigation_failed

  @spec truncate_utf8(String.t(), non_neg_integer()) :: String.t()
  defp truncate_utf8(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate_utf8(text, max_bytes) do
    text
    |> binary_part(0, max_bytes)
    |> ensure_valid_utf8_prefix()
  end

  @spec ensure_valid_utf8_prefix(binary()) :: String.t()
  defp ensure_valid_utf8_prefix(bin) do
    if String.valid?(bin) do
      bin
    else
      trim_trailing_utf8_bytes(bin, 3)
    end
  end

  @spec trim_trailing_utf8_bytes(binary(), non_neg_integer()) :: String.t()
  defp trim_trailing_utf8_bytes(<<>>, _remaining), do: ""

  defp trim_trailing_utf8_bytes(bin, 0) do
    String.replace_invalid(bin)
  end

  defp trim_trailing_utf8_bytes(bin, remaining) do
    trimmed = binary_part(bin, 0, byte_size(bin) - 1)

    if String.valid?(trimmed) do
      trimmed
    else
      trim_trailing_utf8_bytes(trimmed, remaining - 1)
    end
  end
end
