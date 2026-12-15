defmodule MingaEditor.NativeIPC.Navigation do
  @moduledoc """
  Thin NativeIPC adapter over `MingaEditor.Control` for macOS inspection and semantic navigation.

  Binds NativeIPC identity checks (`app_instance_id`, `core_instance_id`) and
  wire capability metadata around `MingaEditor.Control.Inspect` and
  `MingaEditor.Control.Navigate`.
  """

  alias MingaEditor.Control
  alias MingaEditor.Control.Command, as: ControlCommand
  alias MingaEditor.Control.Inspect, as: ControlInspect
  alias MingaEditor.Control.Navigate, as: ControlNavigate
  alias MingaEditor.NativeIPC.Identity
  alias MingaEditor.NativeIPC.NavigationCommand
  alias MingaEditor.State, as: EditorState

  @type apply_failure ::
          :app_replaced
          | :core_replaced
          | ControlNavigate.apply_failure()

  @type apply_result :: ControlNavigate.apply_result()

  @doc "Returns the finite shipping semantic API and its coordinate and bounding contracts."
  @spec capabilities(Identity.t()) :: map()
  def capabilities(%Identity{} = identity) do
    limits = ControlInspect.limits()

    %{
      "version" => 1,
      "supported_versions" => [1, 2],
      "type" => "capabilities",
      "app_instance_id" => identity.app_instance_id,
      "core_instance_id" => identity.core_instance_id,
      "commands" => [
        "capabilities",
        "inspect",
        "focus_pane",
        "select_tab",
        "goto_location",
        "activate_picker_choice",
        "operation_lookup",
        "operation_wait"
      ],
      "coordinates" => %{"line_base" => 1, "column_base" => 0, "column_encoding" => "utf-16"},
      "limits" => %{
        "maximum_frame_bytes" => 65_536,
        "maximum_tabs" => limits.maximum_tabs,
        "maximum_panes" => limits.maximum_panes,
        "maximum_viewport_lines_per_pane" => limits.maximum_viewport_lines_per_pane,
        "default_picker_choice_page" => limits.default_picker_choice_page,
        "maximum_picker_choice_page" => limits.maximum_picker_choice_page
      },
      "receipt_outcomes" => [
        "ready",
        "applied",
        "rejected",
        "presentation_failed",
        "hidden",
        "unavailable",
        "superseded",
        "app_replaced",
        "core_replaced",
        "indeterminate"
      ]
    }
  end

  @doc "Returns a revision-scoped bounded inspection with NativeIPC identity envelope fields."
  @spec inspect(EditorState.t(), Identity.t(), String.t() | nil, pos_integer()) ::
          {:ok, map()} | {:error, ControlInspect.inspect_error()}
  def inspect(%EditorState{} = state, %Identity{} = identity, continuation, choice_limit) do
    with {:ok, inspection} <-
           ControlInspect.inspect(state, identity.core_instance_id, continuation, choice_limit) do
      {:ok,
       Map.merge(inspection, %{
         "version" => 1,
         "type" => "inspection",
         "app_instance_id" => identity.app_instance_id,
         "core_instance_id" => identity.core_instance_id
       })}
    end
  end

  @doc "Validates NativeIPC identity and applies one semantic operation via `MingaEditor.Control.Navigate`."
  @spec apply(EditorState.t(), Identity.t(), NavigationCommand.t()) ::
          {:ok, EditorState.t(), apply_result()} | {:error, apply_failure()}
  def apply(%EditorState{} = state, %Identity{} = identity, %NavigationCommand{} = command) do
    with :ok <- validate_identity(command, identity) do
      ControlNavigate.apply(state, identity.core_instance_id, to_control_command(command))
    end
  end

  @doc "Returns a core-scoped opaque semantic token safe for JSON string transport."
  @spec token(Identity.t() | String.t(), atom(), [term()]) :: non_neg_integer()
  def token(%Identity{core_instance_id: core}, kind, parts),
    do: Control.token(core, kind, parts)

  def token(core_instance_id, kind, parts) when is_binary(core_instance_id) and is_list(parts),
    do: Control.token(core_instance_id, kind, parts)

  @spec validate_identity(NavigationCommand.t(), Identity.t()) ::
          :ok | {:error, :app_replaced | :core_replaced}
  defp validate_identity(
         %NavigationCommand{app_instance_id: app, core_instance_id: core},
         %Identity{app_instance_id: app, core_instance_id: core}
       ),
       do: :ok

  defp validate_identity(
         %NavigationCommand{app_instance_id: app},
         %Identity{app_instance_id: current_app}
       )
       when app != current_app,
       do: {:error, :app_replaced}

  defp validate_identity(%NavigationCommand{}, %Identity{}), do: {:error, :core_replaced}

  @spec to_control_command(NavigationCommand.t()) :: ControlCommand.t()
  defp to_control_command(%NavigationCommand{} = command) do
    %ControlCommand{
      kind: command.kind,
      target_token: command.target_token,
      tab_id: command.tab_id,
      pane_id: command.pane_id,
      buffer_id: command.buffer_id,
      buffer_revision: command.buffer_revision,
      buffer_sequence: command.buffer_sequence,
      line: command.line,
      column: command.column,
      picker_generation: command.picker_generation,
      activation_id: command.activation_id,
      choice_kind: command.choice_kind
    }
  end
end
