defmodule MingaEditor.Shell.Traditional.DiagnosticsDrawer do
  @moduledoc """
  A diagnostics publication offered for one buffer in one window.

  Rows are fixed for the lifetime of their offer. Selection moves without rebuilding the rows. A frontend activates a row by its offered ID, never by the visible index or the editor's current cursor.
  """

  alias Minga.Buffer.TextSnapshot
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias MingaEditor.Window

  @type offer_id :: pos_integer()
  @type row_id :: pos_integer()
  @type row ::
          {row_id(), Diagnostic.position(), Diagnostic.severity(), String.t(), String.t() | nil}
  @type source ::
          {{Window.id(), pos_integer()}, pid(), non_neg_integer(), Diagnostics.uri() | nil,
           Diagnostics.revision()}
  @type remedy :: :lsp_restart | :lsp_info | :tool_manage
  @type check :: :no_server | :awaiting_report | {:reported, String.t(), [atom()]}
  @type recovery :: {String.t(), String.t(), [{remedy(), String.t()}], non_neg_integer()}

  @opaque t :: %__MODULE__{
            id: offer_id(),
            source: source(),
            snapshot: TextSnapshot.identity() | nil,
            rows: tuple(),
            row_indices: %{row_id() => non_neg_integer()},
            check: check(),
            selected: non_neg_integer()
          }

  @enforce_keys [:id, :source, :rows, :row_indices, :check]
  defstruct [:id, :source, :rows, :row_indices, :check, snapshot: nil, selected: 0]

  @doc "Offers a captured publication with rows in document order and an ID unique to the offer."
  @spec new(offer_id(), source(), [row()], check()) :: t()
  def new(id, source, rows, check \\ :no_server) do
    indices =
      Enum.reduce(rows, %{}, fn {row_id, _point, _severity, _message, _producer}, indices ->
        Map.put(indices, row_id, map_size(indices))
      end)

    %__MODULE__{
      id: id,
      source: source,
      rows: List.to_tuple(rows),
      row_indices: indices,
      check: check
    }
  end

  @doc "Returns the user-facing title of the offered drawer."
  @spec title(t()) :: String.t()
  def title(%__MODULE__{}), do: "Diagnostics"

  @doc "Returns the offer ID and the ordered resident rows. Neither changes when selection moves."
  @spec publication(t()) :: {offer_id(), tuple()}
  def publication(%__MODULE__{id: id, rows: rows}), do: {id, rows}

  @doc "Attaches the exact buffer snapshot captured alongside the diagnostic offer."
  @spec with_snapshot(t(), TextSnapshot.identity()) :: t()
  def with_snapshot(%__MODULE__{} = drawer, {_, _, _} = snapshot),
    do: %{drawer | snapshot: snapshot}

  @doc "Returns the exact buffer snapshot captured with the drawer offer, if present."
  @spec snapshot(t()) :: TextSnapshot.identity() | nil
  def snapshot(%__MODULE__{snapshot: snapshot}), do: snapshot

  @doc "Returns the captured window, buffer and publication."
  @spec source(t()) :: source()
  def source(%__MODULE__{source: source}), do: source

  @doc "Whether the visible rows and empty-state explanation already describe this publication."
  @spec current?(t(), Diagnostics.uri() | nil, Diagnostics.revision(), check()) :: boolean()
  def current?(%__MODULE__{source: {_, _, _, uri, revision}} = drawer, uri, revision, check) do
    tuple_size(drawer.rows) > 0 or drawer.check == check
  end

  def current?(%__MODULE__{}, _uri, _revision, _check), do: false

  @doc "Moves selection one row and stops at the first or last row."
  @spec move(t(), :previous | :next) :: t()
  def move(%__MODULE__{selected: 0} = drawer, :previous), do: drawer

  def move(%__MODULE__{selected: selected} = drawer, :previous),
    do: %{drawer | selected: selected - 1}

  def move(%__MODULE__{selected: selected, rows: rows} = drawer, :next)
      when selected + 1 < tuple_size(rows),
      do: %{drawer | selected: selected + 1}

  def move(%__MODULE__{rows: {}, selected: 0} = drawer, :next), do: %{drawer | selected: 1}

  def move(%__MODULE__{} = drawer, :next), do: drawer

  @doc "Returns the selected row identity, or nil when the offer has no diagnostics."
  @spec selected(t()) :: row_id() | nil
  def selected(%__MODULE__{rows: rows}) when tuple_size(rows) == 0, do: nil
  def selected(%__MODULE__{rows: rows, selected: index}), do: elem(elem(rows, index), 0)

  @doc "The explanation and available actions when no diagnostics were offered."
  @spec recovery(t()) :: recovery() | nil
  def recovery(%__MODULE__{rows: {}, check: {:reported, file, names}, selected: selected}) do
    {"No problems reported.", "#{Enum.join(names, ", ")} reported no problems in #{file}.",
     connected_remedies(), selected}
  end

  def recovery(%__MODULE__{rows: {}, check: :awaiting_report, selected: selected}) do
    {"This file is not checked.", "Waiting for a diagnostic report for this file.",
     connected_remedies(), selected}
  end

  def recovery(%__MODULE__{rows: {}, check: :no_server, selected: selected}) do
    {"This file is not checked.", "No language server checks this file.",
     [{:tool_manage, "Install a language server"}, {:lsp_info, "Show what ran"}], selected}
  end

  def recovery(%__MODULE__{}), do: nil

  @spec connected_remedies() :: [{remedy(), String.t()}]
  defp connected_remedies,
    do: [{:lsp_restart, "Restart language server"}, {:lsp_info, "Show what ran"}]

  @doc "Resolves an explicit offered row to its captured source and byte position."
  @spec target(t(), offer_id(), row_id()) :: {:ok, source(), Diagnostic.position()} | :stale
  def target(%__MODULE__{id: id, rows: rows, row_indices: indices, source: source}, id, row_id) do
    case Map.fetch(indices, row_id) do
      {:ok, index} -> {:ok, source, elem(elem(rows, index), 1)}
      :error -> :stale
    end
  end

  def target(%__MODULE__{}, _stale_offer, _row_id), do: :stale

  @doc "Resolves an explicit offered row to its captured source and full row tuple."
  @spec row(t(), offer_id(), row_id()) :: {:ok, source(), row()} | :stale
  def row(%__MODULE__{id: id, rows: rows, row_indices: indices, source: source}, id, row_id) do
    case Map.fetch(indices, row_id) do
      {:ok, index} -> {:ok, source, elem(rows, index)}
      :error -> :stale
    end
  end

  def row(%__MODULE__{}, _stale_offer, _row_id), do: :stale
end
