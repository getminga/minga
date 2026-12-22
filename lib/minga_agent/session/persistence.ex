defmodule MingaAgent.Session.Persistence do
  @moduledoc """
  Owns transcript save intent, timer correlation, save locking, and retry state.

  Tracks whether a save is currently in flight (`saving?`) and whether new
  changes arrived during an active save (`dirty_during_save?`), so concurrent
  or failed writes never drop dirty state or overwrite an active timer. Session
  owns timer and storage effects; this value only calculates bookkeeping
  transitions.
  """

  @retry_delays {5_000, 10_000, 20_000, 40_000, 60_000}

  @typedoc "A semantic timer token paired with the runtime timer reference."
  @type timer :: {token :: reference(), timer_ref :: reference()}

  @typedoc "Focused transcript persistence bookkeeping."
  @type t :: %__MODULE__{
          enabled?: boolean(),
          timer: timer() | nil,
          dirty?: boolean(),
          saving?: boolean(),
          dirty_during_save?: boolean(),
          retry_count: non_neg_integer()
        }

  @enforce_keys [:enabled?]
  defstruct enabled?: true,
            timer: nil,
            dirty?: false,
            saving?: false,
            dirty_during_save?: false,
            retry_count: 0

  @doc "Creates persistence bookkeeping for one Session."
  @spec new(boolean()) :: t()
  def new(enabled?) when is_boolean(enabled?), do: %__MODULE__{enabled?: enabled?}

  @doc "Returns whether transcript persistence is enabled."
  @spec enabled?(t()) :: boolean()
  def enabled?(%__MODULE__{} = persistence), do: persistence.enabled?

  @doc "Returns whether the transcript has unsaved changes."
  @spec dirty?(t()) :: boolean()
  def dirty?(%__MODULE__{} = persistence), do: persistence.dirty?

  @doc "Returns whether a transcript write is currently in flight."
  @spec saving?(t()) :: boolean()
  def saving?(%__MODULE__{} = persistence), do: persistence.saving?

  @doc "Marks the transcript dirty and returns the timer Session must cancel."
  @spec changed(t()) :: {t(), timer() | nil}
  def changed(%__MODULE__{enabled?: false} = persistence), do: {persistence, nil}

  def changed(%__MODULE__{} = persistence) do
    next = %__MODULE__{
      persistence
      | timer: nil,
        dirty?: true,
        dirty_during_save?: persistence.saving? or persistence.dirty_during_save?,
        retry_count: 0
    }

    {next, persistence.timer}
  end

  @doc "Installs a runtime timer under its semantic delivery token when dirty and idle."
  @spec scheduled(t(), reference(), reference()) ::
          {:ok, t()} | {:error, :disabled | :not_dirty | :saving | :already_scheduled}
  def scheduled(%__MODULE__{enabled?: false}, _token, _timer_ref), do: {:error, :disabled}
  def scheduled(%__MODULE__{dirty?: false}, _token, _timer_ref), do: {:error, :not_dirty}
  def scheduled(%__MODULE__{saving?: true}, _token, _timer_ref), do: {:error, :saving}

  def scheduled(%__MODULE__{timer: {_existing_token, _existing_ref}}, _token, _timer_ref),
    do: {:error, :already_scheduled}

  def scheduled(
        %__MODULE__{enabled?: true, dirty?: true, saving?: false, timer: nil} = persistence,
        token,
        timer_ref
      )
      when is_reference(token) and is_reference(timer_ref) do
    {:ok, %__MODULE__{persistence | timer: {token, timer_ref}}}
  end

  @doc "Consumes a due save token and acquires the save lock, or rejects stale or unready timers."
  @spec save_due(t(), reference()) :: {:save, t()} | :stale
  def save_due(
        %__MODULE__{enabled?: true, dirty?: true, saving?: false, timer: {token, _timer_ref}} =
          persistence,
        token
      ) do
    next = %__MODULE__{persistence | timer: nil, saving?: true, dirty_during_save?: false}
    {:save, next}
  end

  def save_due(%__MODULE__{}, _token), do: :stale

  @doc "Acquires the save lock for a synchronous write, returning any timer Session must cancel."
  @spec begin_save(t()) :: {:ok, t(), timer() | nil} | {:error, :disabled | :saving}
  def begin_save(%__MODULE__{enabled?: false}), do: {:error, :disabled}
  def begin_save(%__MODULE__{saving?: true}), do: {:error, :saving}

  def begin_save(%__MODULE__{enabled?: true, saving?: false} = persistence) do
    next = %__MODULE__{
      persistence
      | timer: nil,
        dirty?: true,
        saving?: true,
        dirty_during_save?: false
    }

    {:ok, next, persistence.timer}
  end

  @doc "Records a successful write, preserving dirty state if changes arrived during the save."
  @spec saved(t()) :: {:ok, t()} | {:error, :disabled | :not_saving}
  def saved(%__MODULE__{enabled?: false}), do: {:error, :disabled}
  def saved(%__MODULE__{saving?: false}), do: {:error, :not_saving}

  def saved(%__MODULE__{enabled?: true, saving?: true} = persistence) do
    next = %__MODULE__{
      persistence
      | saving?: false,
        dirty?: persistence.dirty_during_save?,
        dirty_during_save?: false,
        retry_count: 0
    }

    {:ok, next}
  end

  @doc "Records a failed write and returns the next retry delay."
  @spec failed(t()) :: {:ok, t(), pos_integer()} | {:error, :disabled | :not_saving}
  def failed(%__MODULE__{enabled?: false}), do: {:error, :disabled}
  def failed(%__MODULE__{saving?: false}), do: {:error, :not_saving}

  def failed(%__MODULE__{enabled?: true, saving?: true} = persistence) do
    retry_count = persistence.retry_count + 1

    next = %__MODULE__{
      persistence
      | saving?: false,
        dirty?: true,
        dirty_during_save?: false,
        retry_count: retry_count
    }

    {:ok, next, retry_delay_ms(retry_count)}
  end

  @doc "Cancels bookkeeping for the current timer and returns its runtime effect handle."
  @spec cancel(t()) :: {t(), timer() | nil}
  def cancel(%__MODULE__{enabled?: false} = persistence), do: {persistence, nil}

  def cancel(%__MODULE__{} = persistence) do
    {%__MODULE__{persistence | timer: nil}, persistence.timer}
  end

  @doc "Marks a restored transcript as already persisted when persistence is enabled and active."
  @spec restored(t()) :: {t(), timer() | nil}
  def restored(%__MODULE__{enabled?: false} = persistence), do: {persistence, nil}

  def restored(%__MODULE__{dirty?: false, timer: nil, saving?: false} = persistence),
    do: {persistence, nil}

  def restored(%__MODULE__{enabled?: true} = persistence) do
    next = %__MODULE__{
      persistence
      | timer: nil,
        dirty?: false,
        saving?: false,
        dirty_during_save?: false,
        retry_count: 0
    }

    {next, persistence.timer}
  end

  @spec retry_delay_ms(pos_integer()) :: pos_integer()
  defp retry_delay_ms(retry_count) do
    index = min(retry_count, tuple_size(@retry_delays)) - 1
    elem(@retry_delays, index)
  end
end
