defmodule Minga.Config.Completion do
  @moduledoc """
  Generates completion items for the Minga config DSL.

  Pure calculation module with no state. Produces `Completion.item()` maps
  from the `Config.Options` registry for use in the completion popup when
  editing `config.exs` or `.minga.exs`.

  Three categories of completions:

  1. **Option names** (`set :tab_width, ...`) with type and default as detail
  2. **Option values** (`set :theme, :catppuccin_frappe`) for enum, boolean, and theme types
  3. **Filetype atoms** (`for_filetype :elixir, ...`) from `Minga.Language.Filetype`
  """

  alias Minga.Config.Options
  alias Minga.Language

  @typedoc "A completion item compatible with `Minga.Editing.Completion.item()`."
  @type item :: %{
          label: String.t(),
          kind: atom(),
          insert_text: String.t(),
          filter_text: String.t(),
          detail: String.t(),
          documentation: String.t(),
          sort_text: String.t(),
          text_edit: nil,
          raw: nil
        }

  @log_level_docs %{
    default: "Follow :log_level.",
    debug: "Everything, including troubleshooting detail.",
    info: "Normal activity, warnings and errors.",
    warning: "Warnings and errors only.",
    error: "Errors only.",
    none: "Log nothing."
  }

  # What choosing each value does. A value that needs no explanation shows the option's own description.
  @value_docs %{
    editing_model: %{
      vim: "Modal editing with Normal, Insert and Visual modes.",
      cua: "Desktop shortcuts. Typing always inserts text, and holding Space reaches the leader."
    },
    space_leader: %{
      chord: "Hold Space and press a key to reach the leader, even where Space types text.",
      off: "No hold chord. Vim still has the leader in Normal mode; CUA has no leader key."
    },
    line_numbers: %{
      hybrid: "The file line number on the cursor line, distances on the others.",
      absolute: "Each line's number in the file.",
      relative: "Each line's distance from the cursor.",
      none: "No line numbers."
    },
    clipboard: %{
      unnamedplus: "Yanks and deletes go to the system clipboard, and paste reads it.",
      unnamed: "Behaves the same as :unnamedplus.",
      none: "Keep registers separate from the system clipboard."
    },
    agent_provider: %{
      auto: "Let Minga choose the agent backend.",
      native: "Always use Minga's built-in backend."
    },
    agent_tool_approval: %{
      destructive: "Ask before the tools in :agent_destructive_tools; run the rest.",
      all:
        "Ask before every tool call except built-in read-only Minga Help, unless an explicit rule restricts Help.",
      none: "Run tools without asking by default. Changing the working root still asks."
    },
    agent_notify_terminal: %{
      off: "No terminal alert.",
      bell: "Ring the terminal bell.",
      desktop: "Send a desktop notification where the terminal supports it.",
      bell_and_desktop: "Ring the bell and send a desktop notification."
    },
    quit_last_tab: %{
      quit: ":q on the last tab quits Minga.",
      empty_state: ":q on the last tab closes it and shows the launchpad."
    },
    whichkey_layout: %{
      bottom: "Show key hints along the bottom of the window.",
      float: "Show key hints in a centered floating window."
    },
    mcp_server: %{
      off: "No external tool can connect.",
      read_only:
        "Tools can read editor context, diagnostics and messages, and jump to a location.",
      sessions: "Everything in :read_only, plus running Minga agent sessions."
    },
    remote_auto_upgrade: %{
      prompt: "Notify once per version pair, with an action to upgrade.",
      when_idle: "Upgrade a lagging host automatically once it has no active tasks.",
      off: "No upgrade prompts or automatic upgrades."
    },
    log_level: @log_level_docs,
    log_level_render: @log_level_docs,
    log_level_lsp: @log_level_docs,
    log_level_agent: @log_level_docs,
    log_level_editor: @log_level_docs,
    log_level_config: @log_level_docs,
    log_level_port: @log_level_docs,
    log_level_distribution: @log_level_docs,
    log_level_ext: @log_level_docs
  }

  @doc """
  Returns completion items for all config option names.

  Each item's label is the atom name (e.g., `:tab_width`), detail shows
  the type and default, and documentation provides a human-readable
  description of the option.
  """
  @spec option_name_items() :: [item()]
  def option_name_items do
    Options.option_specs()
    |> Enum.map(fn {name, type, default, description} ->
      name_str = Atom.to_string(name)

      %{
        label: ":#{name_str}",
        kind: :property,
        insert_text: ":#{name_str}",
        filter_text: name_str,
        detail: format_type(type),
        documentation: option_documentation(name, type, default, description),
        sort_text: name_str,
        text_edit: nil,
        raw: nil
      }
    end)
    |> Enum.sort_by(& &1.sort_text)
  end

  @doc """
  Returns completion items for valid values of the given option.

  Enum, boolean and theme options list their choices. Any other option (strings, numbers, lists) offers its default, so the value position always shows what the option does. Returns `[]` for an unknown option.
  """
  @spec option_value_items(Options.option_name()) :: [item()]
  def option_value_items(option_name) when is_atom(option_name) do
    case Options.type_for(option_name) do
      {:enum, values} ->
        Enum.map(values, fn val ->
          val_str = Atom.to_string(val)
          default = Options.default(option_name)
          is_default = val == default

          %{
            label: ":#{val_str}",
            kind: :enum_member,
            insert_text: ":#{val_str}",
            filter_text: val_str,
            detail: if(is_default, do: "(default)", else: ""),
            documentation: value_documentation(option_name, val),
            sort_text: val_str,
            text_edit: nil,
            raw: nil
          }
        end)

      :boolean ->
        default = Options.default(option_name)

        Enum.map([true, false], fn val ->
          val_str = Atom.to_string(val)
          is_default = val == default

          %{
            label: val_str,
            kind: :value,
            insert_text: val_str,
            filter_text: val_str,
            detail: if(is_default, do: "(default)", else: ""),
            documentation: value_documentation(option_name, val),
            sort_text: val_str,
            text_edit: nil,
            raw: nil
          }
        end)

      :theme_atom ->
        default = Options.default(option_name)

        Minga.Config.ThemeRegistry.available()
        |> Enum.map(fn theme ->
          theme_str = Atom.to_string(theme)
          is_default = theme == default

          %{
            label: ":#{theme_str}",
            kind: :color,
            insert_text: ":#{theme_str}",
            filter_text: theme_str,
            detail: if(is_default, do: "(default)", else: ""),
            documentation: value_documentation(option_name, theme),
            sort_text: theme_str,
            text_edit: nil,
            raw: nil
          }
        end)

      nil ->
        []

      _open_ended ->
        [default_value_item(option_name)]
    end
  end

  def option_value_items(_unknown), do: []

  @doc """
  Returns completion items for known filetype atoms.

  Used when the cursor is after `for_filetype :` to suggest available
  filetypes like `:elixir`, `:go`, `:python`, etc.
  """
  @spec filetype_items() :: [item()]
  def filetype_items do
    filetypes =
      Language.all()
      |> Enum.map(& &1.name)
      |> Enum.sort()

    Enum.map(filetypes, fn ft ->
      ft_str = Atom.to_string(ft)
      extensions = extensions_for_filetype(ft)

      %{
        label: ":#{ft_str}",
        kind: :enum_member,
        insert_text: ":#{ft_str}",
        filter_text: ft_str,
        detail: extensions,
        documentation: "",
        sort_text: ft_str,
        text_edit: nil,
        raw: nil
      }
    end)
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec default_value_item(Options.option_name()) :: item()
  defp default_value_item(option_name) do
    literal = inspect(Options.default(option_name), limit: :infinity, printable_limit: :infinity)

    %{
      label: literal,
      kind: :value,
      insert_text: literal,
      filter_text: literal,
      detail: "(default)",
      documentation: Options.describe(option_name).description,
      sort_text: literal,
      text_edit: nil,
      raw: nil
    }
  end

  @spec value_documentation(Options.option_name(), atom() | boolean()) :: String.t()
  defp value_documentation(option_name, value),
    do: get_in(@value_docs, [option_name, value]) || Options.describe(option_name).description

  @spec format_type(Options.type_descriptor()) :: String.t()
  defp format_type(:pos_integer), do: "positive integer"
  defp format_type(:non_neg_integer), do: "non-negative integer"
  defp format_type(:integer), do: "integer"
  defp format_type(:boolean), do: "boolean"
  defp format_type(:atom), do: "atom"
  defp format_type(:string), do: "string"
  defp format_type(:string_or_nil), do: "string or nil"
  defp format_type(:string_list), do: "list of strings"
  defp format_type(:atom_list), do: "list of atoms"
  defp format_type(:map_or_nil), do: "map or nil"

  defp format_type({:atom_map, keys, values}),
    do:
      "map of #{Enum.map_join(keys, " | ", &inspect/1)} to #{Enum.map_join(values, " | ", &inspect/1)}"

  defp format_type(:map_list), do: "list of maps"
  defp format_type(:float_or_nil), do: "float or nil"
  defp format_type(:theme_atom), do: "theme"
  defp format_type(:any), do: "any"
  defp format_type({:enum, values}), do: Enum.map_join(values, " | ", &inspect/1)

  @spec option_documentation(atom(), Options.type_descriptor(), term(), String.t()) :: String.t()
  defp option_documentation(_name, type, default, description) do
    type_line = "**Type:** #{format_type(type)}"
    default_line = "**Default:** `#{inspect(default)}`"

    lines = [description, "", type_line, default_line]
    Enum.join(lines, "\n")
  end

  @spec extensions_for_filetype(atom()) :: String.t()
  defp extensions_for_filetype(filetype) do
    case Language.get(filetype) do
      nil ->
        ""

      lang ->
        lang.extensions
        |> Enum.map(&".#{&1}")
        |> Enum.sort()
        |> Enum.take(4)
        |> Enum.join(", ")
    end
  end
end
