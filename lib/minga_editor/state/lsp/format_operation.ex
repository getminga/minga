defmodule MingaEditor.State.LSP.FormatOperation do
  @moduledoc "Lifecycle data for one asynchronous LSP formatting request."

  alias Minga.LSP.DocumentContext
  alias Minga.LSP.PositionEncoding
  alias MingaEditor.Commands.BufferManagement

  @enforce_keys [
    :client,
    :ref,
    :buffer,
    :identity,
    :encoding,
    :spinner_timer,
    :cancellable_timer,
    :timeout_timer
  ]
  defstruct [
    :client,
    :ref,
    :buffer,
    :identity,
    :encoding,
    :continuation,
    :spinner_timer,
    :cancellable_timer,
    :timeout_timer,
    admitted?: false
  ]

  @type t :: %__MODULE__{
          client: pid(),
          ref: reference(),
          buffer: pid(),
          identity: Minga.Buffer.TextSnapshot.identity(),
          encoding: PositionEncoding.encoding(),
          continuation: BufferManagement.save_continuation() | nil,
          spinner_timer: reference(),
          cancellable_timer: reference(),
          timeout_timer: reference(),
          admitted?: boolean()
        }

  @doc "Builds a formatting operation from captured request data."
  @spec new(keyword()) :: t()
  def new(attrs) when is_list(attrs) do
    struct!(__MODULE__, attrs)
  end

  @doc "Records the receipt for the exact snapshot sent to the formatter."
  @spec admit(t(), DocumentContext.t()) :: t()
  def admit(
        %__MODULE__{client: client, buffer: buffer} = operation,
        %DocumentContext{
          client: client,
          buffer: buffer
        } = context
      ) do
    if DocumentContext.identity(context) == operation.identity,
      do: %{operation | admitted?: true},
      else: operation
  end

  def admit(%__MODULE__{} = operation, %DocumentContext{}), do: operation

  @doc "Returns every Editor-owned timer reference for this operation."
  @spec timer_refs(t()) :: [reference()]
  def timer_refs(%__MODULE__{} = operation) do
    [operation.spinner_timer, operation.cancellable_timer, operation.timeout_timer]
  end
end
