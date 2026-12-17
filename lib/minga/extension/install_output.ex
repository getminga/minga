defmodule Minga.Extension.InstallOutput do
  @moduledoc """
  An IO device that keeps everything an extension install prints and hands each chunk to a listener as it arrives.

  `Minga.Extension.Hex.install_in_vm/2` points the installing process's group leader at a capture device and tees `:standard_error` into it. With a `StringIO` the output is only readable at the end; this device also calls `on_chunk` with every write, so a background install can show its stages and its output while Mix runs. Reads answer end of file, because nothing should wait for input during an install.
  """

  use GenServer

  @typedoc "Called with each chunk of output, in order, from the device's own process."
  @type on_chunk :: (String.t() -> term())

  @typep state :: %{output: iodata(), on_chunk: on_chunk(), encoding: :unicode | :latin1}

  @doc "Starts a capture device linked to the caller."
  @spec start_link(on_chunk()) :: GenServer.on_start()
  def start_link(on_chunk) when is_function(on_chunk, 1),
    do: GenServer.start_link(__MODULE__, on_chunk)

  @doc "Returns everything written so far as `{input, output}`, answering the same call as `StringIO.contents/1`."
  @spec contents(pid()) :: {String.t(), String.t()}
  def contents(device), do: GenServer.call(device, :contents)

  @doc "Stops the device."
  @spec close(pid()) :: :ok
  def close(device), do: GenServer.stop(device)

  @impl true
  @spec init(on_chunk()) :: {:ok, state()}
  def init(on_chunk), do: {:ok, %{output: [], on_chunk: on_chunk, encoding: :unicode}}

  @impl true
  def handle_call(:contents, _from, state),
    do: {:reply, {"", IO.iodata_to_binary(state.output)}, state}

  @impl true
  def handle_info({:io_request, from, reply_as, request}, state) do
    {reply, state} = io_request(request, state)
    send(from, {:io_reply, reply_as, reply})
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @spec io_request(term(), state()) :: {term(), state()}
  defp io_request({:put_chars, chars}, state), do: put_chars(:latin1, chars, state)
  defp io_request({:put_chars, encoding, chars}, state), do: put_chars(encoding, chars, state)

  defp io_request({:put_chars, module, function, args}, state),
    do: io_request({:put_chars, :latin1, module, function, args}, state)

  defp io_request({:put_chars, encoding, module, function, args}, state) do
    put_chars(encoding, apply(module, function, args), state)
  rescue
    _error -> {{:error, :put_chars}, state}
  end

  defp io_request({:setopts, opts}, state),
    do: {:ok, %{state | encoding: Keyword.get(opts, :encoding, state.encoding)}}

  defp io_request(:getopts, state), do: {[binary: true, encoding: state.encoding], state}
  defp io_request({:get_geometry, _kind}, state), do: {{:error, :enotsup}, state}

  defp io_request({:requests, requests}, state) do
    Enum.reduce(requests, {:ok, state}, fn request, {_reply, acc} -> io_request(request, acc) end)
  end

  defp io_request(_get_request, state), do: {:eof, state}

  @spec put_chars(:unicode | :latin1, iodata() | term(), state()) :: {term(), state()}
  defp put_chars(encoding, chars, state) do
    case :unicode.characters_to_binary(chars, encoding, :unicode) do
      text when is_binary(text) ->
        state.on_chunk.(text)
        {:ok, %{state | output: [state.output, text]}}

      _invalid ->
        {{:error, :put_chars}, state}
    end
  end
end
