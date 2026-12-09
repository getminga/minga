defmodule Minga.ExternalCommand do
  @moduledoc """
  Behaviour for a running external command whose output, exit and timeouts its caller pulls one event at a time.

  A caller starts the command, asks for the next event with how long it is willing to wait, and stops the command when it has decided to (a deadline, a byte limit, a cancel). What the caller decides from those events (when to give up, what output to keep, what to report) belongs to the caller; how the command is started and killed belongs to the backend.

  `Minga.ExternalCommand.Port` is the production backend for a plain Port. `MingaAgent.Tools.Shell.OutputReader` is the backend for retained shell output. Callers take a backend per call as `command_backend: {module, opts}`, never from Application env, so a test can hand in a fake that delivers events only when the test says so.
  """

  @typedoc "Opaque backend-owned handle for one running command."
  @type handle :: term()

  @typedoc """
  The next thing that happened to the command.

  `{:timeout, handle}` means the wait the caller asked for passed with nothing to report. The caller decides whether its deadline has come.
  """
  @type event ::
          {:data, binary(), handle()}
          | {:exit_status, non_neg_integer(), handle()}
          | {:timeout, handle()}
          | {:error, term(), handle()}

  @typedoc "A backend module with the options it was given for one call."
  @type backend :: {module(), keyword()}

  @typedoc "Writes to a running command's standard input; with `true`, closes it afterwards."
  @type input_writer :: (binary(), boolean() -> :ok | {:error, :closed})

  @doc """
  Starts `executable` with `args`.

  Options the caller passes and a backend honours: `:cd`, `:env`, `:stderr_to_stdout`, `:input` (bytes written to standard input at start). A backend can take more of its own.
  """
  @callback start(executable :: String.t(), args :: [String.t()], opts :: keyword()) ::
              {:ok, handle()} | {:error, term()}

  @doc "Returns the next event, waiting at most `wait_ms` for one."
  @callback next(handle(), wait_ms :: non_neg_integer() | :infinity) :: event()

  @doc "Stops the command if it still runs, and leaves no message from it in the caller's mailbox."
  @callback stop(handle()) :: :ok

  @doc "Returns a writer for the command's standard input, for a command started to read one."
  @callback input_writer(handle()) :: input_writer()

  @optional_callbacks input_writer: 1

  @doc "The backend in `opts[:command_backend]`, or `default` with no options."
  @spec backend(keyword(), module()) :: backend()
  def backend(opts, default) when is_list(opts) and is_atom(default) do
    case Keyword.get(opts, :command_backend) do
      nil ->
        {default, []}

      {module, backend_opts} when is_atom(module) and is_list(backend_opts) ->
        {module, backend_opts}

      module when is_atom(module) ->
        {module, []}
    end
  end

  @doc "Starts a command through `backend`, adding the backend's own options to the caller's."
  @spec start(backend(), String.t(), [String.t()], keyword()) ::
          {:ok, handle()} | {:error, term()}
  def start({module, backend_opts}, executable, args, opts) do
    module.start(executable, args, Keyword.merge(opts, backend_opts))
  end
end
