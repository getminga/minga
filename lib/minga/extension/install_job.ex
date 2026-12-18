defmodule Minga.Extension.InstallJob do
  @moduledoc """
  One extension's background install: where it is, how often it was tried, and why it last failed.

  `Minga.Extension.BackgroundInstall` owns these. The stages run in this order: `:waiting` until its turn, `:resolving` while Mix picks versions, `:downloading` while packages or the Git checkout arrive, `:compiling` while it builds and loads, then `:ready` once its commands, keys and panels are registered, or `:failed`. A retry goes back to `:waiting` as a new attempt: `attempt` counts the tries, so work started for an earlier try can tell it is no longer current.

  `installer` names the installer process that owns the job. A restarted installer counts attempts from 1 again, so an attempt number alone does not say which run it is; `run/1`, the installer and the attempt together, does.
  """

  @typedoc "Where an install stands."
  @type stage :: :waiting | :resolving | :downloading | :compiling | :ready | :failed

  @typedoc "Where the extension comes from, which decides how it installs."
  @type source :: :hex | :git

  @typedoc "One installer process's identity, new each time the installer starts."
  @type installer :: reference()

  @typedoc "One run of one install: the installer that ran it and its attempt there. No two runs share it, even across installer restarts."
  @type run :: {installer(), pos_integer()}

  @enforce_keys [:name, :source, :installer]
  defstruct [
    :name,
    :source,
    :installer,
    :reason,
    :started_at_ms,
    :duration_ms,
    stage: :waiting,
    failures: 0,
    attempt: 1
  ]

  @type t :: %__MODULE__{
          name: atom(),
          source: source(),
          installer: installer(),
          stage: stage(),
          failures: non_neg_integer(),
          attempt: pos_integer(),
          reason: String.t() | nil,
          started_at_ms: integer() | nil,
          duration_ms: non_neg_integer() | nil
        }

  @stage_order [:waiting, :resolving, :downloading, :compiling]

  @doc "A job of `installer` waiting for its first install."
  @spec new(atom(), source(), installer()) :: t()
  def new(name, source, installer)
      when is_atom(name) and source in [:hex, :git] and is_reference(installer),
      do: %__MODULE__{name: name, source: source, installer: installer}

  @doc "The run the job's current attempt is."
  @spec run(t()) :: run()
  def run(%__MODULE__{installer: installer, attempt: attempt}), do: {installer, attempt}

  @doc "Whether the install is still waiting or running, which is what the modeline counts."
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{stage: stage}), do: stage in @stage_order

  @doc "The install started now, at `now_ms` on the monotonic clock."
  @spec start(t(), integer()) :: t()
  def start(%__MODULE__{} = job, now_ms), do: %{job | started_at_ms: now_ms, reason: nil}

  @doc """
  Moves a running install to `stage`. Stages only move forward, so a late line that names an earlier step changes nothing; a finished install stays finished.
  """
  @spec advance(t(), :resolving | :downloading | :compiling) :: t()
  def advance(%__MODULE__{stage: current} = job, stage) when stage in @stage_order do
    if current in @stage_order and rank(stage) > rank(current),
      do: %{job | stage: stage},
      else: job
  end

  @doc "The install finished and the extension is loaded."
  @spec ready(t(), integer()) :: t()
  def ready(%__MODULE__{} = job, now_ms),
    do: %{job | stage: :ready, reason: nil, duration_ms: elapsed(job, now_ms)}

  @doc "The install or the load failed with `reason`."
  @spec fail(t(), String.t(), integer()) :: t()
  def fail(%__MODULE__{failures: failures} = job, reason, now_ms) when is_binary(reason),
    do: %{
      job
      | stage: :failed,
        reason: reason,
        failures: failures + 1,
        duration_ms: elapsed(job, now_ms)
    }

  @doc "A failed install goes back in line for another try, as the next attempt."
  @spec retry(t()) :: t()
  def retry(%__MODULE__{stage: :failed, attempt: attempt} = job),
    do: %{job | stage: :waiting, started_at_ms: nil, duration_ms: nil, attempt: attempt + 1}

  @spec rank(stage()) :: non_neg_integer()
  defp rank(stage), do: Enum.find_index(@stage_order, &(&1 == stage))

  @spec elapsed(t(), integer()) :: non_neg_integer() | nil
  defp elapsed(%__MODULE__{started_at_ms: nil}, _now_ms), do: nil
  defp elapsed(%__MODULE__{started_at_ms: started}, now_ms), do: max(now_ms - started, 0)
end
