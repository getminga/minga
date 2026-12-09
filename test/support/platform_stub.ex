defmodule Minga.Platform.Stub do
  @moduledoc """
  Test stub for `Minga.Platform`. Returns `:ok` by default.

  Error-path tests can configure a caller-local result. Jobs started by an
  isolated scheduler inherit its test configuration through Task callers.
  """

  @type response :: Minga.Platform.trash_result() | {:wait, pid(), Minga.Platform.trash_result()}

  @key :platform_stub_trash_result

  @spec trash(String.t()) :: Minga.Platform.trash_result()
  def trash(path) do
    case Process.get(@key) || task_caller_result() do
      nil ->
        :ok

      {:wait, test, result} ->
        send(test, {:trash_started, self(), path})

        receive do
          :finish_trash -> result
        after
          wait_timeout() -> {:error, "test did not release trash worker"}
        end

      result ->
        result
    end
  end

  @spec open_url(String.t()) :: :ok
  def open_url(_url), do: :ok

  @opened_key :platform_stub_open_file

  @doc """
  Records an open: the process that called `notify_open_file/1`, directly or as a caller of the opening task, receives `{:platform_open_file, path}`. Answers the configured result, `:ok` by default.
  """
  @spec open_file(String.t()) :: :ok | {:error, String.t()}
  def open_file(path) do
    case Process.get(@opened_key) || caller_value(@opened_key) do
      {listener, result} ->
        send(listener, {:platform_open_file, path})
        result

      nil ->
        :ok
    end
  end

  @doc """
  Sends `{:platform_open_file, path}` to `listener` for each open made by the calling process or by a task whose callers include it. `result` is what the open answers.

  An editor runs its tasks with itself as their caller, so a test calls this inside the editor, through `:sys.replace_state/2`.
  """
  @spec notify_open_file(pid(), :ok | {:error, String.t()}) :: :ok
  def notify_open_file(listener, result \\ :ok) do
    Process.put(@opened_key, {listener, result})
    :ok
  end

  @spec caller_value(atom()) :: term()
  defp caller_value(key) do
    Enum.find_value(Process.get(:"$callers", []), fn caller ->
      case Process.info(caller, :dictionary) do
        {:dictionary, values} -> Keyword.get(values, key)
        nil -> nil
      end
    end)
  end

  @spec task_caller_result() :: response() | nil
  defp task_caller_result do
    Enum.find_value(Process.get(:"$callers", []), fn caller ->
      case Process.info(caller, :dictionary) do
        {:dictionary, values} -> Keyword.get(values, @key)
        nil -> nil
      end
    end)
  end

  @doc """
  Configures the return value for `trash/1` in the current test process.

  ## Examples

      Minga.Platform.Stub.set_trash_result({:error, "no trash support"})
  """
  @spec set_trash_result(response()) :: :ok
  def set_trash_result(result) do
    Process.put(@key, result)
    :ok
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
