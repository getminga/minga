defmodule MingaEditor.Extension.Sidebar.SnapshotTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Extension.Sidebar.Snapshot

  test "selection-only changes keep structural fingerprint stable" do
    rows = [
      %{id: "a", text: "alpha", selected?: true},
      %{id: "b", text: "beta", selected?: false}
    ]

    moved_selection = [
      %{id: "a", text: "alpha", selected?: false},
      %{id: "b", text: "beta", selected?: true}
    ]

    first = Snapshot.new(rows: rows)
    second = Snapshot.new(rows: moved_selection)

    assert first.structural_fingerprint == second.structural_fingerprint
    assert first.selection_fingerprint != second.selection_fingerprint
    assert Snapshot.selection_only_change?(first, second)
  end

  test "structural changes update the structural fingerprint" do
    first = Snapshot.new(rows: [%{id: "a", text: "alpha"}])
    second = Snapshot.new(rows: [%{id: "a", text: "alpha"}, %{id: "b", text: "beta"}])

    assert first.structural_fingerprint != second.structural_fingerprint
  end

  test "section headers, row actions, and toolbar controls update the structural fingerprint" do
    alias Minga.RenderModel.UI.StructuredList.Control

    base = Snapshot.new(rows: [%{id: "a", text: "alpha"}])
    section = Snapshot.new(rows: [%{id: "a", text: "alpha", section_header?: true}])

    row_action = %Control{kind: :row_action, label: "Pin", action_id: "pin"}
    with_row_action = Snapshot.new(rows: [%{id: "a", text: "alpha", actions: [row_action]}])

    toolbar = %Control{kind: :toolbar, label: "Refresh", action_id: "refresh"}
    with_toolbar = Snapshot.new(rows: [%{id: "a", text: "alpha"}], controls: [toolbar])

    assert base.structural_fingerprint != section.structural_fingerprint
    assert base.structural_fingerprint != with_row_action.structural_fingerprint
    assert base.structural_fingerprint != with_toolbar.structural_fingerprint
  end

  test "subtitle and meta updates change the structural fingerprint" do
    base = Snapshot.new(rows: [%{id: "a", text: "alpha"}])
    with_subtitle = Snapshot.new(rows: [%{id: "a", text: "alpha", subtitle: "lib/"}])
    with_meta = Snapshot.new(rows: [%{id: "a", text: "alpha", meta: "+3 -1"}])

    assert base.structural_fingerprint != with_subtitle.structural_fingerprint
    assert base.structural_fingerprint != with_meta.structural_fingerprint
    assert with_subtitle.structural_fingerprint != with_meta.structural_fingerprint
  end

  test "nil, empty, and missing subtitle and meta share the same structural fingerprint" do
    missing = Snapshot.new(rows: [%{id: "a", text: "alpha"}])
    nil_fields = Snapshot.new(rows: [%{id: "a", text: "alpha", subtitle: nil, meta: nil}])
    empty_fields = Snapshot.new(rows: [%{id: "a", text: "alpha", subtitle: "", meta: ""}])

    assert Snapshot.same_structure?(missing, nil_fields)
    assert Snapshot.same_structure?(missing, empty_fields)
    assert Snapshot.same_structure?(nil_fields, empty_fields)
  end

  test "rejects non-text subtitle and meta before publication" do
    for {field, value} <- [subtitle: 123, meta: :ok] do
      row = Map.put(%{id: "a", text: "alpha"}, field, value)
      assert {:error, {:invalid, ^field}} = Snapshot.cast(rows: [row])
    end
  end
end
