defmodule MingaEditor.Shell.Traditional.ProjectTrustDrawer do
  @moduledoc """
  Snapshot state for the Project Trust bottom drawer (`:trust` / `SPC p t`).

  Holds a read-only inspection (`Minga.Project.Consent.check/2`) of everything a project supplies (`.minga.exs`, `.minga/plugins`, `.minga/mcp.json`, project `AGENTS.md`, skills, and saved shell rules) without executing code or starting processes.
  """

  alias Minga.Project.Consent
  alias Minga.Project.Sources
  alias Minga.Project.Trust
  alias MingaEditor.Shell.Traditional.GroupedDrawer

  @typedoc "Trust status presented by the drawer."
  @type status :: :empty | :trusted | Consent.untrusted_reason() | :refused

  @typedoc "Group ordering inside the trust drawer."
  @type group :: Sources.trust_category()

  @typedoc "One inspected project artifact rendered as a drawer row."
  @type row_entry :: %{
          id: pos_integer(),
          name: String.t(),
          group: group(),
          path: String.t(),
          refused: Trust.code_refusal() | nil,
          glyph: :done | :waiting | :failed,
          tone: :success | :warning | :error,
          edge_mark?: boolean(),
          title: String.t(),
          subtitle: String.t(),
          meta: String.t(),
          actions: [{String.t(), String.t()}]
        }

  @type t :: %__MODULE__{
          offer: pos_integer(),
          root: String.t() | nil,
          canonical_root: String.t() | nil,
          status: status(),
          refusal: Trust.config_refusal() | nil,
          digest: String.t() | nil,
          has_extensions_or_plugins?: boolean(),
          consent_store: String.t() | nil,
          selected: String.t() | nil,
          rows: [row_entry()]
        }

  @enforce_keys [:offer, :status]
  defstruct offer: 1,
            root: nil,
            canonical_root: nil,
            status: :empty,
            refusal: nil,
            digest: nil,
            has_extensions_or_plugins?: false,
            consent_store: nil,
            selected: nil,
            rows: []

  @doc "Builds a snapshot drawer from `Consent.check(root, opts)`."
  @spec inspect_root(pos_integer(), String.t() | nil, keyword()) :: t()
  def inspect_root(offer, root, opts \\ [])
      when is_integer(offer) and offer > 0 and is_list(opts) do
    consent_store = Keyword.get(opts, :store_path) || Keyword.get(opts, :consent_store)

    consent_opts =
      if is_binary(consent_store),
        do: [store_path: consent_store],
        else: []

    case check_root(root, consent_opts) do
      {:ok, :empty, inspection} ->
        from_inspection(offer, root, :empty, inspection, consent_store)

      {:ok, :trusted, inspection} ->
        from_inspection(offer, root, :trusted, inspection, consent_store)

      {:untrusted, reason, inspection} ->
        from_inspection(offer, root, reason, inspection, consent_store)

      {:error, reason} ->
        %__MODULE__{
          offer: offer,
          root: root,
          canonical_root: nil,
          status: :refused,
          refusal: reason,
          digest: nil,
          has_extensions_or_plugins?: false,
          consent_store: consent_store,
          selected: nil,
          rows: []
        }
    end
  end

  @doc "Moves row selection forward or backward."
  @spec move(t(), :next | :previous) :: t()
  def move(%__MODULE__{} = drawer, direction), do: GroupedDrawer.move(drawer, direction)

  @doc "Selects the row matching `row_id`."
  @spec select_id(t(), pos_integer()) :: t()
  def select_id(%__MODULE__{} = drawer, row_id) when is_integer(row_id) and row_id > 0,
    do: GroupedDrawer.select_id(drawer, row_id)

  @doc "Returns the wire ID of the selected row, or `0` when none."
  @spec selected_id(t()) :: non_neg_integer()
  def selected_id(%__MODULE__{rows: rows, selected: selected}) do
    case GroupedDrawer.selected_entry(rows, selected) do
      %{id: id} -> id
      nil -> 0
    end
  end

  @spec check_root(String.t() | nil, [Consent.option()]) ::
          Consent.check_result() | {:error, :unresolvable}
  defp check_root(nil, _opts), do: {:error, :unresolvable}
  defp check_root("", _opts), do: {:error, :unresolvable}
  defp check_root(root, opts) when is_binary(root), do: Consent.check(root, opts)

  @spec from_inspection(
          pos_integer(),
          String.t(),
          :empty | :trusted | Consent.untrusted_reason(),
          Sources.trust_inspection(),
          String.t() | nil
        ) :: t()
  defp from_inspection(offer, root, status, inspection, consent_store) do
    rows =
      inspection.items
      |> Enum.with_index(1)
      |> Enum.map(&build_row(&1, status))
      |> GroupedDrawer.assign_wire_ids()

    %__MODULE__{
      offer: offer,
      root: root,
      canonical_root: inspection.sources.root,
      status: status,
      refusal: nil,
      digest: inspection.digest,
      has_extensions_or_plugins?: inspection.has_extensions_or_plugins?,
      consent_store: consent_store,
      selected: GroupedDrawer.keep_selection(rows, nil),
      rows: rows
    }
  end

  @spec build_row({Sources.trust_item(), pos_integer()}, status()) :: row_entry()
  defp build_row({item, idx}, status) do
    {glyph, tone, edge_mark?, meta} = row_presentation(item, status)

    %{
      id: idx * 2,
      name: "#{item.category}:#{idx}:#{item.path}",
      group: item.category,
      path: item.path,
      refused: item.refused,
      glyph: glyph,
      tone: tone,
      edge_mark?: edge_mark?,
      title: item.title,
      subtitle: item.detail,
      meta: meta,
      actions: []
    }
  end

  @spec row_presentation(Sources.trust_item(), status()) ::
          {:done | :waiting | :failed, :success | :warning | :error, boolean(), String.t()}
  defp row_presentation(%{refused: nil}, :trusted),
    do: {:done, :success, false, "trusted"}

  defp row_presentation(%{refused: nil}, _untrusted),
    do: {:waiting, :warning, true, "pending trust"}

  defp row_presentation(_refused_item, _status),
    do: {:failed, :error, true, "refused"}
end
