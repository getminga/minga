defmodule MingaEditor.Frontend.DropProtocolTest do
  use ExUnit.Case, async: true

  alias Minga.Protocol.Opcodes
  alias MingaEditor.Frontend
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.FrameTransaction
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI
  alias MingaEditor.State.Frontend, as: FrontendState

  @position <<65_534::16, 41::64, 2::32, 900::64, 7::32>>
  @decoded_position %{
    window_id: 65_534,
    presentation_id: 41,
    row_index: 2,
    row_id: 900,
    utf16_offset: 7
  }

  describe "drop_files" do
    test "decodes a drop on a text position with its paths in drop order" do
      payload =
        <<12::32, 0, @position::binary, 2::16, 9::16, "/shot.png", 10::16, "/notes.txt">>

      assert {:ok, {:drop_files, 12, {:text, @decoded_position}, ["/shot.png", "/notes.txt"]}} =
               GUI.decode_gui_action(Opcodes.gui_action_drop_files(), payload)
    end

    test "decodes a drop on the transcript, which carries no position" do
      payload = <<3::32, 1, 1::16, 9::16, "/shot.png">>

      assert {:ok, {:drop_files, 3, :transcript, ["/shot.png"]}} =
               GUI.decode_gui_action(Opcodes.gui_action_drop_files(), payload)
    end

    test "decodes a Home drop with the displayed draft's offer" do
      payload = <<4::32, 2, 91::64, 1::16, 9::16, "/shot.png">>

      assert {:ok, {:drop_files, 4, {:home, 91}, ["/shot.png"]}} =
               GUI.decode_gui_action(Opcodes.gui_action_drop_files(), payload)
    end

    test "decodes through the gui_action envelope" do
      action = Opcodes.gui_action_drop_files()
      payload = <<3::32, 1, 1::16, 9::16, "/shot.png">>

      assert {:ok, {:gui_action, {:drop_files, 3, :transcript, ["/shot.png"]}}} =
               Protocol.decode_event(<<Opcodes.gui_action(), action, payload::binary>>)
    end

    test "rejects malformed drops" do
      action = Opcodes.gui_action_drop_files()

      for payload <- [
            # no paths
            <<1::32, 1, 0::16>>,
            # fewer paths than counted
            <<1::32, 1, 2::16, 2::16, "/a">>,
            # bytes after the last path
            <<1::32, 1, 1::16, 2::16, "/a", 0>>,
            # an empty path
            <<1::32, 1, 1::16, 0::16>>,
            # a path that is not UTF-8
            <<1::32, 1, 1::16, 2::16, "/", 0xFF>>,
            # an unknown target
            <<1::32, 3, 1::16, 2::16, "/a">>,
            # a Home drop without a valid offer
            <<1::32, 2, 0::64, 1::16, 2::16, "/a">>,
            # a text target cut short
            <<1::32, 0, 65_534::16, 41::64>>,
            # a string longer than the payload
            <<1::32, 1, 1::16, 9::16, "/a">>
          ] do
        assert :error = GUI.decode_gui_action(action, payload), inspect(payload)
      end
    end
  end

  describe "drop_image_data" do
    @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13>>

    test "decodes a composer text-position drop with metadata and raw bytes" do
      payload =
        <<12::32, 0, @position::binary, 9::16, "image/png", 11::16, "diagram.png", 7::16,
          "Firefox", byte_size(@png)::32, @png::binary>>

      assert {:ok,
              {:drop_image_data, 12, {:text, @decoded_position},
               %{
                 media_type: "image/png",
                 suggested_name: "diagram.png",
                 source_label: "Firefox",
                 data: @png
               }}} = GUI.decode_gui_action(Opcodes.gui_action_drop_image_data(), payload)
    end

    test "decodes a transcript drop with empty optional strings" do
      payload = <<3::32, 1, 0::16, 0::16, 0::16, byte_size(@png)::32, @png::binary>>

      assert {:ok,
              {:drop_image_data, 3, :transcript,
               %{media_type: "", suggested_name: "", source_label: "", data: @png}}} =
               GUI.decode_gui_action(Opcodes.gui_action_drop_image_data(), payload)
    end

    test "decodes a Home drop with the displayed draft's offer" do
      payload =
        <<4::32, 2, 91::64, 10::16, "image/webp", 9::16, "clip.webp", 6::16, "Safari",
          byte_size(@png)::32, @png::binary>>

      assert {:ok,
              {:drop_image_data, 4, {:home, 91},
               %{
                 media_type: "image/webp",
                 suggested_name: "clip.webp",
                 source_label: "Safari",
                 data: @png
               }}} = GUI.decode_gui_action(Opcodes.gui_action_drop_image_data(), payload)
    end

    test "decodes through the gui_action envelope" do
      action = Opcodes.gui_action_drop_image_data()
      payload = <<3::32, 1, 0::16, 0::16, 0::16, byte_size(@png)::32, @png::binary>>

      assert {:ok,
              {:gui_action,
               {:drop_image_data, 3, :transcript,
                %{media_type: "", suggested_name: "", source_label: "", data: @png}}}} =
               Protocol.decode_event(<<Opcodes.gui_action(), action, payload::binary>>)
    end

    test "decodes payloads between 5 MB and 25 MB and passes them through ImageInput.from_bytes/2" do
      over_16mb = @png <> :binary.copy(<<0>>, 17 * 1024 * 1024)
      over_16mb_size = byte_size(over_16mb)

      payload_17mb =
        <<9::32, 1, 0::16, 7::16, "big.png", 7::16, "Firefox", over_16mb_size::32,
          over_16mb::binary>>

      assert {:ok,
              {:drop_image_data, 9, :transcript, %{suggested_name: "big.png", data: ^over_16mb}}} =
               GUI.decode_gui_action(Opcodes.gui_action_drop_image_data(), payload_17mb)

      retina = retina_noisy_png(1600, 1200)
      retina_size = byte_size(retina)
      assert retina_size > 5 * 1024 * 1024

      retina_payload =
        <<10::32, 1, 0::16, 10::16, "retina.png", 7::16, "Preview", retina_size::32,
          retina::binary>>

      assert {:ok, {:drop_image_data, 10, :transcript, decoded}} =
               GUI.decode_gui_action(Opcodes.gui_action_drop_image_data(), retina_payload)

      assert {:ok, prepared} =
               MingaAgent.ImageInput.from_bytes(decoded.data,
                 suggested_name: decoded.suggested_name,
                 media_type: decoded.media_type
               )

      assert prepared.resized?
      assert prepared.byte_size <= MingaAgent.ImageInput.max_bytes()
    end

    test "rejects malformed raw image data drops" do
      action = Opcodes.gui_action_drop_image_data()
      too_huge = :binary.copy(<<0>>, 25 * 1024 * 1024 + 1)

      for payload <- [
            # empty data (0 bytes)
            <<1::32, 1, 0::16, 0::16, 0::16, 0::32>>,
            # exceeds wire bound (> 25 MiB)
            <<1::32, 1, 0::16, 0::16, 0::16, byte_size(too_huge)::32, too_huge::binary>>,
            # declared data length larger than remaining payload
            <<1::32, 1, 0::16, 0::16, 0::16, 99::32, @png::binary>>,
            # trailing byte after data
            <<1::32, 1, 0::16, 0::16, 0::16, byte_size(@png)::32, @png::binary, 0>>,
            # invalid UTF-8 in media_type
            <<1::32, 1, 2::16, "a", 0xFF, 0::16, 0::16, 1::32, 0>>,
            # invalid UTF-8 in suggested_name
            <<1::32, 1, 0::16, 2::16, "a", 0xFF, 0::16, 1::32, 0>>,
            # invalid UTF-8 in source_label
            <<1::32, 1, 0::16, 0::16, 2::16, "a", 0xFF, 1::32, 0>>,
            # unknown target
            <<1::32, 3, 0::16, 0::16, 0::16, 1::32, 0>>,
            # Home drop with zero offer
            <<1::32, 2, 0::64, 0::16, 0::16, 0::16, 1::32, 0>>,
            # truncated text position
            <<1::32, 0, 65_534::16, 41::64>>
          ] do
        assert :error = GUI.decode_gui_action(action, payload), inspect(payload)
      end
    end

    test "redacts raw image data frames in Manager, Editor, and Ordered input status" do
      action = Opcodes.gui_action_drop_image_data()
      raw_frame = <<Opcodes.gui_action(), action, 1::32, 1, 0::16, 0::16, 0::16, 1::32, 0>>
      port_msg = {:fake_port, {:data, raw_frame}}

      decoded_event =
        {:gui_action,
         {:drop_image_data, 1, :transcript,
          %{media_type: "image/png", suggested_name: "shot.png", source_label: "", data: @png}}}

      minga_msg = {:minga_input, decoded_event}

      raw_status =
        MingaEditor.Frontend.Manager.format_status(%{
          message: port_msg,
          queue: [port_msg, minga_msg, :other],
          reason: :boom,
          log: [:secret]
        })

      assert raw_status.message == :redacted_image_data_drop_frame
      assert raw_status.reason == :redacted

      assert raw_status.queue == [
               :redacted_image_data_drop_frame,
               :redacted_image_data_drop_frame,
               :other
             ]

      editor_status =
        MingaEditor.format_status(%{
          state: :editor_state,
          message: minga_msg,
          queue: [minga_msg, :other],
          reason: :boom
        })

      assert editor_status.state == :redacted
      assert editor_status.message == :attachment_picker
      assert editor_status.queue == [:redacted, :other]
      assert editor_status.reason == :redacted

      read_msg =
        {:composer_images_read, %{paths: ["shot.png"]}, [{"shot.png", {:ok, %{bytes: @png}}}]}

      read_status =
        MingaEditor.format_status(%{
          state: :editor_state,
          message: read_msg,
          queue: [read_msg, :other],
          reason: :boom
        })

      assert read_status.state == :redacted
      assert read_status.message == :attachment_picker
      assert read_status.queue == [:redacted, :other]
      assert read_status.reason == :redacted

      prepared_msg =
        {:drop_image_prepared, make_ref(),
         %{
           display_name: "shot.png",
           suggested_name: "shot.png",
           media_type: "image/png",
           source_label: "Preview",
           result: {:ok, %{bytes: @png}}
         }}

      mgr_prepared =
        MingaEditor.Frontend.Manager.format_status(%{
          message: prepared_msg,
          queue: [prepared_msg, :other],
          reason: :boom,
          log: [:secret]
        })

      assert mgr_prepared.message == :redacted_image_data_drop_frame
      assert mgr_prepared.queue == [:redacted_image_data_drop_frame, :other]
      assert mgr_prepared.reason == :redacted

      editor_prepared =
        MingaEditor.format_status(%{
          state: :editor_state,
          message: prepared_msg,
          queue: [prepared_msg, :other],
          reason: :boom
        })

      assert editor_prepared.state == :redacted
      assert editor_prepared.message == :attachment_picker
      assert editor_prepared.queue == [:redacted, :other]
      assert editor_prepared.reason == :redacted

      minga_prepared_msg = {:minga_input, prepared_msg}

      editor_minga_prepared =
        MingaEditor.format_status(%{
          state: :editor_state,
          message: minga_prepared_msg,
          queue: [minga_prepared_msg, :other],
          reason: :boom
        })

      assert editor_minga_prepared.state == :redacted
      assert editor_minga_prepared.message == :attachment_picker
      assert editor_minga_prepared.queue == [:redacted, :other]
      assert editor_minga_prepared.reason == :redacted

      alias_reply = {[:alias | make_ref()], {:image, %{result: {:ok, %{bytes: @png}}}}}
      task_reply = {make_ref(), {:image, %{result: {:ok, %{bytes: @png}}}}}

      editor_clipboard_reply =
        MingaEditor.format_status(%{
          state: :editor_state,
          message: alias_reply,
          queue: [alias_reply, task_reply, :other],
          reason: :boom
        })

      assert editor_clipboard_reply.state == :redacted
      assert editor_clipboard_reply.message == :attachment_picker
      assert editor_clipboard_reply.queue == [:redacted, :redacted, :other]
      assert editor_clipboard_reply.reason == :redacted

      secret_bytes = "SUPER-SECRET-IMAGE-PIXELS"
      held = {%{paths: ["shot.png"]}, [{"shot.png", {:ok, %{bytes: secret_bytes}}}]}
      panel = %MingaEditor.Agent.UIState.Panel{held_image_attaches: [held]}

      refute inspect(panel) =~ secret_bytes
      refute inspect(panel) =~ "held_image_attaches"

      editor_with_held = %MingaEditor.State{
        workspace: %MingaEditor.Session.State{
          agent_ui: %MingaEditor.Agent.UIState{panel: panel}
        }
      }

      held_status =
        MingaEditor.format_status(%{
          state: editor_with_held,
          message: :unrelated,
          reason: :boom
        })

      assert held_status.state == :redacted
      assert held_status.message == :attachment_picker
      assert held_status.reason == :redacted

      bg_with_held = %MingaEditor.State{
        workspace: %MingaEditor.Session.State{},
        conversations: %{"conv-1" => %{ui: %MingaEditor.Agent.UIState{panel: panel}}}
      }

      bg_held_status =
        MingaEditor.format_status(%{
          state: bg_with_held,
          message: :unrelated,
          reason: :boom
        })

      assert bg_held_status.state == :redacted
      assert bg_held_status.message == :attachment_picker
      assert bg_held_status.reason == :redacted

      ordered = %MingaEditor.Input.Ordered{
        queue: :queue.in({decoded_event, :stream, 0}, :queue.new())
      }

      assert MingaEditor.Input.Ordered.contains_sensitive?(ordered)
    end
  end

  describe "inline_object_action" do
    test "decodes open, remove, menu and a move with its landing position" do
      action = Opcodes.gui_action_inline_object_action()

      assert {:ok, {:inline_object_action, 5, :open}} =
               GUI.decode_gui_action(action, <<5::32, 0>>)

      assert {:ok, {:inline_object_action, 5, :remove}} =
               GUI.decode_gui_action(action, <<5::32, 1>>)

      assert {:ok, {:inline_object_action, 5, :menu}} =
               GUI.decode_gui_action(action, <<5::32, 2>>)

      assert {:ok, {:inline_object_action, 5, {:move, @decoded_position}}} =
               GUI.decode_gui_action(action, <<5::32, 3, @position::binary>>)
    end

    test "rejects malformed actions" do
      action = Opcodes.gui_action_inline_object_action()

      for payload <- [
            <<0::32, 0>>,
            <<5::32, 4>>,
            <<5::32, 0, 0>>,
            <<5::32, 3>>,
            <<5::32, 3, @position::binary, 0>>,
            <<5::32>>
          ] do
        assert :error = GUI.decode_gui_action(action, payload), inspect(payload)
      end
    end
  end

  describe "gui_drop_result" do
    test "encodes the drop id, the outcome and the announcement with len32 framing" do
      for {outcome, byte} <- [attached: 0, refused: 1, opened: 2] do
        text = "Attached shot.png as Image 3"
        encoded = Protocol.encode_drop_result(77, outcome, text)
        opcode = Opcodes.gui_drop_result()
        size = byte_size(text)

        assert <<^opcode, length::32, 77::32, ^byte, ^size::16, ^text::binary>> = encoded
        assert length == 7 + size
      end
    end

    test "is allowed outside a frame" do
      assert :ok = FrameTransaction.validate([Protocol.encode_drop_result(1, :refused, "No")])
    end

    test "goes only to the native window, never to a terminal" do
      gui = %Capabilities{frontend_type: :native_gui, semantic_ui: true}
      tui = %Capabilities{frontend_type: :tui, semantic_ui: true}
      port = start_supervised!({Minga.Test.HeadlessPort, record_packets: true})

      :ok =
        Frontend.send_drop_result(
          %FrontendState{port_manager: port, capabilities: tui},
          10,
          :refused,
          "No"
        )

      :ok =
        Frontend.send_drop_result(
          %FrontendState{port_manager: port, capabilities: gui},
          9,
          :attached,
          "Attached 2 images"
        )

      assert Minga.Test.HeadlessPort.packets(port) == [
               Protocol.encode_drop_result(9, :attached, "Attached 2 images")
             ]
    end
  end

  describe "local_to_core?/2 over SSH" do
    test "a terminal frontend of a core running in an SSH session is not local" do
      frontend = %FrontendState{port_manager: self()}

      refute FrontendState.local_to_core?(frontend, %{
               "SSH_CONNECTION" => "10.0.0.2 5000 10.0.0.1 22"
             })

      refute FrontendState.local_to_core?(frontend, %{"SSH_TTY" => "/dev/ttys003"})
      assert FrontendState.local_to_core?(frontend, %{})
    end

    test "a native GUI frontend stays local in an SSH session" do
      frontend = %FrontendState{
        port_manager: self(),
        capabilities: %MingaEditor.Frontend.Capabilities{frontend_type: :native_gui}
      }

      assert FrontendState.local_to_core?(frontend, %{
               "SSH_CONNECTION" => "10.0.0.2 5000 10.0.0.1 22"
             })
    end
  end

  describe "local_to_core?/2" do
    test "a frontend whose manager runs on this node is local; one on another node is not" do
      assert FrontendState.local_to_core?(%FrontendState{port_manager: self()}, %{})

      assert FrontendState.local_to_core?(
               %FrontendState{
                 port_manager: MingaEditor.Frontend.Manager
               },
               %{}
             )

      assert FrontendState.local_to_core?(%FrontendState{port_manager: {:frontend, node()}}, %{})

      refute FrontendState.local_to_core?(
               %FrontendState{
                 port_manager: {:frontend, :core@elsewhere}
               },
               %{}
             )

      refute FrontendState.local_to_core?(%FrontendState{port_manager: nil}, %{})
    end
  end

  defp retina_noisy_png(width, height) do
    row_bytes = width * 3

    scanlines =
      for _y <- 0..(height - 1), into: <<>> do
        <<0, :crypto.strong_rand_bytes(row_bytes)::binary>>
      end

    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>
    idat = :zlib.compress(scanlines)

    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", idat) <>
      png_chunk("IEND", <<>>)
  end

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary-size(4), data::binary, crc::32>>
  end
end
