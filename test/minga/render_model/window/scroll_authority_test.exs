defmodule Minga.RenderModel.Window.ScrollAuthorityTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.RenderModel.Window.ScrollAuthority

  @half_max 0xFFFF_FFFF

  describe "packing" do
    test "numeric order is the lexicographic order of (editor, renderer)" do
      assert ScrollAuthority.pack(0, 1) < ScrollAuthority.pack(1, 0)
      assert ScrollAuthority.pack(1, 0) < ScrollAuthority.pack(1, 1)
      assert ScrollAuthority.pack(0, @half_max) < ScrollAuthority.pack(1, 0)
    end

    test "the halves read back what was packed" do
      token = ScrollAuthority.pack(7, 3)
      assert ScrollAuthority.editor_part(token) == 7
      assert ScrollAuthority.renderer_part(token) == 3
      assert ScrollAuthority.initial() == ScrollAuthority.pack(0, 0)
    end
  end

  describe "the two writers" do
    test "an editor jump issued without seeing a renderer token is still above it" do
      renderer = ScrollAuthority.next_renderer(0, 0)
      editor = ScrollAuthority.next_editor(0, 0)

      assert renderer == ScrollAuthority.pack(0, 1)
      assert editor == ScrollAuthority.pack(1, 0)
      assert editor > renderer
    end

    test "the renderer keeps the editor half and advances its own" do
      current = ScrollAuthority.pack(2, 0)
      floor = ScrollAuthority.pack(1, 9)

      assert ScrollAuthority.next_renderer(current, floor) == ScrollAuthority.pack(2, 1)
      assert ScrollAuthority.next_renderer(floor, current) == ScrollAuthority.pack(2, 1)
    end

    test "the editor takes the larger editor half and restarts the renderer half" do
      assert ScrollAuthority.next_editor(ScrollAuthority.pack(1, 5), ScrollAuthority.pack(3, 0)) ==
               ScrollAuthority.pack(4, 0)
    end

    property "every token either writer issues is above both of its inputs" do
      check all(
              current <- token(),
              floor <- token()
            ) do
        assert ScrollAuthority.next_editor(current, floor) > max(current, floor)
        assert ScrollAuthority.next_renderer(current, floor) > max(current, floor)
      end
    end

    property "the editor and the renderer never issue the same token" do
      check all(
              steps <-
                list_of(member_of([:editor, :renderer, :editor_receipt, :renderer_receipt]))
            ) do
        {_editor, _renderer, issued} =
          Enum.reduce(steps, {0, 0, []}, fn
            :editor, {e, r, issued} ->
              next = ScrollAuthority.next_editor(e, 0)
              {next, r, [{:editor, next} | issued]}

            :renderer, {e, r, issued} ->
              next = ScrollAuthority.next_renderer(r, 0)
              {e, next, [{:renderer, next} | issued]}

            :editor_receipt, {e, r, issued} ->
              {max(e, r), r, issued}

            :renderer_receipt, {e, r, issued} ->
              {e, max(e, r), issued}
          end)

        editor_tokens = for {:editor, t} <- issued, into: MapSet.new(), do: t
        renderer_tokens = for {:renderer, t} <- issued, into: MapSet.new(), do: t
        assert MapSet.disjoint?(editor_tokens, renderer_tokens)
      end
    end
  end

  describe "saturation" do
    test "a full renderer half stays full instead of carrying into the editor half" do
      full = ScrollAuthority.pack(3, @half_max)
      assert ScrollAuthority.next_renderer(full, 0) == full
      assert ScrollAuthority.next_editor(full, 0) == ScrollAuthority.pack(4, 0)
    end

    test "a full editor half stays full and never moves the token backwards" do
      full = ScrollAuthority.pack(@half_max, 5)
      assert ScrollAuthority.next_editor(full, 0) == full
      assert ScrollAuthority.next_renderer(full, 0) == ScrollAuthority.pack(@half_max, 6)
    end
  end

  # Tokens below saturation in both halves.
  defp token do
    gen all(
          editor <- integer(0..(@half_max - 1)),
          renderer <- integer(0..(@half_max - 1))
        ) do
      ScrollAuthority.pack(editor, renderer)
    end
  end
end
