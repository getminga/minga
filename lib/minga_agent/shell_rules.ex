defmodule MingaAgent.ShellRules do
  @moduledoc """
  Understands an agent shell command well enough to trust a kind of command, and no further.

  Trust follows Codex's prefix rules and Claude Code's `Bash(prefix:*)` allow rules: a rule names a program and its subcommand, never its arguments, and a command matches only when every part of it is understood and covered. Anything this module cannot account for is `:unclassifiable` instead of a guess, and an unclassifiable command never matches a rule. It only ever gets exact-command trust.

  ## What is understood

  A command is split into stages on `|`, `&&`, `||` and `;`. Words may use single quotes, double quotes and backslash escapes. Everything else makes the command unclassifiable:

    * any `$`, backtick, `>` or `<` anywhere in the command, even inside quotes, so no command or process substitution, variable expansion or redirection (`2>&1` included);
    * backgrounding (a lone `&`), `|&`, subshells and groups (`(`, `)`, `{ ...; }`);
    * an environment assignment before the program (`FOO=1 cmd`), a word starting with an unquoted `~` or `#`, and a line break;
    * a program word or subcommand word that is a glob or starts with `-`;
    * shell keywords (`if`, `for`, `!`), programs that run another program from their arguments (`env`, `sudo`, `xargs`, `eval`, `exec`, `timeout`, `nohup` and the like), and builtins that run a string or change what a later stage runs (`cd`, `export`, `alias`, `trap`, `set` and the like). Programs are compared by their lowercased name without a directory, so `/usr/bin/env` and `ENV` count as `env`;
    * a shell named by a directory other than the system ones (`./bash -c ...`).

  Shell wrappers follow Codex: `bash -c`, `bash -lc` and their `sh` and `zsh` equivalents are split into the commands of their script when the script is itself understood, and matched command by command. When it is not, the whole command is unclassifiable.

  ## Rules

  Each stage's rule is its program plus the subcommand words the program takes (`git status`, `gh pr view`, `mix test`; `rg` and `head` take none). `rules_for/2` derives the rules a card offers; `covered?/3` says whether rules cover a command and the access it requests: every stage must match a rule with the same prefix whose access is no narrower (`MingaAgent.Tools.SandboxPolicy.Access.covers?/2`).

  This module is pure and holds no state.
  """

  alias MingaAgent.ShellRules.Rule
  alias MingaAgent.Tools.SandboxPolicy.Access

  @typedoc "A command's stages, each as the prefix a rule for it names."
  @type analysis :: {:ok, [[String.t(), ...], ...]} | :unclassifiable

  # Programs that take a subcommand, and how many words it spans. A per-subcommand entry overrides the default.
  @subcommands %{
    "git" => {1, %{}},
    "mix" => {1, %{}},
    "gh" => {2, %{}},
    "cargo" => {1, %{}},
    "go" => {1, %{"mod" => 2}},
    "npm" => {1, %{"run" => 2, "run-script" => 2}},
    "docker" => {1, %{"compose" => 2}},
    "kubectl" => {1, %{}}
  }

  # Words that start shell syntax rather than a program.
  @keywords ~w(if then else elif fi for while until do done case esac function select in time coproc ! { } [[ ]])

  # Programs that run another program named in their arguments, so their prefix says nothing about what runs.
  @runners ~w(env sudo doas su runuser xargs eval exec command builtin source . nohup timeout nice ionice stdbuf setsid chroot flock watch strace ltrace script parallel unbuffer busybox noglob nocorrect zmodload)

  # Builtins that run a string, or change what a later stage runs (its directory, environment, functions or options).
  # `printf -v`, `read`, `mapfile`, `let` and `getopts` assign variables such as PATH without `=` or `$`.
  @state_builtins ~w(trap hash enable export alias unalias set unset declare typeset readonly local shopt cd pushd popd printf read mapfile readarray let getopts)

  @unclassifiable_programs MapSet.new(@runners ++ @state_builtins)

  @shells ~w(bash sh zsh)
  @shell_dirs ["", "/bin/", "/usr/bin/", "/usr/local/bin/", "/opt/homebrew/bin/"]
  @script_flags ["-c", "-lc"]
  @max_wrapper_depth 3

  @doc "Splits `command` into its stages' rule prefixes, or says it cannot be understood."
  @spec analyze(String.t()) :: analysis()
  def analyze(command) when is_binary(command), do: analyze(command, 0)

  @doc """
  The rules that would trust this kind of command with `access`, one per distinct stage prefix, in the order they appear. `:unclassifiable` when the command can only get exact-command trust.
  """
  @spec rules_for(String.t(), Access.t()) :: {:ok, [Rule.t(), ...]} | :unclassifiable
  def rules_for(command, %Access{} = access) when is_binary(command) do
    case analyze(command) do
      {:ok, prefixes} -> {:ok, prefixes |> Enum.uniq() |> Enum.map(&Rule.new(&1, access))}
      :unclassifiable -> :unclassifiable
    end
  end

  @doc """
  The rules a card for this command should offer: those for the stages `rules` do not already cover. A command that adds one untrusted stage to trusted ones offers only that stage's rule.
  """
  @spec uncovered_rules(String.t(), Access.t(), [Rule.t()]) ::
          {:ok, [Rule.t()]} | :unclassifiable
  def uncovered_rules(command, %Access{} = access, rules)
      when is_binary(command) and is_list(rules) do
    case rules_for(command, access) do
      {:ok, wanted} -> {:ok, Enum.reject(wanted, &rule_covered?(&1.prefix, access, rules))}
      :unclassifiable -> :unclassifiable
    end
  end

  @doc """
  True when `rules` cover `command` requesting `access`: the command is understood, and every stage has a rule with its exact prefix whose access covers the request.
  """
  @spec covered?(String.t(), Access.t(), [Rule.t()]) :: boolean()
  def covered?(command, %Access{} = access, rules) when is_binary(command) and is_list(rules) do
    case analyze(command) do
      {:ok, prefixes} -> Enum.all?(prefixes, &rule_covered?(&1, access, rules))
      :unclassifiable -> false
    end
  end

  @doc ~S'The rules in words, for a card: "`gh pr view` with network", or several joined with "and".'
  @spec describe([Rule.t(), ...], String.t() | nil) :: String.t()
  def describe([%Rule{access: access} | _] = rules, home \\ nil) do
    names = Enum.map(rules, &("`" <> Enum.join(&1.prefix, " ") <> "`"))

    joined = join_words(names)

    case Access.describe(access, home) do
      "" -> joined
      words -> joined <> " " <> words
    end
  end

  @spec rule_covered?([String.t()], Access.t(), [Rule.t()]) :: boolean()
  defp rule_covered?(prefix, access, rules) do
    Enum.any?(rules, fn %Rule{} = rule ->
      rule.prefix == prefix and Access.covers?(rule.access, access)
    end)
  end

  # ── Analysis ──────────────────────────────────────────────────────────────

  @spec analyze(String.t(), non_neg_integer()) :: analysis()
  defp analyze(_command, depth) when depth > @max_wrapper_depth, do: :unclassifiable

  defp analyze(command, depth) do
    with {:ok, stages} <- tokenize(command),
         {:ok, prefixes} <- stage_prefixes(stages, depth) do
      {:ok, prefixes}
    else
      _unclassifiable -> :unclassifiable
    end
  end

  @spec stage_prefixes([[word()]], non_neg_integer()) ::
          {:ok, [[String.t(), ...], ...]} | :unclassifiable
  defp stage_prefixes(stages, depth) do
    Enum.reduce_while(stages, {:ok, []}, fn stage, {:ok, acc} ->
      case stage_prefix(stage, depth) do
        {:ok, prefixes} -> {:cont, {:ok, acc ++ prefixes}}
        :unclassifiable -> {:halt, :unclassifiable}
      end
    end)
  end

  @spec stage_prefix([word()], non_neg_integer()) ::
          {:ok, [[String.t(), ...], ...]} | :unclassifiable
  defp stage_prefix([{program, true} | _rest], _depth) when program != "", do: :unclassifiable

  defp stage_prefix([{program, false} | rest] = words, depth) do
    # Compared by name, lowercased: `/usr/bin/env`, `ENV` and `Bash` run the same program on a case-insensitive
    # filesystem such as macOS's.
    name = program |> Path.basename() |> String.downcase()

    cond do
      program == "" or program in @keywords or MapSet.member?(@unclassifiable_programs, name) ->
        :unclassifiable

      String.contains?(program, "=") ->
        :unclassifiable

      name in @shells ->
        if known_shell?(program), do: wrapper_script(rest, depth), else: :unclassifiable

      true ->
        subcommand_prefix(words)
    end
  end

  defp stage_prefix(_words, _depth), do: :unclassifiable

  # `bash -c 'script'` and `bash -lc 'script'`: the script's own commands are what runs.
  @spec wrapper_script([word()], non_neg_integer()) ::
          {:ok, [[String.t(), ...], ...]} | :unclassifiable
  defp wrapper_script([{flag, false}, {script, _glob?}], depth) when flag in @script_flags,
    do: analyze(script, depth + 1)

  defp wrapper_script(_args, _depth), do: :unclassifiable

  # A shell named by a directory outside the system ones (`./bash`) is some other program, so its script says nothing
  # about what runs.
  @spec known_shell?(String.t()) :: boolean()
  defp known_shell?(program) do
    lower = String.downcase(program)
    not String.contains?(lower, "/") or (Path.dirname(lower) <> "/") in @shell_dirs
  end

  @spec subcommand_prefix([word(), ...]) :: {:ok, [[String.t(), ...], ...]} | :unclassifiable
  defp subcommand_prefix([{program, false} | args]) do
    span = subcommand_span(program, args)
    sub = Enum.take(args, span)

    if Enum.all?(sub, &plain_subcommand?/1),
      do: {:ok, [[program | Enum.map(sub, &elem(&1, 0))]]},
      else: :unclassifiable
  end

  @spec subcommand_span(String.t(), [word()]) :: non_neg_integer()
  defp subcommand_span(program, args) do
    case Map.fetch(@subcommands, program) do
      {:ok, {default, overrides}} ->
        case args do
          [{first, false} | _rest] -> Map.get(overrides, first, default)
          _other -> default
        end

      :error ->
        0
    end
  end

  # A subcommand word is a plain name: not an option, not a glob, not empty.
  @spec plain_subcommand?(word()) :: boolean()
  defp plain_subcommand?({word, false}), do: word != "" and not String.starts_with?(word, "-")
  defp plain_subcommand?({_word, true}), do: false

  # ── Tokenizer ─────────────────────────────────────────────────────────────

  # A word and whether it holds an unquoted glob or brace character, which makes it a pattern, not a name.
  @typep word :: {String.t(), boolean()}
  @typep token :: {:word, word()} | :separator

  # Expansion, substitution and redirection characters make a command unclassifiable wherever they appear,
  # quoted or not, so no quoting subtlety can smuggle one past a rule.
  @opaque_chars ["$", "`", ">", "<"]

  @spec tokenize(String.t()) :: {:ok, [[word(), ...], ...]} | :unclassifiable
  defp tokenize(command) do
    if String.contains?(command, @opaque_chars), do: :unclassifiable, else: lex_stages(command)
  end

  @spec lex_stages(String.t()) :: {:ok, [[word(), ...], ...]} | :unclassifiable
  defp lex_stages(command) do
    case lex(command, [], nil) do
      {:ok, tokens} -> split_stages(tokens)
      :unclassifiable -> :unclassifiable
    end
  end

  # Every separator sits between two stages: none leading, trailing or doubled.
  @spec split_stages([token()]) :: {:ok, [[word(), ...], ...]} | :unclassifiable
  defp split_stages(tokens), do: split_stages(tokens, [], [])

  @spec split_stages([token()], [word()], [[word(), ...]]) ::
          {:ok, [[word(), ...], ...]} | :unclassifiable
  defp split_stages([], [], _stages), do: :unclassifiable

  defp split_stages([], current, stages),
    do: {:ok, Enum.reverse([Enum.reverse(current) | stages])}

  defp split_stages([:separator | _rest], [], _stages), do: :unclassifiable

  defp split_stages([:separator | rest], current, stages),
    do: split_stages(rest, [], [Enum.reverse(current) | stages])

  defp split_stages([{:word, word} | rest], current, stages),
    do: split_stages(rest, [word | current], stages)

  # `current` is the word being built: nil between words, or {iodata, glob?}.
  @spec lex(binary(), [token()], {iodata(), boolean()} | nil) ::
          {:ok, [token()]} | :unclassifiable
  defp lex(<<>>, acc, current), do: {:ok, Enum.reverse(push(acc, current))}

  defp lex(<<c, rest::binary>>, acc, current) when c in [?\s, ?\t],
    do: lex(rest, push(acc, current), nil)

  defp lex(<<"&&", rest::binary>>, acc, current),
    do: lex(rest, [:separator | push(acc, current)], nil)

  defp lex(<<"||", rest::binary>>, acc, current),
    do: lex(rest, [:separator | push(acc, current)], nil)

  defp lex(<<"|&", _rest::binary>>, _acc, _current), do: :unclassifiable
  defp lex(<<";;", _rest::binary>>, _acc, _current), do: :unclassifiable

  defp lex(<<c, rest::binary>>, acc, current) when c in [?|, ?;],
    do: lex(rest, [:separator | push(acc, current)], nil)

  # Backgrounding, redirection, substitution, expansion, subshells and line breaks.
  defp lex(<<c, _rest::binary>>, _acc, _current)
       when c in [?&, ?>, ?<, ?(, ?), ?`, ?$, ?\n, ?\r],
       do: :unclassifiable

  # A comment or a home-directory expansion can only start a word.
  defp lex(<<c, _rest::binary>>, _acc, nil) when c in [?#, ?~], do: :unclassifiable

  defp lex(<<?', rest::binary>>, acc, current) do
    case :binary.split(rest, "'") do
      [quoted, after_quote] -> lex(after_quote, acc, append(current, quoted, false))
      [_unterminated] -> :unclassifiable
    end
  end

  defp lex(<<?", rest::binary>>, acc, current) do
    case double_quoted(rest, []) do
      {:ok, quoted, after_quote} -> lex(after_quote, acc, append(current, quoted, false))
      :unclassifiable -> :unclassifiable
    end
  end

  defp lex(<<?\\, ?\n, rest::binary>>, acc, current), do: lex(rest, acc, current)
  defp lex(<<?\\>>, _acc, _current), do: :unclassifiable

  defp lex(<<?\\, rest::binary>>, acc, current) do
    {char, after_char} = String.split_at(rest, 1)
    lex(after_char, acc, append(current, char, false))
  end

  defp lex(<<c, rest::binary>>, acc, current) when c in [?*, ??, ?[, ?], ?{, ?}, ?!],
    do: lex(rest, acc, append(current, <<c>>, true))

  defp lex(<<c, rest::binary>>, acc, current), do: lex(rest, acc, append(current, <<c>>, false))

  # Inside double quotes `$` and backticks still expand, so they make the command unclassifiable.
  # A backslash escapes only `$`, backtick, `"`, `\` and a line break; before anything else it is literal.
  @spec double_quoted(binary(), iodata()) :: {:ok, binary(), binary()} | :unclassifiable
  defp double_quoted(<<>>, _acc), do: :unclassifiable
  defp double_quoted(<<?", rest::binary>>, acc), do: {:ok, IO.iodata_to_binary(acc), rest}
  defp double_quoted(<<c, _rest::binary>>, _acc) when c in [?$, ?`], do: :unclassifiable
  defp double_quoted(<<?\\, ?\n, rest::binary>>, acc), do: double_quoted(rest, acc)

  defp double_quoted(<<?\\, c, rest::binary>>, acc) when c in [?$, ?`, ?", ?\\],
    do: double_quoted(rest, [acc, c])

  defp double_quoted(<<c, rest::binary>>, acc), do: double_quoted(rest, [acc, c])

  @spec append({iodata(), boolean()} | nil, iodata(), boolean()) :: {iodata(), boolean()}
  defp append(nil, text, glob?), do: {text, glob?}
  defp append({word, seen}, text, glob?), do: {[word, text], seen or glob?}

  @spec push([token()], {iodata(), boolean()} | nil) :: [token()]
  defp push(acc, nil), do: acc
  defp push(acc, {word, glob?}), do: [{:word, {IO.iodata_to_binary(word), glob?}} | acc]

  @spec join_words([String.t(), ...]) :: String.t()
  defp join_words([one]), do: one
  defp join_words([one, two]), do: one <> " and " <> two
  defp join_words([one | rest]), do: one <> ", " <> join_words(rest)
end
