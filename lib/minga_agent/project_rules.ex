defmodule MingaAgent.ProjectRules do
  @moduledoc """
  The one owner of a project's saved shell trust rules, the ones granted with **Always for this project**.

  Following Claude Code's `.claude/settings.local.json`, the rules live in a project-local file that is meant to stay out of version control: `.minga/permissions.local.toml`. When Minga creates it inside a Git repository it adds the file to the repository's `info/exclude`, which no commit carries, as Claude Code configures Git to ignore its local settings file.

  Following Codex, which loads a project's rules only when the project is trusted, the file is read and written only when `Minga.Project.Trust.config_root/2` accepts the project's configuration, the same gate `.minga.exs` and `.minga/mcp.json` pass, and the file and its folder must be the user's own (`Minga.Project.Trust.read_config_file/3`). A rule that does not parse is skipped, never widened.

  Commands inside the sandbox cannot write this file: `.minga/` is one of the sandbox's protected paths, so a command cannot grant itself trust.

  Session code reads rules with `load/2` and saves a granted rule with `add/3`; `/trust` lists and removes them. Nothing else writes the file.
  """

  alias MingaAgent.ShellRules.Rule
  alias Minga.Project.Consent
  alias Minga.Project.Trust

  @folder ".minga"
  @file_name "permissions.local.toml"
  @header """
  # Shell commands Minga's agent may run in this project without asking, with the access named here.
  # Minga writes this file when you choose "Always for this project" on an approval card.
  # It is personal: keep it out of version control. Remove a rule with /trust revoke or by deleting it here.
  """

  @typedoc "Why the project's rules cannot be used."
  @type refusal ::
          Trust.code_refusal() | :untrusted | {:invalid, String.t()} | {:write_failed, term()}

  @typedoc "Options a test uses: `:user_id`, `:trusted?`, `:store_path`, `:consent_store`, and `Minga.Project.Trust` options."
  @type option ::
          Trust.option()
          | {:trusted?, boolean()}
          | {:store_path, String.t()}
          | {:consent_store, String.t()}

  @doc "The rules file's path inside `root`."
  @spec path(String.t()) :: String.t()
  def path(root) when is_binary(root), do: Path.join([root, @folder, @file_name])

  @doc """
  True when rules may be saved for `root`: its configuration passes `Minga.Project.Trust` and explicit project consent (or `:empty`). A card offers **Always for this project** only then, because a rule saved in an untrusted project would never load.
  """
  @spec savable?(String.t() | nil, [option()]) :: boolean()
  def savable?(root, opts \\ [])
  def savable?(nil, _opts), do: false

  def savable?(root, opts) when is_binary(root) do
    match?({:ok, _canonical}, Trust.config_root(root, opts)) and project_trusted?(root, opts)
  end

  @doc """
  The project's saved rules. A project that is untrusted, whose configuration is refused, or that has no rules file, has none. A refused or unreadable file is an error so the caller can say why its rules were not loaded.
  """
  @spec load(String.t() | nil, [option()]) :: {:ok, [Rule.t()]} | {:error, refusal()}
  def load(root, opts \\ [])
  def load(nil, _opts), do: {:ok, []}

  def load(root, opts) when is_binary(root) do
    opts = Keyword.put_new_lazy(opts, :user_id, &Trust.current_user_id/0)

    if project_trusted?(root, opts) do
      case Trust.config_root(root, opts) do
        {:ok, canonical} -> read_rules(canonical, opts)
        {:error, _refused} -> {:ok, []}
      end
    else
      {:ok, []}
    end
  end

  @doc """
  Saves `rules` for `root`, keeping the rules already there. Returns the rules now saved.
  """
  @spec add(String.t(), [Rule.t()], [option()]) :: {:ok, [Rule.t()]} | {:error, refusal()}
  def add(root, rules, opts \\ []) when is_binary(root) and is_list(rules) do
    update(root, opts, fn saved -> Enum.uniq(saved ++ rules) end)
  end

  @doc "Removes `rule` from the rules saved for `root`. Returns the rules left."
  @spec remove(String.t(), Rule.t(), [option()]) :: {:ok, [Rule.t()]} | {:error, refusal()}
  def remove(root, %Rule{} = rule, opts \\ []) when is_binary(root) do
    update(root, opts, fn saved -> List.delete(saved, rule) end)
  end

  @doc "Removes every rule saved for `root`."
  @spec clear(String.t(), [option()]) :: {:ok, []} | {:error, refusal()}
  def clear(root, opts \\ []) when is_binary(root) do
    update(root, opts, fn _saved -> [] end)
  end

  @doc "The rules file's text for `rules`. The inverse of what `load/2` parses."
  @spec encode([Rule.t()]) :: String.t()
  def encode(rules) when is_list(rules) do
    body = Enum.map_join(rules, "\n", &encode_rule/1)
    if body == "", do: @header, else: @header <> "\n" <> body
  end

  @doc "Parses the rules file's text. Entries that are not well-formed rules are skipped."
  @spec decode(String.t()) :: {:ok, [Rule.t()]} | {:error, {:invalid, String.t()}}
  def decode(text) when is_binary(text) do
    case Toml.decode(text) do
      {:ok, %{"shell" => entries}} when is_list(entries) ->
        {:ok, Enum.flat_map(entries, &decode_entry/1)}

      {:ok, _no_rules} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:invalid, inspect(reason)}}
    end
  end

  @spec decode_entry(term()) :: [Rule.t()]
  defp decode_entry(entry) when is_map(entry) do
    case Rule.from_map(entry) do
      {:ok, rule} -> [rule]
      :error -> []
    end
  end

  defp decode_entry(_entry), do: []

  @spec update(String.t(), [option()], ([Rule.t()] -> [Rule.t()])) ::
          {:ok, [Rule.t()]} | {:error, refusal()}
  defp update(root, opts, change) do
    opts = Keyword.put_new_lazy(opts, :user_id, &Trust.current_user_id/0)

    with {:ok, canonical} <- Trust.config_root(root, opts),
         :ok <- check_project_trusted(canonical, opts),
         was_empty? <- consent_empty?(canonical, opts),
         {:ok, saved} <- read_rules(canonical, opts),
         :ok <- ensure_folder(canonical, opts),
         {:ok, written} <- write(canonical, change.(saved)),
         :ok <- sync_consent_after_write(canonical, written, was_empty?, opts) do
      {:ok, written}
    end
  end

  @spec check_project_trusted(String.t(), [option()]) :: :ok | {:error, :untrusted}
  defp check_project_trusted(root, opts) do
    if project_trusted?(root, opts), do: :ok, else: {:error, :untrusted}
  end

  @spec project_trusted?(String.t(), [option()]) :: boolean()
  defp project_trusted?(root, opts) do
    case Keyword.fetch(opts, :trusted?) do
      {:ok, trusted?} when is_boolean(trusted?) -> trusted?
      :error -> match?({:ok, _status, _inspection}, Consent.check(root, consent_opts(opts)))
    end
  end

  @spec consent_empty?(String.t(), [option()]) :: boolean()
  defp consent_empty?(canonical, opts) do
    if Keyword.has_key?(opts, :trusted?) do
      false
    else
      match?({:ok, :empty, _}, Consent.check(canonical, consent_opts(opts)))
    end
  end

  @spec sync_consent_after_write(String.t(), [Rule.t()], boolean(), [option()]) ::
          :ok | {:error, {:write_failed, term()}}
  defp sync_consent_after_write(canonical, rules, was_empty?, opts) do
    if Keyword.has_key?(opts, :trusted?) do
      :ok
    else
      persist_consent_after_write(canonical, rules, was_empty?, consent_opts(opts))
    end
  end

  @spec persist_consent_after_write(String.t(), [Rule.t()], boolean(), [Consent.option()]) ::
          :ok | {:error, {:write_failed, term()}}
  defp persist_consent_after_write(canonical, rules, true, c_opts) when rules != [] do
    case Consent.trust!(canonical, Keyword.put(c_opts, :broadcast?, false)) do
      {:ok, _canon, _digest} -> :ok
      {:error, reason} -> {:error, {:write_failed, reason}}
    end
  end

  defp persist_consent_after_write(canonical, _rules, _was_empty?, c_opts) do
    case Consent.refresh_if_trusted(canonical, c_opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {:write_failed, reason}}
    end
  end

  @spec consent_opts([option()]) :: [Consent.option()]
  defp consent_opts(opts) do
    opts =
      case Keyword.fetch(opts, :consent_store) do
        {:ok, path} when is_binary(path) -> Keyword.put_new(opts, :store_path, path)
        _other -> opts
      end

    Keyword.drop(opts, [:trusted?, :consent_store])
  end

  @spec read_rules(String.t(), [option()]) :: {:ok, [Rule.t()]} | {:error, refusal()}
  defp read_rules(canonical, opts) do
    folder = Path.join(canonical, @folder)
    file = Path.join(folder, @file_name)
    user_id = Keyword.get(opts, :user_id)

    if File.exists?(file) do
      with {:ok, folder} <- Trust.config_folder(folder, user_id, opts),
           {:ok, content, _path} <-
             Trust.read_config_file(Path.join(folder, @file_name), user_id, opts) do
        decode(content)
      end
    else
      {:ok, []}
    end
  end

  # The folder is created private to the user, then held to the same rule a folder configuration is read from.
  @spec ensure_folder(String.t(), [option()]) :: :ok | {:error, refusal()}
  defp ensure_folder(canonical, opts) do
    folder = Path.join(canonical, @folder)

    with :ok <- make_folder(folder),
         {:ok, _folder} <- Trust.config_folder(folder, Keyword.get(opts, :user_id), opts) do
      :ok
    end
  end

  @spec make_folder(String.t()) :: :ok | {:error, refusal()}
  defp make_folder(folder) do
    if File.dir?(folder) do
      :ok
    else
      with :ok <- File.mkdir(folder), :ok <- File.chmod(folder, 0o700) do
        :ok
      else
        {:error, reason} -> {:error, {:write_failed, reason}}
      end
    end
  end

  # Written beside the file and renamed over it, so a reader never sees half a file.
  @spec write(String.t(), [Rule.t()]) :: {:ok, [Rule.t()]} | {:error, refusal()}
  defp write(canonical, rules) do
    file = path(canonical)
    created? = not File.exists?(file)
    temp = file <> ".#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.write(temp, encode(rules), [:exclusive]),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.rename(temp, file) do
      if created?, do: exclude_from_git(canonical)
      {:ok, rules}
    else
      {:error, reason} ->
        _ = File.rm(temp)
        {:error, {:write_failed, reason}}
    end
  end

  # Claude Code configures Git to ignore its local settings when it creates them.
  # `info/exclude` keeps the file out of commits without changing any tracked file.
  @spec exclude_from_git(String.t()) :: :ok
  defp exclude_from_git(canonical) do
    with {out, 0} <-
           System.cmd("git", ["-C", canonical, "rev-parse", "--git-path", "info/exclude"],
             stderr_to_stdout: true
           ),
         exclude = Path.expand(String.trim(out), canonical),
         entry = "/" <> Path.join(@folder, @file_name),
         false <- excluded?(exclude, entry) do
      File.mkdir_p(Path.dirname(exclude))
      File.write(exclude, ensure_newline(exclude) <> entry <> "\n", [:append])
      :ok
    else
      _not_a_repository_or_already_excluded -> :ok
    end
  rescue
    _no_git -> :ok
  end

  @spec excluded?(String.t(), String.t()) :: boolean()
  defp excluded?(exclude, entry) do
    case File.read(exclude) do
      {:ok, text} -> entry in String.split(text, ["\r\n", "\n"])
      {:error, _reason} -> false
    end
  end

  @spec ensure_newline(String.t()) :: String.t()
  defp ensure_newline(exclude) do
    case File.read(exclude) do
      {:ok, ""} -> ""
      {:ok, text} -> if String.ends_with?(text, "\n"), do: "", else: "\n"
      {:error, _reason} -> ""
    end
  end

  @spec encode_rule(Rule.t()) :: String.t()
  defp encode_rule(%Rule{} = rule) do
    map = Rule.to_map(rule)

    """
    [[shell]]
    prefix = #{toml_list(map["prefix"])}
    network = #{map["network"]}
    write_paths = #{toml_list(map["write_paths"])}
    unconfined = #{map["unconfined"]}
    """
  end

  # A JSON string is a valid TOML basic string: both escape quotes, backslashes and control characters the same way.
  @spec toml_list([String.t()]) :: String.t()
  defp toml_list(strings), do: "[" <> Enum.map_join(strings, ", ", &JSON.encode!/1) <> "]"
end
