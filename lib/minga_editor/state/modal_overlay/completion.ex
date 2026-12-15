defmodule MingaEditor.State.ModalOverlay.Completion do
  @moduledoc """
  Modal-overlay payload for the completion menu.

  The completion menu is logically per-tab: it tracks the cursor position of
  the buffer that triggered it. The `owner` field carries the tab identifier
  so the tab-switch hook (`MingaEditor.Shell.Traditional.ModalWorkflow.dismiss_if_stale/1`) can auto-dismiss
  completion that no longer belongs to the active tab. The originating
  `buffer` also fences acceptance and retirement within that tab.

  ## Trigger lifecycle

  The completion trigger (debounce/pending-ref machinery) is part of the
  modal's lifecycle: it only matters while completion is being driven, and
  resets when completion dismisses. Carrying the trigger on the payload —
  rather than as an independent field on workspace state — keeps the
  modal's lifecycle self-contained and removes a per-tab field that other
  callers had to know about.
  """

  alias Minga.Editing.Completion
  alias Minga.Editing.Completion.Session
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.State.Tab
  alias MingaEditor.Window

  @typedoc """
  Identifier of the tab that triggered completion.

  Tab IDs are the positive integer keys of `MingaEditor.State.TabBar`'s tab map. `nil` is valid while completion-trigger work starts before a tab is available.
  """
  @type owner :: Tab.id() | nil

  @typedoc """
  The user-visible completion menu, or `nil` while a request is pending.

  `nil` represents the brief window between the trigger firing an LSP
  request and the response arriving. The render layer paints nothing
  while completion is `nil`; the modal exists so the trigger's debounce/
  pending-ref state has a home.
  """
  @type completion_or_nil :: Completion.t() | nil

  @type t :: %__MODULE__{
          completion: completion_or_nil(),
          trigger: CompletionTrigger.t(),
          owner: owner(),
          window_id: Window.id() | nil,
          buffer: pid() | nil,
          opened_at: integer(),
          presentation_generation: pos_integer()
        }

  @enforce_keys [:owner]
  defstruct [
    :owner,
    window_id: nil,
    buffer: nil,
    completion: nil,
    trigger: nil,
    opened_at: 0,
    presentation_generation: 1
  ]

  @doc """
  Builds a completion payload bound to `owner` (typically a tab id) and optional pane/buffer origin.

  Pass `:completion` to seed an already-resolved completion menu, or
  omit to open a payload that just tracks the trigger lifecycle while
  an LSP request is in flight.
  """
  @spec new(owner(), keyword()) :: t()
  def new(owner, opts \\ []) when (is_integer(owner) and owner > 0) or is_nil(owner) do
    %CompletionTrigger{} = trigger = Keyword.get(opts, :trigger, CompletionTrigger.new())
    buffer = Keyword.get(opts, :buffer, session_buffer(trigger))

    %__MODULE__{
      completion: Keyword.get(opts, :completion),
      trigger: trigger,
      owner: owner,
      window_id: Keyword.get(opts, :window_id),
      buffer: buffer,
      opened_at: Keyword.get(opts, :opened_at, 0),
      presentation_generation: Keyword.get(opts, :presentation_generation, 1)
    }
  end

  @doc "Binds missing pane and buffer origin fields from the editor context."
  @spec bind_origin(t(), Window.id() | nil, pid() | nil) :: t()
  def bind_origin(%__MODULE__{} = payload, window_id, buffer) do
    %{
      payload
      | window_id: payload.window_id || window_id,
        buffer: payload.buffer || session_buffer(payload.trigger) || buffer
    }
  end

  @doc "Returns whether the active pane and buffer match this completion's recorded origin."
  @spec origin_matches?(t(), Window.id() | nil, pid() | nil) :: boolean()
  def origin_matches?(%__MODULE__{} = payload, window_id, buffer) do
    window_matches? = is_nil(payload.window_id) or payload.window_id == window_id
    buffer_matches? = is_nil(payload.buffer) or payload.buffer == buffer
    session_matches? = session_matches?(payload.trigger, buffer)
    window_matches? and buffer_matches? and session_matches?
  end

  @spec session_matches?(CompletionTrigger.t() | nil, pid() | nil) :: boolean()
  defp session_matches?(%CompletionTrigger{session: %Session{buffer: session_buffer}}, buffer),
    do: session_buffer == buffer

  defp session_matches?(_trigger, _buffer), do: true

  @spec session_buffer(CompletionTrigger.t() | nil) :: pid() | nil
  defp session_buffer(%CompletionTrigger{session: %Session{buffer: buffer}}), do: buffer
  defp session_buffer(_trigger), do: nil

  @doc "Returns the opaque generation of this completion presentation lifecycle."
  @spec presentation_generation(t()) :: pos_integer()
  def presentation_generation(%__MODULE__{presentation_generation: generation}), do: generation

  @doc """
  Replaces the inner `Completion.t()` on the payload while preserving lifecycle ownership.

  Automatic ranking, filtering, and resolve updates use this transition. They must not turn the current default into a user-owned selection.
  """
  @spec put_completion(t(), completion_or_nil()) :: t()
  def put_completion(%__MODULE__{} = payload, completion)
      when is_struct(completion, Completion) or is_nil(completion) do
    %{payload | completion: completion}
  end

  @doc "Records a completion value selected by explicit user navigation."
  @spec navigate(t(), Completion.t()) :: t()
  def navigate(%__MODULE__{} = payload, %Completion{} = completion) do
    %{
      payload
      | completion: completion,
        trigger: CompletionTrigger.sync_selection(payload.trigger, completion)
    }
  end

  @doc """
  Replaces the inner trigger on the payload. The only sanctioned way to
  update the trigger from outside this module.
  """
  @spec put_trigger(t(), CompletionTrigger.t()) :: t()
  def put_trigger(%__MODULE__{} = payload, %CompletionTrigger{} = trigger) do
    %{payload | trigger: trigger}
  end
end
