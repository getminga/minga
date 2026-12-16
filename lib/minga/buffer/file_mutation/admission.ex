defmodule Minga.Buffer.FileMutation.Admission do
  @moduledoc "The admission token a file mutation may carry while it waits to write."

  @enforce_keys [:gate, :session, :call, :ref, :owner, :effect, :cursor_turn]
  defstruct @enforce_keys ++ [turn_gate: nil, task_id: nil]

  @type effect :: {:file, String.t()} | :lsp_command
  @type outcome :: :written | :dispatched | :unknown | {:error, term()}
  @typedoc "A turn's cursor generation and its separately revocable presentation gate."
  @type cursor_turn :: {pos_integer(), :atomics.atomics_ref()}
  @type t :: %__MODULE__{
          gate: :atomics.atomics_ref(),
          session: pid(),
          call: String.t(),
          ref: reference(),
          owner: pid(),
          effect: effect(),
          cursor_turn: cursor_turn(),
          turn_gate: :atomics.atomics_ref() | nil,
          task_id: String.t() | nil
        }
end
