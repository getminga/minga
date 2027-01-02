defmodule Minga.ClipboardTest do
  @moduledoc """
  Tests for `Minga.Clipboard` facade, including the async write path
  introduced to eliminate blocking the Editor GenServer on system
  clipboard writes.
  """
  use ExUnit.Case, async: true

  import Hammox

  alias Minga.Clipboard

  setup :verify_on_exit!

  setup do
    %{clipboard: Minga.Test.ClipboardFixture.start!()}
  end

  test "async admission and reads do not wait for the backend write", %{clipboard: clipboard} do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:write_started, self(), text})

      receive do
        :release -> :ok
      end
    end)

    assert :ok = Clipboard.write_async("hello", clipboard)
    assert_receive {:write_started, worker, "hello"}
    assert Clipboard.read(clipboard) == "hello"
    send(worker, :release)
  end

  test "an empty pending write is a value", %{clipboard: clipboard} do
    test_pid = self()

    expect(Minga.Clipboard.Mock, :write, fn "" ->
      send(test_pid, {:write_started, self()})

      receive do
        :release -> :ok
      end
    end)

    assert :ok = Clipboard.write_async("", clipboard)
    assert_receive {:write_started, worker}
    assert Clipboard.read(clipboard) == ""
    send(worker, :release)
  end

  test "sync writes wait behind async writes and retain their own result", %{clipboard: clipboard} do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:write_started, self(), text})

      receive do
        {:release, result} -> result
      end
    end)

    assert :ok = Clipboard.write_async("first", clipboard)
    assert_receive {:write_started, first, "first"}
    sync = Task.async(fn -> Clipboard.write("second", clipboard) end)
    send(first, {:release, :unavailable})
    assert_receive {:write_started, second, "second"}
    assert Clipboard.read(clipboard) == "second"
    send(second, {:release, {:error, :denied}})
    assert Task.await(sync, wait_timeout()) == {:error, :denied}
  end

  test "request_read_with_image prepares >5 MB PNGs off the caller before replying" do
    stub(Minga.Clipboard.Mock, :read, fn -> "" end)

    row_bytes = 1600 * 3

    scanlines =
      for _y <- 0..1199, into: <<>> do
        <<0, :crypto.strong_rand_bytes(row_bytes)::binary>>
      end

    ihdr = <<1600::32, 1200::32, 8, 2, 0, 0, 0>>
    idat = :zlib.compress(scanlines)

    retina =
      <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, byte_size(ihdr)::32, "IHDR", ihdr::binary,
        :erlang.crc32(["IHDR", ihdr])::32, byte_size(idat)::32, "IDAT", idat::binary,
        :erlang.crc32(["IDAT", idat])::32, 0::32, "IEND", :erlang.crc32(["IEND", <<>>])::32>>

    assert byte_size(retina) > 5 * 1024 * 1024

    image_clipboard =
      start_supervised!(
        {Minga.Clipboard,
         name: nil,
         image_reader: fn ->
           {:ok,
            %{
              media_type: "image/png",
              suggested_name: "clipboard-retina.png",
              source_label: "",
              data: retina
            }}
         end},
        id: :prepared_image_clipboard
      )

    Mox.allow(Minga.Clipboard.Mock, self(), image_clipboard)
    request = Clipboard.request_read_with_image(image_clipboard)

    assert_receive msg
    assert {:reply, {:image, payload}} = :gen_server.check_response(msg, request)
    assert payload.display_name == "clipboard-retina.png"
    assert {:ok, prepared} = payload.result
    assert prepared.resized?
    assert prepared.byte_size <= MingaAgent.ImageInput.max_bytes()
    refute Map.has_key?(payload, :data)
  end

  test "request_read_with_image preserves preflight refusal reasons and parses REFUSED macOS output" do
    reason = "image dimensions (17000x64) exceed the 16384px limit"

    assert Minga.Clipboard.System.parse_macos_image_output("REFUSED:#{reason}\n") ==
             {:refused, reason}

    stub(Minga.Clipboard.Mock, :read, fn -> nil end)

    refused_clipboard =
      start_supervised!(
        {Clipboard, name: nil, image_reader: fn -> {:refused, reason} end},
        id: :refused_image_clipboard
      )

    Mox.allow(Minga.Clipboard.Mock, self(), refused_clipboard)
    request = Clipboard.request_read_with_image(refused_clipboard)

    assert_receive msg
    assert {:reply, {:image_refused, ^reason}} = :gen_server.check_response(msg, request)
  end

  test "format_status redacts clipboard image payloads from task and alias replies" do
    task_msg = {make_ref(), {:image, %{result: {:ok, %{bytes: "SECRET-PNG-BYTES"}}}}}
    alias_msg = {[:alias | make_ref()], {:image, %{result: {:ok, %{bytes: "SECRET-PNG-BYTES"}}}}}

    status =
      Clipboard.format_status(%{
        message: task_msg,
        queue: [task_msg, alias_msg, :other],
        reason: :boom,
        log: [:secret]
      })

    assert status.log == :redacted
    assert status.message == :redacted_clipboard_image
    assert status.queue == [:redacted, :redacted, :other]
    assert status.reason == :redacted
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
