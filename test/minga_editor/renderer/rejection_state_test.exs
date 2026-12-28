defmodule MingaEditor.Renderer.RejectionStateTest do
  use ExUnit.Case, async: true

  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.AckLease
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.Renderer.FrameAttempt
  alias MingaEditor.Renderer.RejectionState

  describe "FrameIntent.store_versions and RejectionState.blocks?/2" do
    test "retires the one-off file_tree_diagnostic_badges field from caches and rejection state" do
      refute Map.has_key?(%Caches{}, :file_tree_diagnostic_badges)
      refute Map.has_key?(%RejectionState{}, :file_tree_diagnostic_badges)
    end

    test "captures Category 1 store_versions into FrameIntent material fields" do
      frame = TestHelpers.base_state() |> FrameIntent.from_editor_state()

      assert is_map(frame.store_versions)
      assert Map.has_key?(frame.store_versions, :diagnostics)
      assert Map.has_key?(frame.store_versions, :extension_badges)
      assert Map.has_key?(frame.store_versions, :extension_installs)
      assert Map.has_key?(frame.store_versions, :git_tracker)
      assert Map.has_key?(frame.store_versions, :model_catalog)
      assert Map.has_key?(frame.store_versions, :tool_manager)
      assert is_map(frame.store_versions.review_index)
    end

    test "stays blocked on pure input echo when store_versions is unchanged" do
      output = TestHelpers.base_state() |> Input.from_editor_state()
      attempt = FrameAttempt.new(output.intent, 1, 0)
      lease = AckLease.start_unadmitted(attempt, output)
      rejection = RejectionState.terminal(RejectionState.new(), lease, 0, :frame_byte_limit)

      echo =
        put_in(output.intent.frame.last_input_seq, output.intent.frame.last_input_seq + 1).intent

      assert RejectionState.blocks?(rejection, echo)
    end

    test "unblocks after a terminal rejection whenever any Category 1 store version advances" do
      base_output = TestHelpers.base_state() |> Input.from_editor_state()

      base_versions = %{
        diagnostics: {10, 1},
        extension_badges: {20, 1},
        extension_installs: {30, 1},
        git_tracker: {40, 1},
        model_catalog: {50, 1},
        tool_manager: {60, 1},
        review_index: %{"/project" => {70, 1}}
      }

      output = put_in(base_output.intent.frame.store_versions, base_versions)
      attempt = FrameAttempt.new(output.intent, 1, 0)
      lease = AckLease.start_unadmitted(attempt, output)
      rejection = RejectionState.terminal(RejectionState.new(), lease, 0, :frame_byte_limit)

      assert RejectionState.blocks?(rejection, output.intent)

      for key <- [
            :diagnostics,
            :extension_badges,
            :extension_installs,
            :git_tracker,
            :model_catalog,
            :tool_manager
          ] do
        {epoch, rev} = Map.fetch!(base_versions, key)
        updated_versions = Map.put(base_versions, key, {epoch, rev + 1})
        updated_intent = put_in(output.intent.frame.store_versions, updated_versions).intent

        refute RejectionState.blocks?(rejection, updated_intent),
               "expected #{key} advance to unblock terminal rejection"
      end

      updated_review =
        put_in(base_versions.review_index["/project"], {70, 2})

      refute RejectionState.blocks?(
               rejection,
               put_in(output.intent.frame.store_versions, updated_review).intent
             )
    end

    test "unblocks when a store restarts with a fresh epoch at rev 1" do
      base_output = TestHelpers.base_state() |> Input.from_editor_state()

      base_versions = %{
        diagnostics: {111, 1},
        extension_badges: {222, 1},
        extension_installs: {333, 1},
        git_tracker: {444, 1},
        model_catalog: {555, 1},
        tool_manager: {666, 1},
        review_index: %{}
      }

      output = put_in(base_output.intent.frame.store_versions, base_versions)
      attempt = FrameAttempt.new(output.intent, 1, 0)
      lease = AckLease.start_unadmitted(attempt, output)
      rejection = RejectionState.terminal(RejectionState.new(), lease, 0, :frame_byte_limit)

      restarted_versions = %{base_versions | diagnostics: {999, 1}}

      refute RejectionState.blocks?(
               rejection,
               put_in(output.intent.frame.store_versions, restarted_versions).intent
             )
    end
  end
end
