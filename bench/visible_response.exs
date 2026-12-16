# Install observers in the benchmark VM only. The renderer and BEAM share IDs, not an assumed clock origin.
defmodule VisibleResponse do
  @events [
    [:minga, :input, :dispatch, :stop],
    [:minga, :render, :pipeline, :stop],
    [:minga, :render, :emit_prepare, :stop]
  ]

  @spec start(String.t()) :: :ok
  def start(directory) do
    {:ok, writer} =
      Task.start(fn ->
        File.open!(Path.join(directory, "beam.jsonl"), [:write, :binary, :raw], &write/1)
      end)

    :telemetry.attach_many(__MODULE__, @events, &__MODULE__.record/4, writer)
  end

  @spec record([atom()], map(), map(), pid()) :: :ok
  def record([:minga, _, stage, :stop], %{duration: duration}, metadata, writer) do
    fields = Map.take(metadata, [:frame_seq, :input_seq, :byte_count])

    if Map.has_key?(fields, :frame_seq) or Map.has_key?(fields, :input_seq) do
      send(
        writer,
        Map.merge(fields, %{
          stage: stage,
          ns: System.convert_time_unit(duration, :native, :nanosecond)
        })
      )
    end

    :ok
  end

  defp write(file) do
    receive do
      span ->
        :ok = :file.write(file, [JSON.encode_to_iodata!(span), "\n"])
        write(file)
    end
  end
end

if System.get_env("MINGA_RESPONSE_TRACE") == "1" do
  {:ok, _} = Application.ensure_all_started(:telemetry)
  :ok = VisibleResponse.start(System.fetch_env!("MINGA_RESPONSE_OUTPUT"))
end

Mix.Task.reenable("run")
Mix.Task.run("minga", ["--" | System.argv()])
