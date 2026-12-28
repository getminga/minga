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
end
