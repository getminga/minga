defmodule MingaEditor.UI.Notification.Action do
  @moduledoc """
  Inline action shown on a GUI notification.

  The action id is the stable wire value sent back by native frontends. `key` is the leader sequence that runs the same action (`SPC c l r`), shown beside the label, or `""` when none does. The optional dispatch value tells the BEAM how to route the click.

  The action with id `messages` opens `*Messages*` on the notification's entry; frontends send it when the card itself is clicked.

  `letter` is the key that runs the action after `SPC !` while its card is the newest error card (`r` for Retry runs on `SPC ! r`). The card's own actions decide what each letter does, so one prefix serves every card; `nil` means `SPC !` does not reach the action.
  """

  alias Minga.Extension.CallbackInvoker
  alias MingaEditor.Extension.AsyncJob

  @messages_id "messages"

  @enforce_keys [:id, :label]
  defstruct [:id, :label, key: "", dispatch: nil, letter: nil]

  @typedoc """
  BEAM-side routing target for a notification action.

  A command can be a named atom or a tuple carrying its exact subject, so a click acts on what the notification describes rather than what happens to be active.
  """
  @type dispatch ::
          {:command, atom() | {atom(), term()}}
          | {:event, atom(), term()}
          | {:job, {CallbackInvoker.source(), AsyncJob.t()}}
          | nil

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          key: String.t(),
          dispatch: dispatch(),
          letter: String.t() | nil
        }

  @doc "The id of the action that opens `*Messages*` on the notification's entry, which a click on the card also sends."
  @spec messages_id() :: String.t()
  def messages_id, do: @messages_id

  @doc "Builds an action from attrs, normalizing ids and labels to strings."
  @spec new(keyword() | map()) :: t()
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(%{} = attrs) do
    dispatch = Map.get(attrs, :dispatch)

    %__MODULE__{
      id: attrs |> Map.fetch!(:id) |> to_string(),
      label: attrs |> Map.fetch!(:label) |> to_string(),
      key: attrs |> Map.get(:key, "") |> to_string(),
      dispatch: validate_dispatch!(dispatch),
      letter: Map.get(attrs, :letter)
    }
  end

  @spec validate_dispatch!(dispatch()) :: dispatch()
  defp validate_dispatch!(nil), do: nil
  defp validate_dispatch!({:command, command} = dispatch) when is_atom(command), do: dispatch

  defp validate_dispatch!({:command, {command, _subject}} = dispatch) when is_atom(command),
    do: dispatch

  defp validate_dispatch!({:event, event, _payload} = dispatch) when is_atom(event), do: dispatch

  defp validate_dispatch!({:job, {{:extension, name}, %AsyncJob{}}} = dispatch)
       when is_atom(name),
       do: dispatch

  defp validate_dispatch!(dispatch) do
    raise ArgumentError, "invalid notification action dispatch: #{inspect(dispatch)}"
  end
end
