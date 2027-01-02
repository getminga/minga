defmodule MingaEditor.State.Frontend do
  @moduledoc """
  Per-editor frontend connection and capability state.

  The value owns frontend identity, rendering policy, connection handles,
  terminal dimensions, capability negotiation, pressure reporting, and input
  correlation. Renderer-owned state lives in `MingaEditor.State.Render`.

  It also keeps the picker row fit the frontend last reported. Row fit is a presentation fact the frontend owns (ADR-0001), so the editor stores the report and never derives a row count itself.
  """

  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.TerminalReport
  alias MingaEditor.NativeIPC.NativePresentationObservation
  alias MingaEditor.State.ResourcePressure
  alias MingaEditor.Viewport

  @type backend :: :tui | :gui | :gtk | :native_gui | :headless
  @type rendering_policy :: :enabled | :disabled
  @type file_dialog_request_id :: 0..0xFFFFFFFF
  @type file_dialog_request ::
          :idle
          | {:open, file_dialog_request_id()}
          | {:save_as, file_dialog_request_id(), pid()}
          | {:attach_files, file_dialog_request_id(), map()}

  @typedoc """
  Whether the frontend is in the foreground: the terminal has the window focus, or the macOS app is active.

  `:unknown` until a frontend reports it. A terminal without focus reporting never reports, so a reader must decide what `:unknown` means for its own purpose and match all three values.
  """
  @type foreground_status :: :foreground | :background | :unknown

  @type presentation_waiter ::
          {reference(), pid(), non_neg_integer() | :any, non_neg_integer(), non_neg_integer()}

  @type t :: %__MODULE__{
          backend: backend(),
          rendering: rendering_policy(),
          port_manager: GenServer.server() | nil,
          terminal_viewport: Viewport.t(),
          text_inset: non_neg_integer(),
          picker_rows: pos_integer() | nil,
          capabilities: Capabilities.t(),
          foreground: foreground_status(),
          terminal_report: TerminalReport.t() | nil,
          resource_pressure: ResourcePressure.t(),
          native_presentation: NativePresentationObservation.t() | nil,
          presentation_waiters: [presentation_waiter()],
          last_input_seq: non_neg_integer(),
          composer_input_offer: pos_integer() | nil,
          composer_send_now?: boolean(),
          file_dialog: file_dialog_request(),
          next_file_dialog_request_id: file_dialog_request_id()
        }

  defstruct backend: :headless,
            rendering: :enabled,
            port_manager: nil,
            terminal_viewport: Viewport.new(24, 80),
            text_inset: 0,
            picker_rows: nil,
            capabilities: %Capabilities{},
            foreground: :unknown,
            terminal_report: nil,
            resource_pressure: ResourcePressure.new(),
            native_presentation: nil,
            presentation_waiters: [],
            last_input_seq: 0,
            composer_input_offer: nil,
            composer_send_now?: false,
            file_dialog: :idle,
            next_file_dialog_request_id: 1

  @doc "Builds frontend state from editor startup options."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    backend = Keyword.get(opts, :backend, :headless)

    %__MODULE__{
      backend: backend,
      rendering: Keyword.get(opts, :rendering, :enabled),
      port_manager: Keyword.get(opts, :port_manager),
      terminal_viewport: Keyword.get(opts, :terminal_viewport, Viewport.new(24, 80)),
      capabilities: Keyword.get(opts, :capabilities, %Capabilities{})
    }
  end

  @doc """
  Returns whether the frontend runs on the same machine as the editor core, so something the core launches, such as an image viewer, opens on the screen the person is looking at.

  Every frontend today is a Port child of the core's frontend manager, so it is local only when that manager is a process on this node. A terminal frontend is also remote when the core itself runs in an SSH session (`SSH_CONNECTION` or `SSH_TTY` in `env`), because the terminal it draws in is on the machine the person connected from.
  """
  @spec local_to_core?(t(), %{String.t() => String.t()}) :: boolean()
  def local_to_core?(%__MODULE__{} = frontend, env \\ System.get_env()),
    do: manager_on_this_node?(frontend.port_manager) and not ssh_terminal?(frontend, env)

  @spec manager_on_this_node?(term()) :: boolean()
  defp manager_on_this_node?(pid) when is_pid(pid), do: node(pid) == node()
  defp manager_on_this_node?(name) when is_atom(name) and name != nil, do: true
  defp manager_on_this_node?({name, node}) when is_atom(name), do: node == node()
  defp manager_on_this_node?(_none), do: false

  @spec ssh_terminal?(t(), %{String.t() => String.t()}) :: boolean()
  defp ssh_terminal?(%__MODULE__{capabilities: %Capabilities{frontend_type: :tui}}, env),
    do: Map.has_key?(env, "SSH_CONNECTION") or Map.has_key?(env, "SSH_TTY")

  defp ssh_terminal?(%__MODULE__{}, _env), do: false

  @doc "Returns whether this editor emits rendered frames."
  @spec rendering_enabled?(t()) :: boolean()
  def rendering_enabled?(%__MODULE__{rendering: :enabled}), do: true
  def rendering_enabled?(%__MODULE__{rendering: :disabled}), do: false

  @doc "Accepts frontend capability negotiation."
  @spec accept_capabilities(t(), Capabilities.t()) :: t()
  def accept_capabilities(%__MODULE__{} = frontend, %Capabilities{} = capabilities),
    do: %{frontend | capabilities: capabilities}

  @doc "Records whether the frontend reported that it is in the foreground or in the background."
  @spec report_foreground(t(), :foreground | :background) :: t()
  def report_foreground(%__MODULE__{} = frontend, status)
      when status in [:foreground, :background] do
    capabilities =
      if frontend.capabilities.platform == :tui and frontend.capabilities.focus_evidence == :none do
        %{frontend.capabilities | focus_evidence: :terminal_focus_reporting}
      else
        frontend.capabilities
      end

    %{frontend | foreground: status, capabilities: capabilities}
  end

  @doc "Returns whether the frontend is in the foreground, in the background, or has not said."
  @spec foreground(t()) :: foreground_status()
  def foreground(%__MODULE__{foreground: status}), do: status

  @doc "Replaces the terminal frontend's report of its host terminal's features. Each report is a complete snapshot."
  @spec accept_terminal_report(t(), TerminalReport.t()) :: t()
  def accept_terminal_report(%__MODULE__{} = frontend, %TerminalReport{} = report),
    do: %{frontend | terminal_report: report}

  @doc "Returns the terminal frontend's report, or `nil` when the frontend has no host terminal or has not reported yet."
  @spec terminal_report(t()) :: TerminalReport.t() | nil
  def terminal_report(%__MODULE__{terminal_report: report}), do: report

  @doc "Forgets what a frontend connection reported about itself: a new connection reports again."
  @spec clear_connection_reports(t()) :: t()
  def clear_connection_reports(%__MODULE__{} = frontend),
    do: %{frontend | foreground: :unknown, terminal_report: nil}

  @doc "Clears connection-scoped native presentation evidence."
  @spec clear_native_presentation(t()) :: t()
  def clear_native_presentation(%__MODULE__{} = frontend),
    do: %{frontend | native_presentation: nil}

  @doc """
  Records the grid reported by the active frontend and its text inset.

  The text inset is how many columns at the end of every editor pane's text area the frontend's own gutter margins cover; the frontend measures it (ADR-0001). A frontend that draws no such margin reports 0.
  """
  @spec resize_terminal(t(), Viewport.t(), non_neg_integer()) :: t()
  def resize_terminal(%__MODULE__{} = frontend, %Viewport{} = viewport, text_inset \\ 0)
      when is_integer(text_inset) and text_inset >= 0,
      do: %{frontend | terminal_viewport: viewport, text_inset: text_inset}

  @doc """
  Records how many result rows the frontend's picker list shows.

  The report outlives the picker that produced it, so a key typed before the next picker is drawn pages by the rows the frontend last showed.
  """
  @spec report_picker_rows(t(), pos_integer()) :: t()
  def report_picker_rows(%__MODULE__{} = frontend, rows) when is_integer(rows) and rows > 0,
    do: %{frontend | picker_rows: rows}

  @doc "Forgets the picker row report when another frontend attaches."
  @spec clear_picker_rows(t()) :: t()
  def clear_picker_rows(%__MODULE__{} = frontend), do: %{frontend | picker_rows: nil}

  @doc """
  Returns how many rows one picker page moves.

  A frontend that has reported its picker rows pages by that count. Until a report arrives, a page is one row: the editor cannot know what the frontend shows, and a page must never pass a row the user has not seen.
  """
  @spec picker_page_rows(t()) :: pos_integer()
  def picker_page_rows(%__MODULE__{picker_rows: nil}), do: 1
  def picker_page_rows(%__MODULE__{picker_rows: rows}), do: rows

  @doc "Scopes a committed composer offer to one dispatched input."
  @spec composer_input(t(), pos_integer() | nil, boolean()) :: t()
  def composer_input(%__MODULE__{} = frontend, offer, send_now? \\ false),
    do: %{frontend | composer_input_offer: offer, composer_send_now?: send_now?}

  @doc "Records the frontend's current resource-pressure report."
  @spec report_resource_pressure(t(), boolean(), ResourcePressure.thermal_state()) :: t()
  def report_resource_pressure(%__MODULE__{} = frontend, low_power?, thermal_state)
      when is_boolean(low_power?) do
    pressure = ResourcePressure.update(frontend.resource_pressure, low_power?, thermal_state)
    %{frontend | resource_pressure: pressure}
  end

  @doc "Records the latest native presentation proven by the connected frontend."
  @spec observe_native_presentation(t(), NativePresentationObservation.t()) :: t()
  def observe_native_presentation(
        %__MODULE__{} = frontend,
        %NativePresentationObservation{} = observation
      ),
      do: %{frontend | native_presentation: observation}

  @doc """
  Registers a bounded presentation waiter for an in-flight navigation target or operation, returning any older waiters on the same `(window_id, revision)` that were overwritten before rendering (or evicted beyond capacity).
  """
  @spec register_presentation_waiter(
          t(),
          reference(),
          pid(),
          non_neg_integer() | :any,
          non_neg_integer(),
          non_neg_integer()
        ) :: {[{reference(), pid()}], t()}
  def register_presentation_waiter(
        %__MODULE__{presentation_waiters: waiters} = frontend,
        ref,
        pid,
        token,
        window_id,
        revision
      )
      when is_reference(ref) and is_pid(pid) do
    {superseded, kept} =
      Enum.split_with(waiters, fn {_waiter_ref, _waiter_pid, _waiter_token, w_id, rev} ->
        w_id == window_id and rev == revision
      end)

    {retained, evicted} = Enum.split([{ref, pid, token, window_id, revision} | kept], 64)

    retired =
      Enum.map(superseded ++ evicted, fn {waiter_ref, waiter_pid, _tok, _w_id, _rev} ->
        {waiter_ref, waiter_pid}
      end)

    {retired, %{frontend | presentation_waiters: retained}}
  end

  @doc """
  Partitions presentation waiters for `observation` into exact revision matches, superseded earlier waiters on the same window, and still-pending waiters.

  A waiter is confirmed only when `observation` presents its exact submitted `application_revision` on its `window_id` (and matching `target_token`). Earlier waiters on the same `window_id` whose revision was skipped by frame coalescing (`obs.application_revision > revision`) can no longer be confirmed and are retired as superseded.
  """
  @spec settle_presentation_waiters(t(), NativePresentationObservation.t()) ::
          {[{reference(), pid()}], [{reference(), pid()}], t()}
  def settle_presentation_waiters(
        %__MODULE__{presentation_waiters: waiters} = frontend,
        %NativePresentationObservation{} = obs
      ) do
    {matched, superseded, remaining} =
      Enum.reduce(waiters, {[], [], []}, fn {ref, pid, token, window_id, revision} = entry,
                                            {m, s, r} ->
        cond do
          obs.window_id == window_id and obs.application_revision == revision and
              (token == :any or obs.target_token == token) ->
            {[{ref, pid} | m], s, r}

          obs.window_id == window_id and obs.application_revision > revision ->
            {m, [{ref, pid} | s], r}

          true ->
            {m, s, [entry | r]}
        end
      end)

    {Enum.reverse(matched), Enum.reverse(superseded),
     %{frontend | presentation_waiters: Enum.reverse(remaining)}}
  end

  @doc "Removes a presentation waiter when its caller cancels or times out."
  @spec cancel_presentation_waiter(t(), reference()) :: t()
  def cancel_presentation_waiter(%__MODULE__{presentation_waiters: waiters} = frontend, ref)
      when is_reference(ref) do
    remaining = Enum.reject(waiters, fn {waiter_ref, _, _, _, _} -> waiter_ref == ref end)
    %{frontend | presentation_waiters: remaining}
  end

  @doc "Begins one native file-dialog request and retains its BEAM-owned origin."
  @spec begin_file_dialog(t(), :open | {:save_as, pid()} | {:attach_files, map()}) ::
          {:ok, file_dialog_request_id(), t()} | {:error, :busy}
  def begin_file_dialog(%__MODULE__{file_dialog: :idle} = frontend, :open) do
    request_id = frontend.next_file_dialog_request_id

    {:ok, request_id,
     %{
       frontend
       | file_dialog: {:open, request_id},
         next_file_dialog_request_id: next_request_id(request_id)
     }}
  end

  def begin_file_dialog(%__MODULE__{file_dialog: :idle} = frontend, {:save_as, buffer})
      when is_pid(buffer) do
    request_id = frontend.next_file_dialog_request_id

    {:ok, request_id,
     %{
       frontend
       | file_dialog: {:save_as, request_id, buffer},
         next_file_dialog_request_id: next_request_id(request_id)
     }}
  end

  def begin_file_dialog(%__MODULE__{file_dialog: :idle} = frontend, {:attach_files, origin})
      when is_map(origin) do
    request_id = frontend.next_file_dialog_request_id

    {:ok, request_id,
     %{
       frontend
       | file_dialog: {:attach_files, request_id, origin},
         next_file_dialog_request_id: next_request_id(request_id)
     }}
  end

  def begin_file_dialog(%__MODULE__{}, _request), do: {:error, :busy}

  @doc "Takes the matching file-dialog origin and rejects stale or mismatched results."
  @spec take_file_dialog(t(), file_dialog_request_id()) ::
          {:ok, file_dialog_request(), t()} | :stale
  def take_file_dialog(
        %__MODULE__{file_dialog: {:open, request_id}} = frontend,
        request_id
      ),
      do: {:ok, frontend.file_dialog, %{frontend | file_dialog: :idle}}

  def take_file_dialog(
        %__MODULE__{file_dialog: {:save_as, request_id, _buffer}} = frontend,
        request_id
      ),
      do: {:ok, frontend.file_dialog, %{frontend | file_dialog: :idle}}

  def take_file_dialog(
        %__MODULE__{file_dialog: {:attach_files, request_id, _origin}} = frontend,
        request_id
      ),
      do: {:ok, frontend.file_dialog, %{frontend | file_dialog: :idle}}

  def take_file_dialog(%__MODULE__{}, _request_id), do: :stale

  @doc "Clears a request whose frontend command was not admitted."
  @spec cancel_file_dialog(t(), file_dialog_request_id()) :: t()
  def cancel_file_dialog(%__MODULE__{} = frontend, request_id) do
    case take_file_dialog(frontend, request_id) do
      {:ok, _request, next} -> next
      :stale -> frontend
    end
  end

  @doc "Drops connection-scoped file-dialog ownership without reusing its request id."
  @spec clear_file_dialog(t()) :: t()
  def clear_file_dialog(%__MODULE__{} = frontend), do: %{frontend | file_dialog: :idle}

  @doc "Correlates the next committed frame with the latest frontend input."
  @spec correlate_input(t(), non_neg_integer()) :: t()
  def correlate_input(%__MODULE__{} = frontend, sequence)
      when is_integer(sequence) and sequence >= 0,
      do: %{frontend | last_input_seq: sequence}

  @spec next_request_id(file_dialog_request_id()) :: file_dialog_request_id()
  defp next_request_id(0xFFFFFFFF), do: 1
  defp next_request_id(request_id), do: request_id + 1
end
