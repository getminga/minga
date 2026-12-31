defmodule MingaEditor.MCP.Control do
  @moduledoc """
  Whether an outside tool may run Minga's named commands or explicitly granted operations over the BEAM MCP server right now.

  Outside control combines live server presence with either the `:mcp_commands` opt-in (for allowlisted editor commands) or an exact-registration per-operation grant recorded on the Editor's session state. Options and grants are read directly from their owners on every check, so turning `:mcp_commands` off, revoking a grant, replacing a command registration, or stopping the server (`:mcp-stop`) takes effect immediately without stale caches.
  """

  alias Minga.Command.Registry
  alias Minga.Config.Options
  alias MingaEditor.Control.Screen
  alias MingaEditor.Input.Router
  alias MingaEditor.MCP.Commands
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @type grant_error ::
          :server_stopped
          | :unknown_operation
          | :operation_not_discoverable

  @doc "Returns true when the `:mcp_commands` opt-in is on, whether or not the MCP server is running."
  @spec enabled?(EditorState.t()) :: boolean()
  def enabled?(%EditorState{interaction: %{options_server: server}}) do
    Options.get(server, :mcp_commands) == true
  catch
    :error, _reason -> false
  end

  @doc "Returns true while outside control is active: the MCP server is live and `:mcp_commands` is on."
  @spec active?(EditorState.t()) :: boolean()
  def active?(%EditorState{session: session} = state) do
    SessionState.mcp_server(session) != nil and enabled?(state)
  end

  @doc """
  Grants an external MCP client authority to invoke one exact operation on this editor generation.

  For authored extension or config operations (`extension:<ext>:<cmd>` or `config:<cmd>`), the grant binds to the live `Minga.Command.Registry` insertion identity (`registration_id`), so replacing or reloading the registration never inherits authorization. For allowlisted MCP commands (`command:<name>`), grants authority for that command without enabling `:mcp_commands` globally.
  """
  @spec authorize_operation(EditorState.t(), String.t()) ::
          {:ok, SessionState.mcp_operation_grant(), EditorState.t()} | {:error, grant_error()}
  def authorize_operation(%EditorState{session: session} = state, operation_id)
      when is_binary(operation_id) do
    if SessionState.mcp_server(session) == nil do
      {:error, :server_stopped}
    else
      do_authorize_operation(state, operation_id)
    end
  end

  @spec do_authorize_operation(EditorState.t(), String.t()) ::
          {:ok, SessionState.mcp_operation_grant(), EditorState.t()} | {:error, grant_error()}
  defp do_authorize_operation(state, "command:" <> cmd_name = operation_id) do
    cond do
      cmd_name in Commands.verified_names() ->
        grant = %{
          operation_id: operation_id,
          source: :mcp_command,
          command_name: cmd_name,
          registration_id: nil,
          granted_at: System.monotonic_time(:millisecond)
        }

        Minga.Log.message(:info, :editor, "MCP grant added: #{operation_id}")
        {:ok, grant, EditorState.grant_mcp_operation(state, grant)}

      cmd_name in Commands.names() ->
        {:error, :operation_not_discoverable}

      true ->
        {:error, :unknown_operation}
    end
  end

  defp do_authorize_operation(state, operation_id) do
    with {:ok, source, cmd_name} <- parse_authored_operation_id(operation_id),
         project_root = Workspace.project_root(state.workspace),
         {:ok, detail, _cmd} <-
           Registry.lookup_external(
             state.interaction.command_registry,
             project_root,
             source,
             cmd_name
           ) do
      grant = %{
        operation_id: detail.id,
        source: source,
        command_name: cmd_name,
        registration_id: detail.registration,
        granted_at: System.monotonic_time(:millisecond)
      }

      Minga.Log.message(:info, :editor, "MCP grant added: #{detail.id}")
      {:ok, grant, EditorState.grant_mcp_operation(state, grant)}
    else
      :error -> {:error, :operation_not_discoverable}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Revokes an explicit per-operation MCP grant."
  @spec revoke_operation(EditorState.t(), String.t()) :: EditorState.t()
  def revoke_operation(%EditorState{} = state, operation_id) when is_binary(operation_id) do
    Minga.Log.message(:info, :editor, "MCP grant revoked: #{operation_id}")
    EditorState.revoke_mcp_operation(state, operation_id)
  end

  @doc "Revokes all explicit per-operation MCP grants on this editor."
  @spec revoke_all_operations(EditorState.t()) :: EditorState.t()
  def revoke_all_operations(%EditorState{} = state) do
    Minga.Log.message(:info, :editor, "MCP grants revoked")
    EditorState.revoke_all_mcp_operations(state)
  end

  @doc """
  Checks live authorization for one operation on the current editor generation.

  Extension and config commands always require an exact-registration grant matching `source` and `registration_id`; enabling `:mcp_commands` never authorizes arbitrary extension or config commands.
  """
  @spec authorized_operation?(
          EditorState.t(),
          String.t(),
          Registry.contribution_source() | :mcp_command,
          Registry.registration_id() | nil
        ) :: boolean()
  def authorized_operation?(%EditorState{session: session} = state, operation_id, :mcp_command, _)
      when is_binary(operation_id) do
    SessionState.mcp_server(session) != nil and
      (enabled?(state) or
         match?({:ok, %{source: :mcp_command}}, SessionState.mcp_grant(session, operation_id)))
  end

  def authorized_operation?(
        %EditorState{session: session} = state,
        operation_id,
        source,
        registration_id
      )
      when is_binary(operation_id) and source != :builtin and is_reference(registration_id) do
    with %{pid: _} <- SessionState.mcp_server(session),
         {:ok,
          %{
            operation_id: ^operation_id,
            source: ^source,
            command_name: cmd_name,
            registration_id: ^registration_id
          }} <- SessionState.mcp_grant(session, operation_id) do
      Registry.current_registration?(
        state.interaction.command_registry,
        cmd_name,
        registration_id
      )
    else
      _other -> false
    end
  end

  def authorized_operation?(_state, _operation_id, _source, _registration_id), do: false

  @doc "Returns sorted operation IDs whose explicit grants are currently valid."
  @spec active_grant_ids(EditorState.t()) :: [String.t()]
  def active_grant_ids(%EditorState{session: session} = state) do
    if SessionState.mcp_server(session) == nil do
      []
    else
      session
      |> SessionState.mcp_grants()
      |> Enum.filter(fn {id, grant} ->
        authorized_operation?(state, id, grant.source, grant.registration_id)
      end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()
    end
  end

  @doc "Parses an authored operation ID (`extension:<ext>:<cmd>` or `config:<cmd>`) without creating new atoms."
  @spec parse_authored_operation_id(String.t()) ::
          {:ok, Registry.contribution_source(), atom()} | {:error, :unknown_operation}
  def parse_authored_operation_id("extension:" <> rest) do
    case String.split(rest, ":", parts: 2) do
      [ext_str, cmd_str] when ext_str != "" and cmd_str != "" ->
        {:ok, {:extension, String.to_existing_atom(ext_str)}, String.to_existing_atom(cmd_str)}

      _other ->
        {:error, :unknown_operation}
    end
  rescue
    ArgumentError -> {:error, :unknown_operation}
  end

  def parse_authored_operation_id("config:" <> cmd_str) when cmd_str != "" do
    {:ok, :config, String.to_existing_atom(cmd_str)}
  rescue
    ArgumentError -> {:error, :unknown_operation}
  end

  def parse_authored_operation_id(_other), do: {:error, :unknown_operation}

  @doc """
  Runs one validated MCP command in the Editor process and returns the reply for the tool and the next state.

  The command runs like a key press: the same before-and-after snapshot and post-action housekeeping (`MingaEditor.Input.Router`), which also renders. `*Messages*` records every command that reaches here, run or refused. The reply carries the screen the command left, read through `MingaEditor.Control.Screen`.
  """
  @spec run_command(EditorState.t(), Commands.t(), non_neg_integer()) ::
          {{:ok, map()} | {:error, atom()}, EditorState.t()}
  def run_command(%EditorState{} = state, command, transcript_limit) do
    if authorized_operation?(state, "command:" <> command.name, :mcp_command, nil) do
      snapshot = Router.capture_snapshot(state)

      case Commands.run(state, command) do
        {:ok, next} ->
          Minga.Log.message(:info, :editor, "MCP command: #{Commands.describe(command)}")
          next = Router.post_action_housekeeping(next, snapshot)

          {{:ok,
            %{
              "command" => command.name,
              "status" => "ran",
              "screen" =>
                Screen.read(next,
                  transcript_limit: transcript_limit,
                  bodies: active?(next)
                )
            }}, next}

        {:error, code} ->
          refuse(state, command, code)
      end
    else
      refuse(state, command, :commands_disabled)
    end
  end

  @spec refuse(EditorState.t(), Commands.t(), atom()) :: {{:error, atom()}, EditorState.t()}
  defp refuse(state, command, code) do
    Minga.Log.message(
      :warning,
      :editor,
      "MCP command refused: #{Commands.describe(command)} (#{code})"
    )

    {{:error, code}, state}
  end
end
