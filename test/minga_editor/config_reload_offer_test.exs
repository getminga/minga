defmodule MingaEditor.ConfigReloadOfferTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.LiveDefinition.Admission
  alias MingaEditor.LiveDefinitionWorkflow
  alias MingaEditor.UI.NotificationCenter

  @tag :tmp_dir
  test "saving a project config offers to reload it", %{tmp_dir: root} do
    path = Path.join(root, ".minga.exs")
    File.write!(path, "use Minga.Config\n")
    ctx = start_editor("use Minga.Config\n", file_path: path, project_root: root)

    send_keys_sync(ctx, ":w<CR>")

    assert [notification] = offers(ctx)
    assert notification.title == "Configuration saved"
    assert [%{dispatch: {:command, :reload_config}}] = notification.actions
  end

  @tag :tmp_dir
  test "saving any other file offers nothing", %{tmp_dir: root} do
    path = Path.join(root, "notes.exs")
    File.write!(path, "1\n")
    ctx = start_editor("1\n", file_path: path, project_root: root)

    send_keys_sync(ctx, ":w<CR>")

    assert offers(ctx) == []
  end

  @tag :tmp_dir
  test "Save All handles single and grouped trial source saves without requesting a config reload",
       %{tmp_dir: root} = context do
    Minga.Test.ReviewTrialCase.with_private_vm(__ENV__.file, context.line, fn ->
      {:ok, root} = Minga.Project.Root.canonical_path(root)
      source_dir = Path.join(root, "source")
      alias_dir = Path.join(root, "alias")
      File.mkdir!(source_dir)
      File.ln_s!(source_dir, alias_dir)
      file = Path.join(source_dir, "revision.ex")
      declaration = Path.join(root, "revision.review.json")
      first_source = review_source("DROP")
      File.write!(file, first_source)

      File.write!(
        declaration,
        JSON.encode!(%{
          kind: "buffer_check",
          command: "reload_offer_review",
          description: "Review saved source revision",
          files: ["source/revision.ex"],
          modules: ["Elixir.Minga.LiveDefinition.Units.ReloadOfferReview"],
          entry: ["Elixir.Minga.LiveDefinition.Units.ReloadOfferReview", "check", 1]
        })
      )

      ctx =
        start_editor(first_source,
          file_path: Path.join(alias_dir, "revision.ex"),
          project_root: root
        )

      admit_from_editor(ctx, root, declaration)
      first = active_trial(ctx, root, nil)
      :ok = Buffer.replace_content(ctx.buffer, review_source("TRUNCATE"))
      send_keys_sync(ctx, ":wall<CR>")
      assert File.read!(file) == review_source("TRUNCATE")
      second = active_trial(ctx, root, first.revision)
      refute second.revision == first.revision

      :ok = Buffer.replace_content(ctx.buffer, review_source("ALTER"))

      :sys.replace_state(ctx.editor, fn state ->
        assert [trial] = Admission.trials(root)
        next = LiveDefinitionWorkflow.control(state, trial, :begin)
        assert [%{group: group}] = Admission.trials(root)
        assert is_reference(group)
        next
      end)

      send_keys_sync(ctx, ":wall<CR>")
      assert File.read!(file) == review_source("ALTER")

      :sys.replace_state(ctx.editor, fn state ->
        assert [^second] = Admission.offers(root)
        assert [trial] = Admission.trials(root)
        LiveDefinitionWorkflow.control(state, trial, :complete)
      end)

      third = active_trial(ctx, root, second.revision)
      refute third.revision == second.revision
      assert offers(ctx) == []
    end)
  end

  defp review_source(needle) do
    """
    defmodule Minga.LiveDefinition.Units.ReloadOfferReview do
      def check(text) do
        if String.contains?(text, "#{needle}") do
          {:ok, "Migration findings", [%{line: 0, column: 0, message: "#{needle}"}]}
        else
          {:ok, "Migration findings", []}
        end
      end
    end
    """
  end

  defp admit_from_editor(ctx, root, declaration) do
    :sys.replace_state(ctx.editor, fn state ->
      scope = %{editor: self(), session: self(), workspace: root, origin: "Editor test"}
      assert {:ok, %{ref: ref}} = Admission.inspect_source(scope, declaration)
      assert :ok = Admission.authorize(ref)
      state
    end)
  end

  defp active_trial(ctx, root, previous) do
    parent = self()
    ref = make_ref()

    wait_until(ctx, fn _state ->
      :sys.replace_state(ctx.editor, fn state ->
        send(parent, {ref, Admission.offers(root)})
        state
      end)

      receive do
        {^ref, [%{revision: revision} = offer]} when revision != previous ->
          send(parent, {:active_trial, ref, offer})
          true

        {^ref, _other} ->
          false
      end
    end)

    assert_receive {:active_trial, ^ref, offer}
    offer
  end

  defp offers(%{editor: editor}) do
    editor
    |> :sys.get_state()
    |> then(& &1.feedback.notifications)
    |> NotificationCenter.list()
    |> Enum.filter(&(&1.id == "config:saved"))
  end
end
