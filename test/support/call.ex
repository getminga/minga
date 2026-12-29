defmodule Minga.Test.Call do
  @moduledoc """
  Synchronous calls from tests that wait as long as the suite's `assert_receive` deadline.

  `:sys.get_state/1`, `:sys.replace_state/2` and `GenServer.call/2` give up after OTP's 5 second default, which fails a correct test when a busy machine delays the reply. A deadline only detects a failed test, because a passing call returns as soon as the reply arrives, so these wait for the deadline `test_helper.exs` gives `assert_receive` instead.

  A test that wants a call to time out, or calls a process it suspended, passes its own timeout to the OTP function instead.

  These read `:assert_receive_timeout` from `test_helper.exs`. A script that starts ExUnit without that file gets ExUnit's own 100 millisecond default, so scripts under `bench/` must not use this module.

  `test/support/editor_case.ex` and the files it loads pass their own timeout and do not use this module, because extension suites load them on their own with `Code.require_file/1`.
  """

  @doc "Returns the state of `server`, as `:sys.get_state/2` does."
  @spec state(:sys.name()) :: term()
  def state(server), do: :sys.get_state(server, timeout())

  @doc "Replaces the state of `server` with `fun.(state)` and returns the new state, as `:sys.replace_state/3` does."
  @spec replace_state(:sys.name(), (term() -> term())) :: term()
  def replace_state(server, fun) when is_function(fun, 1),
    do: :sys.replace_state(server, fun, timeout())

  @doc "Updates one key in `server`'s map/struct state; safe to invoke over `:erpc` from test modules not loaded on a peer."
  @spec put_state(:sys.name(), atom(), term()) :: term()
  def put_state(server, key, value) when is_atom(key),
    do: replace_state(server, &Map.put(&1, key, value))

  @doc "Makes a synchronous call to `server`, as `GenServer.call/3` does."
  @spec call(GenServer.server(), term()) :: term()
  def call(server, request), do: GenServer.call(server, request, timeout())

  @doc "The suite's `assert_receive` deadline in milliseconds, for library functions that take a timeout argument."
  @spec timeout() :: timeout()
  def timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
