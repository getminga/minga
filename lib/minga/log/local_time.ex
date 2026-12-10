defmodule Minga.Log.LocalTime do
  @moduledoc """
  Shows when a message happened as a clock time in the user's time zone.

  `minga.log` is written by OTP's default `:logger_formatter`, which stamps local time. The Messages drawer, the `*Messages*` buffer, the remote messages tail, the Agent's session and branch times and the Sessions picker use this module so a user sees the same clock time for an event in all of them.

  Callers keep the message's real instant as a `DateTime` and convert only when they show it, so the occurrence time stays available.

  Tests pin the zone with `config :minga, message_utc_offset: seconds`, so renders and assertions do not depend on the host's zone.
  """

  @seconds_per_day 86_400

  @typedoc "`:system` uses the host's local zone; an integer is a fixed offset from UTC in seconds."
  @type zone :: :system | integer()

  @doc "Returns the configured zone: a fixed UTC offset from `:message_utc_offset`, or the host's local zone."
  @spec zone() :: zone()
  def zone do
    case Application.get_env(:minga, :message_utc_offset) do
      offset when is_integer(offset) -> offset
      _ -> :system
    end
  end

  @doc "Returns seconds after local midnight for the instant, the value the output drawer rows carry."
  @spec seconds_of_day(DateTime.t(), zone()) :: 0..86_399
  def seconds_of_day(%DateTime{} = at, zone \\ zone()) do
    {_date, {hour, minute, second}} = local_datetime(at, zone)
    rem(hour * 3600 + minute * 60 + second, @seconds_per_day)
  end

  @doc "Formats the instant as local `HH:MM:SS`, the stamp `*Messages*` lines carry."
  @spec format_hms(DateTime.t(), zone()) :: String.t()
  def format_hms(%DateTime{} = at, zone \\ zone()), do: format(at, "%H:%M:%S", zone)

  @doc "Formats the instant's local date and clock time with a `Calendar.strftime/2` pattern."
  @spec format(DateTime.t(), String.t(), zone()) :: String.t()
  def format(%DateTime{} = at, pattern, zone \\ zone()) when is_binary(pattern) do
    at |> local_datetime(zone) |> NaiveDateTime.from_erl!() |> Calendar.strftime(pattern)
  end

  @spec local_datetime(DateTime.t(), zone()) :: :calendar.datetime()
  defp local_datetime(at, :system),
    do: :calendar.system_time_to_local_time(DateTime.to_unix(at), :second)

  defp local_datetime(at, offset) when is_integer(offset),
    do: :calendar.system_time_to_universal_time(DateTime.to_unix(at) + offset, :second)
end
