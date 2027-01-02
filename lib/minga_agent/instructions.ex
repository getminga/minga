defmodule MingaAgent.Instructions do
  @moduledoc """
  Multi-level AGENTS.md discovery and assembly.

  Discovers instruction files from multiple locations and layers them
  into the system prompt. Files are checked in order, and all found
  files are included with section headers showing their source path.

  ## Discovery order

  1. **Global**: `~/.config/minga/AGENTS.md` (user-wide defaults)
  2. **Project root**: `AGENTS.md` at the project root
  3. **Project config**: `.minga/AGENTS.md` at the project root
  4. **Directory-scoped**: `AGENTS.md` files in parent directories between
     the current file's directory and the project root (for monorepo subdirectory rules)

  Global instructions come first, project instructions next, directory-scoped
  instructions last (most specific wins when instructions conflict).
  """

  alias MingaAgent.Instruction
  alias Minga.Core.Plural
  alias Minga.Project.Consent
  alias Minga.Project.Root
  alias Minga.Project.Sources
  alias Minga.Project.Trust
  alias Minga.UserPaths

  @typedoc "A discovered instruction file."
  @type instruction :: Instruction.t()

  @typedoc "Options controlling project trust checks during discovery."
  @type option ::
          {:trusted?, boolean()}
          | {:store_path, String.t()}
          | {:consent_store, String.t()}
          | Consent.option()

  @doc """
  Discovers all instruction files and returns them as an ordered list.

  `project_root` is the project root directory. `current_file` is the
  path of the file the user is currently editing (optional, used for
  directory-scoped discovery in monorepos). Project and directory-scoped
  instructions are only loaded when `project_root` is trusted via `Minga.Project.Consent`.
  """
  @spec discover(String.t() | nil, String.t() | nil, [option()]) :: [instruction()]
  def discover(project_root, current_file \\ nil, opts \\ [])
  def discover(nil, _current_file, _opts), do: global_instructions()

  def discover(project_root, current_file, opts) when is_binary(project_root) do
    if project_trusted?(project_root, opts) do
      global_instructions() ++
        project_instructions(project_root, opts) ++
        directory_instructions(project_root, current_file, opts)
    else
      global_instructions()
    end
  end

  @doc """
  Assembles discovered instructions into a single string with section headers.

  Returns nil if no instruction files were found.
  """
  @spec assemble(String.t() | nil, String.t() | nil, [option()]) :: String.t() | nil
  def assemble(project_root, current_file \\ nil, opts \\ []) do
    instructions = discover(project_root, current_file, opts)

    case instructions do
      [] ->
        nil

      found ->
        Enum.map_join(found, "\n\n", fn %Instruction{label: label, content: content} ->
          "## #{label}\n\n#{String.trim(content)}"
        end)
    end
  end

  @doc """
  Returns a summary of discovered instruction files (paths and sizes).

  Useful for the `/instructions` slash command.
  """
  @spec summary(String.t() | nil, String.t() | nil, [option()]) :: String.t()
  def summary(project_root, current_file \\ nil, opts \\ [])

  def summary(nil, current_file, opts) do
    case discover(nil, current_file, opts) do
      [] -> "No instruction files found.\n\nSearched:\n  ~/.config/minga/AGENTS.md"
      found -> instruction_summary(found)
    end
  end

  def summary(project_root, current_file, opts) when is_binary(project_root) do
    trusted? = project_trusted?(project_root, opts)
    instructions = discover(project_root, current_file, Keyword.put(opts, :trusted?, trusted?))

    base =
      case instructions do
        [] ->
          "No instruction files found.\n\nSearched:\n" <>
            "  ~/.config/minga/AGENTS.md\n" <>
            "  #{project_root}/AGENTS.md\n" <>
            "  #{project_root}/.minga/AGENTS.md"

        found ->
          instruction_summary(found)
      end

    if trusted? do
      base
    else
      folder = UserPaths.collapse_home(project_root)

      base <>
        "\n\nProject instructions in #{folder} are skipped until you trust this project (:trust)."
    end
  end

  @spec project_trusted?(String.t(), [option()]) :: boolean()
  defp project_trusted?(project_root, opts),
    do: Consent.trusted_from_opts?(project_root, opts)

  @spec instruction_summary([instruction()]) :: String.t()
  defp instruction_summary(found) do
    header =
      "Loaded #{Plural.count(Enum.count(found), "instruction file", "instruction files")}:\n"

    lines =
      Enum.map_join(found, "\n", fn %Instruction{label: label, path: path, content: content} ->
        size = String.length(content)
        "  ✓ #{label} (#{path}, #{Plural.count(size, "char", "chars")})"
      end)

    header <> lines
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec global_instructions() :: [instruction()]
  defp global_instructions do
    config_dir = System.get_env("XDG_CONFIG_HOME") || Path.join(System.user_home!(), ".config")
    path = Path.join([config_dir, "minga", "AGENTS.md"])
    read_global_instruction("Global Instructions", path)
  end

  @spec project_instructions(String.t(), [option()]) :: [instruction()]
  defp project_instructions(project_root, opts) do
    canon_root = canonical_or_expanded(project_root)
    root_path = Path.join(canon_root, "AGENTS.md")
    config_path = Path.join([canon_root, ".minga", "AGENTS.md"])
    user_id = Keyword.get_lazy(opts, :user_id, &Trust.current_user_id/0)
    trust_opts = trust_opts(opts)

    read_project_instruction("Project Instructions", root_path, user_id, trust_opts) ++
      read_project_instruction("Project Config Instructions", config_path, user_id, trust_opts)
  end

  @spec directory_instructions(String.t(), String.t() | nil, [option()]) :: [instruction()]
  defp directory_instructions(_project_root, nil, _opts), do: []

  defp directory_instructions(project_root, current_file, opts) do
    canon_root = canonical_or_expanded(project_root)
    abs_dir = current_file |> Path.dirname() |> Path.expand()
    user_id = Keyword.get_lazy(opts, :user_id, &Trust.current_user_id/0)
    trust_opts = trust_opts(opts)

    walk_up(abs_dir, canon_root, user_id, trust_opts)
  end

  # Walks up from `dir` toward `root`, collecting AGENTS.md files at each level.
  # Skips the root itself (already handled by project_instructions) and rejects
  # sibling prefix collisions, skipped dirs, CACHEDIR.TAG dirs, and symlinked dirs.
  @spec walk_up(String.t(), String.t(), Trust.user_id() | nil, [Trust.option()]) :: [
          instruction()
        ]
  defp walk_up(dir, root, _user_id, _trust_opts) when dir == root, do: []

  defp walk_up(dir, root, user_id, trust_opts) do
    if Sources.instruction_dir_allowed?(root, dir) do
      parent = Path.dirname(dir)
      parent_results = walk_up(parent, root, user_id, trust_opts)

      path = Path.join(dir, "AGENTS.md")
      relative = Path.relative_to(path, root)
      label = "Directory Instructions (#{relative})"

      parent_results ++ read_project_instruction(label, path, user_id, trust_opts)
    else
      []
    end
  end

  @spec canonical_or_expanded(String.t()) :: String.t()
  defp canonical_or_expanded(path) do
    case Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(path)
    end
  end

  @spec trust_opts([option()]) :: [Trust.option()]
  defp trust_opts(opts),
    do: Keyword.drop(opts, [:trusted?, :store_path, :consent_store, :broadcast?])

  @spec read_global_instruction(String.t(), String.t()) :: [instruction()]
  defp read_global_instruction(label, path) do
    case File.read(path) do
      {:ok, content} when content != "" ->
        [%Instruction{label: label, path: path, content: content}]

      _ ->
        []
    end
  end

  @spec read_project_instruction(
          String.t(),
          String.t(),
          Trust.user_id() | nil,
          [Trust.option()]
        ) :: [instruction()]
  defp read_project_instruction(label, path, user_id, trust_opts) do
    case Trust.read_config_file(path, user_id, trust_opts) do
      {:ok, content, canon} when content != "" ->
        [%Instruction{label: label, path: canon, content: content}]

      _ ->
        []
    end
  end
end
