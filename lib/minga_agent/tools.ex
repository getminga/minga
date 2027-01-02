defmodule MingaAgent.Tools do
  @moduledoc """
  Tool definitions for the native agent provider.

  Each tool is declared once as a `MingaAgent.Tool.Spec` with a name, description,
  JSON Schema parameters, and a context-bound callback factory. Tools are scoped
  to the project root and its registered Git worktrees for safety. Each file
  operation stays inside the selected checkout.

  ## Available tools

  | Tool              | Description                                          |
  |-------------------|------------------------------------------------------|
  | `read_file`       | Read file contents (supports offset/limit for slices)|
  | `write_file`      | Explicit revision-checked creation or replacement   |
  | `edit_file`       | Atomic ordered exact replacements in one file       |
  | `delete_file`     | Delete a file                                        |
  | `list_directory`  | List files and directories at a path                 |
  | `find`            | Find files by name/glob pattern                      |
  | `grep`            | Search file contents for a pattern                   |
  | `fetch_url`       | Fetch a URL and return readable text content         |
  | `shell`           | Run a shell command in the project root              |
  | `set_worktree`    | Select a registered Git worktree as the working root |
  | `move_to_project` | Propose moving the conversation to a project folder  |
  | `git_status`      | Show changed files with structured status (read-only)|
  | `git_diff`        | Show unified diff for files or all changes (read-only)|
  | `git_log`         | Show recent commits with structured output (read-only)|
  | `git_stage`       | Stage files for commit (destructive)                 |
  | `git_commit`      | Create a commit with a message (destructive)         |
  | `diagnostics`     | Get current LSP diagnostics for a file (read-only)   |
  | `definition`      | Find where a symbol is defined via LSP (read-only)   |
  | `references`      | Find all usages of a symbol via LSP (read-only)      |
  | `hover`           | Get type info and docs for a symbol via LSP (read-only)|
  | `document_symbols`| List all symbols in a file via LSP (read-only)       |
  | `workspace_symbols`| Search for symbols project-wide via LSP (read-only) |
  | `rename`          | Semantic rename across the project via LSP (destructive)|
  | `code_actions`    | List/apply LSP code actions (apply is destructive)   |
  | `describe_runtime`| Describe the runtime's capabilities and features     |
  | `describe_tools`  | List all available tools with descriptions            |
  | `fetch_output`    | Fetch an exact retained byte/item range              |
  """

  alias MingaAgent.ProjectView
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Codec, as: OutputCodec
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolRouter
  alias MingaAgent.Tools.DirectoryListing
  alias MingaAgent.Tools.DiagnosticFeedback
  alias MingaAgent.Tools.FetchOutput
  alias MingaAgent.Tools.FetchUrl
  alias MingaAgent.Tools.Git, as: GitTools
  alias MingaAgent.Tools.JobOwner
  alias MingaAgent.Tools.ListDirectory
  alias MingaAgent.Tools.LspCodeActions
  alias MingaAgent.Tools.LspDefinition
  alias MingaAgent.Tools.LspDiagnostics
  alias MingaAgent.Tools.LspDocumentSymbols
  alias MingaAgent.Tools.LspHover
  alias MingaAgent.Tools.LspReferences
  alias MingaAgent.Tools.LspRename
  alias MingaAgent.Tools.LspWorkspaceSymbols
  alias MingaAgent.Tools.OutputCapture
  alias MingaAgent.Tools.ReadFile
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.ProcessBackend.System, as: SystemProcessBackend
  alias MingaAgent.Tools.SandboxPolicy.Access
  alias Minga.Config

  @typedoc "Options passed to `all/1`."
  @type tools_opts :: [
          project_root: String.t(),
          project_view: ProjectView.t() | nil,
          parent_session: GenServer.server() | nil,
          shell_output_callback: (String.t() -> :ok) | nil,
          process_backend: module(),
          artifact_store: GenServer.server() | nil,
          capture_key: Context.capture_key() | nil,
          image_tool_result_delivery: Context.image_tool_result_delivery()
        ]

  # Tools that start an OS process.
  # The sandbox confines them; when it cannot start they run unconfined, so they need approval even when they only read.
  @command_backed_tools ~w(shell find grep git_status git_diff git_log git_stage git_commit)

  @default_destructive_tools ~w(write_file edit_file delete_file shell git_stage git_commit rename set_worktree move_to_project)
  @file_read_tools ~w(read_file list_directory find grep)
  @no_job_session "Jobs are unavailable: this tool call has no owning agent session."
  @read_only_tools [
    Minga.Help.Lookup.name()
    | ~w(read_file memory_read fetch_output list_directory find grep fetch_url git_status git_diff git_log diagnostics definition references hover document_symbols workspace_symbols describe_runtime describe_tools produce_rewrite job_status job_output)
  ]
  @max_symlink_depth 40

  @doc """
  Returns true if the named tool is classified as destructive.

  Reads the configured list from `:agent_destructive_tools`. Accepts an
  optional list override for testing without starting the Options agent.

  Some tools have conditional destructiveness based on their arguments.
  Pass the tool arguments map to check parameter-dependent cases like
  `code_actions` with `apply` set.
  """
  @spec destructive?(String.t()) :: boolean()
  def destructive?(name), do: destructive?(name, %{}, configured_destructive_tools())

  @spec destructive?(String.t(), map()) :: boolean()
  def destructive?(name, args) when is_map(args) do
    destructive?(name, args, configured_destructive_tools())
  end

  @doc """
  Returns true when the call starts or steers a child agent that may change files or run commands.

  A general-purpose child can edit and run commands; scouts and reviewers only read. Plan mode refuses these calls, because the child would not be in plan mode itself.
  """
  @spec delegates_changes?(String.t(), map()) :: boolean()
  def delegates_changes?("task", %{"tasks" => tasks}) when is_list(tasks),
    do: Enum.any?(tasks, &(not (is_map(&1) and &1["agent"] in ["scout", "reviewer"])))

  def delegates_changes?(name, _args) when name in ["task", "task_message"], do: true
  def delegates_changes?(_name, _args), do: false

  @spec destructive?(String.t(), map(), [String.t()]) :: boolean()
  def destructive?("code_actions", args, _destructive_list) when is_map(args) do
    # code_actions is destructive only when applying an action
    args["apply"] != nil
  end

  def destructive?("list_mcp_tools", _args, _destructive_list), do: true
  def destructive?("call_mcp_tool", _args, _destructive_list), do: true
  def destructive?("mcp_" <> _rest, _args, _destructive_list), do: true
  def destructive?("set_worktree", _args, _destructive_list), do: true
  def destructive?("move_to_project", _args, _destructive_list), do: true

  def destructive?(name, _args, destructive_list) when is_list(destructive_list) do
    name in destructive_list
  end

  @doc """
  Like `destructive?/3`, knowing whether the sandbox confines this call.

  With `sandboxed: true` (the sandbox is on and a backend confines the command), a `shell` call that asks for nothing beyond the sandbox's defaults is not destructive, so it runs without asking under `:destructive` approval. This is Claude Code's sandboxed auto-allow and Codex's `workspace-write` sandbox with `on-request` approval: the sandbox decides what is safe. A call that asks for network, extra write paths or to run unconfined is classified as destructive whatever `:agent_destructive_tools` says, sandboxed or not (#5234 AC 3). The Session applies the configured approval mode and per-tool permissions to decide whether it needs an approval. Trust rules are not consulted here; the Session applies them to that authorization decision.
  """
  @spec destructive?(String.t(), map(), [String.t()], keyword()) :: boolean()
  def destructive?("shell", args, destructive_list, opts) when is_map(args) and is_list(opts) do
    cond do
      not default_access?(args) -> true
      Keyword.get(opts, :sandboxed, false) -> false
      true -> destructive?("shell", args, destructive_list)
    end
  end

  def destructive?(name, args, destructive_list, opts) when is_list(opts),
    do: destructive?(name, args, destructive_list)

  @spec default_access?(map()) :: boolean()
  defp default_access?(args) do
    case Access.from_args(args) do
      {:ok, {access, _reason}} -> Access.default?(access)
      {:error, _message} -> false
    end
  end

  @spec configured_destructive_tools() :: [String.t()]
  defp configured_destructive_tools do
    Config.get(:agent_destructive_tools)
  rescue
    # Options agent not started (e.g., in tests that don't start the app)
    _ -> @default_destructive_tools
  end

  @doc "Returns every canonical built-in and bundled tool declaration."
  @spec specs() :: [Spec.t()]
  def specs do
    [
      read_file(),
      MingaAgent.Tools.MingaHelp.spec(),
      fetch_output(),
      MingaAgent.Tools.Checklist.read_spec(),
      MingaAgent.Tools.Checklist.write_spec(),
      MingaAgent.Tools.AskUser.spec(),
      write_file(),
      edit_file(),
      delete_file(),
      list_directory(),
      find(),
      grep(),
      fetch_url(),
      shell(),
      set_worktree(),
      MingaAgent.Tools.MoveToProject.spec(),
      job_status(),
      job_output(),
      job_input(),
      job_cancel()
    ] ++
      MingaAgent.Tools.ChildAgents.specs() ++
      [
        git_status(),
        git_diff(),
        git_log(),
        git_stage(),
        git_commit(),
        memory_read(),
        lsp_diagnostics(),
        lsp_definition(),
        lsp_references(),
        lsp_hover(),
        lsp_document_symbols(),
        lsp_workspace_symbols(),
        lsp_rename(),
        lsp_code_actions(),
        describe_runtime(),
        describe_tools()
      ]
  end

  @doc "Returns every canonical tool declaration. Options are accepted for source compatibility."
  @spec all(tools_opts()) :: [Spec.t()]
  def all(_opts \\ []), do: specs()

  @doc "Returns source-owned built-in tool declarations."
  @spec builtin_specs() :: [Spec.t()]
  def builtin_specs, do: specs_for_source(:builtin)

  @doc "Returns canonical tool declarations owned by one source."
  @spec specs_for_source(Spec.source()) :: [Spec.t()]
  def specs_for_source(source), do: Enum.filter(specs(), &(&1.source == source))

  @doc "Returns all core built-in tool names."
  @spec builtin_names() :: [String.t()]
  def builtin_names, do: Enum.map(builtin_specs(), & &1.name)

  @doc "Returns the read-only tool declaration subset for ephemeral inline ask sessions."
  @spec read_only(tools_opts()) :: [Spec.t()]
  def read_only(_opts \\ []), do: Enum.filter(specs(), &read_only_name?/1)

  @doc "Returns the file/project read declaration subset for constrained rewrite sessions."
  @spec file_read(tools_opts()) :: [Spec.t()]
  def file_read(_opts \\ []), do: Enum.filter(specs(), &file_read_name?/1)

  @doc "Returns true when the tool name is allowed in constrained file-read sessions."
  @spec file_read_name?(Spec.t() | %{required(:name) => String.t()} | String.t()) :: boolean()
  def file_read_name?(%{name: name}), do: file_read_name?(name)
  def file_read_name?(name) when is_binary(name), do: name in @file_read_tools

  @doc "Returns true when the named tool starts an OS process under the command sandbox."
  @spec command_backed?(String.t()) :: boolean()
  def command_backed?(name) when is_binary(name), do: name in @command_backed_tools

  @doc "Returns true when the tool name is allowed in read-only sessions."
  @spec read_only_name?(Spec.t() | %{required(:name) => String.t()} | String.t()) :: boolean()
  def read_only_name?(%{name: name}), do: read_only_name?(name)
  def read_only_name?(name) when is_binary(name), do: name in @read_only_tools

  # ── Tool definitions ────────────────────────────────────────────────────────

  @spec read_file() :: Spec.t()
  defp read_file do
    Spec.new!(
      name: "read_file",
      description: """
      Read the contents of a file. Returns the file content as a string.
      Use this to examine files before editing them. Supports optional
      offset and limit for partial reads of large files.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" =>
              "File path relative to the working root, or a path in a registered worktree"
          },
          "offset" => %{
            "type" => "integer",
            "description" =>
              "Line number to start reading from (1-indexed). Omit to read from the beginning."
          },
          "limit" => %{
            "type" => "integer",
            "description" => "Maximum number of lines to return. Omit to read to end of file."
          }
        },
        "required" => ["path"]
      },
      source: :builtin,
      category: :filesystem,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:read_project],
      context_requirements: [:tool_context],
      build: fn context ->
        fn args ->
          {context, path} = Context.for_path(context, args["path"])
          path = checked_tool_path!(context.project_root, path, :requested)

          case ReadFile.capture(context, path, build_read_opts(args)) do
            {:error, :ambiguous_file_owner} -> {:error, duplicate_file_buffer(path)}
            result -> result
          end
        end
      end
    )
  end

  @spec build_read_opts(map()) :: ReadFile.read_opts()
  defp build_read_opts(args) do
    opts = []
    opts = if args["offset"], do: [{:offset, args["offset"]} | opts], else: opts
    opts = if args["limit"], do: [{:limit, args["limit"]} | opts], else: opts
    opts
  end

  @spec fetch_output() :: Spec.t()
  defp fetch_output do
    Spec.new!(
      name: "fetch_output",
      description: """
      Fetch an exact bounded byte or item range from retained tool output.
      Uses immutable captured content and never re-runs the original tool.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "reference" => %{
            "type" => "object",
            "properties" => %{
              "token" => %{"type" => "string"},
              "media_type" => %{"type" => "string"},
              "bytes" => %{"type" => "integer"},
              "items" => %{"type" => ["integer", "null"]},
              "sha256" => %{"type" => "string"}
            },
            "required" => ["token", "media_type", "bytes", "sha256"]
          },
          "unit" => %{"type" => "string", "enum" => ["bytes", "items"]},
          "start" => %{"type" => "integer", "minimum" => 0},
          "count" => %{"type" => "integer", "minimum" => 0}
        },
        "required" => ["reference", "unit", "start", "count"]
      },
      source: :builtin,
      category: :filesystem,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:read_project],
      context_requirements: [:tool_context],
      build: fn context -> fn args -> FetchOutput.execute(context, args) end end
    )
  end

  @spec fetch_url() :: Spec.t()
  defp fetch_url do
    Spec.new!(
      name: "fetch_url",
      description: """
      Fetch a URL and return readable text content. HTML pages are converted to structured text with headings, lists, paragraphs, and code blocks preserved. Non-HTML text responses such as JSON, plain text, and XML are returned as-is. This is read-only and does not require approval.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "url" => %{
            "type" => "string",
            "description" => "HTTP or HTTPS URL to fetch"
          },
          "timeout_ms" => %{
            "type" => "integer",
            "description" =>
              "Request timeout in milliseconds. Defaults to 10000 and is capped at 30000."
          },
          "max_bytes" => %{
            "type" => "integer",
            "description" => "Maximum bytes of extracted text to return. Defaults to 51200."
          }
        },
        "required" => ["url"]
      },
      source: {:bundle, :read_only_tools},
      category: :network,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:network],
      context_requirements: [:tool_context],
      metadata: %{pack: :read_only_tools},
      build: fn context -> &FetchUrl.execute_retained(&1, context) end
    )
  end

  @spec write_file() :: Spec.t()
  defp write_file do
    Spec.new!(
      name: "write_file",
      description: """
      Explicitly create or replace one file atomically. For mode=create, expected_revision must be \"absent\" and the target must not exist. For mode=replace, pass the exact full-source revision from read_file. A stale revision changes nothing. This is one-file atomicity, not a cross-file transaction. Changes remain in the session's owned view for existing review and undo.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Path relative to the working root or in a registered worktree"
          },
          "mode" => %{"type" => "string", "enum" => ["create", "replace"]},
          "content" => %{"type" => "string", "description" => "Complete new file content"},
          "expected_revision" => revision_schema()
        },
        "required" => ["path", "mode", "content", "expected_revision"]
      },
      source: :builtin,
      category: :filesystem,
      approval_level: :ask,
      capabilities: [:mutate_project],
      context_requirements: [:tool_context],
      build: fn context -> &execute_file_mutation(context, "write_file", &1) end
    )
  end

  @spec edit_file() :: Spec.t()
  defp edit_file do
    Spec.new!(
      name: "edit_file",
      description: """
      Apply an ordered batch of exact replacements to one file as one undoable change or none. Pass expected_revision from a full read_file result. Each nonempty old_text must occur exactly once in the sequential prepared content, including overlapping occurrences. An empty old_text appends new_text at the end of the existing file; a newline separates it from a last line that lacks one. Use write_file to create files. Later edits see earlier changes but cannot touch earlier replacement bytes. Any stale, missing, ambiguous, overlapping, or invalid edit rejects the entire batch and reports the failing edit. No fuzzy matching. Atomicity is per file only; cross-file work reports separate outcomes.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Path relative to the working root or in a registered worktree"
          },
          "expected_revision" => revision_schema(),
          "edits" => %{
            "type" => "array",
            "minItems" => 1,
            "items" => %{
              "type" => "object",
              "properties" => %{
                "old_text" => %{
                  "type" => "string",
                  "description" => "Exact text to replace; empty appends new_text at the end"
                },
                "new_text" => %{"type" => "string"}
              },
              "required" => ["old_text", "new_text"]
            }
          }
        },
        "required" => ["path", "expected_revision", "edits"]
      },
      source: :builtin,
      category: :filesystem,
      approval_level: :ask,
      capabilities: [:mutate_project],
      context_requirements: [:tool_context],
      build: fn context -> &execute_file_mutation(context, "edit_file", &1) end
    )
  end

  @spec delete_file() :: Spec.t()
  defp delete_file do
    Spec.new!(
      name: "delete_file",
      description:
        "Delete one file only if expected_revision matches its full read_file revision. Destructive: requires ordinary approval. Stale revisions leave content unchanged. No cross-file transaction.",
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Path relative to the working root or in a registered worktree"
          },
          "expected_revision" => revision_schema()
        },
        "required" => ["path", "expected_revision"]
      },
      source: :builtin,
      category: :filesystem,
      approval_level: :ask,
      capabilities: [:mutate_project],
      context_requirements: [:tool_context],
      build: fn context -> &execute_file_mutation(context, "delete_file", &1) end
    )
  end

  @spec revision_schema() :: map()
  defp revision_schema do
    %{
      "type" => "string",
      "description" =>
        "Exact revision token from a complete full-source read_file result; use \"absent\" only for creation"
    }
  end

  @doc "Prepares the exact file operation and writable route used by the built-in callback."
  @spec preview_file_mutation(Context.t(), String.t(), map()) :: ProjectView.mutation_preview()
  def preview_file_mutation(%Context{} = context, name, args) do
    with {:ok, path, expected, operation} <- file_mutation_request(name, args),
         {:ok, {context, requested, canonical}} <- preview_mutation_route(context, path),
         :ok <-
           Minga.Project.WriteTarget.require_writable(context.project_root, [requested, canonical]) do
      ToolRouter.preflight_mutation(
        context.router_context,
        context.project_root,
        requested,
        expected,
        operation
      )
    end
  end

  @spec execute_file_mutation(Context.t(), String.t(), map()) ::
          {:ok, String.t() | MingaAgent.Tool.FileMutationResult.t()} | {:error, String.t()}
  defp execute_file_mutation(context, name, args) do
    case file_mutation_request(name, args) do
      {:ok, path, expected, operation} ->
        mutate_file(context, path, expected, operation)

      {:error, :invalid_arguments} ->
        {:error, "A path, expected_revision and valid file operation are required"}
    end
  end

  @spec file_mutation_request(String.t(), map()) ::
          {:ok, String.t(), Minga.Buffer.FileMutation.expectation(),
           Minga.Buffer.FileMutation.operation()}
          | {:error, :invalid_arguments}
  defp file_mutation_request(name, %{"path" => path, "expected_revision" => token} = args)
       when is_binary(path) and is_binary(token) do
    expected = if token == "absent", do: :absent, else: token

    case file_operation(name, args) do
      {:ok, operation} -> {:ok, path, expected, operation}
      {:error, :invalid_arguments} = error -> error
    end
  end

  defp file_mutation_request(_name, _args), do: {:error, :invalid_arguments}

  @spec file_operation(String.t(), map()) ::
          {:ok, Minga.Buffer.FileMutation.operation()} | {:error, :invalid_arguments}
  defp file_operation("write_file", %{"mode" => "create", "content" => content})
       when is_binary(content),
       do: {:ok, {:create, content}}

  defp file_operation("write_file", %{"mode" => "replace", "content" => content})
       when is_binary(content),
       do: {:ok, {:replace, content}}

  defp file_operation("edit_file", %{"edits" => [_ | _] = edits}) do
    with {:ok, pairs} <- edit_pairs(edits, []), do: {:ok, {:edit, pairs}}
  end

  defp file_operation("delete_file", _args), do: {:ok, :delete}
  defp file_operation(_name, _args), do: {:error, :invalid_arguments}

  @spec edit_pairs(list(), [{String.t(), String.t()}]) ::
          {:ok, [{String.t(), String.t()}]} | {:error, :invalid_arguments}
  defp edit_pairs([], pairs), do: {:ok, Enum.reverse(pairs)}

  defp edit_pairs([%{"old_text" => old, "new_text" => new} | rest], pairs)
       when is_binary(old) and is_binary(new),
       do: edit_pairs(rest, [{old, new} | pairs])

  defp edit_pairs([%{old_text: old, new_text: new} | rest], pairs)
       when is_binary(old) and is_binary(new),
       do: edit_pairs(rest, [{old, new} | pairs])

  defp edit_pairs(_invalid, _pairs), do: {:error, :invalid_arguments}

  @spec preview_mutation_route(Context.t(), String.t()) ::
          {:ok, {Context.t(), String.t(), String.t()}} | {:error, {:target_path, String.t()}}
  defp preview_mutation_route(context, path) do
    {:ok, file_mutation_route(context, path)}
  rescue
    error in ArgumentError -> {:error, {:target_path, Exception.message(error)}}
  end

  @spec file_mutation_route(Context.t(), String.t()) :: {Context.t(), String.t(), String.t()}
  defp file_mutation_route(context, path) do
    {context, path} = Context.for_path(context, path)
    {requested, canonical} = checked_tool_path!(context.project_root, path, :both)
    {context, requested, canonical}
  end

  @spec mutate_file(
          Context.t(),
          String.t(),
          Minga.Buffer.FileMutation.expectation(),
          Minga.Buffer.FileMutation.operation()
        ) :: {:ok, String.t() | MingaAgent.Tool.FileMutationResult.t()} | {:error, String.t()}
  defp mutate_file(context, path, expected, operation) do
    {context, requested, canonical} = file_mutation_route(context, path)
    shown = mutation_display_path(context, requested, path)
    fallback_path = if operation == :delete, do: requested, else: canonical

    result =
      with :ok <-
             Minga.Project.WriteTarget.require_writable(context.project_root, [
               requested,
               canonical
             ]),
           :ok <- require_approved_if_protected(context, [requested, canonical]) do
        ToolRouter.conditional_mutate(
          context.router_context,
          requested,
          expected,
          operation,
          Context.file_mutation_options(context, mutation_report_path(context, requested, shown))
        )
      end

    case result do
      {:ok, %Minga.Buffer.FileMutation.Receipt{} = receipt} ->
        path = receipt.path || fallback_path

        text =
          maybe_append_diagnostics(path, committed_text(path, shown, operation, receipt))

        case context.session_invocation do
          nil ->
            {:ok, text}

          {_session, _invocation} ->
            {:ok, MingaAgent.Tool.FileMutationResult.new(fallback_path, receipt, text)}
        end

      {:error, reason} ->
        {:error, mutation_refusal(fallback_path, shown, operation, reason)}
    end
  end

  @spec require_approved_if_protected(Context.t(), [String.t()]) ::
          :ok | {:error, {:protected_path, String.t()}}
  defp require_approved_if_protected(context, paths) do
    if Map.get(context.metadata, :unapproved_file_mutation?, false) do
      extra_opts = Map.get(context.metadata, :protected_path_opts, [])
      opts = [{:project_root, context.project_root} | extra_opts]

      case Enum.find_value(paths, &Minga.Project.ProtectedPaths.classify(&1, opts)) do
        nil -> :ok
        %{effect: effect} -> {:error, {:protected_path, effect}}
      end
    else
      :ok
    end
  end

  @spec mutation_display_path(Context.t(), String.t(), String.t()) :: String.t()
  defp mutation_display_path(
         %Context{router_context: %{project_view: %ProjectView{worktree_metadata: {_, _}}}},
         _requested,
         path
       ),
       do: path

  defp mutation_display_path(context, requested, _path),
    do: Path.relative_to(requested, context.project_root)

  @spec mutation_report_path(Context.t(), String.t(), String.t()) :: String.t()
  defp mutation_report_path(
         %Context{router_context: %{project_view: %ProjectView{worktree_metadata: {_, _}}}},
         requested,
         _shown
       ),
       do: requested

  defp mutation_report_path(_context, _requested, shown), do: shown

  @spec committed_text(
          String.t(),
          String.t(),
          Minga.Buffer.FileMutation.operation(),
          Minga.Buffer.FileMutation.Receipt.t()
        ) :: String.t()
  defp committed_text(_path, shown, :delete, %{waited?: true}),
    do: "Waited for the user to save #{shown}, then deleted it."

  defp committed_text(_path, shown, _operation, %{waited?: true}),
    do: "Waited for the user to save #{shown}, then made the edit."

  defp committed_text(path, _shown, _operation, _receipt),
    do: "committed one atomic file mutation to #{path}"

  # How a wait for the user's save ended without the edit (ADR-0012, decision 13).
  @spec wait_refusal(
          String.t(),
          :changed_while_waiting | :stopped_while_waiting | :buffer_stopped | :stopped
        ) ::
          String.t()
  defp wait_refusal(shown, :changed_while_waiting),
    do:
      "#{shown} changed while you waited for the user to save it, so your edit was not made. Read the file again before editing it."

  defp wait_refusal(shown, :stopped_while_waiting),
    do: "Stopped while waiting for the user to save #{shown}; the edit was not made."

  defp wait_refusal(shown, :stopped),
    do: "Stopped; the edit to #{shown} was not made."

  defp wait_refusal(shown, :buffer_stopped),
    do:
      "#{shown} was closed while you waited for the user to save it, so your edit was not made. Read the file again before editing it."

  @spec mutation_refusal(String.t(), String.t(), Minga.Buffer.FileMutation.operation(), term()) ::
          String.t()
  defp mutation_refusal(_path, shown, _operation, reason)
       when reason in [:changed_while_waiting, :stopped_while_waiting, :buffer_stopped, :stopped],
       do: wait_refusal(shown, reason)

  defp mutation_refusal(path, _shown, _operation, :git_metadata),
    do: "Git metadata cannot be modified by file tools: #{path}"

  defp mutation_refusal(path, _shown, _operation, {:protected_path, effect}),
    do: "Did not mutate #{path}: protected path requires per-call approval (#{effect})."

  defp mutation_refusal(path, _shown, _operation, :write_target_changed),
    do:
      "The write target for #{path} changed before the write. No edit was made; read the file again."

  defp mutation_refusal(path, _shown, _operation, :write_outcome_unconfirmed),
    do:
      "Could not confirm whether the write to #{path} finished. Reopen and read the file before retrying."

  defp mutation_refusal(path, _shown, _operation, :unsupported_acl),
    do:
      "Did not write #{path}: Minga cannot preserve the file's access controls during an approved replacement."

  defp mutation_refusal(path, _shown, _operation, :unsafe_staging),
    do:
      "Did not write #{path}: Minga could not stage an approved save in a directory writable only by its owner."

  defp mutation_refusal(path, _shown, operation, reason) do
    case reason do
      :stale_revision ->
        "stale revision for #{path}; read the file again"

      :revision_required ->
        "stale revision: expected_revision is required for #{path}"

      :ambiguous_file_owner ->
        duplicate_file_buffer(path)

      :recovered_unsaved_text ->
        "#{path} has recovered unsaved text the user has not restored or discarded. Your edit was not made. Ask the user to restore or discard it with SPC q u."

      :file_changed ->
        "#{path} changed on disk while your edit was being written, so it was not made. Read the file again before editing it."

      {:edit_failed, index, :empty_edit} ->
        "edit #{index} failed for #{path}: old_text and new_text are both empty, so the edit changes nothing; no edits committed"

      {:edit_failed, index, reason} ->
        "edit #{index} failed for #{path}: #{inspect(reason)}; no edits committed"

      :enoent when is_tuple(operation) and elem(operation, 0) == :edit ->
        "#{path} does not exist; edit_file only changes existing files. Use write_file with mode=create and expected_revision=absent to create it"

      reason ->
        "file mutation rejected for #{path}: #{inspect(reason)}"
    end
  end

  @spec duplicate_file_buffer(String.t()) :: String.t()
  defp duplicate_file_buffer(path),
    do: "#{path} is open in more than one buffer. Close the duplicate buffer and retry."

  @spec list_directory() :: Spec.t()
  defp list_directory do
    Spec.new!(
      name: "list_directory",
      description: """
      List files and directories at a known-small path. Returns at most 200 entries, one per line. Directories have a trailing slash. Generated, dependency, build, cache, and secret env files are omitted. Use find for broad file discovery instead of walking directories.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" =>
              "Directory path relative to the working root or in a registered worktree. Use \".\" for the working root."
          }
        },
        "required" => ["path"]
      },
      source: {:bundle, :read_only_tools},
      category: :filesystem,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:read_project],
      context_requirements: [:tool_context],
      metadata: %{pack: :read_only_tools},
      build: fn context ->
        fn args ->
          {context, path} = Context.for_path(context, args["path"])
          path = resolve_and_validate_path!(context.project_root, path)
          router_ctx = context.router_context

          result =
            case ToolRouter.list_directory(router_ctx, path) do
              :passthrough ->
                ListDirectory.execute(path)

              {:ok, entries} ->
                {:ok, DirectoryListing.format_entries(path, entries)}

              {:error, reason} ->
                {:error, inspect(reason)}
            end

          retained_process_result(result, context)
        end
      end
    )
  end

  @spec find() :: Spec.t()
  defp find do
    Spec.new!(
      name: "find",
      description: """
      Find files and directories by name pattern (glob). Returns the first 100
      sorted matching paths and retains the canonical result for item pagination.
      Generated, dependency, build, cache, and secret env paths are omitted.
      Use this for broad file discovery instead of shell + find.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "pattern" => %{
            "type" => "string",
            "description" => "Glob pattern to match, e.g. \"*.ex\", \"test_*.exs\", \"Makefile\""
          },
          "path" => %{
            "type" => "string",
            "description" =>
              "Directory to search, relative to the working root or in a registered worktree. Defaults to the working root."
          },
          "type" => %{
            "type" => "string",
            "enum" => ["file", "directory", "any"],
            "description" => "Type of entries to find (default: \"file\")"
          },
          "max_depth" => %{
            "type" => "integer",
            "description" => "Maximum directory depth to search (default: 10)"
          }
        },
        "required" => ["pattern"]
      },
      source: {:bundle, :read_only_tools},
      category: :filesystem,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:read_project],
      context_requirements: [:tool_context],
      metadata: %{pack: :read_only_tools},
      build: fn context ->
        process_backend = Map.get(context.metadata, :process_backend, SystemProcessBackend)

        fn args ->
          {context, path} = Context.for_path(context, args["path"] || ".")
          path = resolve_and_validate_path!(context.project_root, path)
          router_ctx = context.router_context

          case ToolRouter.search_context(router_ctx, path) do
            {:ok, search} ->
              public_args = Map.take(args, ["type", "max_depth"])

              process_backend.find(args["pattern"], search.exec_path, public_args,
                filter_root: search.filter_root,
                artifact_store: context.artifact_store,
                capture_key: context.capture_key,
                sandbox_resolver_opts: sandbox_resolver_opts(context)
              )
              |> retained_process_result(context)

            {:error, reason} ->
              {:error, inspect(reason)}
          end
        end
      end
    )
  end

  @spec grep() :: Spec.t()
  defp grep do
    Spec.new!(
      name: "grep",
      description: """
      Search file contents for a pattern. Returns at most 100 matching lines with
      file paths and line numbers. Generated, dependency, build, cache, and secret
      env paths are omitted. Use this instead of shell + grep for structured,
      bounded search results.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "pattern" => %{
            "type" => "string",
            "description" => "The search pattern (regex supported)"
          },
          "path" => %{
            "type" => "string",
            "description" =>
              "Directory or file to search, relative to the working root or in a registered worktree. Defaults to the working root."
          },
          "glob" => %{
            "type" => "string",
            "description" => "File pattern filter, e.g. \"*.ex\" to search only Elixir files"
          },
          "case_sensitive" => %{
            "type" => "boolean",
            "description" => "Whether the search is case-sensitive (default: true)"
          },
          "context_lines" => %{
            "type" => "integer",
            "description" => "Number of context lines around each match (default: 0)"
          }
        },
        "required" => ["pattern"]
      },
      source: {:bundle, :read_only_tools},
      category: :filesystem,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:read_project],
      context_requirements: [:tool_context],
      metadata: %{pack: :read_only_tools},
      build: fn context ->
        process_backend = Map.get(context.metadata, :process_backend, SystemProcessBackend)

        fn args ->
          {context, path} = Context.for_path(context, args["path"] || ".")
          path = resolve_and_validate_path!(context.project_root, path)
          router_ctx = context.router_context

          case ToolRouter.search_context(router_ctx, path) do
            {:ok, search} ->
              public_args = Map.take(args, ["glob", "case_sensitive", "context_lines"])

              process_backend.grep(args["pattern"], search.exec_path, public_args,
                filter_root: search.filter_root,
                sandbox_root: context.project_root,
                artifact_store: context.artifact_store,
                capture_key: context.capture_key,
                sandbox_resolver_opts: sandbox_resolver_opts(context)
              )
              |> retained_process_result(context)

            {:error, reason} ->
              {:error, inspect(reason)}
          end
        end
      end
    )
  end

  @spec shell() :: Spec.t()
  defp shell do
    Spec.new!(
      name: "shell",
      description: """
      Run a shell command in the session's working root. Returns the combined
      stdout and stderr: the first 20KB and the last 30KB, with a marker where
      the middle was left out and lines over 768 bytes cut, plus a stable
      fetch_output reference to the full retained output (up to 16MB: the first
      3MB and the last part). Commands time out after 300 seconds by default.
      A command still running after 60 seconds moves to the background and the
      call returns its job id; you are told when it ends.
      Use this for running tests, linters, builds, git commands, etc.
      Use find and grep for broad file discovery and content search.
      Pass background: true to start the command and return a job id at once.
      Pass name to start a service (a dev server, a watcher) that runs until
      it exits or is stopped, with no timeout; add ready with an output
      pattern, a TCP port, or both, to wait up to 30 seconds for it to be ready.
      Use job_status and job_output to inspect jobs without waiting,
      job_input to write to a background job's or service's standard input,
      and job_cancel to stop one. Foreground commands read no input.
      To create, edit, delete or rename project files, use write_file,
      edit_file and delete_file, not shell commands such as sed -i, echo >,
      cat <<EOF, mv or rm: Minga tracks and attributes changes made through its
      file tools, and a file a shell command changes shows up only as an
      untracked change.
      When the user has turned the command sandbox on, a command can read most
      of the machine, write only the working root and the temporary directory,
      and has no network. Such a command runs without asking. If a command
      needs more, ask for it up front: network: true for network access,
      write_paths for paths outside the writable ones, or unconfined: true to
      run without the sandbox, always with a one-line reason. The user is asked
      to approve that access first. If a command fails with a [sandbox: ...]
      notice, run it again with the access it was denied and a reason; never
      try to work around the sandbox another way.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "command" => %{
            "type" => "string",
            "description" => "The shell command to run (passed to /bin/sh -c)"
          },
          "timeout" => %{
            "type" => "integer",
            "description" =>
              "Timeout in seconds (default: 300, max: 3600). Ignored for a service."
          },
          "background" => %{
            "type" => "boolean",
            "description" =>
              "When true, start the command in the background and return a stable job id immediately. You are told when it ends. Defaults to false."
          },
          "name" => %{
            "type" => "string",
            "description" =>
              "Start the command as a named service that runs until it exits or is stopped (no timeout, no restart). 1 to 48 letters, digits, dots, underscores or hyphens, starting with a letter or digit. Starting a name that is already running replaces it."
          },
          "ready" => %{
            "type" => "object",
            "description" =>
              "For a service: what to wait for, up to 30 seconds, before the call returns. Give an output regex, a TCP port on 127.0.0.1, or both (both must pass). A service that is not ready in time keeps running.",
            "properties" => %{
              "pattern" => %{"type" => "string", "description" => "Regex matched against output"},
              "port" => %{
                "type" => "integer",
                "description" =>
                  "TCP port on 127.0.0.1 that accepts a connection. Refused when the sandbox gives the command its own network; use pattern then."
              }
            }
          },
          "network" => %{
            "type" => "boolean",
            "description" =>
              "Ask for network access for this command when the sandbox is on. The user approves it first. Defaults to false."
          },
          "write_paths" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" =>
              "Paths outside the working root and temporary directory this command needs to write, when the sandbox is on: /absolute, ~/home-relative or ./relative, with a trailing /** for a directory. The user approves them first."
          },
          "unconfined" => %{
            "type" => "boolean",
            "description" =>
              "Ask to run this command without the sandbox, only when it cannot work inside it even with network or write_paths. The user approves it first, and it can be turned off. Defaults to false."
          },
          "reason" => %{
            "type" => "string",
            "description" =>
              "One line saying why the command needs network, write_paths or unconfined. Shown to the user on the approval card."
          }
        },
        "required" => ["command"]
      },
      source: :builtin,
      category: :shell,
      approval_level: :ask,
      capabilities: [:run_shell],
      context_requirements: [:tool_context],
      build: fn context ->
        root = context.project_root
        router_ctx = context.router_context
        shell_output_callback = Map.get(context.metadata, :shell_output_callback)
        process_backend = Map.get(context.metadata, :process_backend, SystemProcessBackend)
        job_session = job_session(context)

        fn args ->
          timeout_secs = normalize_shell_timeout(args["timeout"])
          background? = args["background"] == true

          with {:ok, service} <- shell_service(args),
               {:ok, access} <- requested_access(args),
               {:ok, cwd} <- ToolRouter.working_dir_result(router_ctx),
               {:ok, env} <- ToolRouter.command_env_result(router_ctx) do
            shell_root = cwd || root

            spec =
              Map.merge(
                %{
                  command: args["command"],
                  cwd: shell_root,
                  background?: background?,
                  timeout_secs: timeout_secs,
                  tool_call_key: session_tool_call_key(context)
                },
                service
              )

            shell_opts = [
              process_backend: process_backend,
              env: env,
              artifact_store: context.artifact_store,
              capture_key: context.capture_key,
              sandbox_access: access,
              sandbox_resolver_opts: sandbox_resolver_opts(context)
            ]

            shell_opts =
              shell_opts
              |> put_pinned_shell_check(context)
              |> put_command_backend(context)

            with :ok <- check_port_observable(spec, process_backend, shell_opts) do
              run_shell_job(job_session, spec,
                shell_opts: shell_opts,
                on_output: shell_output_callback,
                context: context
              )
            end
          else
            {:error, {:invalid_access, message}} -> {:error, "Command not run: " <> message}
            {:error, reason} when is_binary(reason) -> {:error, reason}
            {:error, reason} -> {:error, inspect(reason)}
          end
        end
      end
    )
  end

  # A test runs the real shell path against a fake command by naming the `Minga.ExternalCommand` backend in metadata.
  @spec put_command_backend(keyword(), Context.t()) :: keyword()
  defp put_command_backend(opts, context) do
    case Map.get(context.metadata, :command_backend) do
      nil -> opts
      backend -> Keyword.put(opts, :command_backend, backend)
    end
  end

  @service_name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,47}\z/

  # A name makes the call a service; `ready` only means something for a service. Everything is checked before the
  # command is admitted, so a bad pattern or port never starts anything.
  @spec shell_service(map()) :: {:ok, map()} | {:error, String.t()}
  defp shell_service(%{"name" => name} = args) when is_binary(name) and name != "" do
    with :ok <- check_service_name(name),
         {:ok, ready} <- ready_condition(Map.get(args, "ready")) do
      {:ok, %{name: name, ready: ready}}
    end
  end

  defp shell_service(%{"ready" => ready}) when is_map(ready) and map_size(ready) > 0,
    do: {:error, "ready applies only to a service: pass name as well."}

  defp shell_service(_args), do: {:ok, %{}}

  # The readiness probe connects from Minga, outside the sandbox. A confined command that cannot share the host's
  # loopback would never look ready, so say so before it starts instead of reporting a false timeout.
  @spec check_port_observable(map(), module(), keyword()) :: :ok | {:error, String.t()}
  defp check_port_observable(
         %{ready: %{port: port}, command: command, cwd: cwd},
         SystemProcessBackend,
         shell_opts
       )
       when is_integer(port) do
    resolver_opts = SandboxResolver.command_options(shell_opts)

    access = Keyword.fetch!(shell_opts, :sandbox_access)

    if SandboxResolver.sandboxed?(resolver_opts) and
         hidden_listener?(cwd, command, access, resolver_opts) do
      {:error,
       "ready.port cannot be observed: the sandbox gives this command its own network, so Minga cannot connect to port #{port}. Use ready.pattern on the line the server prints when it is ready instead."}
    else
      :ok
    end
  end

  defp check_port_observable(_spec, _backend, _opts), do: :ok

  @spec hidden_listener?(String.t(), String.t(), Access.t(), [SandboxResolver.option()]) ::
          boolean()
  defp hidden_listener?(cwd, command, access, resolver_opts) do
    case SandboxPolicy.for_workspace(cwd, Keyword.take(resolver_opts, [:options_server])) do
      {:ok, policy} ->
        policy = SandboxPolicy.widen(policy, access)

        not SandboxPolicy.runs_unconfined?(policy, command) and
          not SandboxPolicy.host_reaches_listener?(policy, command)

      {:error, _invalid} ->
        false
    end
  end

  @spec check_service_name(String.t()) :: :ok | {:error, String.t()}
  defp check_service_name(name) do
    if Regex.match?(@service_name, name),
      do: :ok,
      else:
        {:error,
         "Invalid service name: use 1 to 48 letters, digits, dots, underscores or hyphens, starting with a letter or digit."}
  end

  @spec ready_condition(term()) :: {:ok, JobRecord.ready_condition() | nil} | {:error, String.t()}
  defp ready_condition(nil), do: {:ok, nil}

  defp ready_condition(ready) when is_map(ready) do
    pattern = blank_to_nil(Map.get(ready, "pattern"))
    port = Map.get(ready, "port")

    cond do
      pattern == nil and port == nil ->
        {:ok, nil}

      pattern != nil and not is_binary(pattern) ->
        {:error, "ready.pattern must be a string."}

      port != nil and not (is_integer(port) and port in 1..65_535) ->
        {:error, "ready.port must be an integer from 1 to 65535."}

      pattern != nil and match?({:error, _}, Regex.compile(pattern)) ->
        {:error,
         "ready.pattern is not a valid regex: #{inspect(elem(Regex.compile(pattern), 1))}"}

      true ->
        {:ok, %{pattern: pattern, port: port}}
    end
  end

  defp ready_condition(_ready), do: {:error, "ready must be an object with pattern and/or port."}

  @spec blank_to_nil(term()) :: term()
  defp blank_to_nil(text) when is_binary(text),
    do: if(String.trim(text) == "", do: nil, else: text)

  defp blank_to_nil(other), do: other

  @spec requested_access(map()) ::
          {:ok, Access.t()} | {:error, {:invalid_access, String.t()}}
  defp requested_access(args) do
    case Access.from_args(args) do
      {:ok, {access, _reason}} -> {:ok, access}
      {:error, message} -> {:error, {:invalid_access, message}}
    end
  end

  @spec set_worktree() :: Spec.t()
  defp set_worktree do
    Spec.new!(
      name: "set_worktree",
      description:
        "Change this session's tool working directory to a registered Git worktree of the same project. Subsequent relative file paths, shell commands and Git tools use that checkout. Requires approval.",
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Path to the worktree root"}
        },
        "required" => ["path"]
      },
      source: :builtin,
      category: :git,
      approval_level: :ask,
      capabilities: [:mutate_project],
      context_requirements: [:tool_context],
      build: fn context ->
        fn args ->
          case Map.get(context.metadata, :select_worktree) do
            select when is_function(select, 1) ->
              {_scoped, path} = Context.for_path(context, args["path"])
              select.(path)

            nil ->
              {:error, "Changing worktrees is unavailable in this session."}
          end
        end
      end
    )
  end

  @spec put_pinned_shell_check(keyword(), Context.t()) :: keyword()
  defp put_pinned_shell_check(opts, %Context{
         router_context: %{project_view: %ProjectView{launch_folder: {_, _}} = view}
       }) do
    Keyword.put(opts, :working_directory_check, fn ->
      if ProjectView.active?(view), do: :ok, else: {:error, "The launch folder changed."}
    end)
  end

  defp put_pinned_shell_check(opts, _context), do: opts

  # The owning Session runs jobs only when it started this provider; nothing else may stand in for it.
  @spec job_session(Context.t()) :: GenServer.server() | nil
  defp job_session(%Context{metadata: %{session_jobs?: true, parent_session: nil}}), do: nil

  defp job_session(%Context{metadata: %{session_jobs?: true, parent_session: session}}),
    do: session

  defp job_session(%Context{}), do: nil

  @spec session_tool_call_key(Context.t()) :: Invocation.key() | nil
  defp session_tool_call_key(%Context{
         session_invocation: {_session, %Invocation{} = invocation}
       }),
       do: Invocation.key(invocation)

  defp session_tool_call_key(%Context{}), do: nil

  # Every shell command is a job admitted by the owning Session and run by its JobOwner:
  # background returns the job's handle, foreground waits for the same job's outcome.
  @spec run_shell_job(GenServer.server() | nil, JobRecord.spec(), keyword()) ::
          {:ok, term()} | {:error, term()}
  defp run_shell_job(nil, _spec, _opts),
    do: {:error, "Shell is unavailable: this tool call has no owning agent session to run jobs."}

  defp run_shell_job(session, spec, opts) do
    case admit_job(session, spec) do
      {:ok, record, owner} -> start_job(owner, record, opts)
      {:error, reason} -> {:error, job_admission_message(reason)}
    end
  end

  @typep admission_error :: MingaAgent.Session.job_admission_error() | :session_unavailable

  @spec admit_job(GenServer.server(), JobRecord.spec()) ::
          {:ok, JobRecord.t(), pid()} | {:error, admission_error()}
  defp admit_job(session, spec) do
    MingaAgent.Session.admit_job(session, spec)
  catch
    :exit, _reason -> {:error, :session_unavailable}
  end

  @spec start_job(pid(), JobRecord.t(), keyword()) :: {:ok, term()} | {:error, term()}
  defp start_job(owner, %JobRecord{name: name} = record, opts) when is_binary(name) do
    case JobOwner.start_service(owner, record, Keyword.fetch!(opts, :shell_opts)) do
      {:running, readiness} ->
        {:ok, service_started_text(record, readiness)}

      {:settled, result, {outcome, exit_code}} ->
        {:error,
         "Service #{name} (#{record.id}) exited: #{outcome}#{exit_words(exit_code)}.\n" <>
           result_view(result)}

      {:error, reason} ->
        {:error, "Failed to start service #{name}: #{inspect(reason)}"}
    end
  catch
    :exit, reason -> {:error, "Shell job owner is unavailable: #{inspect(reason)}"}
  end

  defp start_job(owner, %JobRecord{background?: true} = record, opts) do
    # A background job outlives this tool call, so it must not stream into the call's output.
    case JobOwner.start_background(owner, record, Keyword.fetch!(opts, :shell_opts)) do
      :ok ->
        {:ok,
         "Background job started: #{record.id}\nUse job_status(\"#{record.id}\") to check progress."}

      {:error, reason} ->
        {:error, "Failed to start background job: #{inspect(reason)}"}
    end
  catch
    :exit, reason -> {:error, "Shell job owner is unavailable: #{inspect(reason)}"}
  end

  defp start_job(owner, %JobRecord{background?: false} = record, opts) do
    shell_opts = Keyword.put(Keyword.fetch!(opts, :shell_opts), :on_output, opts[:on_output])

    case JobOwner.start_foreground(owner, record, shell_opts) do
      {:error, reason} ->
        {:error, "Failed to start shell job: #{inspect(reason)}"}

      {:backgrounded, id} ->
        backgrounded_output(id)

      {:settled, result, verdict} ->
        case retained_process_result(result, Keyword.fetch!(opts, :context)) do
          {tag, %Output{} = output} -> {tag, Output.with_job_verdict(output, verdict)}
          {:error, reason} -> {:error, reason}
        end
    end
  catch
    :exit, reason -> {:error, "Shell job owner is unavailable: #{inspect(reason)}"}
  end

  @spec service_started_text(JobRecord.t(), JobRecord.readiness()) :: String.t()
  defp service_started_text(%JobRecord{name: name, id: id}, readiness) do
    state =
      case readiness do
        :none -> "running (no readiness condition was given)"
        :ready -> "running and ready"
        :timed_out -> "running but not ready after 30 seconds; it was left running"
      end

    "Service #{name} started as #{id}: #{state}.\n" <>
      "Use job_output(\"#{id}\") to read its output, job_input to write to it, and job_cancel to stop it. You are told when it exits."
  end

  # The call's own capture key holds the job's output capture, which keeps streaming, so the handle is returned as an
  # unretained output instead of being stored under the same key.
  @spec backgrounded_output(JobRecord.id()) :: {:ok, Output.t()} | {:error, String.t()}
  defp backgrounded_output(id) do
    text =
      "The command was still running after 60 seconds, so it moved to the background as job #{id}. " <>
        "Use job_output(\"#{id}\") to read its output so far and job_cancel to stop it. You are told when it ends."

    {:ok, range} =
      MingaAgent.Tool.Output.Range.new(:full, :bytes, 0, byte_size(text), byte_size(text))

    case Output.new(text, :complete, range) do
      {:ok, output} -> {:ok, output}
      {:error, :invalid_output} -> {:error, text}
    end
  end

  @spec exit_words(integer() | nil) :: String.t()
  defp exit_words(nil), do: ""
  defp exit_words(code), do: ", exit #{code}"

  @spec result_view(term()) :: String.t()
  defp result_view({_tag, %Output{view: view}}), do: view
  defp result_view({_tag, text}) when is_binary(text), do: text
  defp result_view({:error, {:incomplete, _reason, text}}) when is_binary(text), do: text
  defp result_view(_result), do: ""

  @spec job_admission_message(admission_error()) :: String.t()
  defp job_admission_message({:service_already_running, name}),
    do: "Service already running: #{name}. Stop it with job_cancel before starting another."

  defp job_admission_message({:job_limit, :session, limit}),
    do:
      "Job limit reached: this session already runs #{limit} jobs. Wait for one to finish or cancel one with job_cancel."

  defp job_admission_message({:job_limit, :retained, limit}),
    do:
      "Job limit reached: this session retains #{limit} jobs that are still running or have undelivered results."

  defp job_admission_message(:no_job_owner),
    do: "Shell is unavailable: this session has no job owner."

  defp job_admission_message(:session_unavailable),
    do: "Shell is unavailable: the owning agent session is not responding."

  # ── Job management tools ──────────────────────────────────────────────────

  @spec job_status() :: Spec.t()
  defp job_status do
    Spec.new!(
      name: "job_status",
      description: """
      Check the status of a shell job. Returns the job's current lifecycle
      state (running, completed, failed, timeout, cancelled, crashed,
      interrupted), exit code, and timing information.
      """,
      parameter_schema: job_id_schema(),
      source: :builtin,
      category: :shell,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [],
      context_requirements: [:tool_context],
      build: fn context ->
        job_session = job_session(context)

        fn args ->
          with {:ok, record} <- fetch_job(job_session, args["job_id"]) do
            {:ok, format_job_status(record)}
          end
        end
      end
    )
  end

  @spec job_output() :: Spec.t()
  defp job_output do
    Spec.new!(
      name: "job_output",
      description: """
      Read a shell job's output. For a running job or service, returns the
      live view so far (the first 20KB and the last 30KB). For a finished job,
      returns a bounded preview and, when the output was retained, a reference
      to pass to fetch_output for the full output. Reading never waits and
      never consumes the notice you get when a background job ends.
      """,
      parameter_schema: job_id_schema(),
      source: :builtin,
      category: :shell,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [],
      context_requirements: [:tool_context],
      build: fn context ->
        job_session = job_session(context)

        fn args ->
          case fetch_job(job_session, args["job_id"]) do
            {:ok, %JobRecord{status: :running} = record} ->
              live_job_output(job_session, record)

            {:ok, record} ->
              {:ok, format_job_output(record)}

            {:error, _message} = error ->
              error
          end
        end
      end
    )
  end

  @spec live_job_output(GenServer.server(), JobRecord.t()) :: {:ok, String.t()}
  defp live_job_output(session, %JobRecord{id: id} = record) do
    view =
      case MingaAgent.Session.job_live_output(session, id) do
        {:ok, "", _summary} -> "(no output yet)"
        {:ok, view, _summary} -> view
        {:error, :job_not_found} -> "(the job just ended; call job_output again for its result)"
      end

    {:ok,
     Enum.join(
       ["Job: #{id}", "Status: #{live_status(record)} (still running; output so far)", view],
       "\n"
     )}
  catch
    :exit, _reason -> {:ok, "Job: #{id}\nStatus: running\n(the session is not responding)"}
  end

  @spec live_status(JobRecord.t()) :: String.t()
  defp live_status(%JobRecord{readiness: :ready}), do: "running, ready"
  defp live_status(%JobRecord{readiness: :waiting}), do: "running, waiting to be ready"
  defp live_status(%JobRecord{readiness: :timed_out}), do: "running, not ready in time"
  defp live_status(%JobRecord{}), do: "running"

  @spec job_input() :: Spec.t()
  defp job_input do
    Spec.new!(
      name: "job_input",
      description: """
      Write text to the standard input of a running background job or
      service. Pass close: true to close its input afterwards (end of file).
      Foreground commands read no input. Input sent before the command starts
      is held until it does. Input waits in a 1 MiB buffer while the command
      is not reading; input that would overflow it is dropped.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "job_id" => %{"type" => "string", "description" => "The job id returned by shell"},
          "input" => %{
            "type" => "string",
            "description" => "Text to write; include a trailing newline to send a line"
          },
          "close" => %{
            "type" => "boolean",
            "description" => "Close the job's input after writing. Defaults to false."
          }
        },
        "required" => ["job_id", "input"]
      },
      source: :builtin,
      category: :shell,
      approval_level: :ask,
      capabilities: [:run_shell],
      context_requirements: [:tool_context],
      build: fn context ->
        job_session = job_session(context)

        fn args ->
          send_job_input(job_session, args["job_id"], args["input"], args["close"] == true)
        end
      end
    )
  end

  @max_job_input_bytes 65_536

  @spec send_job_input(GenServer.server() | nil, term(), term(), boolean()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp send_job_input(nil, _job_id, _input, _close?), do: {:error, @no_job_session}

  defp send_job_input(_session, _job_id, input, _close?)
       when not is_binary(input) or byte_size(input) > @max_job_input_bytes,
       do: {:error, "input must be a string of at most #{@max_job_input_bytes} bytes."}

  defp send_job_input(session, job_id, input, close?) when is_binary(job_id) do
    case MingaAgent.Session.send_job_input(session, job_id, input, close?) do
      :ok ->
        closed = if close?, do: " and closed its input", else: ""
        {:ok, "Wrote #{byte_size(input)} bytes to #{job_id}#{closed}."}

      {:error, :job_not_found} ->
        {:error, "Job not found: #{job_id}"}

      {:error, :already_terminal} ->
        {:error, "Job already finished. Use job_output to read its result."}

      {:error, :no_input} ->
        {:error,
         "#{job_id} was started in the foreground and reads no input. Start it with background: true or a name to write to it."}

      {:error, :input_closed} ->
        {:error, "#{job_id} no longer reads input."}
    end
  catch
    :exit, _reason -> {:error, job_admission_message(:session_unavailable)}
  end

  defp send_job_input(_session, job_id, _input, _close?),
    do: {:error, "Job not found: #{inspect(job_id)}"}

  @spec job_cancel() :: Spec.t()
  defp job_cancel do
    Spec.new!(
      name: "job_cancel",
      description: """
      Stop a running shell job or service. Its process group gets TERM, then
      KILL one second later, and the job ends as cancelled.
      """,
      parameter_schema: job_id_schema(),
      source: :builtin,
      category: :shell,
      approval_level: :ask,
      capabilities: [:run_shell],
      context_requirements: [:tool_context],
      build: fn context ->
        job_session = job_session(context)

        fn args -> cancel_job(job_session, args["job_id"]) end
      end
    )
  end

  @spec job_id_schema() :: map()
  defp job_id_schema do
    %{
      "type" => "object",
      "properties" => %{
        "job_id" => %{
          "type" => "string",
          "description" => "The job handle returned by shell"
        }
      },
      "required" => ["job_id"]
    }
  end

  @spec fetch_job(GenServer.server() | nil, term()) :: {:ok, JobRecord.t()} | {:error, String.t()}
  defp fetch_job(nil, _job_id), do: {:error, @no_job_session}

  defp fetch_job(session, job_id) when is_binary(job_id) do
    case MingaAgent.Session.job(session, job_id) do
      {:ok, record} -> {:ok, record}
      {:error, :job_not_found} -> {:error, "Job not found: #{job_id}"}
    end
  catch
    :exit, _reason -> {:error, job_admission_message(:session_unavailable)}
  end

  defp fetch_job(_session, job_id), do: {:error, "Job not found: #{inspect(job_id)}"}

  @spec cancel_job(GenServer.server() | nil, term()) :: {:ok, String.t()} | {:error, String.t()}
  defp cancel_job(nil, _job_id), do: {:error, @no_job_session}

  defp cancel_job(session, job_id) when is_binary(job_id) do
    case MingaAgent.Session.cancel_job(session, job_id) do
      :ok ->
        {:ok, "Job #{job_id} cancelled."}

      {:error, :job_not_found} ->
        {:error, "Job not found: #{job_id}"}

      {:error, :already_terminal} ->
        {:error, "Job already finished. Use job_output to retrieve its result."}
    end
  catch
    :exit, _reason -> {:error, job_admission_message(:session_unavailable)}
  end

  defp cancel_job(_session, job_id), do: {:error, "Job not found: #{inspect(job_id)}"}

  @spec format_job_status(JobRecord.t()) :: String.t()
  defp format_job_status(%JobRecord{} = record) do
    elapsed_ms =
      DateTime.diff(record.finished_at || DateTime.utc_now(), record.started_at, :millisecond)

    mode = if record.background?, do: "background", else: "foreground"
    exit_code = JobRecord.exit_code(record)

    [
      "Job: #{record.id}",
      if(record.name, do: "Service: #{record.name}"),
      "Status: #{status_words(record)}",
      "Command: #{record.command}",
      "Started: #{DateTime.to_iso8601(record.started_at)}",
      "Elapsed: #{elapsed_ms}ms",
      if(exit_code != nil, do: "Exit code: #{exit_code}"),
      "Mode: #{mode}",
      if(JobRecord.running?(record),
        do: "Input: #{if record.input?, do: "open (job_input writes to it)", else: "none"}"
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  @spec status_words(JobRecord.t()) :: String.t()
  defp status_words(%JobRecord{status: :running} = record), do: live_status(record)
  defp status_words(record), do: Atom.to_string(JobRecord.status_name(record))

  # The reference is printed in the exact shape fetch_output accepts.
  @spec format_job_output(JobRecord.t()) :: String.t()
  defp format_job_output(%JobRecord{} = record) do
    reference_line =
      case record.output_ref do
        nil ->
          "Full output: not retained; only the preview below is available."

        reference ->
          "Full output reference for fetch_output: " <>
            JSON.encode!(OutputCodec.encode_reference(reference))
      end

    preview =
      case record.preview do
        nil -> "(no output captured)"
        "" -> "(no output)"
        text -> text
      end

    Enum.join(
      [
        "Job: #{record.id}",
        "Status: #{JobRecord.status_name(record)}",
        reference_line,
        "Preview (at most #{JobRecord.preview_bytes()} bytes):",
        preview
      ],
      "\n"
    )
  end

  # ── Git tools ────────────────────────────────────────────────────────────────

  @spec git_status() :: Spec.t()
  defp git_status do
    Spec.new!(
      name: "git_status",
      description: """
      Show git status: staged, unstaged, and untracked files with their change type.
      Returns structured output grouped by staged/unstaged state. Read-only.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{}
      },
      source: :builtin,
      category: :git,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:git_read],
      context_requirements: [:tool_context],
      build: fn context ->
        fn _args ->
          with {:ok, cwd} <- ToolRouter.working_dir_result(context.router_context) do
            GitTools.status(cwd || context.project_root, git_tool_opts(context))
            |> retained_process_result(context)
          end
        end
      end
    )
  end

  @spec git_diff() :: Spec.t()
  defp git_diff do
    Spec.new!(
      name: "git_diff",
      description: """
      Show git diff. Returns unified diff output. Read-only.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "File path to diff (omit for all changes)"
          },
          "staged" => %{
            "type" => "boolean",
            "description" => "Show staged changes instead of unstaged (default: false)"
          }
        }
      },
      source: :builtin,
      category: :git,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:git_read],
      context_requirements: [:tool_context],
      build: fn context ->
        fn args ->
          {context, path} = git_file_scope!(context, args["path"])

          opts = git_tool_opts(context)
          opts = if path, do: [{:path, path} | opts], else: opts
          opts = if args["staged"], do: [{:staged, args["staged"]} | opts], else: opts

          with {:ok, cwd} <- ToolRouter.working_dir_result(context.router_context) do
            GitTools.diff(cwd || context.project_root, opts) |> retained_process_result(context)
          end
        end
      end
    )
  end

  @spec git_log() :: Spec.t()
  defp git_log do
    Spec.new!(
      name: "git_log",
      description: """
      Show recent git commits with hash, author, date, and message. Read-only.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "count" => %{
            "type" => "integer",
            "description" => "Number of commits to show (default: 10)"
          },
          "path" => %{
            "type" => "string",
            "description" => "File path to limit history to (omit for all files)"
          }
        }
      },
      source: :builtin,
      category: :git,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:git_read],
      context_requirements: [:tool_context],
      build: fn context ->
        fn args ->
          {context, path} = git_file_scope!(context, args["path"])
          opts = git_tool_opts(context)
          opts = if args["count"], do: [{:count, args["count"]} | opts], else: opts
          opts = if path, do: [{:path, path} | opts], else: opts

          with {:ok, cwd} <- ToolRouter.working_dir_result(context.router_context) do
            GitTools.log(cwd || context.project_root, opts) |> retained_process_result(context)
          end
        end
      end
    )
  end

  @spec git_stage() :: Spec.t()
  defp git_stage do
    Spec.new!(
      name: "git_stage",
      description: """
      Stage files for commit (equivalent to git add). Destructive: requires approval.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "paths" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "List of file paths to stage"
          }
        },
        "required" => ["paths"]
      },
      source: :builtin,
      category: :git,
      approval_level: :ask,
      capabilities: [:git_mutate],
      context_requirements: [:tool_context],
      build: fn context ->
        fn args ->
          paths = args["paths"] || []

          with {:ok, cwd} <- ToolRouter.working_dir_result(context.router_context) do
            GitTools.stage(cwd || context.project_root, paths, git_tool_opts(context))
          end
        end
      end
    )
  end

  @spec git_commit() :: Spec.t()
  defp git_commit do
    Spec.new!(
      name: "git_commit",
      description: """
      Create a git commit with a message. Stage files first with git_stage.
      Destructive: requires approval.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "message" => %{
            "type" => "string",
            "description" => "The commit message"
          }
        },
        "required" => ["message"]
      },
      source: :builtin,
      category: :git,
      approval_level: :ask,
      capabilities: [:git_mutate],
      context_requirements: [:tool_context],
      build: fn context ->
        fn args ->
          with {:ok, cwd} <- ToolRouter.working_dir_result(context.router_context) do
            GitTools.commit(cwd || context.project_root, args["message"], git_tool_opts(context))
          end
        end
      end
    )
  end

  @spec git_tool_opts(Context.t()) :: keyword()
  defp git_tool_opts(context) do
    [git_backend: context.git_backend, sandbox_resolver_opts: sandbox_resolver_opts(context)]
  end

  @spec sandbox_resolver_opts(Context.t()) :: [SandboxResolver.option()]
  defp sandbox_resolver_opts(context), do: Map.get(context.metadata, :sandbox_resolver_opts, [])

  @spec git_file_scope!(Context.t(), String.t() | nil) :: {Context.t(), String.t() | nil}
  defp git_file_scope!(context, nil), do: {context, nil}

  defp git_file_scope!(context, path) do
    {context, path} = Context.for_path(context, path)
    path = checked_tool_path!(context.project_root, path, :requested)
    {context, Path.relative_to(path, context.project_root)}
  end

  # ── Memory tools ──────────────────────────────────────────────────────────────

  @spec memory_read() :: Spec.t()
  defp memory_read do
    Spec.new!(
      name: "memory_read",
      description: "Read the existing user memory file when explicitly requested.",
      parameter_schema: %{"type" => "object", "properties" => %{}},
      source: {:bundle, :memory_tools},
      category: :memory,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [],
      context_requirements: [],
      build: fn _context ->
        fn _args -> {:ok, MingaAgent.Memory.read() || "No saved memory."} end
      end
    )
  end

  # ── LSP tools ──────────────────────────────────────────────────────────────

  @spec lsp_diagnostics() :: Spec.t()
  defp lsp_diagnostics do
    Spec.new!(
      name: "diagnostics",
      description: """
      Get current LSP diagnostics (errors, warnings, hints) for a file.
      Returns compiler-verified diagnostics in 1-3 seconds instead of
      running `mix compile` (5-30 seconds). The file must be open in
      the editor for LSP features to work.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Path to the file, relative to the project root"
          }
        },
        "required" => ["path"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:lsp_read],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: false},
      build: fn context ->
        root = context.project_root

        fn args ->
          path = resolve_and_validate_path!(root, args["path"])
          LspDiagnostics.execute(path, root: root) |> retained_process_result(context)
        end
      end
    )
  end

  @spec lsp_definition() :: Spec.t()
  defp lsp_definition do
    Spec.new!(
      name: "definition",
      description: """
      Find where a symbol is defined. Returns the file path, line, and
      context. Uses LSP for compiler-verified semantic resolution (handles
      macros, re-exports, dynamic dispatch). Line and column are 0-indexed.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "File containing the symbol reference"
          },
          "line" => %{
            "type" => "integer",
            "description" => "Line number (0-indexed)"
          },
          "column" => %{
            "type" => "integer",
            "description" => "Column number (0-indexed)"
          }
        },
        "required" => ["path", "line", "column"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:lsp_read],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: false},
      build: fn context ->
        root = context.project_root

        fn args ->
          path = resolve_and_validate_path!(root, args["path"])

          LspDefinition.execute(path, args["line"], args["column"], root: root)
          |> retained_process_result(context)
        end
      end
    )
  end

  @spec lsp_references() :: Spec.t()
  defp lsp_references do
    Spec.new!(
      name: "references",
      description: """
      Find all usages of a symbol across the project. Returns file paths,
      line numbers, and context for each reference. Uses LSP for semantic
      search (finds references through aliases, imports, re-exports).
      Line and column are 0-indexed.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "File containing the symbol"
          },
          "line" => %{
            "type" => "integer",
            "description" => "Line number (0-indexed)"
          },
          "column" => %{
            "type" => "integer",
            "description" => "Column number (0-indexed)"
          }
        },
        "required" => ["path", "line", "column"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:lsp_read],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: false},
      build: fn context ->
        root = context.project_root

        fn args ->
          path = resolve_and_validate_path!(root, args["path"])

          LspReferences.execute(path, args["line"], args["column"], root: root)
          |> retained_process_result(context)
        end
      end
    )
  end

  @spec lsp_hover() :: Spec.t()
  defp lsp_hover do
    Spec.new!(
      name: "hover",
      description: """
      Get type signature and documentation for a symbol. Returns the same
      hover information a human developer sees: type signatures, @doc content,
      parameter descriptions. Line and column are 0-indexed.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "File containing the symbol"
          },
          "line" => %{
            "type" => "integer",
            "description" => "Line number (0-indexed)"
          },
          "column" => %{
            "type" => "integer",
            "description" => "Column number (0-indexed)"
          }
        },
        "required" => ["path", "line", "column"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:lsp_read],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: false},
      build: fn context ->
        root = context.project_root

        fn args ->
          path = resolve_and_validate_path!(root, args["path"])

          LspHover.execute(path, args["line"], args["column"])
          |> retained_process_result(context)
        end
      end
    )
  end

  @spec lsp_document_symbols() :: Spec.t()
  defp lsp_document_symbols do
    Spec.new!(
      name: "document_symbols",
      description: """
      List all symbols (functions, types, modules) defined in a file.
      Returns a hierarchical outline with symbol kind, name, and line number.
      Faster than reading the entire file to understand module structure.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Path to the file, relative to the project root"
          }
        },
        "required" => ["path"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:lsp_read],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: false},
      build: fn context ->
        root = context.project_root

        fn args ->
          path = resolve_and_validate_path!(root, args["path"])
          LspDocumentSymbols.execute(path, root: root) |> retained_process_result(context)
        end
      end
    )
  end

  @spec lsp_workspace_symbols() :: Spec.t()
  defp lsp_workspace_symbols do
    Spec.new!(
      name: "workspace_symbols",
      description: """
      Search for symbols (modules, functions, types) across the entire project.
      Faster and more precise than grep for "where is module X defined?".
      Results are limited to 50 to avoid context overflow.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" => "Symbol name to search for (fuzzy matching)"
          }
        },
        "required" => ["query"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [:lsp_read],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: false},
      build: fn context ->
        root = context.project_root

        fn args ->
          args["query"]
          |> LspWorkspaceSymbols.execute(root: root)
          |> retained_process_result(context)
        end
      end
    )
  end

  @spec lsp_rename() :: Spec.t()
  defp lsp_rename do
    Spec.new!(
      name: "rename",
      description: """
      Rename a symbol across the entire project using LSP semantic rename.
      Safer than find-and-replace: knows every location that needs to change
      (including aliases, imports, re-exports) and nothing else. Destructive:
      requires approval. Line and column are 0-indexed.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "File containing the symbol to rename"
          },
          "line" => %{
            "type" => "integer",
            "description" => "Line number (0-indexed)"
          },
          "column" => %{
            "type" => "integer",
            "description" => "Column number (0-indexed)"
          },
          "new_name" => %{
            "type" => "string",
            "description" => "The new name for the symbol"
          }
        },
        "required" => ["path", "line", "column", "new_name"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :ask,
      capabilities: [:lsp_mutate],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: true},
      build: fn context ->
        root = context.project_root

        fn args ->
          path = resolve_and_validate_path!(root, args["path"])
          LspRename.execute(context, path, args["line"], args["column"], args["new_name"])
        end
      end
    )
  end

  @spec lsp_code_actions() :: Spec.t()
  defp lsp_code_actions do
    Spec.new!(
      name: "code_actions",
      description: """
      List or apply LSP code actions (quickfixes, refactorings, source actions)
      at a position. Without `apply`, lists available actions. With `apply` set
      to an action number or title, applies that action. Listing is read-only;
      applying is destructive (requires approval). Line is 0-indexed.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "File path"
          },
          "line" => %{
            "type" => "integer",
            "description" => "Line number (0-indexed)"
          },
          "column" => %{
            "type" => "integer",
            "description" => "Column number (0-indexed, default: 0)"
          },
          "apply" => %{
            "type" => ["string", "integer"],
            "description" =>
              "Action to apply: title string or 1-indexed number. Omit to list actions."
          }
        },
        "required" => ["path", "line"]
      },
      source: {:bundle, :lsp_tools},
      category: :lsp,
      approval_level: :ask,
      capabilities: [:lsp_read, :lsp_mutate],
      context_requirements: [:tool_context],
      metadata: %{pack: :lsp_tools, destructive: :conditional},
      build: fn context ->
        root = context.project_root

        fn args ->
          path = resolve_and_validate_path!(root, args["path"])
          opts = []
          opts = if args["column"], do: [{:col, args["column"]} | opts], else: opts
          opts = if args["apply"], do: [{:apply, args["apply"]} | opts], else: opts
          result = LspCodeActions.execute(context, path, args["line"], opts)
          if args["apply"], do: result, else: retained_process_result(result, context)
        end
      end
    )
  end

  # ── Introspection tools ─────────────────────────────────────────────────────

  @spec describe_runtime() :: Spec.t()
  defp describe_runtime do
    Spec.new!(
      name: "describe_runtime",
      description: """
      Describe the Minga runtime's capabilities: version, available tool
      categories, active session count, and enabled features. Use this
      to understand what the runtime can do before making requests.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{}
      },
      source: {:bundle, :introspection_tools},
      category: :agent,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [],
      context_requirements: [],
      build: fn _context ->
        &MingaAgent.Tools.Introspection.describe_runtime/1
      end
    )
  end

  @spec describe_tools() :: Spec.t()
  defp describe_tools do
    Spec.new!(
      name: "describe_tools",
      description: """
      List all available tools with their names, categories, and
      descriptions. Use this to discover what tools you can call.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{}
      },
      source: {:bundle, :introspection_tools},
      category: :agent,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [],
      context_requirements: [],
      build: fn _context ->
        &MingaAgent.Tools.Introspection.describe_tools/1
      end
    )
  end

  # ── Shell execution ───────────────────────────────────────────────────────

  @spec normalize_shell_timeout(term()) :: pos_integer()
  defp normalize_shell_timeout(value) when is_integer(value), do: value |> max(1) |> min(3_600)
  defp normalize_shell_timeout(_value), do: 300

  # ── Diagnostic feedback ──────────────────────────────────────────────────────

  @spec maybe_append_diagnostics(String.t(), String.t()) :: String.t()
  defp maybe_append_diagnostics(path, base_message) do
    if diagnostic_feedback_enabled?() do
      result = DiagnosticFeedback.await(path)
      DiagnosticFeedback.append_to_result(base_message, result)
    else
      base_message
    end
  end

  @spec diagnostic_feedback_enabled?() :: boolean()
  defp diagnostic_feedback_enabled? do
    Config.get(:agent_diagnostic_feedback)
  rescue
    _ -> true
  end

  # ── ProjectView routing helpers ────────────────────────────────────────────

  @spec retained_process_result(
          {:ok, String.t() | Output.t()} | {:error, term()},
          Context.t()
        ) :: {:ok, Output.t()} | {:error, Output.t() | term()}
  defp retained_process_result({:ok, %Output{}} = result, _context), do: result
  defp retained_process_result({:error, %Output{}} = result, _context), do: result

  defp retained_process_result(
         {:error, {:incomplete, reason, bytes}},
         %Context{} = context
       )
       when is_atom(reason) and is_binary(bytes) do
    OutputCapture.bytes(context.artifact_store, context.capture_key, bytes,
      capture_status: {:incomplete, reason}
    )
  end

  defp retained_process_result({:ok, message}, %Context{} = context) when is_binary(message) do
    {captured, capture_status} = legacy_capture(message)

    OutputCapture.bytes(context.artifact_store, context.capture_key, captured,
      capture_status: capture_status
    )
  end

  defp retained_process_result({:error, _reason} = error, _context), do: error

  @spec legacy_capture(String.t()) :: {String.t(), Output.capture_status()}
  defp legacy_capture(message) do
    if String.contains?(message, ["[truncated", "... (truncated", "[stream truncated"]) do
      captured =
        Regex.replace(
          ~r/\n+(?:\[truncated[^\]]*\]|\.\.\. \(truncated[^)]*\))\z/,
          message,
          ""
        )

      {captured, {:incomplete, :capture_byte_limit}}
    else
      {message, :complete}
    end
  end

  # ── Path safety ─────────────────────────────────────────────────────────────

  @doc """
  Resolves a relative path against the project root and validates that the
  resolved path does not escape the root directory.

  Raises `ArgumentError` if the path escapes the project root.
  """
  @spec resolve_and_validate_path!(String.t(), String.t()) :: String.t()
  def resolve_and_validate_path!(root, relative_path),
    do: checked_tool_path!(root, relative_path, :canonical)

  @spec checked_tool_path!(String.t(), String.t(), :requested | :canonical | :both) ::
          String.t() | {String.t(), String.t()}
  defp checked_tool_path!(root, relative_path, form) do
    normalized_root = Path.expand(root)
    resolved = Path.expand(relative_path, normalized_root)

    validate_inside_root!(resolved, normalized_root, relative_path)

    canonical_root = canonical_root!(normalized_root, relative_path)

    canonical_resolved =
      resolve_inside_root!(
        canonical_root,
        relative_parts(resolved, normalized_root),
        relative_path
      )

    validate_inside_root!(canonical_resolved, canonical_root, relative_path)

    case form do
      :requested -> resolved
      :canonical -> canonical_resolved
      :both -> {resolved, canonical_resolved}
    end
  end

  @spec canonical_root!(String.t(), String.t()) :: String.t()
  defp canonical_root!(root, original_path) do
    root
    |> Path.expand()
    |> absolute_parts()
    |> resolve_existing_parts!(filesystem_anchor(root), original_path, %{}, 0)
  end

  @spec absolute_parts(String.t()) :: [String.t()]
  defp absolute_parts(path) do
    case Path.split(path) do
      ["/" | parts] -> parts
      parts -> parts
    end
  end

  @spec filesystem_anchor(String.t()) :: String.t()
  defp filesystem_anchor(path) do
    case Path.split(Path.expand(path)) do
      ["/" | _parts] -> "/"
      [anchor | _parts] -> anchor
      [] -> "/"
    end
  end

  @spec resolve_existing_parts!(
          [String.t()],
          String.t(),
          String.t(),
          %{String.t() => true},
          non_neg_integer()
        ) :: String.t()
  defp resolve_existing_parts!([], current, _original_path, _seen_links, _depth), do: current

  defp resolve_existing_parts!(_parts, _current, original_path, _seen_links, depth)
       when depth >= @max_symlink_depth do
    raise ArgumentError, "too many symlinks while resolving #{original_path}"
  end

  defp resolve_existing_parts!([part | rest], current, original_path, seen_links, depth) do
    next = Path.join(current, part)

    case File.lstat(next) do
      {:ok, %File.Stat{type: :symlink}} ->
        canonical_link = Path.expand(next)
        ensure_new_symlink!(canonical_link, seen_links, original_path)
        seen_links = Map.put(seen_links, canonical_link, true)
        target = read_link_target!(next, current)

        target =
          resolve_existing_parts!(
            absolute_parts(target),
            filesystem_anchor(target),
            original_path,
            seen_links,
            depth + 1
          )

        resolve_existing_parts!(rest, target, original_path, seen_links, depth + 1)

      {:ok, _stat} ->
        resolve_existing_parts!(rest, next, original_path, seen_links, depth)

      {:error, reason} ->
        raise ArgumentError,
              "cannot resolve project root for #{original_path}: #{inspect(reason)}"
    end
  end

  @spec resolve_inside_root!(String.t(), [String.t()], String.t()) :: String.t()
  defp resolve_inside_root!(canonical_root, parts, original_path) do
    resolve_parts!(parts, canonical_root, canonical_root, original_path, %{}, 0)
  end

  @spec relative_parts(String.t(), String.t()) :: [String.t()]
  defp relative_parts(path, root) do
    case Path.relative_to(path, root) do
      "." -> []
      relative -> Path.split(relative)
    end
  end

  @spec resolve_parts!(
          [String.t()],
          String.t(),
          String.t(),
          String.t(),
          %{String.t() => true},
          non_neg_integer()
        ) :: String.t()
  defp resolve_parts!([], _root, current, _original_path, _seen_links, _depth), do: current

  defp resolve_parts!([part | rest], root, current, original_path, seen_links, depth) do
    next = Path.join(current, part)
    validate_inside_root!(next, root, original_path)

    case File.lstat(next) do
      {:ok, %File.Stat{type: :symlink}} ->
        {target, seen_links} =
          resolve_symlink_target!(next, current, root, original_path, seen_links, depth)

        resolve_parts!(rest, root, target, original_path, seen_links, depth + 1)

      {:ok, _stat} ->
        resolve_parts!(rest, root, next, original_path, seen_links, depth)

      {:error, _reason} ->
        resolve_missing_parts!(rest, root, next, original_path)
    end
  end

  @spec resolve_missing_parts!([String.t()], String.t(), String.t(), String.t()) :: String.t()
  defp resolve_missing_parts!([], _root, current, _original_path), do: current

  defp resolve_missing_parts!([part | rest], root, current, original_path) do
    next = Path.join(current, part)
    validate_inside_root!(next, root, original_path)
    resolve_missing_parts!(rest, root, next, original_path)
  end

  @spec resolve_symlink_target!(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          %{String.t() => true},
          non_neg_integer()
        ) :: {String.t(), %{String.t() => true}}
  defp resolve_symlink_target!(_link_path, _parent, _root, original_path, _seen_links, depth)
       when depth >= @max_symlink_depth do
    raise ArgumentError, "too many symlinks while resolving #{original_path}"
  end

  defp resolve_symlink_target!(link_path, parent, root, original_path, seen_links, depth) do
    canonical_link = Path.expand(link_path)
    ensure_new_symlink!(canonical_link, seen_links, original_path)
    seen_links = Map.put(seen_links, canonical_link, true)

    target = read_link_target!(link_path, parent)
    validate_inside_root!(target, root, original_path)

    target_parts = relative_parts(target, root)
    target = resolve_parts!(target_parts, root, root, original_path, seen_links, depth + 1)
    validate_inside_root!(target, root, original_path)

    {target, seen_links}
  end

  @spec ensure_new_symlink!(String.t(), %{String.t() => true}, String.t()) :: :ok
  defp ensure_new_symlink!(link_path, seen_links, original_path) do
    if Map.has_key?(seen_links, link_path) do
      raise ArgumentError, "symlink loop while resolving #{original_path}"
    end

    :ok
  end

  @spec read_link_target!(String.t(), String.t()) :: String.t()
  defp read_link_target!(path, parent) do
    case File.read_link(path) do
      {:ok, target} ->
        Path.expand(target, parent)

      {:error, reason} ->
        raise ArgumentError, "cannot resolve symlink #{path}: #{inspect(reason)}"
    end
  end

  @spec validate_inside_root!(String.t(), String.t(), String.t()) :: :ok
  defp validate_inside_root!(_path, "/", _original_path), do: :ok

  defp validate_inside_root!(path, root, original_path) do
    expanded_path = Path.expand(path)
    expanded_root = Path.expand(root)

    unless String.starts_with?(expanded_path, expanded_root <> "/") or
             expanded_path == expanded_root do
      raise ArgumentError,
            "path escapes project root (#{scoped_workspace_label(expanded_root)}): #{original_path}"
    end

    :ok
  end

  @spec scoped_workspace_label(String.t()) :: String.t()
  defp scoped_workspace_label(expanded_root) do
    display_root = Minga.UserPaths.collapse_home(expanded_root)

    if MingaAgent.WorkingFolder.scratch_path?(expanded_root) do
      "scratch workspace #{display_root}"
    else
      display_root
    end
  end
end
