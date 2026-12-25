defmodule Minga.Config.OnboardingWriter do
  @moduledoc """
  Pure generator and atomic writer for the `Servus.` onboarding config block in `config.exs` (#6085).

  Resolves the default target path through `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`, never hardcoding `~/.config`). When updating an existing `config.exs`, replaces only the lines between the `# BEGIN minga onboarding` and `# END minga onboarding` markers; if those markers are absent, appends the managed block cleanly so hand-written bindings, hooks, and expressions are left untouched. Never writes secrets into `config.exs`.
  """

  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.Token

  @managed_keys [:editing_model, :theme, :font_family, :font_size, :font_ligatures]
  @begin_marker "# BEGIN minga onboarding (managed by :setup)"
  @begin_marker_regex ~r/^# BEGIN minga onboarding(?: \([^\n]*\))?$/
  @end_marker "# END minga onboarding"
  @end_marker_regex ~r/^# END minga onboarding(?:(?![A-Za-z0-9_]).*)?$/

  @type managed_key :: :editing_model | :theme | :font_family | :font_size | :font_ligatures
  @type options_map :: %{optional(managed_key()) => term()}
  @type snapshot :: {:existing, binary()} | :missing

  @doc "Returns the option keys managed by the onboarding wizard."
  @spec managed_keys() :: [managed_key()]
  def managed_keys, do: @managed_keys

  @doc "Returns the resolved `config.exs` path from `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`)."
  @spec config_path() :: String.t()
  def config_path do
    case Process.whereis(Loader) do
      nil -> Path.join(Minga.UserPaths.config_dir!(), "config.exs")
      _pid -> Loader.config_path()
    end
  end

  @doc "Formats a path for display by collapsing the user's home directory to `~`."
  @spec display_path(String.t()) :: String.t()
  def display_path(path) when is_binary(path) do
    Minga.Project.collapse_home(path)
  end

  @doc "Generates a fresh formatted `config.exs` containing `use Minga.Config` and the bounded managed block."
  @spec generate_fresh(options_map()) :: String.t()
  def generate_fresh(options) when is_map(options) do
    "use Minga.Config\n\n" <> managed_block(options) <> "\n"
  end

  @doc "Generates the minimal default `config.exs` written on first-run skip so subsequent launches never loop back into onboarding."
  @spec generate_minimal_default() :: String.t()
  def generate_minimal_default do
    "use Minga.Config\n"
  end

  @doc """
  Merges wizard-managed directives into an existing `config.exs` without disturbing hand-written code.

  If the existing content already contains both `# BEGIN minga onboarding` and `# END minga onboarding` markers, only the bounded section between them is replaced. Otherwise, the managed block is appended after the existing content.
  """
  @spec merge_existing(String.t(), options_map()) :: String.t()
  def merge_existing(existing, options) when is_binary(existing) and is_map(options) do
    case merge_existing_source(existing, options) do
      {:ok, updated} -> updated
      {:error, _reason} -> append_block(existing, managed_block(options))
    end
  end

  @doc "Captures whether `path` currently exists and its exact bytes so a failed follow-up write can roll back."
  @spec snapshot(String.t()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(path) when is_binary(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, {:existing, bytes}}
      {:error, :enoent} -> {:ok, :missing}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Restores `path` to a previously captured snapshot (rewriting prior bytes or deleting a newly created file)."
  @spec restore(String.t(), snapshot()) :: :ok | {:error, term()}
  def restore(path, :missing) when is_binary(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def restore(path, {:existing, bytes}) when is_binary(path) and is_binary(bytes) do
    atomic_write(path, bytes)
  end

  @doc """
  Writes onboarding configuration atomically to `config.exs`.

  Options:
  - `:path` — explicit target path (defaults to `config_path/0`, honoring `$XDG_CONFIG_HOME`)
  - `:mode` — `:managed` (default) writes/merges managed `set` directives; `:minimal` writes a clean minimal default `use Minga.Config` only when creating a new file
  """
  @spec write(options_map(), keyword()) :: :ok | {:error, term()}
  def write(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    path = Keyword.get_lazy(opts, :path, &config_path/0)
    mode = Keyword.get(opts, :mode, :managed)

    content =
      case {mode, File.read(path)} do
        {:minimal, {:error, :enoent}} -> {:ok, generate_minimal_default()}
        {:minimal, {:ok, existing}} -> {:ok, existing}
        {:managed, {:error, :enoent}} -> {:ok, generate_fresh(options)}
        {:managed, {:ok, existing}} -> merge_existing_source(existing, options)
        {_mode, {:error, reason}} -> {:error, reason}
      end

    with {:ok, body} <- content do
      atomic_write(path, body)
    end
  end

  @doc "Builds semantic `ConfigPreviewLine` entries reflecting the active wizard step and draft options."
  @spec preview_lines(options_map(), :keys | :appearance) :: [ConfigPreviewLine.t()]
  def preview_lines(options, active_step) when is_map(options) do
    entries = preview_entries(options, active_step)

    [
      %ConfigPreviewLine{
        line_number: 1,
        is_active_step?: false,
        twist_kind: :none,
        tokens: [
          %Token{text: "use", tone: :syntax_keyword},
          %Token{text: " Minga.Config", tone: :syntax_module}
        ]
      }
      | entries
        |> Enum.with_index(2)
        |> Enum.map(fn {{step, tokens}, line_number} ->
          %ConfigPreviewLine{
            line_number: line_number,
            is_active_step?: step == active_step,
            twist_kind: :none,
            tokens: tokens
          }
        end)
    ]
  end

  @doc "Formats preview lines into plain Elixir source text for clipboard copy."
  @spec preview_text(options_map()) :: String.t()
  def preview_text(options) when is_map(options) do
    generate_fresh(options)
  end

  @doc "Returns a short human-readable message for a config write failure."
  @spec format_error(String.t(), term()) :: String.t()
  def format_error(path, reason) when is_binary(path) do
    "Could not write #{display_path(path)}: #{error_detail(reason)}"
  end

  @spec error_detail(term()) :: String.t()
  defp error_detail(:eacces), do: "permission denied"
  defp error_detail(:enospc), do: "no space left on device"
  defp error_detail(:erofs), do: "read-only filesystem"
  defp error_detail(:eisdir), do: "path is a directory"
  defp error_detail(:enotdir), do: "parent path is not a directory"
  defp error_detail(:invalid_utf8), do: "file is not valid UTF-8"
  defp error_detail(:invalid_syntax), do: "existing file has a syntax error"

  defp error_detail(reason) when is_atom(reason),
    do: reason |> :file.format_error() |> List.to_string()

  defp error_detail(reason), do: inspect(reason)

  @spec managed_block(options_map()) :: String.t()
  defp managed_block(options) do
    lines =
      @managed_keys
      |> Enum.filter(&Map.has_key?(options, &1))
      |> Enum.map(fn key ->
        "Elixir.Minga.Config.set(:#{key}, #{Writer.format_value(Map.fetch!(options, key))})"
      end)

    Enum.join([@begin_marker | lines] ++ [@end_marker], "\n")
  end

  @spec merge_existing_source(binary(), options_map()) ::
          {:ok, String.t()} | {:error, :invalid_utf8 | :invalid_syntax}
  defp merge_existing_source(existing, options) do
    if String.valid?(existing) do
      parser_opts = [
        columns: true,
        token_metadata: true,
        literal_encoder: fn _literal, meta -> {:ok, {:__literal__, meta, []}} end
      ]

      with {:ok, ast, comments} <- Code.string_to_quoted_with_comments(existing, parser_opts),
           {:ok, token_spans} <- paired_token_spans(existing) do
        top_comments = top_level_comments(comments, ast, token_spans)
        {:ok, merge_parsed_existing(existing, top_comments, managed_block(options))}
      else
        {:error, _reason} -> {:error, :invalid_syntax}
      end
    else
      {:error, :invalid_utf8}
    end
  end

  @spec top_level_comments([map()], Macro.t(), [{pos_integer(), pos_integer()}]) :: [map()]
  defp top_level_comments(comments, ast, token_spans) do
    ast_spans =
      ast
      |> top_level_expressions()
      |> Enum.map(&expression_line_span/1)
      |> Enum.reject(&is_nil/1)

    spans = ast_spans ++ token_spans

    Enum.reject(comments, fn %{line: line} ->
      Enum.any?(spans, fn {min_line, max_line} -> line >= min_line and line <= max_line end)
    end)
  end

  @spec paired_token_spans(String.t()) ::
          {:ok, [{pos_integer(), pos_integer()}]} | {:error, :unbalanced_tokens}
  defp paired_token_spans(existing) do
    case :elixir_tokenizer.tokenize(String.to_charlist(existing), 1, 1,
           existing_atoms_only: false
         ) do
      {:ok, _line, _col, _warnings, rev_tokens, _terminators} ->
        collect_paired_token_spans(Enum.reverse(rev_tokens))

      {:error, _reason, _line, _col, _tokens} ->
        {:error, :unbalanced_tokens}
    end
  end

  @spec collect_paired_token_spans([tuple()]) ::
          {:ok, [{pos_integer(), pos_integer()}]} | {:error, :unbalanced_tokens}
  defp collect_paired_token_spans(tokens) do
    tokens
    |> Enum.reduce_while({[], []}, fn
      {opener, {line, _col, _}}, {spans, stack}
      when opener in [:"(", :"[", :"{", :"<<", :do, :fn] ->
        {:cont, {spans, [line | stack]}}

      {closer, {line, _col, _}}, {spans, [open_line | rest]}
      when closer in [:")", :"]", :"}", :">>", :end] ->
        next_spans = if rest == [], do: [{open_line, line} | spans], else: spans
        {:cont, {next_spans, rest}}

      {closer, _meta}, _acc when closer in [:")", :"]", :"}", :">>", :end] ->
        {:halt, :error}

      _other, acc ->
        {:cont, acc}
    end)
    |> case do
      {spans, []} -> {:ok, spans}
      _unbalanced -> {:error, :unbalanced_tokens}
    end
  end

  @spec top_level_expressions(Macro.t()) :: [Macro.t()]
  defp top_level_expressions({:__block__, _meta, []}), do: []
  defp top_level_expressions({:__block__, [], [_, _ | _] = exprs}), do: exprs
  defp top_level_expressions(expr), do: [expr]

  @spec expression_line_span(Macro.t()) :: {pos_integer(), pos_integer()} | nil
  defp expression_line_span(expr) do
    case collect_ast_lines(expr, []) do
      [] -> nil
      lines -> {Enum.min(lines), Enum.max(lines)}
    end
  end

  @spec collect_ast_lines(term(), [pos_integer()]) :: [pos_integer()]
  defp collect_ast_lines({form, meta, args}, acc) when is_list(meta) do
    acc = collect_meta_lines(meta, acc)
    acc = collect_ast_lines(form, acc)
    collect_ast_lines(args, acc)
  end

  defp collect_ast_lines({left, right}, acc) do
    acc = collect_ast_lines(left, acc)
    collect_ast_lines(right, acc)
  end

  defp collect_ast_lines(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_ast_lines/2)
  end

  defp collect_ast_lines(_other, acc), do: acc

  @spec collect_meta_lines(list(), [pos_integer()]) :: [pos_integer()]
  defp collect_meta_lines(meta, acc) do
    Enum.reduce(meta, acc, fn
      {:end_of_expression, _val}, lines -> lines
      {:line, line}, lines when is_integer(line) and line > 0 -> [line | lines]
      {_key, nested}, lines when is_list(nested) -> collect_meta_lines(nested, lines)
      _other, lines -> lines
    end)
  end

  @spec merge_parsed_existing(String.t(), [map()], String.t()) :: String.t()
  defp merge_parsed_existing(existing, comments, block) do
    case replace_delimited_lines(existing, comments, block) do
      {:ok, updated} -> updated
      :not_found -> append_block(existing, block)
    end
  end

  @spec replace_delimited_lines(String.t(), [map()], String.t()) ::
          {:ok, String.t()} | :not_found
  defp replace_delimited_lines(existing, comments, block) do
    case find_comment_block(comments) do
      {:ok, begin_line, end_line, end_text} ->
        annotation = String.replace_prefix(end_text, @end_marker, "")
        newlines = :binary.matches(existing, "\n")
        start_offset = line_start_offset(newlines, begin_line)
        end_offset = line_end_offset(existing, newlines, end_line)
        prefix = binary_part(existing, 0, start_offset)
        suffix = binary_part(existing, end_offset, byte_size(existing) - end_offset)
        {:ok, prefix <> block <> annotation <> suffix}

      :not_found ->
        :not_found
    end
  end

  @spec find_comment_block([map()]) ::
          {:ok, pos_integer(), pos_integer(), String.t()} | :not_found
  defp find_comment_block(comments) do
    comments
    |> Enum.flat_map(&classify_delimiter_comment/1)
    |> Enum.reduce_while(nil, fn
      {:begin, line}, _current_begin ->
        {:cont, line}

      {:end, _end_line, _end_text}, nil ->
        {:cont, nil}

      {:end, end_line, end_text}, begin_line ->
        {:halt, {:ok, begin_line, end_line, end_text}}
    end)
    |> case do
      {:ok, _begin_line, _end_line, _end_text} = found -> found
      _unclosed -> :not_found
    end
  end

  @spec classify_delimiter_comment(map()) ::
          [{:begin, pos_integer()} | {:end, pos_integer(), String.t()}]
  defp classify_delimiter_comment(%{line: line, column: 1, text: text}) do
    trimmed = trim_trailing_horizontal(text)

    cond do
      Regex.match?(@begin_marker_regex, trimmed) -> [{:begin, line}]
      Regex.match?(@end_marker_regex, trimmed) -> [{:end, line, trimmed}]
      true -> []
    end
  end

  defp classify_delimiter_comment(_comment), do: []

  @spec trim_trailing_horizontal(String.t()) :: String.t()
  defp trim_trailing_horizontal(text), do: String.replace(text, ~r/[ \t]+$/, "")

  @spec line_start_offset([{non_neg_integer(), pos_integer()}], pos_integer()) ::
          non_neg_integer()
  defp line_start_offset(_newlines, 1), do: 0

  defp line_start_offset(newlines, line) do
    {pos, 1} = Enum.at(newlines, line - 2)
    pos + 1
  end

  @spec line_end_offset(String.t(), [{non_neg_integer(), pos_integer()}], pos_integer()) ::
          non_neg_integer()
  defp line_end_offset(existing, newlines, line) do
    case Enum.at(newlines, line - 1) do
      {pos, 1} when pos > 0 ->
        if :binary.at(existing, pos - 1) == ?\r, do: pos - 1, else: pos

      {pos, 1} ->
        pos

      nil ->
        byte_size(existing)
    end
  end

  @spec append_block(String.t(), String.t()) :: String.t()
  defp append_block("", block), do: block <> "\n"

  defp append_block(existing, block) do
    trimmed = String.trim_trailing(existing, "\n")
    trimmed <> "\n\n" <> block <> "\n"
  end

  @spec atomic_write(String.t(), binary()) :: :ok | {:error, term()}
  defp atomic_write(path, bytes) do
    dir = Path.dirname(path)
    tmp_path = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp_path, bytes),
         :ok <- File.rename(tmp_path, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp_path)
        {:error, reason}
    end
  end

  @spec preview_entries(options_map(), :keys | :appearance) :: [
          {:keys | :appearance, [Token.t()]}
        ]
  defp preview_entries(options, active_step) do
    @managed_keys
    |> Enum.filter(&Map.has_key?(options, &1))
    |> Enum.map(fn key ->
      step = if key == :editing_model, do: :keys, else: :appearance
      {step, directive_tokens(key, Map.fetch!(options, key), step == active_step)}
    end)
  end

  @spec directive_tokens(managed_key(), term(), boolean()) :: [Token.t()]
  defp directive_tokens(key, value, _active?) do
    [
      %Token{text: "set", tone: :syntax_keyword},
      %Token{text: " :#{key}", tone: :syntax_constant},
      %Token{text: ", ", tone: :syntax_punctuation},
      %Token{text: format_value_str(value), tone: value_tone(value)}
    ]
  end

  @spec value_tone(term()) :: Token.tone()
  defp value_tone(value) when is_binary(value), do: :syntax_string
  defp value_tone(value) when is_integer(value) or is_float(value), do: :syntax_number
  defp value_tone(_value), do: :syntax_constant

  @spec format_value_str(term()) :: String.t()
  defp format_value_str(value), do: Writer.format_value(value)

  @doc "Validates a managed option value using `Minga.Config.Options.validate_option/2`."
  @spec valid_option?(managed_key(), term()) :: boolean()
  def valid_option?(key, value) when key in @managed_keys do
    Options.validate_option(key, value) == :ok
  end
end
