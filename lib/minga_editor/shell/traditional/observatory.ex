defmodule MingaEditor.Shell.Traditional.Observatory do
  @moduledoc """
  Pure lifecycle owner for the Traditional shell's BEAM Observatory.

  Refresh timers are correlated by semantic tokens. Expiring a scheduled
  refresh moves it to an in-flight state, and only the matching result can
  install data and arm the next refresh. Closing clears every surface value,
  so delayed ticks and results cannot restore a hidden observatory.
  """

  alias MingaEditor.Observatory.Data
  alias MingaEditor.Observatory.Inspection

  @type phase :: :idle | :scheduled | :collecting
  @type timer :: {reference(), reference()}
  @type t :: %__MODULE__{
          visible: boolean(),
          data: Data.t() | nil,
          timer: reference() | nil,
          token: reference() | nil,
          phase: phase(),
          inspection: Inspection.t() | nil,
          collapsed_pids: MapSet.t(pid()),
          selected_pid: pid() | nil,
          offer_id: non_neg_integer(),
          offer_seq: non_neg_integer()
        }

  defstruct visible: false,
            data: nil,
            timer: nil,
            token: nil,
            phase: :idle,
            inspection: nil,
            collapsed_pids: MapSet.new(),
            selected_pid: nil,
            offer_id: 0,
            offer_seq: 0

  @doc "Returns whether the Observatory surface is visible."
  @spec visible?(t()) :: boolean()
  def visible?(%__MODULE__{visible: visible}), do: visible

  @doc "Returns the current non-zero offer identity while visible, or 0 when hidden."
  @spec offer_id(t()) :: non_neg_integer()
  def offer_id(%__MODULE__{visible: false}), do: 0
  def offer_id(%__MODULE__{offer_id: id}) when id > 0, do: id
  def offer_id(%__MODULE__{data: %Data{offer_id: id}}) when id > 0, do: id
  def offer_id(%__MODULE__{}), do: 0

  @doc "Opens the surface and installs its first scheduled refresh."
  @spec open(t(), timer() | nil) :: t()
  def open(%__MODULE__{} = observatory, {timer, token})
      when is_reference(timer) and is_reference(token) do
    next = observatory.offer_seq + 1

    %{
      observatory
      | visible: true,
        timer: timer,
        token: token,
        phase: :scheduled,
        inspection: nil,
        collapsed_pids: MapSet.new(),
        selected_pid: nil,
        offer_id: next,
        offer_seq: next
    }
  end

  def open(%__MODULE__{} = observatory, nil) do
    next = observatory.offer_seq + 1

    %{
      observatory
      | visible: true,
        timer: nil,
        token: nil,
        phase: :idle,
        inspection: nil,
        collapsed_pids: MapSet.new(),
        selected_pid: nil,
        offer_id: next,
        offer_seq: next
    }
  end

  @doc "Closes the surface and invalidates scheduled or in-flight refreshes."
  @spec close(t()) :: t()
  def close(%__MODULE__{} = observatory) do
    %__MODULE__{
      observatory
      | visible: false,
        data: nil,
        timer: nil,
        token: nil,
        phase: :idle,
        inspection: nil,
        collapsed_pids: MapSet.new(),
        selected_pid: nil,
        offer_id: 0
    }
  end

  @doc "Returns the latest collected Observatory data."
  @spec data(t()) :: Data.t() | nil
  def data(%__MODULE__{data: data}), do: data

  @doc "Returns the active process inspection, when present."
  @spec inspection(t()) :: Inspection.t() | nil
  def inspection(%__MODULE__{inspection: inspection}), do: inspection

  @doc "Returns the timer handle that an effectful workflow should cancel."
  @spec timer(%__MODULE__{timer: reference() | nil}) :: reference() | nil
  def timer(%__MODULE__{timer: timer}), do: timer

  @doc "Expires a matching scheduled refresh and marks its collection in flight."
  @spec expire(t(), reference()) :: {:collect | :stale, t()}
  def expire(
        %__MODULE__{visible: true, phase: :scheduled, token: token} = observatory,
        token
      ) do
    {:collect, %{observatory | timer: nil, phase: :collecting}}
  end

  def expire(%__MODULE__{} = observatory, _token), do: {:stale, observatory}

  @doc "Returns whether a collection token is currently in flight."
  @spec collecting?(t(), reference()) :: boolean()
  def collecting?(%__MODULE__{visible: true, phase: :collecting, token: token}, token), do: true
  def collecting?(%__MODULE__{}, _token), do: false

  @doc "Completes a matching collection and schedules the next refresh."
  @spec complete(t(), reference(), Data.t(), timer()) :: {:accepted | :stale, t()}
  def complete(
        %__MODULE__{visible: true, phase: :collecting, token: token} = observatory,
        token,
        %Data{} = data,
        {timer, next_token}
      )
      when is_reference(timer) and is_reference(next_token) do
    next = observatory.offer_seq + 1

    {:accepted,
     %{
       observatory
       | data: data,
         timer: timer,
         token: next_token,
         phase: :scheduled,
         offer_id: next,
         offer_seq: next
     }}
  end

  def complete(%__MODULE__{} = observatory, _token, %Data{}, {_timer, _next_token}),
    do: {:stale, observatory}

  @doc "Installs data without changing refresh correlation."
  @spec replace_data(t(), Data.t() | nil) :: t()
  def replace_data(%__MODULE__{} = observatory, data) do
    next = observatory.offer_seq + 1

    offer =
      case data do
        %Data{offer_id: id} when id > 0 -> id
        _ -> next
      end

    %{observatory | data: data, offer_id: offer, offer_seq: max(next, offer)}
  end

  @doc "Shows or dismisses the process inspection float."
  @spec inspect(t(), Inspection.t() | nil) :: t()
  def inspect(%__MODULE__{} = observatory, inspection),
    do: %{observatory | inspection: inspection}

  @doc "Toggles expansion for a supervisor PID, selects it, clears inspection, and bumps offer_id."
  @spec toggle_expand(t(), pid()) :: t()
  def toggle_expand(%__MODULE__{} = observatory, pid) when is_pid(pid) do
    collapsed =
      if MapSet.member?(observatory.collapsed_pids, pid) do
        MapSet.delete(observatory.collapsed_pids, pid)
      else
        MapSet.put(observatory.collapsed_pids, pid)
      end

    next = observatory.offer_seq + 1

    %{
      observatory
      | collapsed_pids: collapsed,
        selected_pid: pid,
        inspection: nil,
        offer_id: next,
        offer_seq: next
    }
  end

  @doc "Selects a process PID without changing the row offer (metadata-only update)."
  @spec select_process(t(), pid()) :: t()
  def select_process(%__MODULE__{} = observatory, pid) when is_pid(pid) do
    %{observatory | selected_pid: pid}
  end

  @doc "Issues a fresh offer identity when an already-visible Observatory is reactivated."
  @spec refresh_offer(t()) :: t()
  def refresh_offer(%__MODULE__{visible: true} = observatory) do
    next = observatory.offer_seq + 1
    %{observatory | offer_id: next, offer_seq: next}
  end

  def refresh_offer(%__MODULE__{} = observatory), do: observatory
end
