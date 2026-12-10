defmodule MingaEditor.Layout.NotificationCardTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Layout.NotificationCard

  # The same card go/tui/internal/ui/notification_card_test.go renders: at 72 columns it is one body row and two
  # action rows, so both sides agree the card is 5 rows tall.
  @config_reload %{
    level: :error,
    body: "Nothing was applied. config.exs line 12: undefined function sett/2",
    actions: [
      %{label: "Open config", key: "SPC f p"},
      %{label: "Reload", key: "SPC h r"},
      %{label: "Messages", key: "SPC b m"}
    ]
  }

  test "the card is 72 columns, or the area less one column when narrower" do
    assert NotificationCard.width(200) == 72
    assert NotificationCard.width(73) == 72
    assert NotificationCard.width(40) == 39
    assert NotificationCard.width(0) == 0
  end

  test "rows are the frame, the wrapped body and the grouped actions, with esc dismiss on an error card" do
    inner = 72 - 4

    assert NotificationCard.body_lines(@config_reload.body, inner) == [@config_reload.body]

    assert NotificationCard.action_rows(@config_reload, inner) == [
             ["Open config SPC f p", "Reload SPC h r", "Messages SPC b m"],
             ["esc dismiss"]
           ]

    assert NotificationCard.rows(@config_reload, 72) == 5
    assert NotificationCard.rows(%{@config_reload | level: :info}, 72) == 4
  end

  test "the body wraps at words to at most three rows and splits a word wider than a row" do
    body = String.duplicate("word ", 40)
    assert [_first, _second, _third] = NotificationCard.body_lines(body, 20)
    assert NotificationCard.body_lines("abcdefghij", 4) == ["abcd", "efgh", "ij"]
    assert NotificationCard.body_lines(nil, 20) == []
  end

  test "the rect is bottom-anchored and right-aligned with one free trailing column" do
    assert {row, col, 72, 5} = NotificationCard.rect({0, 0, 100, 30}, @config_reload, 30)
    assert row + 5 == 30
    assert col + 72 == 99
  end
end
