defmodule MingaEditor.MCP.Commands do
  @moduledoc """
  The explicit list of named commands an outside tool may run in Minga over MCP, and how each one runs.

  Each entry is a name, its arguments and what it does. Every entry runs the same function the user's key or click reaches: a registry command goes through `MingaEditor.KeyDispatch.dispatch_command/2` (with its advice), a queue action through `MingaEditor.Agent.QueueWorkflow.key/2`, a completion row through `MingaEditor.Commands.AgentSubStates.accept_completion_at/2`, and a picker choice through the same activation a click sends. The Editor runs the result through the input path's post-action housekeeping, so the outcome is what the same action does by hand.

  ## What is deliberately not on the list

  Nothing that runs shell programs, edits or evaluates config, installs or manages extensions, or answers a tool approval or an agent question. The list has no raw keystroke, no command palette, no `:` ex line and no generic "run command by name". Three entries need a closer gate, because they reach other surfaces:

    * Sending, steering and queueing need the composer focused, as their keys do.
    * Sending, steering or queueing composer text that is a slash command runs it, so the slash command must be on `allowed_slash_commands/0`. `/trust`, `/exec`, `/auth`, `/login`, `/memory`, `/export`, `/budget`, `/skill:` and every extension command are refused, and the composer keeps its text. The composer has no `!` shell form; such text is an ordinary prompt.
    * `picker_accept` activates a choice only in the pickers these commands open (model and thinking level), and only a choice that selects (`allowed_choice/2`): the model picker's connection, sign-out, key, authorization, setup, retry and route-check rows are refused. A command palette or any other picker the user left open is refused.
    * A prompt the agent receives follows the user's own tool approval settings, exactly as a prompt typed by hand does. Nothing here answers an approval card.
  """

  alias Minga.Command
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.QueueWorkflow
  alias MingaEditor.Commands, as: EditorCommands
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Control
  alias MingaEditor.KeyDispatch
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.{ActMenuWorkflow, SessionsSidebarWorkflow}
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Picker
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker.Item

  @max_text_bytes 16_384

  @allowed_slash_commands ~w(
    model thinking clear stop help plan resume sessions tasks attachments instructions
    system-prompt compact context clear-chat continue skills mcp branches branch switch
  )

  @accept_pickers [
    MingaEditor.UI.Picker.AgentModelSource,
    MingaEditor.UI.Picker.ThinkingLevelSource
  ]

  @thinking_levels %{
    "off" => :agent_thinking_off,
    "low" => :agent_thinking_low,
    "medium" => :agent_thinking_medium,
    "high" => :agent_thinking_high
  }

  @queue_actions %{
    "queue_next" => :queue_next,
    "queue_previous" => :queue_previous,
    "queue_edit" => :queue_edit,
    "queue_send_now" => :queue_send_now,
    "queue_remove" => :queue_remove,
    "queue_put_back_after" => :queue_paste_after,
    "queue_put_back_before" => :queue_paste_before,
    "queue_close" => :queue_close
  }

  @registry_commands %{
    "agent_toggle" =>
      {:toggle_agent_split, "Open or close the agent chat beside the editor (SPC a v)."},
    "agent_new" => {:agent_new_session, "Start a new agent conversation (SPC a n)."},
    "agent_next" => {:agent_next_conversation, "Show the next agent conversation."},
    "agent_previous" => {:agent_prev_conversation, "Show the previous agent conversation."},
    "agent_switcher" =>
      {:agent_session_switcher, "Open the Sessions sidebar in quick-switch mode (agent view)."},
    "agent_focus_composer" => {:agent_focus_input, "Focus the composer (agent view)."},
    "agent_pick_model" => {:agent_pick_model, "Open the model picker."},
    "agent_pick_thinking" => {:agent_pick_thinking, "Open the thinking level picker."},
    "agent_cycle_thinking" => {:agent_cycle_thinking, "Cycle the thinking level."},
    "agent_stop" => {:agent_abort, "Stop the current agent turn."},
    "queue_open" => {:agent_queued_inputs, "Open and focus the conversation's queue."}
  }

  @composer_sends %{
    "agent_send" =>
      {:agent_send_or_queue,
       "Send the composer, as Enter does: sends when idle, queues while Minga works."},
    "agent_steer" =>
      {:agent_submit_or_newline,
       "Send the composer now: starts a turn when idle; while Minga works, it reads the message after its current step."},
    "agent_queue" =>
      {:agent_queue_follow_up, "Queue the composer as a follow-up after the current turn."}
  }

  # Commands whose BEAM execution synchronously completes and verifies its own state effect.
  # Commands that schedule async work before an outcome is known or silently decline without a session
  # (such as `agent_set_model`, `agent_set_thinking`, `agent_send`, or `picker_accept`) remain on
  # legacy `run_command` and stay out of verified `discover_operations` / `invoke_operation`.
  @verified_command_names MapSet.new([
                            "agent_switcher",
                            "agent_toggle",
                            "completion_accept",
                            "completion_dismiss",
                            "composer_clear",
                            "composer_insert",
                            "picker_close",
                            "queue_close",
                            "queue_next",
                            "queue_previous"
                          ])

  @typedoc "A validated command, ready for the Editor to run."
  @type t :: %{name: String.t(), args: map()}

  @typedoc "Why a command was refused or failed. The command changed nothing."
  @type refusal ::
          :unknown_command
          | :invalid_arguments
          | :not_available
          | :composer_not_focused
          | :slash_command_not_allowed
          | :picker_not_allowed
          | :choice_not_found
          | :choice_not_allowed

  @doc "Returns the slash commands composer text may run when an outside tool sends it."
  @spec allowed_slash_commands() :: [String.t()]
  def allowed_slash_commands, do: @allowed_slash_commands

  @doc "Returns the pickers whose choices `picker_accept` may activate."
  @spec accept_pickers() :: [module()]
  def accept_pickers, do: @accept_pickers

  @doc "Returns every command on the list as `%{name, description, arguments}` for the tool schema and docs."
  @spec definitions() :: [map()]
  def definitions do
    registry =
      for {name, {_command, description}} <- @registry_commands,
          do: %{"name" => name, "description" => description, "arguments" => %{}}

    sends =
      for {name, {_command, description}} <- @composer_sends,
          do: %{
            "name" => name,
            "description" =>
              description <> " Slash commands outside allowed_slash_commands are refused.",
            "arguments" => %{}
          }

    queue =
      for {name, action} <- @queue_actions,
          do: %{
            "name" => name,
            "description" => "Queue action #{action} on the selected row (queue focused).",
            "arguments" => %{}
          }

    custom = [
      %{
        "name" => "composer_insert",
        "description" =>
          "Insert text at the composer cursor, as typing or pasting does; a leading / opens slash command completion.",
        "arguments" => %{"text" => "string, required"}
      },
      %{
        "name" => "composer_clear",
        "description" => "Clear the composer text.",
        "arguments" => %{}
      },
      %{
        "name" => "completion_accept",
        "description" =>
          "Accept a composer completion row (default: the selected one), as Enter or a click does.",
        "arguments" => %{"index" => "integer, optional"}
      },
      %{
        "name" => "completion_dismiss",
        "description" => "Close the composer completion list, as Escape does.",
        "arguments" => %{}
      },
      %{
        "name" => "agent_set_model",
        "description" => "Switch the conversation's model, as :agent-model does.",
        "arguments" => %{"model" => "string, required"}
      },
      %{
        "name" => "agent_set_thinking",
        "description" => "Set the thinking level.",
        "arguments" => %{"level" => "off | low | medium | high"}
      },
      %{
        "name" => "picker_accept",
        "description" =>
          "Activate a choice in an eligible picker or Sessions by index or exact label. A Sessions replacement requires the displayed offer and index.",
        "arguments" => %{
          "index" => "integer, optional",
          "label" => "string, optional",
          "offer" => "integer, required with a Sessions replacement index"
        }
      },
      %{
        "name" => "picker_close",
        "description" => "Close the open picker without choosing, as Escape does.",
        "arguments" => %{}
      }
    ]

    Enum.sort_by(registry ++ sends ++ queue ++ custom, & &1["name"])
  end

  @doc "Returns the command names, sorted."
  @spec names() :: [String.t()]
  def names, do: Enum.map(definitions(), & &1["name"])

  @doc "Returns definitions eligible for verified `discover_operations` and `invoke_operation`."
  @spec verified_definitions() :: [map()]
  def verified_definitions do
    Enum.filter(definitions(), &MapSet.member?(@verified_command_names, &1["name"]))
  end

  @doc "Returns command names eligible for verified `discover_operations` and `invoke_operation`."
  @spec verified_names() :: [String.t()]
  def verified_names, do: Enum.map(verified_definitions(), & &1["name"])

  @doc "Returns the strict JSON input schema for one allowlisted MCP command."
  @spec input_schema(String.t()) :: map()
  def input_schema("composer_insert") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["text"],
      "properties" => %{
        "text" => %{"type" => "string", "minLength" => 1, "maxLength" => @max_text_bytes}
      }
    }
  end

  def input_schema("completion_accept") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "index" => %{"type" => "integer", "minimum" => 0}
      }
    }
  end

  def input_schema("agent_set_model") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["model"],
      "properties" => %{
        "model" => %{"type" => "string", "minLength" => 1, "maxLength" => 256}
      }
    }
  end

  def input_schema("agent_set_thinking") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["level"],
      "properties" => %{
        "level" => %{"type" => "string", "enum" => ["off", "low", "medium", "high"]}
      }
    }
  end

  def input_schema("picker_accept") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "index" => %{"type" => "integer", "minimum" => 0},
        "label" => %{"type" => "string", "minLength" => 1, "maxLength" => 1_024},
        "offer" => %{"type" => "integer", "minimum" => 1}
      }
    }
  end

  def input_schema(_name) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{}
    }
  end

  @doc "Returns target kind and purpose metadata for one allowlisted MCP command."
  @spec operation_meta(String.t()) :: %{
          purpose: String.t(),
          target_kind: String.t(),
          scope: atom() | nil
        }
  def operation_meta(name) when is_map_key(@queue_actions, name),
    do: %{purpose: "ui", target_kind: "queue", scope: :queue}

  def operation_meta(name) when name in ["picker_accept", "picker_close"],
    do: %{purpose: "ui", target_kind: "picker", scope: nil}

  def operation_meta(name) when name in ["completion_accept", "completion_dismiss"],
    do: %{purpose: "ui", target_kind: "agent", scope: :agent}

  def operation_meta(name)
      when name in ["composer_insert", "composer_clear"] or is_map_key(@composer_sends, name),
      do: %{purpose: "agent", target_kind: "agent", scope: :agent}

  def operation_meta(name) when name in ["agent_set_model", "agent_set_thinking"],
    do: %{purpose: "agent", target_kind: "agent", scope: nil}

  def operation_meta(name) when is_map_key(@registry_commands, name) do
    %{purpose: "ui", target_kind: "editor", scope: nil}
  end

  def operation_meta(_name), do: %{purpose: "ui", target_kind: "editor", scope: nil}

  @doc """
  Checks live eligibility for one allowlisted MCP command against `state` without running it.

  Shared by operation discovery and `run/2` so availability and execution never disagree.
  """
  @spec availability(EditorState.t(), String.t()) :: :eligible | {:unavailable, refusal()}
  def availability(%EditorState{} = state, name) when is_map_key(@registry_commands, name) do
    {command, _description} = Map.fetch!(@registry_commands, name)
    registry_availability(state, command)
  end

  def availability(%EditorState{} = state, name) when is_map_key(@composer_sends, name) do
    {command, _description} = Map.fetch!(@composer_sends, name)
    composer_send_eligibility(state, command)
  end

  def availability(%EditorState{workspace: %{keymap_scope: :queue}}, name)
      when is_map_key(@queue_actions, name),
      do: :eligible

  def availability(%EditorState{}, name) when is_map_key(@queue_actions, name),
    do: {:unavailable, :not_available}

  def availability(%EditorState{} = state, name)
      when name in ["composer_insert", "composer_clear"] do
    case composer_focused(state) do
      :ok -> :eligible
      {:error, reason} -> {:unavailable, reason}
    end
  end

  def availability(%EditorState{} = state, "completion_accept") do
    case state.workspace.agent_ui.panel.mention_completion do
      %{candidates: [_ | _]} -> :eligible
      _none -> {:unavailable, :not_available}
    end
  end

  def availability(%EditorState{} = state, "completion_dismiss") do
    case state.workspace.agent_ui.panel.mention_completion do
      nil -> {:unavailable, :not_available}
      _completion -> :eligible
    end
  end

  def availability(%EditorState{}, "agent_set_model"), do: :eligible

  def availability(%EditorState{} = state, "agent_set_thinking") do
    registry_availability(state, :agent_thinking_medium)
  end

  def availability(%EditorState{} = state, "picker_accept") do
    case picker_accept_availability(state) do
      :ok -> :eligible
      {:error, reason} -> {:unavailable, reason}
    end
  end

  def availability(%EditorState{} = state, "picker_close") do
    case Control.current_picker(state) do
      {:ok, _picker} ->
        :eligible

      {:error, :picker_not_open} ->
        if sessions_sidebar_accepting?(state), do: :eligible, else: {:unavailable, :not_available}
    end
  end

  def availability(%EditorState{}, _name), do: {:unavailable, :unknown_command}

  @doc "Validates a command name and its arguments against the list. Anything else is refused."
  @spec validate(term(), term()) :: {:ok, t()} | {:error, :unknown_command | :invalid_arguments}
  def validate(name, args) when is_binary(name) and is_map(args) do
    if name in names(), do: validate_args(name, args), else: {:error, :unknown_command}
  end

  def validate(name, _args) when is_binary(name), do: {:error, :invalid_arguments}
  def validate(_name, _args), do: {:error, :unknown_command}

  @spec validate_args(String.t(), map()) :: {:ok, t()} | {:error, :invalid_arguments}
  defp validate_args("composer_insert", %{"text" => text} = args)
       when is_binary(text) and text != "" and byte_size(text) <= @max_text_bytes and
              map_size(args) == 1 do
    if String.valid?(text), do: ok("composer_insert", %{text: text}), else: invalid()
  end

  defp validate_args("completion_accept", args) when map_size(args) == 0,
    do: ok("completion_accept", %{index: nil})

  defp validate_args("completion_accept", %{"index" => index} = args)
       when is_integer(index) and index >= 0 and map_size(args) == 1,
       do: ok("completion_accept", %{index: index})

  defp validate_args("agent_set_model", %{"model" => model} = args)
       when is_binary(model) and byte_size(model) in 1..256 and map_size(args) == 1 do
    if not String.valid?(model) or String.trim(model) == "" or
         String.match?(model, ~r/[[:cntrl:]]/u),
       do: invalid(),
       else: ok("agent_set_model", %{model: model})
  end

  defp validate_args("agent_set_thinking", %{"level" => level} = args)
       when is_map_key(@thinking_levels, level) and map_size(args) == 1,
       do: ok("agent_set_thinking", %{level: level})

  defp validate_args("picker_accept", %{"index" => index, "offer" => offer} = args)
       when is_integer(index) and index >= 0 and is_integer(offer) and offer > 0 and
              map_size(args) == 2,
       do: ok("picker_accept", %{index: index, label: nil, offer: offer})

  defp validate_args("picker_accept", %{"index" => index} = args)
       when is_integer(index) and index >= 0 and map_size(args) == 1,
       do: ok("picker_accept", %{index: index, label: nil})

  defp validate_args("picker_accept", %{"label" => label} = args)
       when is_binary(label) and label != "" and byte_size(label) <= 1_024 and map_size(args) == 1,
       do: ok("picker_accept", %{index: nil, label: label})

  defp validate_args(name, args)
       when map_size(args) == 0 and
              name not in [
                "composer_insert",
                "agent_set_model",
                "agent_set_thinking",
                "picker_accept"
              ],
       do: ok(name, %{})

  defp validate_args(_name, _args), do: invalid()

  @spec ok(String.t(), map()) :: {:ok, t()}
  defp ok(name, args), do: {:ok, %{name: name, args: args}}

  @spec invalid() :: {:error, :invalid_arguments}
  defp invalid, do: {:error, :invalid_arguments}

  @doc "Describes a command for `*Messages*`: its name and a short, bounded account of its arguments."
  @spec describe(t()) :: String.t()
  def describe(%{name: "composer_insert", args: %{text: text}}),
    do: "composer_insert (#{String.length(text)} characters)"

  def describe(%{name: "agent_set_model", args: %{model: model}}),
    do: "agent_set_model #{inspect(String.slice(model, 0, 80))}"

  def describe(%{name: "agent_set_thinking", args: %{level: level}}),
    do: "agent_set_thinking #{level}"

  def describe(%{name: name, args: %{index: index}}) when is_integer(index),
    do: "#{name} #{index}"

  def describe(%{name: name, args: %{label: label}}) when is_binary(label),
    do: "#{name} #{inspect(String.slice(label, 0, 80))}"

  def describe(%{name: name}), do: name

  @doc """
  Runs a validated command in the Editor process, through the path the same key or click takes.

  Returns `{:ok, state}`, or `{:error, refusal}` when the command is not available where focus is or is not allowed; a refused command changes nothing.
  """
  @spec run(EditorState.t(), t()) :: {:ok, EditorState.t()} | {:error, refusal()}
  def run(state, %{name: name}) when is_map_key(@registry_commands, name) do
    {command, _description} = Map.fetch!(@registry_commands, name)
    dispatch_registry(state, command)
  end

  def run(state, %{name: name}) when is_map_key(@composer_sends, name) do
    {command, _description} = Map.fetch!(@composer_sends, name)

    case composer_send_eligibility(state, command) do
      :eligible -> dispatch_registry(state, command)
      {:unavailable, reason} -> {:error, reason}
    end
  end

  def run(%EditorState{workspace: %{keymap_scope: :queue}} = state, %{name: name})
      when is_map_key(@queue_actions, name),
      do: {:ok, QueueWorkflow.key(state, Map.fetch!(@queue_actions, name))}

  def run(_state, %{name: name}) when is_map_key(@queue_actions, name),
    do: {:error, :not_available}

  def run(state, %{name: "composer_insert", args: %{text: text}}) do
    with :ok <- composer_focused(state) do
      state = AgentCommands.input_paste(state, text)

      state =
        if AgentSubStates.slash_command_token_at_cursor?(state),
          do: AgentSubStates.trigger_slash_completion(state),
          else: AgentSubStates.refresh_model_argument(state)

      {:ok, state}
    end
  end

  def run(state, %{name: "composer_clear"}) do
    with :ok <- composer_focused(state) do
      ui = PromptBuffer.clear_input_without_history(state.workspace.agent_ui)
      {:ok, MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)}
    end
  end

  def run(state, %{name: "completion_accept", args: %{index: index}}) do
    case state.workspace.agent_ui.panel.mention_completion do
      %{candidates: [_ | _] = candidates, selected: selected} ->
        index = index || selected

        if index < length(candidates),
          do: {:ok, AgentSubStates.accept_completion_at(state, index)},
          else: {:error, :choice_not_found}

      _none ->
        {:error, :not_available}
    end
  end

  def run(state, %{name: "completion_dismiss"}) do
    case state.workspace.agent_ui.panel.mention_completion do
      nil -> {:error, :not_available}
      _completion -> {:ok, AgentSubStates.handle_mention_key(state, 27, 0)}
    end
  end

  def run(state, %{name: "agent_set_model", args: %{model: model}}),
    do: {:ok, KeyDispatch.dispatch_command(state, {:agent_set_model, [String.trim(model)]})}

  def run(state, %{name: "agent_set_thinking", args: %{level: level}}),
    do: dispatch_registry(state, Map.fetch!(@thinking_levels, level))

  def run(state, %{name: "picker_accept", args: args}), do: accept_picker_choice(state, args)

  def run(state, %{name: "picker_close"}) do
    case Control.current_picker(state) do
      {:ok, _picker} ->
        {:ok, PickerUI.cancel(state)}

      {:error, :picker_not_open} ->
        if sessions_sidebar_accepting?(state),
          do: {:ok, SessionsSidebarWorkflow.close(state)},
          else: {:error, :not_available}
    end
  end

  @spec composer_send_eligibility(EditorState.t(), atom()) ::
          :eligible | {:unavailable, refusal()}
  defp composer_send_eligibility(state, command) do
    with :ok <- composer_focused(state),
         :ok <- check_slash_text(state) do
      registry_availability(state, command)
    else
      {:error, reason} -> {:unavailable, reason}
    end
  end

  # A registry command bound to the agent view is silent outside it; an outside caller gets a refusal instead.
  @spec registry_availability(EditorState.t(), atom()) ::
          :eligible | {:unavailable, :not_available}
  defp registry_availability(state, command) do
    case Command.Registry.lookup(state.interaction.command_registry, command) do
      {:ok, %Command{scope: scope, requires_buffer: requires_buffer}} ->
        buffer? = not is_nil(state.workspace.buffers.active)

        case EditorCommands.eligibility(
               scope,
               requires_buffer,
               state.workspace.keymap_scope,
               buffer?
             ) do
          :eligible -> :eligible
          {:unavailable, _reason} -> {:unavailable, :not_available}
        end

      :error ->
        {:unavailable, :not_available}
    end
  end

  @spec dispatch_registry(EditorState.t(), atom()) ::
          {:ok, EditorState.t()} | {:error, :not_available}
  defp dispatch_registry(state, command) do
    case registry_availability(state, command) do
      :eligible -> {:ok, KeyDispatch.dispatch_command(state, command)}
      {:unavailable, reason} -> {:error, reason}
    end
  end

  @spec composer_focused(EditorState.t()) :: :ok | {:error, :composer_not_focused}
  defp composer_focused(state) do
    if MingaEditor.FocusOwner.buffer_edit_target(state) == :composer,
      do: :ok,
      else: {:error, :composer_not_focused}
  end

  @doc """
  Returns `:ok` unless the text a send would take is a slash command that is not on `allowed_slash_commands/0`.

  It judges the same text the send, queue and steer keys take (`MingaEditor.Commands.Agent.pressed_text/1`), so a slash command typed after an earlier, unanswered press is judged too.
  """
  @spec check_slash_text(EditorState.t()) :: :ok | {:error, :slash_command_not_allowed}
  def check_slash_text(state) do
    case AgentCommands.pressed_text(state) do
      "/" <> rest -> if allowed_slash?(rest), do: :ok, else: {:error, :slash_command_not_allowed}
      _prompt -> :ok
    end
  end

  @spec allowed_slash?(String.t()) :: boolean()
  defp allowed_slash?(rest) do
    name =
      rest
      |> String.trim()
      |> String.split(~r/\s/u, parts: 2)
      |> hd()
      |> String.downcase()

    name in @allowed_slash_commands
  end

  @spec picker_accept_availability(EditorState.t()) :: :ok | {:error, refusal()}
  defp picker_accept_availability(state) do
    case Control.current_picker(state) do
      {:error, :picker_not_open} ->
        if sessions_sidebar_accepting?(state), do: :ok, else: {:error, :not_available}

      _open ->
        case accepting_offer(state) do
          {:ok, _source, _offer} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @spec accept_picker_choice(EditorState.t(), map()) ::
          {:ok, EditorState.t()} | {:error, refusal()}
  defp accept_picker_choice(state, args) do
    case Control.current_picker(state) do
      {:error, :picker_not_open} ->
        if sessions_sidebar_accepting?(state),
          do: accept_sidebar_choice(state, args),
          else: {:error, :not_available}

      _open when is_map_key(args, :offer) ->
        {:error, :not_available}

      _open ->
        with {:ok, source, offer} <- accepting_offer(state),
             {:ok, activation_id, item} <- find_choice(ActivationOffer.offered_items(offer), args),
             :ok <- allowed_choice(source, item) do
          {:ok,
           MingaEditor.Handlers.GuiActionHandler.dispatch(
             state,
             {:picker_item_activate, offer.generation, activation_id}
           )}
        end
    end
  end

  @spec sessions_sidebar_accepting?(EditorState.t()) :: boolean()
  defp sessions_sidebar_accepting?(state) do
    SessionsSidebarWorkflow.control_focused?(state) and is_nil(ActMenuWorkflow.current(state))
  end

  @spec accept_sidebar_choice(EditorState.t(), map()) ::
          {:ok, EditorState.t()} | {:error, refusal()}
  defp accept_sidebar_choice(state, args) do
    {offer, candidates} = SessionsSidebarWorkflow.control_session_choices(state)

    with {:ok, entry} <- find_offered_sidebar_choice(candidates, args, offer),
         :ok <- allowed_sidebar_choice(entry) do
      {:ok, SessionsSidebarWorkflow.accept_session(state, entry, offer)}
    end
  end

  @spec find_offered_sidebar_choice([map()], map(), pos_integer() | nil) ::
          {:ok, map()} | {:error, :choice_not_found | :not_available}
  defp find_offered_sidebar_choice(candidates, %{index: index, offer: offer}, offer)
       when is_integer(offer) do
    case Enum.find(candidates, &(&1.row_id == index + 1)) do
      %{} = entry -> {:ok, entry}
      nil -> {:error, :choice_not_found}
    end
  end

  defp find_offered_sidebar_choice(candidates, args, nil) when not is_map_key(args, :offer),
    do: find_sidebar_choice(candidates, args)

  defp find_offered_sidebar_choice(_candidates, _args, _offer), do: {:error, :not_available}

  @spec find_sidebar_choice([map()], map()) :: {:ok, map()} | {:error, :choice_not_found}
  defp find_sidebar_choice(candidates, %{index: index}) when is_integer(index) do
    case Enum.at(candidates, index) do
      %{} = entry -> {:ok, entry}
      nil -> {:error, :choice_not_found}
    end
  end

  defp find_sidebar_choice(candidates, %{label: label}) when is_binary(label) do
    case Enum.find(candidates, &(&1.title == label)) do
      %{} = entry -> {:ok, entry}
      nil -> {:error, :choice_not_found}
    end
  end

  @spec allowed_sidebar_choice(map()) :: :ok | {:error, :choice_not_allowed}
  defp allowed_sidebar_choice(entry) do
    if Map.get(entry, :legacy_import?, false) or Map.get(entry, :remote_unattached?, false),
      do: {:error, :choice_not_allowed},
      else: :ok
  end

  # Only the pickers this list opens accept a choice, and only while their item list is the surface in front.
  @spec accepting_offer(EditorState.t()) ::
          {:ok, module(), ActivationOffer.t()} | {:error, :not_available | :picker_not_allowed}
  defp accepting_offer(state) do
    case Control.current_picker(state) do
      {:ok, %Picker{source: source, activation_offer: %ActivationOffer{} = offer}}
      when source in @accept_pickers ->
        if Control.picker_surface(state) == :items,
          do: {:ok, source, offer},
          else: {:error, :not_available}

      {:ok, %Picker{activation_offer: %ActivationOffer{}}} ->
        {:error, :picker_not_allowed}

      _not_open ->
        {:error, :not_available}
    end
  end

  @spec find_choice([{non_neg_integer(), non_neg_integer(), Item.t()}], map()) ::
          {:ok, non_neg_integer(), Item.t()} | {:error, :choice_not_found}
  defp find_choice(items, %{index: index}) when is_integer(index) do
    case Enum.at(items, index) do
      {activation_id, _index, item} -> {:ok, activation_id, item}
      nil -> {:error, :choice_not_found}
    end
  end

  defp find_choice(items, %{label: label}) when is_binary(label) do
    case Enum.find(items, fn {_id, _index, %Item{label: item_label}} -> item_label == label end) do
      {activation_id, _index, item} -> {:ok, activation_id, item}
      nil -> {:error, :choice_not_found}
    end
  end

  @doc """
  Returns `:ok` when a picker choice selects something rather than acting on an account or a list.

  The model picker also offers connection rows (connect a provider, sign out, remove a key, open an authorization link, resume or cancel a setup, retry, check a route); only rows that pick a model or a provider's model are allowed. Every thinking level is a plain choice.
  """
  @spec allowed_choice(module(), Item.t()) :: :ok | {:error, :choice_not_allowed}
  def allowed_choice(source, item) do
    if choice_allowed?(source, item), do: :ok, else: {:error, :choice_not_allowed}
  end

  @spec choice_allowed?(module(), Item.t()) :: boolean()
  defp choice_allowed?(MingaEditor.UI.Picker.AgentModelSource, %Item{meta: %{intent: intent}}),
    do: model_intent?(intent)

  defp choice_allowed?(MingaEditor.UI.Picker.ThinkingLevelSource, %Item{id: level}),
    do: is_binary(level)

  defp choice_allowed?(_source, _item), do: false

  @spec model_intent?(term()) :: boolean()
  defp model_intent?({:model, _selection}), do: true
  defp model_intent?({:provider, provider_id}) when is_binary(provider_id), do: true

  defp model_intent?({:provider_model, provider_id, model_id})
       when is_binary(provider_id) and is_binary(model_id),
       do: true

  defp model_intent?(_intent), do: false
end
