defmodule MingaEditor.Extension.Sidebar.Entry do
  @moduledoc """
  Source-owned sidebar registration metadata.

  The sidebar registry stores this struct in ETS so layout, input, TUI rendering, and GUI emit share one typed shape instead of passing bare maps across module boundaries.
  """

  alias Minga.Extension.{ContributionCleanup, Publication}
  alias MingaEditor.Extension.Sidebar.Snapshot

  @typedoc "Contribution source that owns a sidebar."
  @type source :: ContributionCleanup.contribution_source()

  @typedoc "Sidebar placement."
  @type placement :: :left | :right

  @typedoc "Action handler invoked through the editor action pipeline."
  @type action_handler ::
          (MingaEditor.State.t(), String.t(), map() ->
             MingaEditor.State.t() | :unhandled | {:schedule, MingaEditor.State.t(), term()})
          | {module(), atom()}
          | {module(), atom(), [term()]}
          | nil

  @type t :: %__MODULE__{
          source: source(),
          id: String.t(),
          display_name: String.t(),
          description: String.t(),
          placement: placement(),
          priority: integer(),
          preferred_width: pos_integer(),
          visible?: boolean(),
          focused?: boolean(),
          semantic_kind: String.t(),
          icon: String.t(),
          input_handler: module() | nil,
          action_handler: action_handler(),
          notify_on_close?: boolean(),
          badge_count: non_neg_integer() | nil,
          offer: pos_integer(),
          snapshot: Snapshot.t(),
          revision: reference() | nil,
          row_revision: reference() | nil,
          selection: {non_neg_integer(), non_neg_integer()} | nil,
          focus_request: {pos_integer(), boolean()} | nil
        }

  @enforce_keys [:source, :id, :display_name, :semantic_kind]
  defstruct source: nil,
            id: nil,
            display_name: nil,
            description: "",
            placement: :left,
            priority: 100,
            preferred_width: 30,
            visible?: false,
            focused?: false,
            semantic_kind: nil,
            icon: "sidebar.left",
            input_handler: nil,
            action_handler: nil,
            notify_on_close?: false,
            badge_count: nil,
            offer: 1,
            snapshot: %Snapshot{rows: [], structural_fingerprint: 0, selection_fingerprint: 0},
            revision: nil,
            row_revision: nil,
            selection: nil,
            focus_request: nil

  @doc "Returns whether this registration has a sidebar action."
  @spec actionable?(t()) :: boolean()
  def actionable?(%__MODULE__{action_handler: handler}), do: not is_nil(handler)

  @doc "Updates the cached snapshot, keeping `offer` unchanged when only selection/focus changed or content is identical."
  @spec publish_snapshot(t(), Snapshot.t()) :: t()
  def publish_snapshot(%__MODULE__{snapshot: snapshot, row_revision: revision} = entry, snapshot)
      when revision != nil, do: entry

  def publish_snapshot(%__MODULE__{} = entry, %Snapshot{} = snapshot) do
    same_structure? = Snapshot.same_structure?(entry.snapshot, snapshot)
    same_rows? = same_structure? or Snapshot.same_rows?(entry.snapshot, snapshot)
    offer = if same_structure?, do: entry.offer, else: Publication.next_wire_id()

    %{
      entry
      | snapshot: snapshot,
        offer: offer,
        revision: make_ref(),
        row_revision:
          if(same_rows? and entry.row_revision != nil, do: entry.row_revision, else: make_ref()),
        selection: Snapshot.selection(snapshot)
    }
  end

  @doc "Updates visibility, issuing a fresh offer when a hidden sidebar becomes visible again."
  @spec set_visible(t(), boolean()) :: t()
  def set_visible(%__MODULE__{visible?: visible?} = entry, visible?), do: entry

  def set_visible(%__MODULE__{} = entry, visible?) when is_boolean(visible?) do
    focus_request =
      if visible?,
        do: entry.focus_request,
        else: {System.unique_integer([:positive, :monotonic]), false}

    refresh_offer(%{entry | visible?: visible?, focused?: false, focus_request: focus_request})
  end

  @doc "Issues a fresh offer token for this sidebar."
  @spec refresh_offer(t()) :: t()
  def refresh_offer(%__MODULE__{} = entry),
    do: %{entry | offer: Publication.next_wire_id(), revision: make_ref()}

  @doc "Decorates a projected entry with the Editor’s selected focus."
  @spec set_focused(t(), boolean()) :: t()
  def set_focused(%__MODULE__{} = entry, focused?) when is_boolean(focused?),
    do: %{entry | focused?: focused?}

  @doc "Records a request for the Editor to focus or blur this sidebar."
  @spec request_focus(t(), boolean()) :: t()
  def request_focus(%__MODULE__{} = entry, focused?) when is_boolean(focused?),
    do: %{
      entry
      | focus_request: {System.unique_integer([:positive, :monotonic]), focused?},
        revision: make_ref()
    }

  @doc "Updates the badge count without rotating the offer."
  @spec set_badge_count(t(), non_neg_integer() | nil) :: t()
  def set_badge_count(%__MODULE__{badge_count: badge_count} = entry, badge_count), do: entry

  def set_badge_count(%__MODULE__{} = entry, badge_count)
      when is_nil(badge_count) or (is_integer(badge_count) and badge_count >= 0),
      do: %{entry | badge_count: badge_count, revision: make_ref()}
end
