defmodule MingaEditor.State.ModalOverlay.Conflict do
  @moduledoc """
  Modal-overlay payload for the conflict prompt.

  The conflict prompt asks the user to resolve a buffer/disk conflict. It is
  bound to a specific buffer process; `owner` carries that buffer pid so the
  modal can be auto-dismissed when its buffer dies or the user switches
  away.

  Before #1425 the conflict prompt lived as `state.workspace.pending_conflict
  = {buffer_pid, prompt_text}`. This payload preserves that pair while
  making the metadata explicit.
  """

  @type owner :: pid()

  @type t :: %__MODULE__{
          buffer: pid(),
          message: String.t(),
          owner: owner(),
          opened_at: integer(),
          allow_keep?: boolean(),
          notice: String.t() | nil
        }

  @enforce_keys [:buffer, :message, :owner]
  defstruct [:buffer, :message, :owner, opened_at: 0, allow_keep?: true, notice: nil]

  @doc """
  Builds a conflict payload from the legacy `{buffer_pid, message}` tuple.

  The owner is set to the buffer pid; callers can override via opts.
  """
  @spec new(pid(), String.t(), keyword()) :: t()
  def new(buffer, message, opts \\ []) when is_pid(buffer) and is_binary(message) do
    %__MODULE__{
      buffer: buffer,
      message: message,
      owner: Keyword.get(opts, :owner, buffer),
      opened_at: Keyword.get(opts, :opened_at, 0),
      allow_keep?: Keyword.get(opts, :allow_keep?, true),
      notice: Keyword.get(opts, :notice)
    }
  end

  @doc "Returns the banner notice for this admitted conflict."
  @spec notice_text(t()) :: String.t()
  def notice_text(%__MODULE__{notice: notice}) when is_binary(notice), do: notice

  def notice_text(%__MODULE__{message: message, allow_keep?: true}) do
    "#{Path.basename(message)} changed on disk. [r]eload / [k]eep"
  end

  def notice_text(%__MODULE__{message: message, allow_keep?: false}) do
    "#{Path.basename(message)} changed on disk during auto-save. [f]orce save / [r]eload"
  end

  @doc "Updates the banner notice owned by this admitted conflict."
  @spec with_notice(t(), String.t()) :: t()
  def with_notice(%__MODULE__{} = conflict, notice) when is_binary(notice) do
    %{conflict | notice: notice}
  end
end
