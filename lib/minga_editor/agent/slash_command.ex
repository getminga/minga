defmodule MingaEditor.Agent.SlashCommand do
  @moduledoc """
  Slash command registry and dispatcher for the agent chat input.

  When the user types `/` at the start of input and submits, the text is
  routed here instead of being sent to the LLM. Each command is a simple
  `{description, handler_fn}` where the handler receives the editor state
  and any arguments after the command name.
  """

  alias MingaAgent.Credentials
  alias MingaAgent.DynamicSlashCommand
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaAgent.Instructions
  alias MingaAgent.Memory
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session
  alias MingaAgent.SessionExport
  alias MingaAgent.Skills
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.ConnectionSetup
  alias MingaEditor.Agent.ErrorWords
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Agent.ProviderChoices
  alias MingaEditor.Agent.UIState
  alias MingaEditor.UI.Picker.ThinkingLevelSource
  alias MingaEditor.Remote.SessionClient
  alias Minga.Config
  alias Minga.Core.Plural
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State.Conversations

  @typedoc "Editor state (same as EditorState.t())."
  @type state :: map()

  alias MingaEditor.Agent.SlashCommand.Command
  alias MingaEditor.Agent.SlashCommand.Registry, as: SlashCommandRegistry

  @typedoc "Active external agent provider id and sub-model id, when any."
  @type active_provider :: {String.t() | nil, String.t() | nil}

  @typedoc "A registered slash command."
  @type command :: Command.t()

  @typedoc """
  A completion candidate for agent slash input.

  `group` is the heading the row sits under (a command's purpose, or the model a thinking level is for), `tag` a quiet word on the row's right, such as `current` on the thinking level in use, and `matches` the grapheme indices of `label` the typed letters matched.
  """
  @type completion_candidate :: %{
          required(:label) => String.t(),
          required(:insert) => String.t(),
          required(:description) => String.t(),
          optional(:group) => String.t(),
          optional(:tag) => String.t(),
          optional(:matches) => [non_neg_integer()],
          optional(:choice) => ModelChoices.choice()
        }

  # Grouped by purpose, in the order the completion list shows them; `completions/1` keeps this order.
  @commands [
    %Command{name: "clear", group: "Conversation", description: "Start a fresh session"},
    %Command{
      name: "compact",
      group: "Conversation",
      description: "Summarise older history to free context",
      usage: "/compact [instructions] focuses the summary"
    },
    %Command{name: "resume", group: "Conversation", description: "Resume a saved agent session"},
    %Command{
      name: "sessions",
      group: "Conversation",
      description: "Browse and switch between sessions"
    },
    %Command{
      name: "rename",
      group: "Conversation",
      description: "Rename the current session",
      usage: "/rename <title>, or /rename alone to open the prompt"
    },
    %Command{
      name: "continue",
      group: "Conversation",
      description: "Continue an interrupted reply"
    },
    %Command{
      name: "stop",
      group: "Conversation",
      description: "Stop the current agent operation"
    },
    %Command{
      name: "context",
      group: "Conversation",
      description: "Show how full the context window is"
    },
    %Command{
      name: "usage",
      group: "Conversation",
      description: "Inspect session usage, cost, and context budget"
    },
    %Command{
      name: "session",
      group: "Conversation",
      description: "Open session details, usage, and context budget"
    },
    %Command{
      name: "clear-chat",
      group: "Conversation",
      description: "Hide older messages from the chat"
    },
    %Command{
      name: "branch",
      group: "Conversation",
      description: "Branch the conversation at a turn",
      usage: "/branch alone to pick a turn, or /branch <turn_number> [summary focus]"
    },
    %Command{
      name: "branches",
      group: "Conversation",
      description: "List the conversation's branches"
    },
    %Command{
      name: "switch",
      group: "Conversation",
      description: "Switch to another branch",
      usage: "/switch <branch_number> [summary focus]"
    },
    %Command{
      name: "tasks",
      group: "Conversation",
      description: "Inspect the conversation checklist"
    },
    %Command{
      name: "attachments",
      group: "Conversation",
      description: "Inspect the draft's unsent attachments"
    },
    %Command{
      name: "export",
      group: "Conversation",
      description: "Export the session to Markdown or HTML",
      usage: "/export, /export html"
    },
    %Command{
      name: "model",
      group: "Agent",
      description: "Change model and provider",
      usage: "/model <name>"
    },
    %Command{
      name: "thinking",
      group: "Agent",
      description: "Set the thinking level",
      usage: "/thinking <level>, or /thinking alone for the next level"
    },
    %Command{name: "plan", group: "Agent", description: "Plan mode: destructive tools blocked"},
    %Command{name: "exec", group: "Agent", description: "Leave plan mode and allow changes"},
    %Command{
      name: "trust",
      group: "Agent",
      description: "Manage trusted tools and command rules",
      usage: "/trust list|revoke <number or tool>|clear"
    },
    %Command{
      name: "budget",
      group: "Agent",
      description: "Show or set the session's cost budget",
      usage: "/budget, /budget <amount>, /budget off"
    },
    %Command{
      name: "system-prompt",
      group: "Agent",
      description: "Show the assembled system prompt"
    },
    %Command{
      name: "instructions",
      group: "Project",
      description: "Which AGENTS.md files are loaded"
    },
    %Command{name: "skills", group: "Project", description: "List available skills"},
    %Command{
      name: "skill",
      group: "Project",
      description: "Turn a skill on or off",
      usage: "/skill:name, /skill:off:name"
    },
    %Command{
      name: "memory",
      group: "Project",
      description: "Show or update memory",
      usage: "/memory, /memory add <text>, /memory clear"
    },
    %Command{name: "mcp", group: "Project", description: "Show configured MCP servers"},
    %Command{
      name: "login",
      group: "Account",
      description: "Sign in with ChatGPT",
      usage: "/login, /login --manual, /login --complete <ref> <value>"
    },
    %Command{
      name: "auth",
      group: "Account",
      description: "Manage API keys",
      usage: "/auth, /auth <provider>, /auth revoke <provider>"
    },
    %Command{name: "help", group: "Account", description: "List every command and how to use it"}
  ]

  @extension_group "Extensions"
  @move_in_progress_message "Wait for the project move to finish before running this command."

  @doc "Returns the list of all registered slash commands (static and dynamic)."
  @spec commands() :: [command()]
  def commands, do: @commands ++ dynamic_commands()

  @doc "Returns commands whose names start with the given prefix."
  @spec completions(String.t()) :: [command()]
  def completions(prefix) when is_binary(prefix) do
    clean = String.trim_leading(prefix, "/")
    Enum.filter(commands(), fn cmd -> String.starts_with?(cmd.name, clean) end)
  end

  @doc "Returns true when raw slash input names a registered or skill command."
  @spec known_command?(String.t()) :: boolean()
  def known_command?("/" <> rest) do
    {cmd, _args} = parse_command(rest)
    known_command_name?(cmd)
  end

  def known_command?(_text), do: false

  @doc "Builds the user-facing message for an unknown slash command."
  @spec unknown_command_message(String.t()) :: String.t()
  def unknown_command_message("/" <> rest) do
    {cmd, _args} = parse_command(rest)
    "Unknown command: /#{cmd}"
  end

  def unknown_command_message(_text), do: "Not a slash command"

  @doc "Returns completion candidates for the current slash input, without the leading slash."
  @spec completion_candidates(state(), String.t()) :: [completion_candidate()]
  def completion_candidates(state, input) when is_binary(input) do
    cond do
      model_argument_input?(input) ->
        cached_model_completions(state, input)

      skill_argument_input?(input) ->
        cached_skill_completions(state, input)

      thinking_argument_input?(input) ->
        thinking_completion_candidates(state.workspace.agent_ui.panel, input)

      true ->
        matches = typed_matches(String.trim_leading(input, "/"))

        input
        |> completions()
        |> Enum.map(&command_completion_candidate(&1, matches))
    end
  end

  @doc "Whether the slash input is completing a skill name after `/skill:`."
  @spec skill_argument_input?(String.t()) :: boolean()
  def skill_argument_input?("skill:" <> _rest), do: true
  def skill_argument_input?(_input), do: false

  @doc "Filters discovered skills for the current `/skill:` argument."
  @spec skill_completion_candidates(String.t(), [Skills.skill()]) :: [completion_candidate()]
  def skill_completion_candidates(input, skills) when is_binary(input) and is_list(skills) do
    prefix = String.replace_prefix(input, "skill:", "")

    skills
    |> filter_skills(prefix)
    |> Enum.map(&skill_completion_candidate(&1, prefix))
  end

  @spec cached_skill_completions(state(), String.t()) :: [completion_candidate()]
  defp cached_skill_completions(state, input) do
    with session when is_pid(session) <- Conversations.session(state),
         false <- ProjectMove.moving_session?(state, session) do
      skill_completion_candidates(input, cached_skills_for_session(state, session))
    else
      _no_session_or_moving -> []
    end
  end

  @spec cached_skills_for_session(state(), pid()) :: [Skills.skill()]
  defp cached_skills_for_session(
         %{
           workspace: %{
             agent_ui: %{
               panel: %{mention_completion: %{skill_session: session, skill_lookup: lookup}}
             }
           }
         },
         session
       ) do
    case lookup do
      {:ready, ^session, skills} when is_list(skills) -> skills
      {:pending, ^session, _id, skills} when is_list(skills) -> skills
      _other -> []
    end
  end

  defp cached_skills_for_session(_state, _session), do: []

  @spec filter_skills([Skills.skill()], String.t()) :: [Skills.skill()]
  defp filter_skills(skills, ""), do: Enum.sort_by(skills, & &1.name)

  defp filter_skills(skills, prefix) do
    lower = String.downcase(prefix)

    skills
    |> Enum.filter(&String.contains?(String.downcase(&1.name), lower))
    |> Enum.sort_by(fn skill ->
      {not String.starts_with?(String.downcase(skill.name), lower), skill.name}
    end)
  end

  @spec skill_completion_candidate(Skills.skill(), String.t()) :: completion_candidate()
  defp skill_completion_candidate(skill, prefix) do
    %{
      label: skill.name,
      insert: "skill:#{skill.name}",
      description: skill_description(Map.get(skill, :description)),
      group: "Skills",
      tag: skill_source_label(Map.get(skill, :source)),
      matches: substring_matches(skill.name, prefix)
    }
  end

  @spec skill_description(term()) :: String.t()
  defp skill_description(description) when is_binary(description) do
    description
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp skill_description(_description), do: ""

  @spec skill_source_label(term()) :: String.t()
  defp skill_source_label(:project), do: "project"
  defp skill_source_label(:global), do: "personal"
  defp skill_source_label(:extension), do: "extension"
  defp skill_source_label(_source), do: ""

  @doc "Whether the slash input is completing a thinking level rather than a command name."
  @spec thinking_argument_input?(String.t()) :: boolean()
  def thinking_argument_input?(input), do: String.match?(input, ~r/^thinking\s+/)

  # The levels the shown model supports, the one in use tagged `current`. The panel holds both
  # for the chat header's thinking menu, so the list and the menu always agree.
  @spec thinking_completion_candidates(UIState.Panel.t(), String.t()) :: [completion_candidate()]
  defp thinking_completion_candidates(panel, input) do
    prefix =
      input
      |> String.replace_prefix("thinking", "")
      |> String.trim_leading()
      |> String.downcase()

    group = thinking_group(panel)
    matches = typed_matches(prefix)

    for level <- panel.thinking_options, String.starts_with?(level, prefix) do
      %{
        label: level,
        insert: "thinking #{level}",
        description: ThinkingLevelSource.description(level),
        tag: if(level == panel.thinking_level, do: "current", else: ""),
        group: group,
        matches: matches
      }
    end
  end

  # The heading says which model the levels are for, and on which provider when the panel names one.
  @spec thinking_group(UIState.Panel.t()) :: String.t()
  defp thinking_group(%{model_name: model, provider_label: provider})
       when is_binary(model) and model not in ["", "unknown"] and is_binary(provider) and
              provider != "",
       do: "Thinking · #{model} on #{provider}"

  defp thinking_group(%{model_name: model})
       when is_binary(model) and model not in ["", "unknown"],
       do: "Thinking · #{model}"

  defp thinking_group(_panel), do: "Thinking"

  # Command and level rows match by prefix, so the typed letters are the label's first ones.
  @spec typed_matches(String.t()) :: [non_neg_integer()]
  defp typed_matches(typed) do
    case String.length(typed) do
      0 -> []
      count -> Enum.to_list(0..(count - 1))
    end
  end

  @spec cached_model_completions(state(), String.t()) :: [completion_candidate()]
  defp cached_model_completions(state, input) do
    case Conversations.session(state) do
      session when is_pid(session) ->
        if ProjectMove.moving_session?(state, session),
          do: [],
          else: build_model_completions(state, session, input)

      _no_session ->
        []
    end
  end

  @spec build_model_completions(state(), pid(), String.t()) :: [completion_candidate()]
  defp build_model_completions(state, session, input) do
    entries =
      case cached_model_entries(session) do
        {:ok, entries, _token} -> entries
        :unavailable -> []
      end

    model_completion_candidates(
      input,
      entries,
      session,
      remembered_levels(state),
      active_provider(state)
    )
  end

  @doc """
  Parses and executes a slash command from raw input text.

  Returns `{:ok, state}` if the command was recognized and executed,
  or `{:error, message}` if the command is unknown.
  """
  @spec execute(state(), String.t(), String.t() | nil) :: {:ok, state()} | {:error, String.t()}
  def execute(state, text, config_dir \\ nil)

  def execute(state, "/" <> rest, config_dir) do
    {cmd_name, args} = parse_command(rest)
    dispatch(state, cmd_name, args, config_dir)
  end

  def execute(_state, _text, _config_dir), do: {:error, "Not a slash command"}

  @spec command_completion_candidate(command(), [non_neg_integer()]) :: completion_candidate()
  defp command_completion_candidate(
         %Command{name: name, description: description} = command,
         matches
       ) do
    %{
      label: name,
      insert: name,
      description: description,
      group: command_group(command),
      matches: matches
    }
  end

  @spec command_group(command()) :: String.t()
  defp command_group(%Command{group: group}) when is_binary(group), do: group
  defp command_group(%Command{}), do: @extension_group

  @doc "Whether the slash input is a bare `/model` command with no argument."
  @spec bare_model_command?(String.t()) :: boolean()
  def bare_model_command?(text) when is_binary(text), do: String.trim(text) == "/model"

  @doc "Whether the slash input is completing a model argument rather than a command name."
  @spec model_argument_input?(String.t()) :: boolean()
  def model_argument_input?(input), do: String.match?(input, ~r/^model\s+/)

  @doc "Reads remembered thinking-level overrides and the current conversation's level."
  @spec remembered_levels(state() | nil) :: ModelChoices.remembered()
  def remembered_levels(state) do
    {overrides, default} = remembered_thinking_levels(state)
    %{overrides: overrides, default: default, in_use: level_in_use(state)}
  end

  @spec remembered_thinking_levels(state() | nil) ::
          {%{String.t() => String.t()}, String.t() | nil}
  defp remembered_thinking_levels(%{interaction: %{options_server: nil}}),
    do: MingaAgent.Config.remembered_thinking_levels()

  defp remembered_thinking_levels(%{interaction: %{options_server: options_server}}),
    do: MingaAgent.Config.remembered_thinking_levels(options_server)

  defp remembered_thinking_levels(_state),
    do: MingaAgent.Config.remembered_thinking_levels()

  @doc "Returns the active extension provider and sub-model identity for completion tagging."
  @spec active_provider(state() | nil) :: active_provider()
  def active_provider(%{
        workspace: %{
          agent_ui: %{
            connection: %{provider_id: provider_id, provider_model_name: model_name}
          }
        }
      }) do
    {provider_id, model_name}
  end

  def active_provider(_state), do: {nil, nil}

  @spec level_in_use(state() | nil) :: String.t() | nil
  defp level_in_use(%{workspace: %{agent_ui: %UIState{} = ui}}) do
    case UIState.queued_model_selection(ui) do
      %ModelSelection{policy: %{reasoning: %{effort: effort}}} -> effort
      _no_queued -> ui.panel.thinking_level
    end
  end

  defp level_in_use(%{workspace: %{agent_ui: %{panel: %{thinking_level: level}}}}), do: level
  defp level_in_use(_state), do: nil

  @spec model_argument_prefix(String.t()) :: String.t()
  defp model_argument_prefix(input) do
    input
    |> String.replace_prefix("model", "")
    |> String.trim_leading()
  end

  @doc "Filters prepared exact model routes for the current model argument."
  @spec model_completion_candidates(String.t(), [model_entry()]) :: [completion_candidate()]
  def model_completion_candidates(input, entries) do
    prefix = model_argument_prefix(input)
    remembered = %{overrides: %{}, default: nil, in_use: nil}

    entries
    |> filter_model_entries(prefix)
    |> Enum.map(&model_completion_candidate(&1, prefix, remembered))
    |> gather_by_group()
  end

  @doc """
  Filters prepared exact model routes, then the extension agent providers the Session can switch to, for the current model argument.

  The providers come from `MingaEditor.Agent.ProviderChoices`, the same list the `/model` chooser shows.
  """
  @spec model_completion_candidates(String.t(), [model_entry()], pid()) ::
          [completion_candidate()]
  def model_completion_candidates(input, entries, session) do
    model_completion_candidates(input, entries, session, remembered_levels(nil), {nil, nil})
  end

  @doc "Filters prepared model candidates using `ModelChoices` and the caller's remembered thinking levels."
  @spec model_completion_candidates(
          String.t(),
          [model_entry()],
          pid(),
          ModelChoices.remembered()
        ) :: [completion_candidate()]
  def model_completion_candidates(input, entries, session, %{} = remembered) do
    model_completion_candidates(input, entries, session, remembered, {nil, nil})
  end

  @doc "Filters prepared model candidates using `ModelChoices`, remembered thinking levels, and active provider identity."
  @spec model_completion_candidates(
          String.t(),
          [model_entry()],
          pid(),
          ModelChoices.remembered(),
          active_provider()
        ) :: [completion_candidate()]
  def model_completion_candidates(input, entries, session, %{} = remembered, active_provider) do
    prefix = model_argument_prefix(input)
    selections = Enum.map(entries, fn {_id, entry} -> to_model_selection(entry) end)

    model_rows =
      entries
      |> filter_model_entries(prefix)
      |> Enum.map(&model_completion_candidate(&1, prefix, remembered))
      |> gather_by_group()

    provider_rows =
      session
      |> ProviderChoices.list()
      |> filter_provider_choices(prefix)
      |> Enum.map(&provider_completion_candidate(&1, selections, prefix, active_provider))

    model_rows ++ provider_rows
  end

  @spec known_command_name?(String.t()) :: boolean()
  defp known_command_name?(cmd) do
    command_name?(cmd) or skill_command?(cmd)
  end

  @spec command_name?(String.t()) :: boolean()
  defp command_name?(cmd) do
    Enum.any?(commands(), &(&1.name == cmd))
  end

  @spec skill_command?(String.t()) :: boolean()
  defp skill_command?(cmd) do
    parse_skill_command(cmd) != :not_skill
  end

  @typedoc "An exact route identity and its candidate or selection, prepared for slash argument filtering."
  @type model_entry :: {String.t(), ModelCandidate.t() | ModelSelection.t()}

  @doc "Prepares candidate identities once for a completion query."
  @spec model_entries([ModelCandidate.t()]) :: [model_entry()]
  def model_entries(candidates) do
    for %ModelCandidate{selection: selection} = candidate <- candidates do
      {ModelSelection.id(selection), candidate}
    end
  end

  @spec to_model_candidate(ModelCandidate.t() | ModelSelection.t()) :: ModelCandidate.t()
  defp to_model_candidate(%ModelCandidate{} = candidate), do: candidate

  defp to_model_candidate(%ModelSelection{} = selection),
    do: %ModelCandidate{selection: selection, current: false, favorite: false}

  @spec to_model_selection(ModelCandidate.t() | ModelSelection.t()) :: ModelSelection.t()
  defp to_model_selection(%ModelCandidate{selection: selection}), do: selection
  defp to_model_selection(%ModelSelection{} = selection), do: selection

  @doc "Reads the native resident snapshot. Other backends require a worker lookup."
  @spec cached_model_entries(pid()) ::
          {:ok, [model_entry()], MingaAgent.ModelDiscovery.token() | nil} | :unavailable
  def cached_model_entries(session) do
    case Session.cached_available_models(session) do
      {:ok, candidates, _notice, validity} ->
        if Session.model_discovery_current?(session, validity) do
          {:ok, model_entries(candidates), validity}
        else
          {:ok, [], nil}
        end

      :unavailable ->
        :unavailable
    end
  end

  @spec filter_model_entries([model_entry()], String.t()) :: [model_entry()]
  defp filter_model_entries(entries, ""), do: entries

  defp filter_model_entries(entries, prefix) do
    lower = String.downcase(prefix)

    Enum.filter(entries, fn {id, entry} ->
      candidate = to_model_candidate(entry)
      route = candidate.selection.route
      provider = ModelChoices.provider(candidate)

      [id, route.display_name, route.model_id, route.model_provider, provider]
      |> Enum.any?(&String.contains?(String.downcase(&1), lower))
    end)
  end

  @spec filter_provider_choices([ProviderChoices.Choice.t()], String.t()) ::
          [ProviderChoices.Choice.t()]
  defp filter_provider_choices(choices, ""), do: choices

  defp filter_provider_choices(choices, prefix) do
    lower = String.downcase(prefix)

    Enum.filter(choices, fn choice ->
      choice
      |> ProviderChoices.search_terms()
      |> Enum.any?(&String.contains?(String.downcase(&1), lower))
    end)
  end

  # An unavailable provider stays listed with the reason it gave, so the user knows what to fix.
  @spec provider_completion_candidate(
          ProviderChoices.Choice.t(),
          [ModelSelection.t()],
          String.t(),
          active_provider()
        ) :: completion_candidate()
  defp provider_completion_candidate(
         %ProviderChoices.Choice{} = choice,
         selections,
         prefix,
         {active_provider_id, active_model_id}
       ) do
    label =
      case choice.model_id do
        nil -> "#{choice.label} · agent provider"
        _model -> "#{choice.label} · #{choice.provider_name}"
      end

    active? = ProviderChoices.active?(choice, active_provider_id, active_model_id)

    %{
      label: label,
      insert: "model #{ProviderChoices.completion_argument(choice, selections)}",
      description: provider_completion_description(choice),
      group: "Agent providers",
      tag: if(active?, do: "current", else: ""),
      matches: substring_matches(label, prefix)
    }
  end

  @spec provider_completion_description(ProviderChoices.Choice.t()) :: String.t()
  defp provider_completion_description(choice) do
    state =
      case choice.status.availability do
        {:ready, label} -> "Ready: #{label}"
        {:unavailable, _reason, remedy} -> "Unavailable: #{remedy}"
        :unknown -> "Checking…"
      end

    [state, choice.model_description]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("  ")
  end

  @spec model_completion_candidate(model_entry(), String.t(), ModelChoices.remembered()) ::
          completion_candidate()
  defp model_completion_candidate({id, entry}, prefix, remembered) do
    candidate = to_model_candidate(entry)
    choice = ModelChoices.choice(candidate, remembered)

    %{
      label: choice.name,
      insert: "model #{id}",
      description: model_context(choice.selection.policy.limits.context),
      group: choice.provider,
      tag: model_thinking_tag(choice),
      matches: substring_matches(choice.name, prefix),
      choice: choice
    }
  end

  # Keeps rows under each provider heading contiguous in first-seen order, matching the model pill.
  @spec gather_by_group([completion_candidate()]) :: [completion_candidate()]
  defp gather_by_group(candidates) do
    {order, runs} =
      Enum.reduce(candidates, {[], %{}}, fn item, {order, runs} ->
        group = Map.get(item, :group, "")

        case runs do
          %{^group => run} -> {order, %{runs | group => [item | run]}}
          %{} -> {[group | order], Map.put(runs, group, [item])}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.flat_map(&Enum.reverse(Map.fetch!(runs, &1)))
  end

  @spec model_thinking_tag(ModelChoices.choice()) :: String.t()
  defp model_thinking_tag(%ModelChoices{} = choice) do
    thinking =
      case choice.level do
        nil ->
          nil

        level ->
          label = ModelChoices.level_label(level)
          if ModelChoices.choose_level?(choice), do: "#{label} ›", else: label
      end

    case {choice.current?, thinking} do
      {true, nil} -> "current"
      {true, level_tag} -> "current · #{level_tag}"
      {false, nil} -> ""
      {false, level_tag} -> level_tag
    end
  end

  @spec model_context(integer() | nil) :: String.t()
  defp model_context(ctx) when is_integer(ctx) and ctx >= 1000 do
    Minga.Frontend.Protocol.Encoding.utf8_prefix_bytes("#{div(ctx, 1000)}k context", 512)
  end

  defp model_context(_ctx), do: ""

  @spec substring_matches(String.t(), String.t()) :: [non_neg_integer()]
  defp substring_matches(_label, ""), do: []

  defp substring_matches(label, prefix) do
    lower_label = String.downcase(label)
    lower_prefix = String.downcase(prefix)

    case :binary.match(lower_label, lower_prefix) do
      {byte_offset, byte_len} ->
        start = lower_label |> binary_part(0, byte_offset) |> String.length()
        len = lower_label |> binary_part(byte_offset, byte_len) |> String.length()
        Enum.to_list(start..(start + len - 1))

      :nomatch ->
        []
    end
  end

  @doc """
  Returns true if the given text is a slash command (starts with /).
  """
  @spec slash_command?(String.t()) :: boolean()
  def slash_command?("/" <> _), do: true
  def slash_command?(_), do: false

  @doc "Detects indented credential commands that must never be sent as ordinary prompts."
  @spec indented_credential_command?(String.t()) :: boolean()
  def indented_credential_command?("/" <> _), do: false

  def indented_credential_command?(text) do
    case String.trim_leading(text) do
      "/" <> rest ->
        {command, _args} = parse_command(rest)
        command in ["auth", "login"]

      _ ->
        false
    end
  end

  @doc "Returns true when a slash command may contain secrets and must not enter prompt history."
  @spec sensitive_command?(String.t()) :: boolean()
  def sensitive_command?("/" <> rest) do
    {cmd, args} = parse_command(rest)
    sensitive_parsed_command?(cmd, args)
  end

  def sensitive_command?(_text), do: false

  @spec sensitive_parsed_command?(String.t(), String.t()) :: boolean()
  defp sensitive_parsed_command?("login", args) do
    login_args(args) not in [[], ["openai"], ["--manual"], ["openai", "--manual"]]
  end

  defp sensitive_parsed_command?("auth", args) do
    sensitive_auth_args?(args)
  end

  defp sensitive_parsed_command?(_cmd, _args), do: false

  @spec sensitive_auth_args?(String.t()) :: boolean()
  defp sensitive_auth_args?(args) do
    case auth_args(args) do
      [""] -> false
      ["revoke"] -> false
      ["revoke", provider] -> String.downcase(provider) not in revoke_providers()
      [provider] -> is_nil(Credentials.env_var_for(String.downcase(provider)))
      _inline_or_extra_args -> true
    end
  end

  # ── Command dispatch ────────────────────────────────────────────────────────

  @spec dispatch(state(), String.t(), String.t(), String.t() | nil) ::
          {:ok, state()} | {:error, String.t()}
  defp dispatch(state, "clear", _args, _config_dir), do: {:ok, do_clear(state)}
  defp dispatch(state, "stop", _args, _config_dir), do: {:ok, do_stop(state)}
  defp dispatch(state, "thinking", args, _config_dir), do: {:ok, do_thinking(state, args)}
  defp dispatch(state, "model", args, _config_dir), do: do_model(state, args)
  defp dispatch(state, "trust", args, _config_dir), do: do_trust(state, args)
  defp dispatch(state, "mcp", _args, _config_dir), do: {:ok, do_mcp(state)}
  defp dispatch(state, "help", _args, _config_dir), do: {:ok, do_help(state)}
  defp dispatch(state, "plan", _args, _config_dir), do: do_plan(state)
  defp dispatch(state, "exec", _args, _config_dir), do: do_exec(state)
  defp dispatch(state, "skill:plan", _args, _config_dir), do: do_plan(state)
  defp dispatch(state, "skill:off:plan", _args, _config_dir), do: do_exec(state)
  defp dispatch(state, "resume", _args, config_dir), do: {:ok, do_resume(state, config_dir)}
  defp dispatch(state, "sessions", _args, _config_dir), do: {:ok, do_sessions(state)}
  defp dispatch(state, "rename", args, _config_dir), do: {:ok, do_rename(state, args)}

  defp dispatch(state, "tasks", _args, _config_dir),
    do: {:ok, MingaEditor.UI.Picker.AgentChecklistSource.open(state)}

  defp dispatch(state, "attachments", _args, _config_dir),
    do: {:ok, MingaEditor.UI.Picker.AgentDraftAttachmentSource.open(state)}

  defp dispatch(state, "auth", args, _config_dir), do: {:ok, do_auth(state, args)}
  defp dispatch(state, "instructions", _args, _config_dir), do: {:ok, do_instructions(state)}
  defp dispatch(state, "system-prompt", _args, _config_dir), do: {:ok, do_system_prompt(state)}
  defp dispatch(state, "budget", args, _config_dir), do: do_budget(state, args)
  defp dispatch(state, "compact", args, _config_dir), do: do_compact(state, args)
  defp dispatch(state, "context", _args, _config_dir), do: do_context(state)
  defp dispatch(state, "usage", _args, _config_dir), do: do_usage(state)
  defp dispatch(state, "session", _args, _config_dir), do: do_usage(state)

  defp dispatch(state, "clear-chat", _args, _config_dir),
    do: {:ok, AgentCommands.clear_chat_display(state)}

  defp dispatch(state, "continue", _args, _config_dir), do: do_continue(state)
  defp dispatch(state, "export", "html", _config_dir), do: do_export(state, :html)
  defp dispatch(state, "export", _args, _config_dir), do: do_export(state, :markdown)
  defp dispatch(state, "skills", _args, _config_dir), do: {:ok, do_skills(state)}
  defp dispatch(state, "memory", args, config_dir), do: do_memory(state, args, config_dir)
  defp dispatch(state, "branch", args, _config_dir), do: do_branch(state, args)
  defp dispatch(state, "branches", _args, _config_dir), do: do_branches(state)
  defp dispatch(state, "switch", args, _config_dir), do: do_switch_branch(state, args)
  defp dispatch(state, "login", args, _config_dir), do: {:ok, do_login(state, args)}

  # /skill:name activates, /skill:off:name deactivates, otherwise check dynamic commands
  defp dispatch(state, cmd, args, _config_dir) when is_binary(cmd) do
    case parse_skill_command(cmd) do
      {:activate, name} -> do_activate_skill(state, name)
      {:deactivate, name} -> do_deactivate_skill(state, name)
      :not_skill -> dispatch_dynamic(state, cmd, args)
    end
  end

  # ── Command implementations ────────────────────────────────────────────────

  @spec do_clear(state()) :: state()
  defp do_clear(state) do
    AgentCommands.new_agent_session(state)
  end

  @spec do_rename(state(), String.t()) :: state()
  defp do_rename(state, args) do
    case String.trim(args) do
      "" ->
        MingaEditor.UI.Prompt.AgentSessionRename.open(state)

      title ->
        case MingaEditor.Agent.SessionOrganization.origin(state) do
          nil ->
            NoticeWorkflow.publish(state, "Open a saved local agent to rename it.")

          origin ->
            MingaEditor.Agent.SessionOrganization.start(state, origin, {:rename, title})
        end
    end
  end

  @spec do_stop(state()) :: state()
  defp do_stop(state) do
    AgentCommands.abort_agent(state)
  end

  @spec do_thinking(state(), String.t()) :: state()
  defp do_thinking(state, "") do
    AgentCommands.cycle_thinking_level(state)
  end

  defp do_thinking(state, level) do
    AgentCommands.set_thinking_level(state, String.trim(level))
  end

  @spec do_model(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_model(state, "") do
    {:ok, MingaEditor.UI.Picker.AgentModelSource.open(state)}
  end

  defp do_model(state, model) do
    model = String.trim(model)

    # An extension provider is named `id` or `id:model`, or `agent:...` where a catalog model has that name.
    case ProviderChoices.find(Conversations.session(state), model) do
      {:explicit, choice} ->
        {:ok, ConnectionAction.schedule_current(state, ProviderChoices.intent(choice))}

      {:plain, choice} ->
        intent = {:catalog_or_provider, model, ProviderChoices.intent(choice)}
        {:ok, ConnectionAction.schedule_current(state, intent)}

      :unlisted ->
        {:ok,
         NoticeWorkflow.publish(
           state,
           "No agent provider is listed as #{model}. Type /model to see the ones you can switch to."
         )}

      :not_choice ->
        {:ok, AgentCommands.set_model(state, model)}
    end
  end

  @spec do_mcp(state()) :: state()
  defp do_mcp(state) do
    case require_unmoving_session(state) do
      {:ok, session} when node(session) != node() ->
        MingaEditor.Remote.Operation.session(state, session, __MODULE__, {:mcp, session}, fn ->
          active_provider_mcp_status(session)
        end)

      {:ok, session} ->
        emit_system_message(state, mcp_status_message(active_provider_mcp_status(session)))

      _ ->
        emit_system_message(state, mcp_status_message(:error))
    end
  end

  @spec mcp_status_message({:ok, [map()]} | :error) :: String.t()
  defp mcp_status_message(status) do
    enabled = Minga.Extensions.MCP.enabled?()

    case MingaAgent.MCP.ServerConfig.normalize_list(Config.get(:agent_mcp_servers)) do
      {:ok, servers} ->
        servers = servers ++ MingaAgent.MCP.ServerRegistry.configs()

        case servers do
          [] ->
            "MCP extension: #{mcp_enabled_label(enabled)}\nNo MCP servers configured."

          _servers ->
            lines =
              Enum.map(mcp_live_or_configured_status(status, servers), &mcp_server_status_line/1)

            "MCP extension: #{mcp_enabled_label(enabled)}\n" <> Enum.join(lines, "\n")
        end

      {:error, reason} ->
        "MCP extension: #{mcp_enabled_label(enabled)}\nConfig error: #{reason}"
    end
  rescue
    error ->
      message = "MCP status unavailable: #{Exception.message(error)}"
      Minga.Log.warning(:agent, message)
      message
  catch
    :exit, reason ->
      message = "MCP status unavailable: #{inspect(reason)}"
      Minga.Log.warning(:agent, message)
      message
  end

  @spec mcp_enabled_label(boolean()) :: String.t()
  defp mcp_enabled_label(true), do: "enabled"
  defp mcp_enabled_label(false), do: "disabled"

  @spec mcp_live_or_configured_status({:ok, [map()]} | :error, [MingaAgent.MCP.ServerConfig.t()]) ::
          [map()]
  defp mcp_live_or_configured_status(status, servers) do
    case status do
      {:ok, statuses} ->
        statuses

      :error ->
        Enum.map(
          servers,
          &%{
            "name" => &1.name,
            "source" => mcp_source_label(&1),
            "status" => "not_started",
            "error" => nil
          }
        )
    end
  end

  @spec active_provider_mcp_status(pid()) :: {:ok, [map()]} | :error
  defp active_provider_mcp_status(session) do
    # minga:allow-blocking — remote MCP inspection runs on a peer worker; local inspection is a one-shot user action.
    with provider when is_pid(provider) <- Session.get_provider(session),
         {:ok, %{mcp_status: status}} <- MingaAgent.Providers.Native.get_state(provider) do
      {:ok, status}
    else
      _other -> :error
    end
  catch
    :exit, _ -> :error
  end

  @spec mcp_server_status_line(map()) :: String.t()
  defp mcp_server_status_line(%{
         "name" => name,
         "source" => source,
         "status" => "errored",
         "error" => error
       }) do
    "- #{name} [#{source}]: errored#{mcp_error_suffix(error)}"
  end

  defp mcp_server_status_line(%{"name" => name, "status" => "errored", "error" => error}) do
    "- #{name}: errored#{mcp_error_suffix(error)}"
  end

  defp mcp_server_status_line(%{"name" => name, "source" => source, "status" => status}) do
    "- #{name} [#{source}]: #{status}"
  end

  defp mcp_server_status_line(%{"name" => name, "status" => status}) do
    "- #{name}: #{status}"
  end

  @spec mcp_source_label(MingaAgent.MCP.ServerConfig.t()) :: String.t()
  defp mcp_source_label(%MingaAgent.MCP.ServerConfig{source: :config}), do: "config"
  defp mcp_source_label(%MingaAgent.MCP.ServerConfig{source: :builtin}), do: "builtin"

  defp mcp_source_label(%MingaAgent.MCP.ServerConfig{source: {:bundle, name}}),
    do: "bundle:#{name}"

  defp mcp_source_label(%MingaAgent.MCP.ServerConfig{source: {:extension, name}}),
    do: "extension:#{name}"

  @spec mcp_error_suffix(String.t() | nil) :: String.t()
  defp mcp_error_suffix(nil), do: ""
  defp mcp_error_suffix(error), do: " (#{error})"

  @spec do_trust(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_trust(state, args) do
    args
    |> String.trim()
    |> String.split(" ", parts: 2, trim: true)
    |> do_trust_parts(state)
  end

  defp do_trust_parts(["list"], state),
    do:
      session_action(state, fn session ->
        {:message, trust_list_message(trust_entries(session))}
      end)

  defp do_trust_parts(["revoke", raw], state) do
    name = String.trim(raw)

    session_action(state, fn session, target ->
      case Integer.parse(name) do
        {number, ""} ->
          revoke_numbered(session, number, target)

        _ ->
          :ok = Session.revoke_tool_trust(session, name)
          {:message, "Trust cleared for #{name}"}
      end
    end)
  end

  defp do_trust_parts(["clear"], state) do
    session_action(state, fn session ->
      :ok = Session.revoke_tool_trust(session, :all)

      {:message,
       "All session trust cleared. Rules saved for this project stay; remove them with /trust revoke <number>."}
    end)
  end

  defp do_trust_parts(_parts, _state),
    do: {:error, "Usage: /trust list|revoke <number or tool-name>|clear"}

  @typep trust_entry ::
           {:session, String.t(), Session.trust_scope()}
           | {:project, String.t(), MingaAgent.ShellRules.Rule.t()}

  # Session trust (tools, exact commands and command rules) then the rules saved for this project, in a stable order
  # so `/trust revoke <number>` names what `/trust list` showed.
  @spec trust_entries(pid()) :: [trust_entry()]
  defp trust_entries(session) do
    # minga:allow-blocking — Editor, user-run /trust; one-shot read
    session_entries =
      session
      |> Session.list_tool_trust()
      |> Enum.sort_by(fn {key, _scope} -> key end)
      |> Enum.map(fn {key, scope} -> {:session, key, scope} end)

    # minga:allow-blocking — Editor, user-run /trust; one-shot read
    project_entries = session_project_entries(session)

    session_entries ++ project_entries
  end

  @spec session_project_entries(pid()) :: [trust_entry()]
  defp session_project_entries(session) do
    folder = Session.working_folder(session)

    if MingaAgent.WorkingFolder.project_config_allowed?(folder) do
      load_project_trust_entries(session, MingaAgent.WorkingFolder.root(folder))
    else
      []
    end
  end

  @spec load_project_trust_entries(pid(), String.t() | nil) :: [trust_entry()]
  defp load_project_trust_entries(_, nil), do: []

  defp load_project_trust_entries(session, root) do
    opts = project_rules_opts(session)

    case project_rules(session, :load, [root, opts]) do
      {:ok, rules} -> Enum.map(rules, &{:project, root, &1})
      {:error, _reason} -> []
    end
  end

  @spec project_rules_opts(pid()) :: keyword()
  defp project_rules_opts(session) do
    case Session.consent_store(session) do
      store when is_binary(store) -> [store_path: store]
      nil -> []
    end
  end

  defp project_rules(session, action, args) when node(session) == node(),
    do: apply(MingaAgent.ProjectRules, action, args)

  defp project_rules(session, action, args),
    do: :erpc.call(node(session), MingaAgent.ProjectRules, action, args, 5_000)

  defp revoke_numbered(session, number, target) do
    entry = Enum.at(trust_entries(session), number - 1)

    with :ok <- Minga.Distribution.Work.authorize(target),
         do: revoke_entry(session, number, entry)
  end

  defp revoke_entry(session, number, entry) do
    case entry do
      _missing when number < 1 ->
        {:error, "No trust entry #{number}. /trust list shows the numbers."}

      {:session, key, _scope} ->
        :ok = Session.revoke_tool_trust(session, key)
        {:message, "Trust cleared for #{trust_name(key)}"}

      {:project, root, rule} ->
        # minga:allow-blocking — Editor, user-run /trust revoke; one-shot write through the rules file's owner
        opts = project_rules_opts(session)

        case project_rules(session, :remove, [root, rule, opts]) do
          {:ok, _left} ->
            {:message, "Removed from this project: #{MingaAgent.ShellRules.Rule.describe(rule)}"}

          {:error, reason} ->
            {:error, "Could not remove the rule: #{inspect(reason)}"}
        end

      nil ->
        {:error, "No trust entry #{number}. /trust list shows the numbers."}
    end
  end

  @spec trust_list_message([trust_entry()]) :: String.t()
  defp trust_list_message([]), do: "No trusted tools or command rules"

  defp trust_list_message(entries) do
    lines =
      entries
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {entry, number} -> "#{number}. #{trust_entry_line(entry)}" end)

    "Trusted:\n#{lines}\nTurn trust is cleared when the current response finishes or errors. " <>
      "Remove one with /trust revoke <number>."
  end

  @spec trust_entry_line(trust_entry()) :: String.t()
  defp trust_entry_line({:session, key, scope}), do: "#{trust_name(key)} (#{scope})"

  defp trust_entry_line({:project, _root, rule}),
    do: "#{MingaAgent.ShellRules.Rule.describe(rule)} (always, this project)"

  # A command rule's key is data, so it is listed by what it trusts.
  @spec trust_name(String.t()) :: String.t()
  defp trust_name(key) do
    with :error <- MingaAgent.ShellRules.Rule.from_key(key),
         :error <- MingaAgent.Session.TurnExecution.shell_access_key(key) do
      key
    else
      {:ok, rule} ->
        "commands like #{MingaAgent.ShellRules.Rule.describe(rule)}"

      {:ok, command, access} ->
        "shell:#{command} #{MingaAgent.Tools.SandboxPolicy.Access.describe(access, nil)}"
    end
  end

  @spec do_help(state()) :: state()
  defp do_help(state) do
    help_text =
      commands()
      |> Enum.map_join("\n", &help_line/1)

    if MingaEditor.State.Conversations.session(state) do
      Session.add_system_message(
        MingaEditor.State.Conversations.session(state),
        "Available commands:\n#{help_text}"
      )
    end

    NoticeWorkflow.publish(state, "Commands listed in chat")
  end

  @spec help_line(command()) :: String.t()
  defp help_line(%Command{name: name, description: description, usage: nil}),
    do: "  /#{name} — #{description}"

  defp help_line(%Command{name: name, description: description, usage: usage}),
    do: "  /#{name} — #{description}: #{usage}"

  @spec do_plan(state()) :: {:ok, state()} | {:error, String.t()}
  defp do_plan(state) do
    with {:ok, session} <- require_session(state) do
      :ok = Session.request_enter_plan(session)

      state =
        state
        |> TraditionalWorkflow.install_agent_status(:plan)
        |> NoticeWorkflow.publish("Plan mode enabled")

      {:ok, state}
    end
  end

  @spec do_exec(state()) :: {:ok, state()} | {:error, String.t()}
  defp do_exec(state) do
    with {:ok, session} <- require_session(state) do
      :ok = Session.request_enter_exec(session)

      state =
        state
        |> TraditionalWorkflow.install_agent_status(:idle)
        |> NoticeWorkflow.publish("Execution mode enabled")

      {:ok, state}
    end
  end

  @spec do_resume(state(), String.t() | nil) :: state()
  defp do_resume(state, nil), do: do_sessions(state)

  defp do_resume(state, config_dir),
    do: MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.open(state, config_dir: config_dir)

  @spec do_sessions(state()) :: state()
  defp do_sessions(state),
    do: MingaEditor.KeyDispatch.dispatch_command(state, :agent_session_history)

  # ── Auth command ─────────────────────────────────────────────────────────────

  @doc "Formats and emits the current API key status for `/auth`."
  @spec auth_status(state(), keyword()) :: state()
  def auth_status(state, opts \\ []) do
    snapshot = Keyword.get_lazy(opts, :snapshot, &Credentials.snapshot/0)
    statuses = Credentials.status(snapshot)

    lines =
      Enum.map_join(statuses, "\n", fn s ->
        icon = auth_status_icon(s)
        source_hint = format_source_hint(s)
        url_hint = dashboard_url_hint(s.provider)
        "  #{icon} #{provider_display_name(s.provider)}#{source_hint}#{url_hint}"
      end)

    message =
      "API key status:\n#{lines}\n\nUse /auth <provider> to open a masked key prompt.\nUse /auth revoke <provider> to remove a stored key."

    emit_system_message(state, message)
  end

  @spec do_auth(state(), String.t()) :: state()
  defp do_auth(state, ""), do: auth_status(state)

  defp do_auth(state, args) do
    case auth_args(args) do
      ["revoke", provider] ->
        do_auth_revoke(state, String.downcase(provider))

      ["revoke"] ->
        emit_system_message(
          state,
          "Usage: /auth revoke <provider>\nProviders: #{Enum.join(Credentials.known_providers(), ", ")}"
        )

      [provider] ->
        ConnectionSetup.start_current(state, String.downcase(provider))

      _inline_or_extra_args ->
        emit_system_message(
          state,
          "Enter /auth <provider> without the key to open the masked prompt."
        )
    end
  end

  @spec auth_args(String.t()) :: [String.t()]
  defp auth_args(args), do: args |> String.trim() |> String.split(" ", parts: 3)

  @spec revoke_providers() :: [String.t()]
  defp revoke_providers, do: ["openai_codex" | Credentials.known_providers()]

  @spec do_auth_revoke(state(), String.t()) :: state()
  defp do_auth_revoke(state, "openai_codex") do
    case Credentials.revoke("openai_codex") do
      :ok ->
        emit_system_message(state, "ChatGPT disconnected.")

      {:error, :oauth_file_busy} ->
        emit_system_message(state, "Retry disconnect after refresh.")

      {:error, reason} ->
        emit_system_message(state, "✗ Failed to revoke: #{inspect(reason)}")
    end
  end

  defp do_auth_revoke(state, provider) do
    if provider in Credentials.known_providers() do
      case Credentials.revoke(provider) do
        :ok ->
          emit_system_message(
            state,
            "✓ #{String.capitalize(provider)} API key removed from credentials file.\nNote: if the key is also set via environment variable (#{Credentials.env_var_for(provider)}), it will still be used."
          )

        {:error, reason} ->
          emit_system_message(state, "✗ Failed to revoke key: #{inspect(reason)}")
      end
    else
      emit_system_message(
        state,
        "Choose a supported provider to revoke: #{Enum.join(revoke_providers(), ", ")}."
      )
    end
  end

  # ── /login ─────────────────────────────────────────────────────────────────

  @spec do_login(state(), String.t()) :: state()
  defp do_login(state, args) do
    args
    |> login_args()
    |> do_login_args(state)
  end

  @spec login_args(String.t()) :: [String.t()]
  defp login_args(args) do
    args
    |> String.trim()
    |> String.split(" ", parts: 4, trim: true)
  end

  @spec do_login_args([String.t()], state()) :: state()
  defp do_login_args([], state), do: start_oauth_flow(state)
  defp do_login_args(["openai"], state), do: start_oauth_flow(state)
  defp do_login_args(["--manual"], state), do: start_manual_oauth_flow(state)
  defp do_login_args(["openai", "--manual"], state), do: start_manual_oauth_flow(state)

  defp do_login_args(["--complete", ref, pasted], state),
    do: complete_manual_oauth_flow(state, ref, pasted)

  defp do_login_args(["openai", "--complete", ref, pasted], state),
    do: complete_manual_oauth_flow(state, ref, pasted)

  defp do_login_args(_args, state) do
    emit_system_message(
      state,
      "Usage: /login, /login --manual, or /login --complete <ref> <redirect-url-or-code>. Only OpenAI is supported."
    )
  end

  @spec start_oauth_flow(state()) :: state()
  defp start_oauth_flow(state) do
    case MingaEditor.State.Conversations.session(state) do
      session when is_pid(session) and node(session) != node() ->
        start_remote_browser_oauth(state, session)

      _local ->
        ConnectionSetup.start_current(state, :oauth_browser)
    end
  end

  @doc "Starts manual OAuth sign-in on the active remote session (keeping direct remote sign-in available)."
  @spec execute_remote_manual_login(state()) :: state()
  def execute_remote_manual_login(state), do: start_manual_oauth_flow(state)

  @doc "Runs local-browser-assisted OpenAI OAuth for an attached remote session driver, falling back to manual instructions if local callback binding or browser launch fails."
  @spec run_remote_browser_oauth(
          SessionClient.Attachment.t() | nil,
          keyword()
        ) :: :ok
  def run_remote_browser_oauth(driver, opts \\ []) when is_list(opts) do
    flow_fun = Keyword.get(opts, :flow_fun, &MingaAgent.OAuth.Flow.run_external_browser_flow/3)
    flow_opts = Keyword.get(opts, :flow_opts, [])
    begin_fun = fn port -> SessionClient.drive(driver, {:begin_oauth, port}) end

    complete_fun = fn ref, pasted ->
      SessionClient.drive(driver, {:complete_oauth, ref, pasted})
    end

    case flow_fun.(begin_fun, complete_fun, flow_opts) do
      {:ok, :openai} ->
        deliver_oauth_system_message(driver, "ChatGPT subscription connected.", :info)

      {:error, reason} ->
        handle_remote_browser_oauth_error(driver, reason)
    end
  end

  @doc "Starts local-browser-assisted OAuth sign-in on the active remote session."
  @spec execute_remote_browser_login(state(), keyword()) :: state()
  def execute_remote_browser_login(state, opts \\ []) when is_list(opts) do
    case MingaEditor.State.Conversations.session(state) do
      session when is_pid(session) and node(session) != node() ->
        start_remote_browser_oauth(state, session, opts)

      _local ->
        ConnectionSetup.start_current(state, :oauth_browser)
    end
  end

  # Covers begin_oauth (10s) + browser launch (5s) + callback wait (120s) + complete_oauth (15s) + margin.
  @remote_oauth_work_timeout_ms 155_000

  @spec start_remote_browser_oauth(state(), pid(), keyword()) :: state()
  defp start_remote_browser_oauth(state, session, opts \\ []) do
    case SessionClient.driver(state, session) do
      nil ->
        NoticeWorkflow.publish(
          state,
          "Remote session is not attached as a driver. Reattach before running /login."
        )

      driver ->
        work_result =
          Minga.Distribution.Work.child(
            SessionClient.target(driver, session),
            fn -> run_remote_browser_oauth(driver, opts) end,
            timeout: @remote_oauth_work_timeout_ms
          )

        case work_result do
          {:ok, _pid} ->
            NoticeWorkflow.publish(state, "Opening browser for remote ChatGPT sign-in…")

          {:error, :disconnected} ->
            NoticeWorkflow.publish(
              state,
              "Remote server is disconnected. Reconnect before running /login."
            )

          {:error, _reason} ->
            NoticeWorkflow.publish(state, "Could not start remote ChatGPT sign-in right now.")
        end
    end
  end

  @spec handle_remote_browser_oauth_error(
          SessionClient.Attachment.t() | nil,
          MingaAgent.OAuth.Flow.external_error()
        ) :: :ok
  defp handle_remote_browser_oauth_error(driver, reason)
       when reason in [:ports_unavailable, :browser_launch_failed, {:begin_failed, :unsupported}] do
    fallback_remote_manual_oauth(driver, manual_fallback_prefix(reason))
  end

  defp handle_remote_browser_oauth_error(driver, {:server_start_failed, _port} = reason) do
    fallback_remote_manual_oauth(driver, manual_fallback_prefix(reason))
  end

  defp handle_remote_browser_oauth_error(driver, :already_in_progress) do
    deliver_oauth_system_message(
      driver,
      "Another OpenAI sign-in is already in progress. Finish it first or run /login --manual.",
      :error
    )
  end

  defp handle_remote_browser_oauth_error(driver, :timeout) do
    deliver_oauth_system_message(
      driver,
      "Remote ChatGPT sign-in timed out. Run /login to try again, or /login --manual.",
      :error
    )
  end

  defp handle_remote_browser_oauth_error(driver, :cancelled) do
    deliver_oauth_system_message(driver, "Remote ChatGPT sign-in cancelled.", :info)
  end

  defp handle_remote_browser_oauth_error(driver, :authorization_denied) do
    deliver_oauth_system_message(
      driver,
      "Authorization was denied or failed. Run /login to try again.",
      :error
    )
  end

  defp handle_remote_browser_oauth_error(driver, :invalid_authorize_url) do
    deliver_oauth_system_message(
      driver,
      "Remote server returned an invalid OpenAI authorization URL.",
      :error
    )
  end

  defp handle_remote_browser_oauth_error(driver, _reason) do
    deliver_oauth_system_message(
      driver,
      "Could not complete remote ChatGPT sign-in. Run /login to try again, or /login --manual.",
      :error
    )
  end

  @spec fallback_remote_manual_oauth(SessionClient.Attachment.t() | nil, String.t()) :: :ok
  defp fallback_remote_manual_oauth(driver, prefix) do
    case SessionClient.drive(driver, :begin_oauth) do
      {:ok, url, ref} ->
        deliver_oauth_system_message(
          driver,
          "#{prefix}\n\n#{manual_login_message(url, ref)}",
          :info
        )

      {:error, _reason} ->
        deliver_oauth_system_message(driver, "Could not start remote sign-in.", :error)
    end
  end

  @spec manual_fallback_prefix(term()) :: String.t()
  defp manual_fallback_prefix(:ports_unavailable),
    do: "Local OAuth callback ports (1455 and 1457) are busy; falling back to manual sign-in."

  defp manual_fallback_prefix(:browser_launch_failed),
    do: "Could not open your local browser; falling back to manual sign-in."

  defp manual_fallback_prefix({:server_start_failed, _port}),
    do: "Could not start the local OAuth callback server; falling back to manual sign-in."

  defp manual_fallback_prefix({:begin_failed, :unsupported}),
    do:
      "Remote server does not support fallback callback port 1457 yet; falling back to manual sign-in."

  @spec start_manual_oauth_flow(state()) :: state()
  defp start_manual_oauth_flow(state) do
    case MingaEditor.State.Conversations.session(state) do
      session when is_pid(session) and node(session) != node() ->
        start_remote_manual_oauth(state, session)

      _local ->
        ConnectionSetup.start_current(state, :oauth_manual)
    end
  end

  @spec start_remote_manual_oauth(state(), pid()) :: state()
  defp start_remote_manual_oauth(state, session) do
    state =
      NoticeWorkflow.publish(
        state,
        "Starting manual ChatGPT sign-in..."
      )

    driver = SessionClient.driver(state, session)

    Minga.Distribution.Work.child(SessionClient.target(driver, session), fn ->
      case SessionClient.drive(driver, :begin_oauth) do
        {:ok, url, ref} ->
          deliver_oauth_system_message(driver, manual_login_message(url, ref), :info)

        {:error, _reason} ->
          deliver_oauth_system_message(driver, "Could not start remote sign-in.", :error)
      end
    end)

    state
  end

  @spec complete_manual_oauth_flow(state(), String.t(), String.t()) :: state()
  defp complete_manual_oauth_flow(state, ref, pasted) do
    case MingaEditor.State.Conversations.session(state) do
      session when is_pid(session) and node(session) != node() ->
        complete_remote_manual_oauth(state, session, ref, pasted)

      _local ->
        NoticeWorkflow.publish(
          state,
          "Use the masked OpenAI authorization prompt in Models and connections."
        )
    end
  end

  @spec complete_remote_manual_oauth(state(), pid(), String.t(), String.t()) :: state()
  defp complete_remote_manual_oauth(state, session, ref, pasted) do
    state =
      NoticeWorkflow.publish(
        state,
        "Completing manual ChatGPT sign-in..."
      )

    driver = SessionClient.driver(state, session)

    Minga.Distribution.Work.child(SessionClient.target(driver, session), fn ->
      case SessionClient.drive(driver, {:complete_oauth, ref, pasted}) do
        {:ok, :openai} ->
          deliver_oauth_system_message(
            driver,
            "ChatGPT subscription connected.",
            :info
          )

        {:error, _reason} ->
          deliver_oauth_system_message(
            driver,
            "Login failed. Start a new login and paste the callback URL from that attempt.",
            :error
          )
      end
    end)

    state
  end

  @spec deliver_oauth_system_message(
          SessionClient.Attachment.t() | nil,
          String.t(),
          :info | :error
        ) :: :ok
  defp deliver_oauth_system_message(driver, message, level) do
    _ = SessionClient.drive(driver, {:system_message, message, level})
    :ok
  end

  @spec manual_login_message(String.t(), String.t()) :: String.t()
  defp manual_login_message(url, ref) do
    "Open this URL to sign in:\n#{url}\n\nAfter approving, paste the redirect back with:\n/login --complete #{ref} <redirect-url-or-code>"
  end

  @spec do_instructions(state()) :: state()
  @spec do_system_prompt(state()) :: state()
  defp do_system_prompt(state) do
    # Rebuild the system prompt from the same logic the provider uses.
    # This gives a faithful view of what the model sees.
    root = detect_project_root()
    instructions = Instructions.assemble(root, nil, consent_opts(state))

    custom_base = read_config_string(:agent_system_prompt)
    append = read_config_string(:agent_append_system_prompt)

    summary_parts = [
      "**Base prompt:** #{if custom_base == "", do: "(default)", else: "custom"}",
      if(instructions,
        do:
          "**Instructions:** #{Plural.count(String.length(instructions), "char", "chars")} from AGENTS.md files",
        else: nil
      ),
      if(append != "",
        do: "**Append:** #{Plural.count(String.length(append), "char", "chars")} from config",
        else: nil
      )
    ]

    summary = Enum.reject(summary_parts, &is_nil/1) |> Enum.join("\n")

    emit_system_message(
      state,
      "System prompt assembly:\n\n#{summary}\n\nUse /instructions to see loaded instruction files."
    )
  end

  @spec read_config_string(atom()) :: String.t()
  defp read_config_string(key) do
    case Config.get(key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  rescue
    _ -> ""
  catch
    :exit, _ -> ""
  end

  @spec do_continue(state()) :: {:ok, state()} | {:error, String.t()}
  defp do_continue(state) do
    session_action(state, fn session ->
      case Session.continue(session) do
        :ok -> {:message, "Continuing from interrupted response..."}
        {:error, {:conversation_read_only, _line}} -> :ok
        {:error, reason} -> {:error, "Could not continue: #{ErrorWords.describe(reason)}"}
      end
    end)
  end

  @spec do_export(state(), :markdown | :html) :: {:ok, state()} | {:error, String.t()}
  defp do_export(state, format) do
    root = detect_project_root()

    session_action(state, fn session, destination ->
      # minga:allow-blocking — session_action isolates the remote transcript read from the Editor.
      messages = Session.messages(session)
      model = export_model_identity(session)

      with :ok <- Minga.Distribution.Work.authorize(destination),
           {:ok, path} <-
             SessionExport.export_to_file(messages,
               project_root: root,
               model: model,
               format: format
             ) do
        {:message, "Session exported to ./#{Path.relative_to(path, root)}"}
      end
    end)
  end

  @spec export_model_identity(pid()) :: String.t()
  defp export_model_identity(session) do
    # minga:allow-blocking — Editor, user-run /export; one-shot model read
    case Session.model_selection(session) do
      %ModelSelection{} = selection ->
        route = selection.route
        execution = route.execution

        "#{ModelSelection.id(selection)} · #{route.model_provider}/#{execution.provider_model_id} via #{execution.wire_protocol}"

      nil ->
        "unknown"
    end
  catch
    :exit, reason ->
      Minga.Log.warning(
        :agent,
        "Session export could not read active model selection from #{inspect(session)}: #{inspect(reason)}"
      )

      "unknown"
  end

  @spec parse_skill_command(String.t()) ::
          {:activate, String.t()} | {:deactivate, String.t()} | :not_skill
  defp parse_skill_command(cmd) do
    case String.split(cmd, ":", parts: 3) do
      ["skill", "off", name] when name != "" -> {:deactivate, name}
      ["skill", name] when name != "" -> {:activate, name}
      _ -> :not_skill
    end
  end

  @spec do_skills(state()) :: state()
  defp do_skills(state) do
    case remote_skills_target(state) do
      {_, session} when node(session) != node() ->
        MingaEditor.Remote.Operation.session(state, session, __MODULE__, {:skills, session}, fn ->
          # minga:allow-blocking — the peer worker owns this call, not the Editor or Ingest.
          Session.list_skills(session)
        end)

      {conversation_id, session} ->
        request_remote_skills(conversation_id, session)
        state

      nil ->
        root = skills_project_root(state)
        summary = Skills.summary(root, consent_opts(state))
        emit_system_message(state, summary)
    end
  end

  @doc "Publishes a skills report received asynchronously from a remote session."
  @spec apply_skills_report(state(), pid(), {:ok, [map()], [String.t()]} | {:error, term()}) ::
          state()
  def apply_skills_report(state, session, result) when is_pid(session) do
    {message, level} =
      case result do
        {:ok, skills, _active} when is_list(skills) ->
          {Skills.format_summary(skills), :info}

        {:error, _reason} ->
          {"Remote skills list is unavailable.", :error}
      end

    deliver_system_message(state, session, message, level)
    publish_first_line(state, message)
  end

  @spec remote_skills_target(state()) :: {String.t(), pid()} | nil
  defp remote_skills_target(%MingaEditor.State{last_conversation: id} = state)
       when is_binary(id) do
    case Conversations.fetch(state, id) do
      {:ok, %{remote_session: %MingaEditor.State.Conversation.RemoteSession{}, session: session}}
      when is_pid(session) ->
        {id, session}

      _ ->
        nil
    end
  end

  defp remote_skills_target(_state), do: nil

  @spec request_remote_skills(String.t(), pid()) :: :ok
  defp request_remote_skills(conversation_id, session) do
    editor = self()

    _ =
      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
        result =
          try do
            # minga:allow-blocking — runs inside Task.Supervisor.start_child off the editor process
            Session.list_skills(session)
          catch
            :exit, _ -> {:error, :unavailable}
          end

        send(editor, {:remote_skills_report, conversation_id, session, result})
      end)

    :ok
  end

  @spec skills_project_root(state()) :: String.t() | nil
  defp skills_project_root(%MingaEditor.State{last_conversation: id} = state)
       when is_binary(id) do
    case Conversations.fetch(state, id) do
      {:ok, %{project_root: root}} when is_binary(root) -> root
      _ -> detect_project_root()
    end
  end

  defp skills_project_root(_state), do: detect_project_root()

  @spec do_activate_skill(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_activate_skill(state, name) do
    session_action(state, fn session ->
      case Session.activate_skill(session, name) do
        {:ok, skill} -> {:message, "Loaded skill: #{skill.name} — #{skill.description}"}
        {:error, reason} -> {:error, ErrorWords.describe(reason)}
      end
    end)
  end

  @spec do_deactivate_skill(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_deactivate_skill(state, name) do
    session_action(state, fn session ->
      case Session.deactivate_skill(session, name) do
        :ok -> {:message, "Deactivated skill: #{name}"}
        {:error, reason} -> {:error, ErrorWords.describe(reason)}
      end
    end)
  end

  @spec do_budget(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_budget(state, value) do
    session_action(state, fn session, target ->
      provider = get_provider(session)
      with :ok <- Minga.Distribution.Work.authorize(target), do: budget(provider, value)
    end)
  end

  defp budget(provider, "") do
    with {:ok, budget} <- GenServer.call(provider, :get_budget),
         do: {:message, format_budget_status(budget)}
  end

  defp budget(provider, "off") do
    :ok = GenServer.call(provider, {:set_max_cost, nil})
    {:message, "Cost budget disabled."}
  end

  defp budget(provider, amount_str) do
    case Float.parse(String.trim(amount_str) |> String.trim_leading("$")) do
      {amount, _} when amount > 0 ->
        :ok = GenServer.call(provider, {:set_max_cost, amount})
        formatted = :erlang.float_to_binary(amount, decimals: 2)
        {:message, "Cost budget set to $#{formatted} for this session."}

      _ ->
        {:error, "Invalid amount. Use /budget <number> (e.g., /budget 5.00)"}
    end
  end

  @spec format_budget_status(map()) :: String.t()
  defp format_budget_status(budget) do
    spent = :erlang.float_to_binary(budget.session_cost, decimals: 2)

    limit_text =
      case budget.max_cost do
        nil -> "no limit"
        amount -> "$#{:erlang.float_to_binary(amount + 0.0, decimals: 2)}"
      end

    "Session budget:\n" <>
      "  Spent: $#{spent}\n" <>
      "  Limit: #{limit_text}\n" <>
      "  Max turns per prompt: #{budget.max_turns}\n\n" <>
      "Use /budget <amount> to set a limit, /budget off to disable."
  end

  # Gets the provider pid from the session. Used for direct GenServer calls
  # to provider-specific features (budget, etc.) that aren't in the Provider behaviour.
  # Consider adding get_budget/1 and set_budget/2 to the Provider behaviour
  # so slash commands don't need to reach past the Session abstraction.
  @spec get_provider(pid()) :: pid() | nil
  defp get_provider(session_pid) do
    # The session stores the provider pid in its state. We need to access it.
    # Since Session doesn't expose this directly, we'll use the session's internal
    # forwarding. For now, we add a get_provider call to Session.
    # minga:allow-blocking — Editor, user-run provider slash commands; one-shot pid read
    Session.get_provider(session_pid)
  end

  # The Session shows the running line, then the summary or the failure, in the transcript, so
  # the editor only casts the compaction request and never waits on the session mailbox.
  @spec do_compact(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_compact(state, args) do
    focus = if String.trim(args) == "", do: nil, else: String.trim(args)

    with {:ok, session} <- require_session(state) do
      :ok = Session.request_compact(session, focus: focus, reply_to: self())
      {:ok, state}
    end
  end

  @spec do_context(state()) :: {:ok, state()} | {:error, String.t()}
  defp do_context(state) do
    with {:ok, session} <- require_session(state) do
      draft = MingaEditor.Agent.SessionDetails.draft_input(state)
      :ok = Session.request_context_usage(session, self(), draft: draft)
      {:ok, state}
    end
  end

  @spec do_usage(state()) :: {:ok, state()} | {:error, String.t()}
  defp do_usage(state) do
    with {:ok, session} <- require_session(state) do
      draft = MingaEditor.Agent.SessionDetails.draft_input(state)
      :ok = Session.request_usage_summary(session, self(), draft: draft)
      {:ok, state}
    end
  end

  @doc "Publishes a context usage report received asynchronously from `session`."
  @spec apply_context_usage(state(), pid(), Session.context_usage()) :: state()
  def apply_context_usage(state, session, usage) when is_pid(session) do
    message = context_report(usage)
    deliver_system_message(state, session, message, :info)
    publish_first_line(state, message)
  end

  @doc "Appends a system message to `session` through its remote driver when attached remotely or via local cast."
  @spec deliver_system_message(state(), pid(), String.t(), :info | :error) :: :ok
  def deliver_system_message(state, session, message, level \\ :info)
      when is_pid(session) and is_binary(message) and level in [:info, :error] do
    case SessionClient.driver(state, session) do
      %SessionClient.Attachment{} = driver ->
        _ =
          Minga.Distribution.Work.child(SessionClient.target(driver, session), fn ->
            _ = SessionClient.drive(driver, {:system_message, message, level})
          end)

        :ok

      nil ->
        Session.add_system_message(session, message, level)
    end
  end

  @doc "Formats what `/context` prints: the total against the window, its reported and estimated parts, and the compaction threshold."
  @spec context_report(Session.context_usage()) :: String.t()
  def context_report(usage) do
    total =
      case usage.context_window do
        nil ->
          "Context: #{delimit(usage.tokens)} tokens. This model's context limit is unknown, so automatic compaction cannot run."

        window ->
          "Context: #{delimit(usage.tokens)} of #{delimit(window)} tokens (#{div(usage.tokens * 100, window)}%)."
      end

    parts =
      if usage.reported? do
        "#{delimit(usage.reported_tokens)} reported by the provider for the last response, plus #{delimit(usage.estimated_tokens)} estimated for #{plural(usage.estimated_messages, "newer message")}."
      else
        "All #{delimit(usage.tokens)} are estimated (characters / 4) across #{plural(usage.messages, "message")}, because no provider-reported usage is current."
      end

    breakdown =
      case usage do
        %{prefix_available?: false} ->
          "Pre-send breakdown: instructions and tool declarations unavailable before the first send."

        %{
          instructions_tokens: instr,
          tool_schemas_tokens: tools,
          history_tokens: hist,
          draft_tokens: draft
        } ->
          headroom =
            case Map.get(usage, :headroom_tokens) do
              n when is_integer(n) -> ", #{delimit(n)} remaining headroom"
              nil -> ""
            end

          "Pre-send breakdown (estimated): #{delimit(instr)} instructions, #{delimit(tools)} tool declarations, #{delimit(hist)} history, #{delimit(draft)} unsent draft#{headroom}."

        _other ->
          nil
      end

    threshold =
      case {usage.compacts_above, usage.auto_compaction?} do
        {nil, _enabled} ->
          nil

        {above, true} ->
          "Compacts automatically above #{delimit(above)} tokens (#{delimit(usage.reserve_tokens)} reserved for the response)."

        {above, false} ->
          "Automatic compaction is off; /compact would make room above #{delimit(above)} tokens."
      end

    [total, parts, breakdown, threshold] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
  end

  @spec delimit(non_neg_integer()) :: String.t()
  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  @spec plural(non_neg_integer(), String.t()) :: String.t()
  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"

  @spec do_memory(state(), String.t(), String.t() | nil) :: {:ok, state()} | {:error, String.t()}
  defp do_memory(state, "", config_dir),
    do: {:ok, emit_system_message(state, Memory.summary(config_dir))}

  defp do_memory(state, args, config_dir) do
    args
    |> String.trim()
    |> String.split(" ", parts: 2)
    |> do_memory_parts(state, config_dir)
  end

  @spec do_memory_parts([String.t()], state(), String.t() | nil) ::
          {:ok, state()} | {:error, String.t()}
  defp do_memory_parts(["add", text], state, config_dir) when text != "" do
    case Memory.append(text, config_dir) do
      :ok -> {:ok, emit_system_message(state, "Saved to memory: #{String.trim(text)}")}
      {:error, reason} -> {:error, "Failed to save memory: #{inspect(reason)}"}
    end
  end

  defp do_memory_parts(["clear"], state, config_dir) do
    case Memory.clear(config_dir) do
      :ok -> {:ok, emit_system_message(state, "Memory cleared.")}
      {:error, reason} -> {:error, "Failed to clear memory: #{inspect(reason)}"}
    end
  end

  defp do_memory_parts(_parts, _state, _config_dir),
    do: {:error, "Usage: /memory, /memory add <text>, /memory clear"}

  @spec do_branch(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_branch(state, "") do
    with {:ok, _session} <- require_unmoving_session(state) do
      {:ok, MingaEditor.UI.Picker.AgentBranchTurnSource.open(state)}
    end
  end

  defp do_branch(state, args) do
    with {:ok, turn_index, focus} <-
           parse_branch_args(args, "Invalid turn number. Use /branch <number>") do
      offer_branch_move(state, {:turn, turn_index}, focus)
    end
  end

  @doc "Offers to branch the active conversation at the exact 0-based `transcript.active` entry index, or resolves a user turn's completed boundary when `entry_id` is given."
  @spec offer_turn_branch(state(), non_neg_integer(), pos_integer() | nil, keyword()) ::
          {:ok, state()} | {:error, String.t()}
  def offer_turn_branch(state, entry_index, entry_id \\ nil, branch_opts \\ [])

  def offer_turn_branch(state, entry_index, nil, _branch_opts)
      when is_integer(entry_index) and entry_index >= 0 do
    offer_branch_move(state, {:turn, entry_index}, nil)
  end

  def offer_turn_branch(state, entry_index, entry_id, branch_opts)
      when is_integer(entry_index) and entry_index >= 0 and is_integer(entry_id) and entry_id > 0 and
             is_list(branch_opts) do
    origin = branch_pane(state)

    session_action(state, fn session, destination ->
      # minga:allow-blocking — session_action runs the remote branch lookup on its admitted peer worker.
      case Session.branch_point_for_turn(session, entry_index, entry_id) do
        {:ok, boundary_index, expected} ->
          opts =
            branch_opts
            |> Keyword.take([:guard, :turn_number])
            |> Keyword.put(:expected, expected)
            |> maybe_put_display_turn(Keyword.get(branch_opts, :turn_number))

          offer_branch_for_session(
            destination,
            session,
            {:turn, boundary_index},
            nil,
            origin,
            opts
          )

        {:error, reason} ->
          {:error, branch_error({:turn, entry_index}, reason)}
      end
    end)
  end

  defp maybe_put_display_turn(opts, turn_number)
       when is_integer(turn_number) and turn_number > 0,
       do: Keyword.put(opts, :display_turn, turn_number)

  defp maybe_put_display_turn(opts, _turn_number), do: opts

  @spec do_branches(state()) :: {:ok, state()} | {:error, String.t()}
  defp do_branches(state) do
    case require_unmoving_session(state) do
      {:ok, session} ->
        session_action(state, session, &branch_listing/1)

      {:error, "No active agent session"} ->
        {:ok, emit_system_message(state, "No active agent session")}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp branch_listing(session) do
    # minga:allow-blocking — session_action runs a remote /branches request on its admitted peer worker.
    with {:ok, listing} <- Session.list_branches(session), do: {:message, "Branches:\n#{listing}"}
  end

  @spec do_switch_branch(state(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp do_switch_branch(_state, ""), do: {:error, "Usage: /switch <branch_number>"}

  defp do_switch_branch(state, args) do
    with {:ok, idx, focus} <-
           parse_branch_args(args, "Invalid branch number. Use /branches to list.") do
      offer_branch_move(state, {:branch, idx}, focus)
    end
  end

  # pi's /tree offer: leaving a branch with work on it asks whether to carry that work over as a
  # summary. Text after the number is the summary's focus and skips the question.
  @spec offer_branch_move(state(), Session.branch_target(), String.t() | nil) ::
          {:ok, state()} | {:error, String.t()}
  defp offer_branch_move(state, target, focus) do
    origin = branch_pane(state)

    session_action(state, fn session, destination ->
      offer_branch_for_session(destination, session, target, focus, origin)
    end)
  end

  defp offer_branch_for_session(destination, session, target, focus, origin, branch_opts \\ []) do
    move_opts = Keyword.take(branch_opts, [:expected, :display_turn])

    # minga:allow-blocking — session_action runs the remote branch offer on its admitted peer worker.
    case Session.branch_leaving(session, target) do
      _ when is_binary(focus) ->
        move_after_lookup(
          destination,
          session,
          target,
          [summarize: true, instructions: focus] ++ move_opts
        )

      {:ok, leaving} when leaving > 0 ->
        {:branch_offer, target, leaving, origin, branch_opts}

      {:ok, 0} ->
        move_after_lookup(destination, session, target, move_opts)

      {:error, reason} ->
        {:error, branch_error(target, reason)}
    end
  end

  defp move_after_lookup(destination, session, target, opts) do
    with :ok <- Minga.Distribution.Work.authorize(destination),
         do: branch_result(session, target, opts)
  end

  @doc """
  Moves the agent conversation to another branch, with or without a summary of the branch being left.

  A move that waits for its summary or a `PreBranchSwitch` hook reports itself in the transcript, so only an immediate move is announced here.
  """
  @spec move_branch(state(), Session.branch_target(), [Session.branch_option()]) ::
          {:ok, state()} | {:error, String.t()}
  def move_branch(state, target, opts),
    do: session_action(state, &branch_result(&1, target, opts))

  defp branch_result(session, target, opts) do
    case {target, branch_move(session, target, opts)} do
      {_target, {:ok, :started}} -> :ok
      {{:turn, _turn}, {:ok, message}} -> {:message, message}
      {{:branch, idx}, :ok} -> {:message, "Switched to branch #{idx}."}
      {target, {:error, reason}} -> {:error, branch_error(target, reason)}
    end
  end

  @spec branch_move(pid(), Session.branch_target(), [Session.branch_option()]) :: term()
  defp branch_move(session, {:turn, turn}, opts), do: Session.branch_at(session, turn, opts)
  defp branch_move(session, {:branch, idx}, opts), do: Session.switch_branch(session, idx, opts)

  @spec branch_error(Session.branch_target(), term()) :: String.t()
  defp branch_error({:turn, _turn}, reason) when is_binary(reason), do: reason

  defp branch_error({:turn, _turn}, reason),
    do: "Could not branch: #{ErrorWords.describe(reason)}"

  defp branch_error({:branch, _idx}, reason),
    do: "Could not switch: #{ErrorWords.describe(reason)}"

  @spec parse_branch_args(String.t(), String.t()) ::
          {:ok, integer(), String.t() | nil} | {:error, String.t()}
  defp parse_branch_args(args, error_message) do
    case Integer.parse(String.trim(args)) do
      {n, rest} ->
        focus = String.trim(rest)
        {:ok, n, if(focus == "", do: nil, else: focus)}

      :error ->
        {:error, error_message}
    end
  end

  @spec require_session(state()) :: {:ok, pid()} | {:error, String.t()}
  defp require_session(state) do
    session = MingaEditor.State.Conversations.session(state)

    if is_pid(session) do
      {:ok, session}
    else
      {:error, "No active agent session"}
    end
  end

  # Multi-step commands need the exact original endpoint after a blocking lookup.
  defp session_action(state, work) when is_function(work, 2) do
    with {:ok, session} <- require_unmoving_session(state) do
      target = SessionClient.target(SessionClient.driver(state, session), session)
      session_action(state, session, &work.(&1, target))
    end
  end

  defp session_action(state, work) do
    with {:ok, session} <- require_unmoving_session(state),
         do: session_action(state, session, work)
  end

  defp session_action(state, session, work) when node(session) == node(),
    do: action_reply(state, work.(session))

  defp session_action(state, session, work) do
    {:ok,
     MingaEditor.Remote.Operation.session(
       state,
       session,
       __MODULE__,
       {:action, session},
       fn -> work.(session) end,
       key: {:command, session}
     )}
  end

  @spec remote_result(state(), term(), term()) :: state()
  def remote_result(state, {kind, session}, reply) do
    if require_unmoving_session(state) == {:ok, session} do
      case {kind, reply} do
        {:mcp, {:ok, _}} ->
          emit_system_message(state, mcp_status_message(reply))

        {:mcp, _} ->
          NoticeWorkflow.publish_failure(state, "Remote MCP status unavailable")

        {:skills, result} ->
          apply_skills_report(state, session, result)

        {:action, result} ->
          apply_remote_action(state, result)
      end
    else
      state
    end
  end

  defp branch_pane(state) do
    windows = state.workspace.windows

    case MingaEditor.State.Windows.active_struct(windows) do
      %{content: {:agent_chat, id}} when id == state.last_conversation ->
        tab = MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)
        {tab && tab.id, windows.active, id}

      _ ->
        nil
    end
  end

  defp apply_remote_action(state, {:branch_offer, _, _, origin} = offer) do
    if not is_nil(origin) and branch_pane(state) == origin and
         MingaEditor.Shell.Traditional.ModalWorkflow.admit_open(state, :picker) == :ok do
      {:ok, next} = action_reply(state, offer)
      next
    else
      state
    end
  end

  defp apply_remote_action(state, {:branch_offer, _, _, origin, _opts} = offer) do
    if not is_nil(origin) and branch_pane(state) == origin and
         MingaEditor.Shell.Traditional.ModalWorkflow.admit_open(state, :picker) == :ok do
      {:ok, next} = action_reply(state, offer)
      next
    else
      state
    end
  end

  defp apply_remote_action(state, result) do
    case action_reply(state, result) do
      {:ok, next} -> next
      {:error, reason} when is_binary(reason) -> NoticeWorkflow.publish_failure(state, reason)
      {:error, _} -> NoticeWorkflow.publish_failure(state, "Remote command unavailable")
    end
  end

  defp action_reply(state, :ok), do: {:ok, state}
  defp action_reply(state, {:message, message}), do: {:ok, emit_system_message(state, message)}

  defp action_reply(state, {:branch_offer, target, leaving, _origin}),
    do: {:ok, MingaEditor.UI.Picker.BranchSummarySource.open(state, target, leaving)}

  defp action_reply(state, {:branch_offer, target, leaving, _origin, branch_opts}),
    do: {:ok, MingaEditor.UI.Picker.BranchSummarySource.open(state, target, leaving, branch_opts)}

  defp action_reply(_, {:error, _} = error), do: error

  @spec require_unmoving_session(state()) :: {:ok, pid()} | {:error, String.t()}
  defp require_unmoving_session(state) do
    with {:ok, session} <- require_session(state) do
      if ProjectMove.moving_session?(state, session) do
        {:error, @move_in_progress_message}
      else
        {:ok, session}
      end
    end
  end

  defp do_instructions(state) do
    root = detect_project_root()
    summary = Instructions.summary(root, nil, consent_opts(state))
    emit_system_message(state, summary)
  end

  @spec consent_opts(state()) :: [store_path: String.t()]
  defp consent_opts(state) do
    case state.interaction.consent_store || Config.consent_store() do
      store when is_binary(store) -> [store_path: store]
      nil -> []
    end
  end

  @spec detect_project_root() :: String.t() | nil
  defp detect_project_root, do: Minga.Project.resolve_root()

  @spec emit_system_message(state(), String.t()) :: state()
  defp emit_system_message(state, message) do
    if session = MingaEditor.State.Conversations.session(state) do
      deliver_system_message(state, session, message, :info)
    end

    publish_first_line(state, message)
  end

  @spec publish_first_line(state(), String.t()) :: state()
  defp publish_first_line(state, message) do
    # Take only the first line for the single-line minibuffer status bar.
    # The full message is visible in the semantic agent transcript via add_system_message.
    first_line = message |> String.split("\n", parts: 2) |> hd() |> String.trim()
    NoticeWorkflow.publish(state, String.slice(first_line, 0, 80))
  end

  @doc "Returns slash commands contributed by loaded extensions."
  @spec dynamic_commands() :: [Command.t()]
  def dynamic_commands do
    built_in_names = MapSet.new(Enum.map(@commands, & &1.name))

    SlashCommandRegistry.commands()
    |> Enum.reject(&MapSet.member?(built_in_names, &1.name))
  end

  # ── Dynamic command dispatch ───────────────────────────────────────────────

  @spec dispatch_dynamic(state(), String.t(), String.t()) :: {:ok, state()} | {:error, String.t()}
  defp dispatch_dynamic(state, cmd_name, args) do
    case Enum.find(dynamic_commands(), fn c -> c.name == cmd_name end) do
      nil -> {:error, "Unknown command: /#{cmd_name}"}
      cmd -> execute_dynamic_command(state, cmd, args)
    end
  end

  @spec execute_dynamic_command(state(), Command.t(), String.t()) ::
          {:ok, state()} | {:error, String.t()}
  defp execute_dynamic_command(state, cmd, args) do
    command_path = cmd.execute
    trimmed_args = String.trim(args)
    command_args = if trimmed_args == "", do: [], else: [trimmed_args]

    start_dynamic_command(
      state,
      cmd,
      command_path,
      command_args,
      MingaEditor.State.Conversations.session(state)
    )
  end

  @spec start_dynamic_command(state(), Command.t(), String.t(), [String.t()], pid() | nil) ::
          {:ok, state()} | {:error, String.t()}
  defp start_dynamic_command(_state, _cmd, _command_path, _command_args, nil),
    do: {:error, "No active agent session"}

  defp start_dynamic_command(state, cmd, command_path, command_args, session) do
    # The command acts on the open project, so it runs in its root, the same root a config reload passes on.
    directory = existing_directory(state.workspace.file_tree.project_root)

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
           run_dynamic_command(session, cmd, {command_path, command_args}, directory)
         end) do
      {:ok, _task_pid} ->
        {:ok, NoticeWorkflow.publish(state, "Running /#{cmd.name}…")}

      {:error, reason} ->
        {:error, "Command /#{cmd.name} could not start: #{inspect(reason)}"}
    end
  catch
    :exit, reason -> {:error, "Command /#{cmd.name} could not start: #{inspect(reason)}"}
  end

  @spec existing_directory(String.t() | nil) :: String.t() | nil
  defp existing_directory(directory) when is_binary(directory) do
    if File.dir?(directory), do: directory
  end

  defp existing_directory(nil), do: nil

  @spec run_dynamic_command(pid(), Command.t(), {String.t(), [String.t()]}, String.t() | nil) ::
          :ok
  defp run_dynamic_command(session, cmd, {command_path, command_args}, directory) do
    case DynamicSlashCommand.run(command_path, command_args, directory) do
      {output, 0} ->
        deliver_dynamic_command_message(session, String.trim(output), :info)

      {output, _code} ->
        deliver_dynamic_command_message(
          session,
          "Command /#{cmd.name} failed: #{String.trim(output)}",
          :error
        )
    end
  rescue
    error ->
      deliver_dynamic_command_message(
        session,
        "Command /#{cmd.name} error: #{Exception.message(error)}",
        :error
      )
  catch
    :exit, reason ->
      deliver_dynamic_command_message(
        session,
        "Command /#{cmd.name} exited: #{inspect(reason)}",
        :error
      )
  end

  @spec deliver_dynamic_command_message(pid(), String.t(), :info | :error) :: :ok
  defp deliver_dynamic_command_message(session, message, level) do
    Session.add_system_message(session, message, level)
  catch
    :exit, reason ->
      Minga.Log.warning(
        :agent,
        "Dynamic slash command result could not reach its session: #{inspect(reason)}"
      )

      :ok
  end

  # ── Helpers ─────────────────────────────────────────────────────────────────

  @spec parse_command(String.t()) :: {String.t(), String.t()}
  defp parse_command(text) do
    text = String.trim(text)

    case String.split(text, ~r/\s/u, parts: 2) do
      [cmd] -> {String.downcase(cmd), ""}
      [cmd, args] -> {String.downcase(cmd), args}
    end
  end

  @provider_display_names %{
    "openai_codex" => "OpenAI (ChatGPT subscription)"
  }

  @spec provider_display_name(String.t()) :: String.t()
  defp provider_display_name(provider) do
    Map.get(@provider_display_names, provider, String.capitalize(provider))
  end

  @spec format_source_hint(Credentials.ProviderStatus.t()) :: String.t()
  defp format_source_hint(%{source: :oauth}), do: " (chatgpt subscription)"
  defp format_source_hint(%{source: nil}), do: ""
  defp format_source_hint(%{source: source}), do: " (#{source})"

  @spec auth_status_icon(Credentials.ProviderStatus.t()) :: String.t()
  defp auth_status_icon(%{availability: :pending}), do: "…"
  defp auth_status_icon(%{configured: true}), do: "✓"
  defp auth_status_icon(%{configured: false}), do: "✗"

  # Returns a short URL hint for unconfigured providers in the /auth status display.
  # Configured providers don't need the hint (user already has a key).
  @spec dashboard_url_hint(String.t()) :: String.t()
  defp dashboard_url_hint(provider) do
    case Credentials.dashboard_url_for(provider) do
      nil -> ""
      url -> " → #{url}"
    end
  end

  # Silence the "unused alias" warning; UIState is used transitively
  # via AgentCommands which is called from dispatch.
  _ = @moduledoc && UIState
end
