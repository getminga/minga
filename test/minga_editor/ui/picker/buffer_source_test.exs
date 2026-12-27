defmodule MingaEditor.UI.Picker.BufferSourceTest do
  @moduledoc "Tests for BufferSource and BufferAllSource special buffer filtering."

  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Language.Devicon
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Search
  alias MingaEditor.VimState
  alias MingaEditor.Viewport
  alias MingaEditor.UI.Picker.BufferAllSource
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Theme

  defp start_buffer(opts) do
    {:ok, pid} = BufferProcess.start_link(opts)

    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    pid
  end

  defp fake_state(buffers) do
    %Context{
      buffers: %Buffers{
        list: buffers,
        active: nil,
        active_index: 0
      },
      editing: VimState.new(),
      file_tree: nil,
      search: %Search{},
      viewport: Viewport.new(80, 24),
      agent_session: nil,
      picker_ui: %{},
      capabilities: %{},
      theme: Theme.get!(:catppuccin_frappe)
    }
  end

  defp state_with_buffers([first_content | rest]) do
    state = TestHelpers.base_state(content: first_content)

    buffers =
      Enum.reduce(rest, state.workspace.buffers, fn content, acc ->
        pid = start_buffer(content: content)
        Buffers.add_background(acc, pid)
      end)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_buffers(workspace, buffers)
            end)
      }
    end)
  end

  describe "candidates/1 (SPC b b)" do
    test "hides star-wrapped names but keeps ordinary names and single-star names" do
      unnamed = start_buffer(content: "code")
      ordinary = start_buffer(content: "", buffer_name: "Untitled-1")
      single_star = start_buffer(content: "", buffer_name: "*oops")
      messages = start_buffer(content: "", buffer_name: "*Messages*")
      scratch = start_buffer(content: "", buffer_name: "*scratch*")

      ctx = fake_state([unnamed, messages, ordinary, scratch, single_star])

      assert Enum.map(BufferSource.candidates(ctx), & &1.id) ==
               [{:buffer, unnamed}, {:buffer, ordinary}, {:buffer, single_star}]
    end

    test "skips a stopped registered buffer without reordering live candidates" do
      first = start_buffer(content: "first")
      stopped = start_buffer(content: "gone")
      last = start_buffer(content: "last")
      assert :ok = GenServer.stop(stopped)

      assert [
               %Item{id: {:buffer, ^first}, description: "first"},
               %Item{id: {:buffer, ^last}, description: "last"}
             ] = BufferSource.candidates(fake_state([first, stopped, last]))
    end

    @tag :tmp_dir
    test "a named file buffer uses clean name, active flag, status chip, and relative directory",
         %{
           tmp_dir: dir
         } do
      path = Path.join(dir, "example.ex")
      File.write!(path, "code")
      buf = start_buffer(file_path: path, buffer_name: "Logical name", filetype: :elixir)
      assert :ok = Buffer.insert_text(buf, "# ")
      assert :ok = Buffer.set_read_only(buf, true)

      assert Buffer.listing_info(buf) == %{
               name: "Logical name",
               file_path: path,
               filetype: :elixir,
               unlisted: false,
               read_only: true,
               dirty: true
             }

      {icon, color} = Devicon.icon_and_color(:elixir)
      label = "#{icon} Logical name"

      ctx = %{
        fake_state([buf])
        | buffers: %Buffers{list: [buf], active: buf, active_index: 0},
          project_root: dir
      }

      status = MingaEditor.UI.Picker.Item.Status.new(:warn, "modified · read-only")

      assert [
               %Item{
                 id: {:buffer, ^buf},
                 label: ^label,
                 description: "./",
                 icon_color: ^color,
                 active: true,
                 status: ^status
               }
             ] = BufferSource.candidates(ctx)

      assert BufferSource.row_layout() == :aligned_rail
      assert BufferSource.label_style() == :monospaced
      assert BufferSource.placeholder() == "Filter buffers…"
      assert BufferSource.confirm_word() == "switch"
    end

    @tag :tmp_dir
    test "uses Context.project_root directly without consulting global Minga.Project.root()", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "standalone.ex")
      File.write!(path, "code")
      buf = start_buffer(file_path: path, filetype: :elixir)

      assert [%Item{description: expected_dir}] = BufferSource.candidates(fake_state([buf]))
      assert expected_dir == "#{dir}/"
    end

    @tag :tmp_dir
    test "filtering Switch buffer (all) with a full file path matches that buffer", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "unique_target.ex")
      File.write!(path, "code")
      buf = start_buffer(file_path: path, filetype: :elixir)
      other = start_buffer(content: "scratch")
      ctx = %{fake_state([buf, other]) | project_root: dir}

      filtered =
        BufferAllSource.candidates(ctx)
        |> MingaEditor.UI.Picker.new(title: BufferAllSource.title())
        |> MingaEditor.UI.Picker.filter(path)

      assert [%Item{id: {:buffer, ^buf}, description: "./"}] = filtered.filtered
    end

    @tag :tmp_dir
    test "reads listing info once per buffer and previews only admitted pathless buffers", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "unnamed.ex")
      File.write!(path, "code")
      file = start_buffer(file_path: path, filetype: :elixir)
      hidden = start_buffer(content: "excluded preview", unlisted: true)
      scratch = start_buffer(content: "visible preview")
      buffers = [file, hidden, scratch]
      {icon, _color} = Devicon.icon_and_color(:elixir)
      file_label = "#{icon} unnamed.ex"
      ctx = %{fake_state(buffers) | project_root: dir}

      for pid <- buffers, do: :erlang.trace(pid, true, [:receive, {:tracer, self()}])

      try do
        assert [
                 %Item{id: {:buffer, ^file}, label: ^file_label, description: "./"},
                 %Item{id: {:buffer, ^scratch}, description: "visible preview"}
               ] = BufferSource.candidates(ctx)

        for pid <- buffers do
          delivery_ref = :erlang.trace_delivered(pid)
          assert_receive {:trace_delivered, ^pid, ^delivery_ref}
          assert_received {:trace, ^pid, :receive, {:"$gen_call", _from, :listing_info}}

          if pid == scratch do
            assert_received {:trace, ^pid, :receive, {:"$gen_call", _from, {:lines, 0, _count}}}
          end

          refute_received {:trace, ^pid, :receive, {:"$gen_call", _from, _message}}
        end
      after
        for pid <- buffers, do: :erlang.trace(pid, false, [:receive])
      end
    end

    test "untitled buffers show a first-line content preview as description" do
      buf = start_buffer(content: "\n\n  def parse(line) do\nend", buffer_name: "Untitled-1")

      [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))

      assert description == "def parse(line) do"
    end

    test "empty untitled buffers show an empty description" do
      buf = start_buffer(content: "", buffer_name: "Untitled-1")

      [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))

      assert description == ""
    end

    test "long first lines are truncated in the preview" do
      long = String.duplicate("x", 100)
      buf = start_buffer(content: long, buffer_name: "Untitled-1")

      [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))

      assert String.length(description) == 40
    end

    test "preview caps the raw line before trimming and truncates the result by grapheme" do
      grapheme = "e\u0301"

      content =
        String.duplicate(" ", 200) <>
          "decoy\n" <>
          String.duplicate("\u3000", 159) <> String.duplicate(grapheme, 41)

      buf = start_buffer(content: content, buffer_name: "Untitled-1")
      assert [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))
      assert description == String.duplicate(grapheme, 40)
    end

    test "still excludes unlisted buffers" do
      buf = start_buffer(content: "", buffer_name: "hidden", unlisted: true)

      candidates = BufferSource.candidates(fake_state([buf]))
      assert candidates == []
    end

    test "marks dirty buffers with a semantic modified status chip" do
      buf = start_buffer(content: "clean")
      Buffer.insert_text(buf, "x")

      [item] = BufferSource.candidates(fake_state([buf]))
      refute String.contains?(item.label, "[+]")
      assert item.status == MingaEditor.UI.Picker.Item.Status.new(:warn, "modified")
    end
  end

  describe "selection" do
    test "a buffer removed before activation cannot retarget the offered choice" do
      state = state_with_buffers(["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = state.workspace.buffers.list

      item =
        BufferSource.candidates(fake_state(state.workspace.buffers.list))
        |> Enum.find(&(&1.description == "beta"))

      buffers = Buffers.remove(state.workspace.buffers, alpha)

      changed = %{
        state
        | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)
      }

      selected = BufferSource.on_select(item, changed)

      assert selected.workspace.buffers.active == beta
      assert Buffer.content(gamma) == "gamma"
    end

    test "kill resolves the offered buffer after earlier rows disappear" do
      state = state_with_buffers(["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = state.workspace.buffers.list

      item =
        BufferSource.candidates(fake_state(state.workspace.buffers.list))
        |> Enum.find(&(&1.description == "beta"))

      buffers = Buffers.remove(state.workspace.buffers, alpha)

      changed = %{
        state
        | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)
      }

      monitor = Process.monitor(beta)

      killed = BufferSource.on_action(:kill, item, changed)

      assert_receive {:DOWN, ^monitor, :process, ^beta, :normal}
      assert killed.workspace.buffers.list == [gamma]
      assert Buffer.content(gamma) == "gamma"
    end

    test "closing matches enters the launchpad when every open buffer is closed" do
      state = state_with_buffers(["alpha", "beta", "gamma"])

      items = Enum.map(state.workspace.buffers.list, &%Item{id: {:buffer, &1}, label: "buffer"})

      {selected, :ok} = BufferSource.close_matches(items, state)

      assert selected.workspace.buffers.list == []
      assert selected.workspace.buffers.active == nil
      assert selected.workspace.launchpad != nil

      assert MingaEditor.Session.State.active_window_struct(selected.workspace).content ==
               {:empty, :semantic}
    end
  end

  describe "build_candidates/2 with include_special: true (SPC b B)" do
    test "includes special buffers" do
      file_buf = start_buffer(content: "code")
      special_buf = start_buffer(content: "", buffer_name: "*scratch*")

      candidates =
        BufferSource.build_candidates(fake_state([file_buf, special_buf]), include_special: true)

      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.any?(labels, &String.contains?(&1, "*scratch*"))
    end

    test "includes unlisted special buffers but not unlisted ordinary buffers" do
      ordinary = start_buffer(content: "code")
      hidden = start_buffer(content: "", buffer_name: "internal", unlisted: true)
      special = start_buffer(content: "", buffer_name: "*scratch*", unlisted: true)
      singleton = Minga.Log.MessagesBuffer.pid()
      ctx = fake_state([ordinary, hidden, special])

      assert [%Item{id: {:buffer, ^ordinary}}] = BufferSource.candidates(ctx)

      assert [
               %Item{id: {:buffer, ^ordinary}},
               %Item{id: {:buffer, ^special}},
               %Item{id: {:pid, ^singleton}}
             ] = BufferSource.build_candidates(ctx, include_special: true)
    end
  end

  describe "BufferAllSource delegates correctly" do
    test "title indicates all buffers with aligned metadata" do
      assert BufferAllSource.title() == "Switch buffer (all)"
      assert BufferAllSource.row_layout() == :aligned_rail
      assert BufferAllSource.label_style() == :monospaced
      assert BufferAllSource.placeholder() == "Filter buffers…"
      assert BufferAllSource.confirm_word() == "switch"
    end

    test "preview is enabled" do
      assert BufferAllSource.preview?()
    end

    test "candidates includes special buffers in the list" do
      file_buf = start_buffer(content: "code")
      special_buf = start_buffer(content: "", buffer_name: "*Messages*")

      candidates = BufferAllSource.candidates(fake_state([file_buf, special_buf]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
      assert Enum.count(candidates) >= 2
    end
  end

  describe "extra special buffers not in list" do
    test "SPC b B includes messages singleton even when not in buffer list" do
      file_buf = start_buffer(content: "code")
      singleton = Minga.Log.MessagesBuffer.pid()
      assert singleton != nil

      candidates = BufferAllSource.candidates(fake_state([file_buf]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.count(candidates) == 2
      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end

    test "extra special buffers use {:pid, pid} keys" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferAllSource.candidates(fake_state([]))
      assert [%Item{id: key}] = candidates
      assert {:pid, ^singleton} = key
    end

    test "does not duplicate singleton already in the list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      assert [%Item{id: {:buffer, ^singleton}}] =
               BufferAllSource.candidates(fake_state([singleton]))
    end

    test "SPC b b does not include extra special buffers" do
      file_buf = start_buffer(content: "code")

      candidates = BufferSource.candidates(fake_state([file_buf]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.count(candidates) == 1
      refute Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end
  end

  describe "unlisted special buffers" do
    test "SPC b B shows unlisted special buffers that are in the list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferAllSource.candidates(fake_state([singleton]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end

    test "SPC b B shows unlisted singleton when not in list" do
      singleton = Minga.Log.MessagesBuffer.pid()
      assert singleton != nil

      candidates = BufferAllSource.candidates(fake_state([]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.count(candidates) == 1
      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end

    test "SPC b b still hides unlisted special buffers" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferSource.candidates(fake_state([singleton]))
      assert candidates == []
    end

    test "SPC b B still hides unlisted non-special buffers" do
      internal = start_buffer(content: "", buffer_name: "internal", unlisted: true)

      candidates = BufferAllSource.candidates(fake_state([internal]))
      # Singleton still shows up as an extra special buffer
      singleton = Minga.Log.MessagesBuffer.pid()

      singleton_candidates =
        Enum.filter(candidates, fn %Item{id: id} -> id != {:pid, singleton} end)

      assert singleton_candidates == []
    end
  end

  describe "edge case: all buffers are special" do
    test "SPC b b returns empty list even with singleton in list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferSource.candidates(fake_state([singleton]))
      assert candidates == []
    end

    test "SPC b B shows singleton from extra special buffers" do
      candidates = BufferAllSource.candidates(fake_state([]))
      assert Enum.count(candidates) == 1
    end

    test "SPC b B shows special buffers already in the list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferAllSource.candidates(fake_state([singleton]))
      assert Enum.count(candidates) == 1
    end
  end

  describe "BufferAllSource agent conversations" do
    test "lists open conversations in opened_order alongside buffers while BufferSource omits them" do
      first =
        MingaEditor.State.Conversation.new("conv-1", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.set_opened_order(0)

      second =
        MingaEditor.State.Conversation.new("conv-2", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.set_opened_order(1)
        |> MingaEditor.State.Conversation.set_status(:thinking)

      ctx = %MingaEditor.UI.Picker.Context{
        fake_state([])
        | conversations: %{"conv-2" => second, "conv-1" => first},
          tasks: [%{id: "conv-1", title: "Fix window close", state: "working"}]
      }

      all_items = BufferAllSource.candidates(ctx)
      conv_items = Enum.filter(all_items, &match?(%Item{id: {:conversation, _}}, &1))

      assert Enum.map(conv_items, & &1.id) == [
               {:conversation, "conv-1"},
               {:conversation, "conv-2"}
             ]

      assert Enum.map(conv_items, & &1.label) == ["*agent* Fix window close", "*agent* conv-2"]
      assert Enum.map(conv_items, & &1.description) == ["Agent (idle)", "Agent (thinking)"]

      assert BufferSource.candidates(ctx) == []
    end

    test "actions for a conversation item expose only Switch" do
      item = %Item{id: {:conversation, "conv-1"}, label: "*agent* conv-1"}
      assert BufferAllSource.actions(item) == [{"Switch", :switch}]
    end

    test "on_select ignores conversation items during live preview and opens on confirmation" do
      state = Minga.Test.ScopedInputHelpers.base_state(keymap_scope: :editor)
      id = "conv-picker-test"
      entry = MingaEditor.State.Conversation.new(id, MingaEditor.Agent.UIState.new())
      state = MingaEditor.State.Conversations.open(state, entry)
      item = %Item{id: {:conversation, id}, label: "*agent* #{id}"}

      preview_state = %{
        state
        | buffer_lifecycle:
            MingaEditor.State.BufferLifecycle.expect_buffer(state.buffer_lifecycle, :preview)
      }

      after_preview = BufferAllSource.on_select(item, preview_state)
      assert after_preview.workspace.keymap_scope == :editor
      assert after_preview.last_conversation == nil

      # Mount an ordinary window so Conversations.open_in_split can split beside it.
      buf = state.workspace.buffers.active
      win = MingaEditor.Window.new(1, buf, 24, 80, {0, 0})
      windows = MingaEditor.State.Windows.new(MingaEditor.WindowTree.new(1), 1, 2, %{1 => win})

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)
      }

      confirmed = BufferAllSource.on_select(item, state)
      assert MingaEditor.State.Conversations.focused_id(confirmed) == id
      assert confirmed.workspace.keymap_scope == :agent
    end
  end

  describe "switcher kill cleanup" do
    @tag :tmp_dir
    test "kill cleans up conflict modals, deferred conflicts, and monitors via shared dead-buffer retirement",
         %{tmp_dir: dir} do
      file_a = Path.join(dir, "alpha.ex")
      file_b = Path.join(dir, "beta.ex")
      File.write!(file_a, "alpha\n")
      File.write!(file_b, "beta\n")

      state = TestHelpers.base_state(file_path: file_a)
      [alpha] = state.workspace.buffers.list
      beta = start_buffer(file_path: file_b)
      Buffer.replace_content(beta, "dirty local\n", :user)
      File.write!(file_b, "external change\n")

      buffers = Buffers.add_background(state.workspace.buffers, beta)

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)
      }

      watch_ref = Process.monitor(alpha)
      lifecycle_ref = Process.monitor(alpha)
      beta_ref = Process.monitor(beta)

      conflict = MingaEditor.State.ModalOverlay.Conflict.new(alpha, file_a)

      state =
        state
        |> put_in([Access.key!(:buffer_lifecycle), Access.key!(:buffer_monitors)], %{
          alpha => lifecycle_ref,
          beta => beta_ref
        })
        |> MingaEditor.Shell.Traditional.ModalWorkflow.open({:conflict, conflict})
        |> MingaEditor.State.defer_conflict(beta, file_b, :external)

      item = %Item{id: {:buffer, alpha}, label: "alpha.ex"}
      killed = BufferSource.on_action(:kill, item, state)

      assert_receive {:DOWN, ^watch_ref, :process, ^alpha, :normal}
      refute_receive {:DOWN, ^lifecycle_ref, :process, ^alpha, _reason}
      refute Map.has_key?(killed.buffer_lifecycle.buffer_monitors, alpha)
      assert {:conflict, %{buffer: ^beta}} = killed.shell_runtime.state.modal
      assert killed.buffer_lifecycle.deferred_conflicts == []
    end

    test "capture_closed_cursor returns nil safely when an unrecorded buffer dies mid-capture" do
      state = state_with_buffers(["alpha"])
      dead = start_buffer(content: "ephemeral")
      GenServer.stop(dead, :normal)

      assert MingaEditor.Handlers.BufferRegistry.capture_closed_cursor(
               state,
               dead,
               "ephemeral/a.ex"
             ) == nil
    end

    test "killing the active buffer triggers presentation ensure and GUI search retargeting for an evicted surviving buffer" do
      effects = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({MingaEditor.EffectScheduler, task_supervisor: effects})
      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

      state = TestHelpers.base_state(content: "defmodule Alpha, do: :ok\n", filetype: :elixir)
      [alpha] = state.workspace.buffers.list
      beta = start_buffer(content: "defmodule Beta, do: :target\n", filetype: :elixir)
      buffers = Buffers.add_background(state.workspace.buffers, beta)

      session =
        MingaEditor.State.Search.Session.new("target", false)
        |> MingaEditor.State.Search.Session.begin_build(alpha)

      search = %{state.workspace.search | gui_search: session}

      workspace =
        state.workspace
        |> MingaEditor.Session.State.set_buffers(buffers)
        |> MingaEditor.Session.State.set_search(search)

      # Simulate parser eviction of beta while inactive and non-headless frontend.
      highlighting = %{
        state.parser.highlighting
        | highlights: Map.delete(state.parser.highlighting.highlights, beta)
      }

      parser = %{state.parser | highlighting: highlighting}

      state = %{
        state
        | workspace: workspace,
          parser: parser,
          effect_scheduler: scheduler,
          frontend: %{state.frontend | backend: :tui}
      }

      item = %Item{id: {:buffer, alpha}, label: "alpha"}
      killed = BufferSource.on_action(:kill, item, state)

      assert killed.workspace.buffers.active == beta
      assert_receive {:ensure_highlight, ^beta}
      assert killed.workspace.search.gui_search.target_buffer == beta
    end
  end
end
