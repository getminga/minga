defmodule MingaEditor.Shell.Traditional.Notice do
  @moduledoc """
  Pure lifecycle owner for the traditional shell's ordinary status notice.

  The monotonic identity survives dismissal so a stale timeout can never
  dismiss a later notice. The timer handle is bookkeeping only and is not the
  notice identity.
  """

  alias Minga.RenderModel.UI.EmptyList.Action
  alias MingaEditor.State.Operation

  @type id :: non_neg_integer()
  @typedoc "The buffer revision, cursor and tab that a source-local recovery action was offered for."
  @type action_source ::
          {pid(), {non_neg_integer(), Minga.Buffer.ChangeLog.sequence()}, Minga.Buffer.position(),
           MingaEditor.State.Tab.id() | nil}
  @typedoc "A notice's message, and the next steps it names (`docs/design/anatomy.md`, \"Notice\")."
  @type t :: %__MODULE__{
          id: id(),
          message: String.t() | nil,
          actions: [Action.t()],
          action_source: action_source() | nil,
          owner: reference() | nil,
          timer: reference() | nil
        }

  defstruct id: 0, message: nil, actions: [], action_source: nil, owner: nil, timer: nil

  @doc "Publishes a latest-wins notice, with the next steps it names, and advances its semantic identity."
  @spec publish(t(), String.t(), [Action.t()], action_source() | nil, reference() | nil) :: t()
  def publish(%__MODULE__{} = notice, message, actions \\ [], action_source \\ nil, owner \\ nil)
      when is_binary(message) and is_list(actions) do
    %__MODULE__{
      id: notice.id + 1,
      message: message,
      actions: actions,
      action_source: action_source,
      owner: owner
    }
  end

  @doc "Records the timer handle only when it belongs to the current identity."
  @spec record_timer(t(), id(), reference()) :: t()
  def record_timer(%__MODULE__{id: id, message: message} = notice, id, timer)
      when is_binary(message) and is_reference(timer) do
    %{notice | timer: timer}
  end

  def record_timer(%__MODULE__{} = notice, _id, _timer), do: notice

  @doc "Acknowledges the current notice before keyboard command dispatch."
  @spec acknowledge(t()) :: t()
  def acknowledge(%__MODULE__{} = notice), do: clear(notice)

  @doc "Dismisses the current notice explicitly."
  @spec dismiss(t()) :: t()
  def dismiss(%__MODULE__{} = notice), do: clear(notice)

  @doc "Expires the notice only when the delivered semantic identity matches."
  @spec timeout(t(), id()) :: t()
  def timeout(%__MODULE__{id: id} = notice, id), do: clear(notice)
  def timeout(%__MODULE__{} = notice, _stale_id), do: notice

  @doc "Returns whether an ordinary notice is currently present."
  @spec present?(t()) :: boolean()
  def present?(%__MODULE__{message: message}), do: is_binary(message)

  @doc "A notice can own the echo lane only when recording and active operations do not."
  @spec echo_available?({true, String.t()} | false | nil, Operation.t() | nil) :: boolean()
  def echo_available?({true, _register}, _operation), do: false
  def echo_available?(recording, nil) when recording in [false, nil], do: true

  def echo_available?(recording, %Operation{} = operation) when recording in [false, nil],
    do: not Operation.active?(operation)

  @doc "Returns the exact presented identity of a notice recovery action."
  @spec action_target(t(), Action.t()) :: String.t()
  def action_target(%__MODULE__{id: id}, %Action{id: command}),
    do: "notice_action:#{id}:#{command}"

  @doc "Resolves an action from this exact notice, never from a newer occupant of the echo line."
  @spec resolve_action(t(), String.t()) :: Action.t() | nil
  def resolve_action(%__MODULE__{actions: actions} = notice, target) do
    Enum.find(actions, &(action_target(notice, &1) == target))
  end

  @spec clear(t()) :: t()
  defp clear(%__MODULE__{message: nil, timer: nil, actions: []} = notice), do: notice

  defp clear(%__MODULE__{} = notice),
    do: %{notice | message: nil, actions: [], action_source: nil, owner: nil, timer: nil}
end
