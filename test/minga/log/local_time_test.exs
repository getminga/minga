defmodule Minga.Log.LocalTimeTest do
  use ExUnit.Case, async: true

  alias Minga.Log.LocalTime

  @utc_minus_7 -7 * 3600

  test "shows an instant in the zone's clock time, as minga.log does" do
    at = ~U[2026-11-30 23:25:07Z]

    assert LocalTime.format_hms(at, @utc_minus_7) == "16:25:07"
    assert LocalTime.seconds_of_day(at, @utc_minus_7) == 16 * 3600 + 25 * 60 + 7
  end

  test "formats the local date and time with a strftime pattern" do
    assert LocalTime.format(~U[2026-12-01 03:00:00Z], "%b %d %H:%M", @utc_minus_7) ==
             "Nov 30 20:00"
  end

  test "wraps to the previous local day" do
    at = ~U[2026-12-01 03:00:00Z]

    assert LocalTime.format_hms(at, @utc_minus_7) == "20:00:00"
    assert LocalTime.seconds_of_day(at, @utc_minus_7) == 20 * 3600
  end

  test "the system zone matches the host's local clock that :logger_formatter stamps" do
    at = ~U[2026-11-30 23:25:07Z]

    {_date, {hour, minute, second}} =
      :calendar.system_time_to_local_time(DateTime.to_unix(at), :second)

    assert LocalTime.seconds_of_day(at, :system) == hour * 3600 + minute * 60 + second

    assert LocalTime.format_hms(at, :system) ==
             :io_lib.format("~2..0B:~2..0B:~2..0B", [hour, minute, second])
             |> IO.iodata_to_binary()
  end

  test "tests pin the zone to UTC through config" do
    assert LocalTime.zone() == 0
  end
end
