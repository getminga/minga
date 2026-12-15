defmodule Minga.Buffer.SyncSnapshot do
  @moduledoc """
  Atomic parser synchronization snapshot produced by a buffer process.

  The sequence and payload are captured in the same buffer mailbox turn. A token lets asynchronous consumers reject responses from superseded requests. The read-only revision handle lets a consumer check that sequence against the buffer's latest committed edit without waiting on its mailbox.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.RenderRevision

  @type changes :: {:full, String.t()} | {:edits, [EditDelta.t()]} | :unchanged

  @enforce_keys [:buffer, :token, :version, :sequence, :changes, :revision_handle]
  defstruct [:buffer, :token, :version, :sequence, :changes, :revision_handle]

  @type t :: %__MODULE__{
          buffer: pid(),
          token: reference(),
          version: non_neg_integer(),
          sequence: ChangeLog.sequence(),
          changes: changes(),
          revision_handle: RenderRevision.t()
        }
end
