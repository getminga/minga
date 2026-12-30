defmodule Minga.Config.OnboardingWriterTest do
  # Spawns the real minga-atomic-save executable through a Port during write and restore tests.
  use ExUnit.Case, async: false

  import Bitwise, only: [band: 2]

  @moduletag timeout: 30_000

  alias Minga.Config.OnboardingExtensions
  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Test.ThemeRegistryFixture

  @option_events Module.concat(__MODULE__, Events)

  defp assert_config_options(source, expected) do
    themes = ThemeRegistryFixture.start!([:astrodark, :catppuccin_frappe, :catppuccin_latte])

    options =
      start_supervised!(
        {Options, name: nil, events_registry: @option_events, theme_registry: themes},
        id: make_ref()
      )

    previous = Process.put(:minga_config_options, options)

    try do
      Code.eval_string(source)
      for {name, value} <- expected, do: assert(Options.get(options, name) == value)
    after
      if previous,
        do: Process.put(:minga_config_options, previous),
        else: Process.delete(:minga_config_options)
    end
  end

  describe "generate_fresh/1" do
    test "generates formatted Elixir config with use Minga.Config and managed block" do
      content =
        OnboardingWriter.generate_fresh(%{
          editing_model: :vim,
          theme: :catppuccin_frappe,
          font_family: "JetBrains Mono",
          font_size: 14,
          font_ligatures: true
        })

      assert content =~ "use Minga.Config"
      assert content =~ "# BEGIN minga onboarding (managed by :setup)"
      assert content =~ "Elixir.Minga.Config.set(:editing_model, :vim)"
      assert content =~ "Elixir.Minga.Config.set(:theme, :catppuccin_frappe)"
      assert content =~ ~s|Elixir.Minga.Config.set(:font_family, "JetBrains Mono")|
      assert content =~ "Elixir.Minga.Config.set(:font_size, 14)"
      assert content =~ "Elixir.Minga.Config.set(:font_ligatures, true)"
      assert content =~ "# END minga onboarding"
      assert {:ok, _ast} = Code.string_to_quoted(content)
    end

    test "never writes secret keys into config.exs" do
      content =
        OnboardingWriter.generate_fresh(%{
          editing_model: :vim,
          api_key: "sk-should-never-be-written",
          token: "secret-token"
        })

      refute content =~ "api_key"
      refute content =~ "sk-should-never-be-written"
      refute content =~ "secret-token"
    end
  end

  describe "generate_minimal_default/0" do
    test "writes clean minimal default config" do
      assert OnboardingWriter.generate_minimal_default() == "use Minga.Config\n"
      assert {:ok, _ast} = Code.string_to_quoted(OnboardingWriter.generate_minimal_default())
    end
  end

  describe "merge_existing/2" do
    test "replaces only the bounded onboarding block without disturbing hand-written code" do
      existing = """
      use Minga.Config

      bind :normal, "SPC x", :custom_cmd

      # BEGIN minga onboarding (managed by :setup)
      set :editing_model, :vim
      set :theme, :catppuccin_frappe
      # END minga onboarding

      after_save :reload_hook
      """

      merged =
        OnboardingWriter.merge_existing(existing, %{
          editing_model: :cua,
          theme: :astrodark,
          font_size: 15
        })

      assert merged =~ ~s(bind :normal, "SPC x", :custom_cmd)
      assert merged =~ "after_save :reload_hook"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert merged =~ "Elixir.Minga.Config.set(:font_size, 15)"
      refute merged =~ "set :theme, :catppuccin_frappe"
      refute merged =~ "Minga.Config.set(:theme, :catppuccin_frappe)"
      assert [_single] = Regex.scan(~r/# BEGIN minga onboarding/, merged)
    end

    test "preserves backslashes and \\1 sequences inside a bounded block replacement" do
      existing = """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      set :font_family, "Menlo"
      # END minga onboarding
      """

      merged =
        OnboardingWriter.merge_existing(existing, %{
          font_family: "Foo\\1Bar\\Baz"
        })

      assert merged =~ ~s|Elixir.Minga.Config.set(:font_family, "Foo\\\\1Bar\\\\Baz")|
      assert {:ok, _ast} = Code.string_to_quoted(merged)
    end

    test "appends a bounded block when existing config has no markers" do
      existing = """
      use Minga.Config
      bind :normal, "SPC y", :yank_all
      """

      merged = OnboardingWriter.merge_existing(existing, %{editing_model: :cua})

      assert merged =~ ~s(bind :normal, "SPC y", :yank_all)
      assert merged =~ "# BEGIN minga onboarding"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "# END minga onboarding"
      assert {:ok, _ast} = Code.string_to_quoted(merged)
    end

    test "keeps empty, comments-only, and non-DSL configs self-contained without use Minga.Config" do
      options = %{editing_model: :cua, theme: :astrodark}

      for existing <- [
            "",
            "# Just a comment\n# Another comment\n",
            "tab = 4\nMinga.Config.set(:tab_width, tab)\n",
            "alias Minga.Config, as: Minga\nMinga.set(:tab_width, 4)\n"
          ] do
        merged = OnboardingWriter.merge_existing(existing, options)
        refute merged =~ "use Minga.Config"
        assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
        assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
        assert {:ok, _ast} = Code.string_to_quoted(merged)
      end
    end

    test "ignores marker text inside multiline strings and replaces only real comment markers" do
      existing = """
      example = \"\"\"
      # BEGIN minga onboarding (managed by :setup)
      set :theme, :old_example
      # END minga onboarding
      \"\"\"

      # BEGIN minga onboarding (managed by :setup)
      set :theme, :catppuccin_frappe
      # END minga onboarding
      """

      merged =
        OnboardingWriter.merge_existing(existing, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert merged =~ "set :theme, :old_example"
      refute merged =~ "set :theme, :catppuccin_frappe"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert {:ok, _ast} = Code.string_to_quoted(merged)
    end

    test "replaces markers that have trailing spaces or tabs and keeps unmanaged settings" do
      start_supervised!({Events, name: @option_events})

      for suffix <- ["   ", "\t", " \t "] do
        existing =
          "Minga.Config.set(:tab_width, 4)\n\n" <>
            "# BEGIN minga onboarding (managed by :setup)  \t\n" <>
            "set :editing_model, :vim\n" <>
            "set :theme, :catppuccin_frappe\n" <>
            "# END minga onboarding#{suffix}\n"

        choices = %{editing_model: :cua, theme: :astrodark, font_size: 16}
        merged = OnboardingWriter.merge_existing(existing, choices)

        assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, merged)
        assert [_single_end] = Regex.scan(~r/# END minga onboarding/, merged)
        refute merged =~ "set :editing_model, :vim"
        refute merged =~ "set :theme, :catppuccin_frappe"
        assert_config_options(merged, Map.put(choices, :tab_width, 4))
      end
    end

    test "preserves annotated legacy closers (parenthesized or colon-suffixed) and rejects pairs that span another opener" do
      start_supervised!({Events, name: @option_events})

      for closer_suffix <- [" (do not edit)", ": do not edit"] do
        annotated = """
        # BEGIN minga onboarding (managed by :setup)
        set :theme, :catppuccin_frappe
        # END minga onboarding#{closer_suffix}

        Minga.Config.set(:tab_width, 4)
        """

        first =
          OnboardingWriter.merge_existing(annotated, %{editing_model: :cua, theme: :astrodark})

        assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, first)

        assert [_single_end] =
                 Regex.scan(~r/# END minga onboarding#{Regex.escape(closer_suffix)}/, first)

        assert first =~ "Minga.Config.set(:tab_width, 4)"

        choices = %{editing_model: :vim, theme: :catppuccin_latte, font_size: 15}
        second = OnboardingWriter.merge_existing(first, choices)

        assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, second)

        assert [_single_end] =
                 Regex.scan(~r/# END minga onboarding#{Regex.escape(closer_suffix)}/, second)

        assert second =~ "Minga.Config.set(:tab_width, 4)"
        refute second =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
        assert_config_options(second, Map.put(choices, :tab_width, 4))
      end

      unclosed_then_closed = """
      # BEGIN minga onboarding (managed by :setup)
      # incomplete block without closer
      Minga.Config.set(:tab_width, 6)

      # BEGIN minga onboarding (managed by :setup)
      set :theme, :old
      # END minga onboarding
      """

      replaced =
        OnboardingWriter.merge_existing(unclosed_then_closed, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert replaced =~ "Minga.Config.set(:tab_width, 6)"
      assert replaced =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      refute replaced =~ "set :theme, :old"
      assert {:ok, _ast} = Code.string_to_quoted(replaced)
    end

    test "ignores # END minga onboarding_custom and never overwrites heredocs when source has a syntax error" do
      for prefix <- ["", "broken = (\n"] do
        only_custom_closer =
          prefix <>
            "# BEGIN minga onboarding (managed by :setup)\nset :theme, :old\n# END minga onboarding_custom\n"

        appended =
          OnboardingWriter.merge_existing(only_custom_closer, %{
            editing_model: :cua,
            theme: :astrodark
          })

        assert appended =~ "# END minga onboarding_custom"
        assert appended =~ "set :theme, :old"
        assert [_, _] = Regex.scan(~r/# BEGIN minga onboarding/, appended)
      end

      unparseable_with_heredoc = """
      doc = \"\"\"
      # BEGIN minga onboarding (managed by :setup)  
      keep this heredoc line intact
      \"\"\"

      broken = (

      # BEGIN minga onboarding (managed by :setup)
      set :theme, :old
      # END minga onboarding
      """

      merged =
        OnboardingWriter.merge_existing(unparseable_with_heredoc, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert merged =~ "keep this heredoc line intact"
      assert merged =~ "broken = ("
    end

    test "ignores marker comments inside multiline string interpolation and nested blocks" do
      existing = """
      preview = \"\"\"
      example: \#{
      # BEGIN minga onboarding (managed by :setup)
      :keep_interpolation
      # END minga onboarding
      }
      \"\"\"

      if false do
      # BEGIN minga onboarding (managed by :setup)
      set :theme, :nested_ignored
      # END minga onboarding
      end

      # BEGIN minga onboarding (managed by :setup)
      set :theme, :catppuccin_frappe
      # END minga onboarding
      """

      merged =
        OnboardingWriter.merge_existing(existing, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert merged =~ ":keep_interpolation"
      assert merged =~ "set :theme, :nested_ignored"
      refute merged =~ "set :theme, :catppuccin_frappe"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert {:ok, _ast} = Code.string_to_quoted(merged)
    end

    test "ignores marker comments inside parenthesized literals and bare-literal operator expressions" do
      for nested_literal <- [
            "(\n# BEGIN minga onboarding\n1\n# END minga onboarding\n)\n",
            "1\n# BEGIN minga onboarding\n# END minga onboarding\n|> Kernel.+(2)\n",
            "\"a\"\n# BEGIN minga onboarding\n# END minga onboarding\n<> \"b\"\n",
            "true\n# BEGIN minga onboarding\n# END minga onboarding\nand false\n"
          ] do
        existing =
          nested_literal <>
            "\n# BEGIN minga onboarding (managed by :setup)\nset :theme, :old_theme\n# END minga onboarding\n"

        merged =
          OnboardingWriter.merge_existing(existing, %{
            editing_model: :cua,
            theme: :astrodark
          })

        assert String.starts_with?(merged, nested_literal)
        refute merged =~ "set :theme, :old_theme"
        assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
        assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
        assert {:ok, _ast} = Code.string_to_quoted(merged)
      end
    end

    test "ignores marker comments inside parenthesized dotted-call receivers" do
      for receiver_expr <- [
            "(\n# BEGIN minga onboarding\n%{width: 6}\n# END minga onboarding\n).width\n",
            "(\n# BEGIN minga onboarding\nfn -> 6 end\n# END minga onboarding\n).()\n"
          ] do
        existing =
          "tab_width = " <>
            receiver_expr <>
            "Elixir.Minga.Config.set(:tab_width, tab_width)\n\n" <>
            "# BEGIN minga onboarding (managed by :setup)\nset :theme, :old_theme\n# END minga onboarding\n"

        merged =
          OnboardingWriter.merge_existing(existing, %{
            editing_model: :cua,
            theme: :astrodark
          })

        assert merged =~ receiver_expr
        assert merged =~ "Elixir.Minga.Config.set(:tab_width, tab_width)"
        refute merged =~ "set :theme, :old_theme"
        assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
        assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
        assert {:ok, _ast} = Code.string_to_quoted(merged)
      end
    end

    test "ignores marker comments inside a single parenthesized unary expression" do
      start_supervised!({Events, name: @option_events})

      for {operator, operand} <- [
            {"not", "(Minga.Config.set(:tab_width, 6) != :ok)"},
            {"!", "Minga.Config.set(:tab_width, 6)"}
          ],
          ending <- ["", "\n"] do
        expr =
          "(\n# BEGIN minga onboarding\n#{operator}\n#{operand}\n# END minga onboarding\n)" <>
            ending

        choices = %{editing_model: :cua, theme: :astrodark, font_size: 15}
        merged = OnboardingWriter.merge_existing(expr, choices)
        assert String.starts_with?(merged, expr)
        assert_config_options(merged, Map.put(choices, :tab_width, 6))
      end
    end

    test "ignores markers separated by indented standalone and UTF-8 comments inside parenthesized unary expressions" do
      start_supervised!({Events, name: @option_events})
      choices = %{editing_model: :cua, theme: :astrodark, font_size: 17}

      for {operator, operand} <- [
            {"not", "(Minga.Config.set(:tab_width, 6) != :ok)"},
            {"!", "Minga.Config.set(:tab_width, 6)"}
          ] do
        unmanaged = """
        (
        # BEGIN minga onboarding
          # café indented comment before inner expression
        #{operator}
        #{operand} # café inline comment
          # indented comment before closer
        # END minga onboarding
        )
        """

        existing =
          unmanaged <>
            "\n# BEGIN minga onboarding (managed by :setup)\n" <>
            "set :editing_model, :vim\nset :theme, :old_theme\n# END minga onboarding\n"

        merged = OnboardingWriter.merge_existing(existing, choices)

        assert String.starts_with?(merged, unmanaged)
        refute merged =~ "set :editing_model, :vim"
        refute merged =~ "set :theme, :old_theme"
        assert_config_options(merged, Map.put(choices, :tab_width, 6))
      end
    end

    test "ignores markers separated by continuation-backslash lines inside parenthesized unary expressions" do
      existing =
        "(\n# BEGIN minga onboarding\n\\\nnot\n(Minga.Config.set(:tab_width, 6) != :ok)\n# END minga onboarding\n\\\n)"

      merged =
        OnboardingWriter.merge_existing(existing, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert merged =~ "Minga.Config.set(:tab_width, 6)"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert {:ok, _ast} = Code.string_to_quoted(merged)
    end

    test "replaces a real managed block immediately after a line ending with a continuation backslash" do
      existing =
        "Minga.Config.set(:tab_width, 6) \\\n" <>
          "# BEGIN minga onboarding (managed by :setup)\n" <>
          "set :theme, :catppuccin_frappe\n" <>
          "# END minga onboarding\n"

      merged =
        OnboardingWriter.merge_existing(existing, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, merged)
      assert [_single_end] = Regex.scan(~r/# END minga onboarding/, merged)
      assert merged =~ "Minga.Config.set(:tab_width, 6) \\"
      refute merged =~ "set :theme, :catppuccin_frappe"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert {:ok, _ast} = Code.string_to_quoted(merged)
    end
  end

  describe "snapshot/1, write/2, and restore/2" do
    test "minimal mode creates config.exs only when missing" do
      path = tmp_path("config.exs")
      refute File.exists?(path)

      assert :ok = OnboardingWriter.write(%{}, path: path, mode: :minimal)
      assert File.read!(path) == "use Minga.Config\n"

      File.write!(path, "use Minga.Config\nset :theme, :astrodark\n")
      assert :ok = OnboardingWriter.write(%{}, path: path, mode: :minimal)
      assert File.read!(path) =~ ":astrodark"
    end

    test "restores pre-existing bytes on rollback" do
      path = tmp_path("existing/config.exs")
      File.mkdir_p!(Path.dirname(path))
      File.chmod!(Path.dirname(path), 0o755)
      original = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(path, original)

      assert {:ok, snap} = OnboardingWriter.snapshot(path)
      assert :ok = OnboardingWriter.write(%{theme: :astrodark}, path: path, mode: :managed)
      assert File.read!(path) =~ ":astrodark"

      assert :ok = OnboardingWriter.restore(path, snap)
      assert File.read!(path) == original
    end

    test "leaves newly created file in place and reports incomplete rollback with target path" do
      path = tmp_path("new/config.exs")

      assert {:ok, :missing} = OnboardingWriter.snapshot(path)
      assert :ok = OnboardingWriter.write(%{theme: :astrodark}, path: path, mode: :managed)
      assert File.exists?(path)
      {:ok, %{target_path: resolved_path}} = Minga.Config.Writer.resolve_target_location(path)

      assert {:error, {:incomplete_rollback, ^resolved_path}} =
               OnboardingWriter.restore(path, :missing)

      assert File.exists?(path)
      assert File.read!(path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
    end

    test "preserves relative, chained, and dangling symlinks and restrictive permissions on write and restore" do
      root = tmp_dir("onboarding-symlinks")
      dotfiles = Path.join(root, "dotfiles")
      config_dir = Path.join(root, "config")
      File.mkdir_p!(dotfiles)
      File.mkdir_p!(config_dir)
      File.chmod!(dotfiles, 0o755)
      File.chmod!(config_dir, 0o755)

      # Relative symlink to 0o600 target
      rel_target = Path.join(dotfiles, "config.exs")
      rel_link = Path.join(config_dir, "config.exs")
      original = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(rel_target, original)
      File.chmod!(rel_target, 0o600)
      File.ln_s!("../dotfiles/config.exs", rel_link)
      rel_link_lstat = File.lstat!(rel_link)

      assert {:ok, snap} = OnboardingWriter.snapshot(rel_link)
      assert :ok = OnboardingWriter.write(%{theme: :astrodark}, path: rel_link, mode: :managed)

      assert File.lstat!(rel_link).type == :symlink
      assert File.lstat!(rel_link).inode == rel_link_lstat.inode
      assert File.read_link!(rel_link) == "../dotfiles/config.exs"
      assert band(File.stat!(rel_target).mode, 0o7777) == 0o600
      assert File.read!(rel_target) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      assert :ok = OnboardingWriter.restore(rel_link, snap)
      assert File.lstat!(rel_link).type == :symlink
      assert band(File.stat!(rel_target).mode, 0o7777) == 0o600
      assert File.read!(rel_target) == original

      # Chained symlink with 0o640 target
      chain_target = Path.join(dotfiles, "chain_target.exs")
      chain_mid = Path.join(dotfiles, "chain_mid.exs")
      chain_link = Path.join(config_dir, "chain_config.exs")
      File.write!(chain_target, "use Minga.Config\n")
      File.chmod!(chain_target, 0o640)
      File.ln_s!(chain_target, chain_mid)
      File.ln_s!(chain_mid, chain_link)

      assert :ok = OnboardingWriter.write(%{theme: :astrodark}, path: chain_link, mode: :managed)
      assert File.lstat!(chain_link).type == :symlink
      assert File.lstat!(chain_mid).type == :symlink
      assert band(File.stat!(chain_target).mode, 0o7777) == 0o640
      assert File.read!(chain_target) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      # Dangling symlink: creates target while keeping link; rollback leaves it in place.
      dangling_target = Path.join(dotfiles, "dangling_target.exs")
      dangling_link = Path.join(config_dir, "dangling_config.exs")
      File.ln_s!(dangling_target, dangling_link)

      {:ok, %{target_path: resolved_dangling}} =
        Minga.Config.Writer.resolve_target_location(dangling_link)

      assert {:ok, {:missing_target, ^resolved_dangling} = dangling_snap} =
               OnboardingWriter.snapshot(dangling_link)

      assert :ok =
               OnboardingWriter.write(%{theme: :astrodark}, path: dangling_link, mode: :managed)

      assert File.lstat!(dangling_link).type == :symlink
      assert File.exists?(dangling_target)
      assert File.read!(dangling_link) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      assert {:error, {:incomplete_rollback, ^resolved_dangling}} =
               OnboardingWriter.restore(dangling_link, dangling_snap)

      assert File.lstat!(dangling_link).type == :symlink
      assert File.exists?(dangling_target)
    end

    test "declines unsupported targets before making changes" do
      root = tmp_dir("onboarding-unsupported")

      # Read-only 0o400 file
      ro_path = Path.join(root, "ro_config.exs")
      File.write!(ro_path, "use Minga.Config\n")
      File.chmod!(ro_path, 0o400)
      assert {:error, :eacces} = OnboardingWriter.snapshot(ro_path)
      assert {:error, :eacces} = OnboardingWriter.write(%{theme: :astrodark}, path: ro_path)
      assert band(File.stat!(ro_path).mode, 0o7777) == 0o400
      assert File.read!(ro_path) == "use Minga.Config\n"

      # Hard-linked file
      hard_a = Path.join(root, "hard_a.exs")
      hard_b = Path.join(root, "hard_b.exs")
      File.write!(hard_a, "use Minga.Config\n")
      File.ln!(hard_a, hard_b)
      inode = File.stat!(hard_a).inode

      assert {:error, :hard_link_unsupported} = OnboardingWriter.snapshot(hard_b)

      assert {:error, :hard_link_unsupported} =
               OnboardingWriter.write(%{theme: :astrodark}, path: hard_b)

      assert File.stat!(hard_a).inode == inode
      assert File.stat!(hard_b).inode == inode
      assert File.stat!(hard_b).links == 2
      assert File.read!(hard_b) == "use Minga.Config\n"

      # Symlink loop
      loop_a = Path.join(root, "loop_a.exs")
      loop_b = Path.join(root, "loop_b.exs")
      File.ln_s!(loop_b, loop_a)
      File.ln_s!(loop_a, loop_b)
      assert {:error, :eloop} = OnboardingWriter.snapshot(loop_a)
      assert {:error, :eloop} = OnboardingWriter.write(%{theme: :astrodark}, path: loop_a)

      # Directory
      dir_path = Path.join(root, "config_dir.exs")
      File.mkdir_p!(dir_path)
      assert {:error, :eisdir} = OnboardingWriter.snapshot(dir_path)
      assert {:error, :eisdir} = OnboardingWriter.write(%{theme: :astrodark}, path: dir_path)
    end

    test "write/2 refuses when target changes between snapshot/1 and write/2" do
      root = tmp_dir("onboarding-write-swap")
      path = Path.join(root, "config.exs")
      other = Path.join(root, "other.exs")
      File.write!(path, "use Minga.Config\n")
      File.write!(other, "use Minga.Config\n")

      assert {:ok, snap} = OnboardingWriter.snapshot(path)

      # Replace regular file with a symlink to another file before write/2.
      File.rm!(path)
      File.ln_s!(other, path)

      assert {:error, :write_target_changed} =
               OnboardingWriter.write(%{theme: :astrodark}, path: path, expected_snapshot: snap)

      assert File.read!(other) == "use Minga.Config\n"

      # Replacing a :missing snapshot path before write/2 is also refused.
      missing_path = Path.join(root, "was_missing.exs")
      assert {:ok, :missing} = OnboardingWriter.snapshot(missing_path)
      File.write!(missing_path, "user created\n")

      assert {:error, :write_target_changed} =
               OnboardingWriter.write(%{theme: :astrodark},
                 path: missing_path,
                 expected_snapshot: :missing
               )

      assert File.read!(missing_path) == "user created\n"
    end

    test "write_with_receipt/2 refuses an in-place edit (same inode, newer bytes) after snapshot" do
      root = tmp_dir("onboarding-inplace-edit")
      path = Path.join(root, "config.exs")
      initial = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(path, initial)
      inode = File.stat!(path).inode

      assert {:ok, snap} = OnboardingWriter.snapshot(path)

      # Same-inode in-place overwrite between snapshot and write_with_receipt.
      external_edit =
        "use Minga.Config\n# external in-place edit\nset :theme, :catppuccin_frappe\n"

      File.write!(path, external_edit)
      assert File.stat!(path).inode == inode

      assert {:error, :write_target_changed} =
               OnboardingWriter.write_with_receipt(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: snap
               )

      assert File.read!(path) == external_edit

      # Same-inode, identical-length in-place overwrite during native prepare check is also refused.
      path2 = Path.join(root, "config2.exs")
      orig2 = "use Minga.Config\nset :theme, :catppuccin_aaaaa\n"
      same_len_edit = "use Minga.Config\nset :theme, :catppuccin_bbbbb\n"
      assert byte_size(orig2) == byte_size(same_len_edit)
      File.write!(path2, orig2)
      inode2 = File.stat!(path2).inode

      assert {:ok, snap2} = OnboardingWriter.snapshot(path2)

      assert {:error, :write_target_changed} =
               OnboardingWriter.write_with_receipt(%{theme: :astrodark},
                 path: path2,
                 mode: :managed,
                 expected_snapshot: snap2,
                 before_commit: fn ->
                   File.write!(path2, same_len_edit)
                   assert File.stat!(path2).inode == inode2
                 end
               )

      assert File.read!(path2) == same_len_edit
    end

    test "restore/2 refuses without clobbering when target is swapped to symlink, hard link, or read-only file" do
      root = tmp_dir("onboarding-restore-swap")

      # Swapped to symlink between snapshot and restore
      sym_swap = Path.join(root, "sym_swap.exs")
      sym_target = Path.join(root, "sym_target.exs")
      File.write!(sym_swap, "original\n")
      File.write!(sym_target, "do not clobber\n")
      assert {:ok, sym_snap} = OnboardingWriter.snapshot(sym_swap)
      File.rm!(sym_swap)
      File.ln_s!(sym_target, sym_swap)
      assert {:error, :write_target_changed} = OnboardingWriter.restore(sym_swap, sym_snap)
      assert File.read!(sym_target) == "do not clobber\n"

      # Swapped to hard link between snapshot and restore
      hard_swap = Path.join(root, "hard_swap.exs")
      hard_other = Path.join(root, "hard_other.exs")
      File.write!(hard_swap, "original\n")
      assert {:ok, hard_snap} = OnboardingWriter.snapshot(hard_swap)
      File.ln!(hard_swap, hard_other)
      assert {:error, :hard_link_unsupported} = OnboardingWriter.restore(hard_swap, hard_snap)
      assert File.stat!(hard_other).links == 2

      # Changed to read-only 0o400 between snapshot and restore
      ro_swap = Path.join(root, "ro_swap.exs")
      File.write!(ro_swap, "original\n")
      assert {:ok, ro_snap} = OnboardingWriter.snapshot(ro_swap)
      File.write!(ro_swap, "modified\n")
      File.chmod!(ro_swap, 0o400)
      on_exit(fn -> File.chmod(ro_swap, 0o644) end)
      assert {:error, :eacces} = OnboardingWriter.restore(ro_swap, ro_snap)
      assert File.read!(ro_swap) == "modified\n"

      # :missing snapshot swapped to a symlink must not delete the symlink
      missing_swap = Path.join(root, "missing_swap.exs")
      missing_target = Path.join(root, "missing_target.exs")
      File.write!(missing_target, "keep me\n")
      assert {:ok, :missing} = OnboardingWriter.snapshot(missing_swap)
      File.ln_s!(missing_target, missing_swap)
      assert {:error, :write_target_changed} = OnboardingWriter.restore(missing_swap, :missing)
      assert File.lstat!(missing_swap).type == :symlink
      assert File.read!(missing_target) == "keep me\n"
    end

    test "restore/3 for :missing and {:missing_target, _} refuses conflicts and leaves unreplaced created files in place" do
      root = tmp_dir("onboarding-missing-concurrent-replace")

      # Unreplaced regular file created during Setup is left in place with {:incomplete_rollback, target_path}.
      path = Path.join(root, "config.exs")
      {:ok, %{target_path: resolved_path}} = Minga.Config.Writer.resolve_target_location(path)
      assert {:ok, :missing} = OnboardingWriter.snapshot(path)

      assert {:ok, receipt} =
               OnboardingWriter.write_with_receipt(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: :missing
               )

      assert {:error, {:incomplete_rollback, ^resolved_path}} =
               OnboardingWriter.restore(path, :missing, expected_receipt: receipt)

      assert File.read!(path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      # Externally replaced file returns :rollback_conflict and preserves newer content.
      newer = "use Minga.Config\n# concurrent external save\nset :theme, :nord\n"
      {:ok, info} = Minga.Config.Writer.inspect_target(path)
      :ok = Minga.Config.Writer.write_target_preserving(info, newer)

      assert {:error, :rollback_conflict} =
               OnboardingWriter.restore(path, :missing, expected_receipt: receipt)

      assert File.read!(path) == newer

      # Dangling symlink target created during Setup is left in place when unreplaced and preserves newer replacements.
      target = Path.join(root, "real_config.exs")
      link = Path.join(root, "link_config.exs")
      File.ln_s!(target, link)
      {:ok, %{target_path: resolved_target}} = Minga.Config.Writer.resolve_target_location(link)

      assert {:ok, {:missing_target, ^resolved_target} = link_snap} =
               OnboardingWriter.snapshot(link)

      assert {:ok, link_receipt} =
               OnboardingWriter.write_with_receipt(%{theme: :astrodark},
                 path: link,
                 mode: :managed,
                 expected_snapshot: link_snap
               )

      assert {:error, {:incomplete_rollback, ^resolved_target}} =
               OnboardingWriter.restore(link, link_snap, expected_receipt: link_receipt)

      assert File.read!(resolved_target) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      newer_link = "use Minga.Config\n# concurrent symlink save\nset :theme, :doom_one\n"
      {:ok, link_info} = Minga.Config.Writer.inspect_target(resolved_target)
      :ok = Minga.Config.Writer.write_target_preserving(link_info, newer_link)

      assert {:error, :rollback_conflict} =
               OnboardingWriter.restore(link, link_snap, expected_receipt: link_receipt)

      assert File.read!(resolved_target) == newer_link
    end

    test "restore/3 with expected_receipt preserves a newer external edit on conflict" do
      root = tmp_dir("onboarding-newer-edit")
      path = Path.join(root, "config.exs")
      File.write!(path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      assert {:ok, snap} = OnboardingWriter.snapshot(path)

      assert {:ok, receipt} =
               OnboardingWriter.write_with_receipt(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: snap
               )

      # External edit overwrites config.exs while Finish is awaiting settings clear.
      newer = "use Minga.Config\n# newer manual edit\nset :theme, :catppuccin_frappe\n"
      File.write!(path, newer)

      assert {:error, :rollback_conflict} =
               OnboardingWriter.restore(path, snap, expected_receipt: receipt)

      assert File.read!(path) == newer

      # Same-second chmod refuses write_with_outcome/2 against snapshot and restore/3 against receipt.
      chmod_path = Path.join(root, "chmod_config.exs")
      File.write!(chmod_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.chmod!(chmod_path, 0o600)
      assert {:ok, chmod_snap} = OnboardingWriter.snapshot(chmod_path)

      File.chmod!(chmod_path, 0o640)

      assert {:error, :write_target_changed} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: chmod_path,
                 mode: :managed,
                 expected_snapshot: chmod_snap
               )

      File.chmod!(chmod_path, 0o600)
      assert {:ok, chmod_snap2} = OnboardingWriter.snapshot(chmod_path)

      assert {:ok, chmod_receipt} =
               OnboardingWriter.write_with_receipt(%{theme: :astrodark},
                 path: chmod_path,
                 mode: :managed,
                 expected_snapshot: chmod_snap2
               )

      assert :ok = OnboardingWriter.verify_written_receipt(chmod_path, chmod_receipt)

      File.chmod!(chmod_path, 0o640)

      assert {:error, :write_target_changed} =
               OnboardingWriter.verify_written_receipt(chmod_path, chmod_receipt)

      assert {:error, :rollback_conflict} =
               OnboardingWriter.restore(chmod_path, chmod_snap2, expected_receipt: chmod_receipt)

      assert band(File.stat!(chmod_path).mode, 0o7777) == 0o640
    end

    test "write/2 declines symlink with unresolved parent traversal before replacing unrelated file" do
      root = tmp_dir("onboarding-unresolved-link")
      unrelated = Path.join(root, "unrelated.exs")
      link = Path.join(root, "config.exs")

      File.write!(unrelated, "use Minga.Config\nbind :normal, \"SPC x\", :keep\n")
      File.ln_s!("missing_dir/../unrelated.exs", link)

      assert {:error, :enoent} = OnboardingWriter.snapshot(link)
      assert {:error, :enoent} = OnboardingWriter.write(%{theme: :astrodark}, path: link)
      assert File.read!(unrelated) == "use Minga.Config\nbind :normal, \"SPC x\", :keep\n"
    end

    test "creates missing parent directories with mode 0o755 and leaves no directory on :unsafe_staging" do
      root = tmp_dir("onboarding-missing-dirs")
      nested_dir = Path.join(root, "new_nested/sub")
      nested_config = Path.join(nested_dir, "config.exs")

      assert :ok =
               OnboardingWriter.write(%{theme: :astrodark}, path: nested_config, mode: :managed)

      assert File.read!(nested_config) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert band(File.stat!(Path.join(root, "new_nested")).mode, 0o777) == 0o755
      assert band(File.stat!(nested_dir).mode, 0o777) == 0o755

      # Group-writable parent (0o775) is declined with :unsafe_staging and creates no child directory.
      shared_dir = Path.join(root, "shared_0775")
      File.mkdir_p!(shared_dir)
      File.chmod!(shared_dir, 0o775)
      child_dir = Path.join(shared_dir, "would_be_created")
      shared_config = Path.join(child_dir, "config.exs")

      assert {:error, :unsafe_staging} =
               OnboardingWriter.write(%{theme: :astrodark}, path: shared_config, mode: :managed)

      refute File.exists?(child_dir)
    end

    test "write_with_outcome/2 retains intended revision on post-write stamp failure and unconfirmed outcomes, and verify_written_config/4 reconciles safely" do
      root = tmp_dir("onboarding-write-outcome")
      path = Path.join(root, "config.exs")
      original = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(path, original)
      assert {:ok, snap} = OnboardingWriter.snapshot(path)

      # Case 1: write_target_preserving commits, then post-write stamp lookup fails.
      assert {:error, {:post_commit_stamp_error, :eacces, intended}} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: snap,
                 stamp_fn: fn _target -> {:error, :eacces} end
               )

      assert intended.bytes =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      assert {:committed, recovered_receipt} =
               OnboardingWriter.verify_written_config(path, snap, intended, :committed)

      assert recovered_receipt.content_hash == intended.content_hash

      # Restore works with the recovered receipt when disk still matches intended bytes.
      assert :ok = OnboardingWriter.restore(path, snap, expected_receipt: recovered_receipt)
      assert File.read!(path) == original

      # Case 2: helper exits unconfirmed before modifying disk vs after replacing with concurrent edit.
      assert {:ok, snap2} = OnboardingWriter.snapshot(path)

      assert {:error, {:write_outcome_unconfirmed, intended2}} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: snap2,
                 write_fn: fn _target_info, _bytes, _stat, _opts ->
                   {:error, :write_outcome_unconfirmed}
                 end
               )

      assert :not_committed ==
               OnboardingWriter.verify_written_config(path, snap2, intended2, :helper_terminated)

      assert :ambiguous ==
               OnboardingWriter.verify_written_config(path, snap2, intended2, :worker_lost)

      # Replacement followed by an unrelated concurrent edit returns :ambiguous and preserves it.
      concurrent = "use Minga.Config\nset :tab_width, 4\n"
      File.write!(path, concurrent)

      assert :ambiguous ==
               OnboardingWriter.verify_written_config(path, snap2, intended2, :helper_terminated)

      assert File.read!(path) == concurrent

      # Mode mismatch (0o600 -> 0o644) on intended bytes returns :ambiguous.
      mode_path = Path.join(root, "mode_config.exs")
      File.write!(mode_path, original)
      File.chmod!(mode_path, 0o600)
      assert {:ok, mode_info} = Minga.Config.Writer.inspect_target(mode_path)
      assert {:ok, mode_snap} = OnboardingWriter.snapshot(mode_path)

      assert {:error, {:write_outcome_unconfirmed, mode_intended}} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: mode_path,
                 mode: :managed,
                 expected_snapshot: mode_snap,
                 write_fn: fn _target_info, _bytes, _stat, _opts ->
                   {:error, :write_outcome_unconfirmed}
                 end
               )

      assert :ok =
               Minga.Config.Writer.write_target_preserving(
                 mode_info,
                 mode_intended.bytes
               )

      File.chmod!(mode_path, 0o644)

      assert :ambiguous ==
               OnboardingWriter.verify_written_config(
                 mode_path,
                 mode_snap,
                 mode_intended,
                 :committed
               )

      # New file created from :missing snapshot must have 0o600 mode, not 0o644.
      missing_path = Path.join(root, "new_config.exs")
      assert {:ok, :missing} = OnboardingWriter.snapshot(missing_path)

      assert {:error, {:write_outcome_unconfirmed, missing_intended}} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: missing_path,
                 mode: :managed,
                 expected_snapshot: :missing,
                 write_fn: fn _target_info, _bytes, _stat, _opts ->
                   {:error, :write_outcome_unconfirmed}
                 end
               )

      File.write!(missing_path, missing_intended.bytes)
      File.chmod!(missing_path, 0o644)

      assert :ambiguous ==
               OnboardingWriter.verify_written_config(
                 missing_path,
                 :missing,
                 missing_intended,
                 :committed
               )
    end

    test "verify_restored_config/4 verifies target, symlink, bytes, and mode after unconfirmed rollback" do
      root = tmp_dir("onboarding-verify-restore")
      target = Path.join(root, "dotfiles_config.exs")
      link = Path.join(root, "config.exs")
      original = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(target, original)
      File.chmod!(target, 0o600)
      File.ln_s!(target, link)

      assert {:ok, snap} = OnboardingWriter.snapshot(link)

      assert {:ok, receipt} =
               OnboardingWriter.write_with_receipt(%{theme: :astrodark},
                 path: link,
                 mode: :managed,
                 expected_snapshot: snap
               )

      # Still holding receipt bytes -> :not_restored when helper stopped, :ambiguous when worker lost.
      assert :not_restored ==
               OnboardingWriter.verify_restored_config(link, snap, receipt, :helper_terminated)

      assert :ambiguous ==
               OnboardingWriter.verify_restored_config(link, snap, receipt, :worker_lost)

      # Restored bytes with wrong mode (0o644 != 0o600) -> :ambiguous.
      File.write!(target, original)
      File.chmod!(target, 0o644)

      assert :ambiguous ==
               OnboardingWriter.verify_restored_config(link, snap, receipt, :helper_terminated)

      # Matching mode 0o600 + restored bytes + symlink target -> :restored.
      File.chmod!(target, 0o600)
      File.write!(target, File.read!(target))
      # Ensure inode differs from receipt (atomic rename behavior): replace target atomically.
      {:ok, target_info} = Minga.Config.Writer.inspect_target(link)
      assert :ok = Minga.Config.Writer.write_target_preserving(target_info, original)

      assert :restored ==
               OnboardingWriter.verify_restored_config(link, snap, receipt, :helper_terminated)

      assert :restored ==
               OnboardingWriter.verify_restored_config(link, snap, receipt, :worker_lost)

      # Byte-identical forward receipt on disk with matching mode and target also verifies :restored.
      identical_bytes = OnboardingWriter.generate_fresh(%{theme: :catppuccin_latte})
      File.write!(target, identical_bytes)
      assert {:ok, snap_identical} = OnboardingWriter.snapshot(link)

      assert {:ok, receipt_identical} =
               OnboardingWriter.write_with_receipt(%{theme: :catppuccin_latte},
                 path: link,
                 mode: :managed,
                 expected_snapshot: snap_identical
               )

      assert :restored ==
               OnboardingWriter.verify_restored_config(
                 link,
                 snap_identical,
                 receipt_identical,
                 :helper_terminated
               )

      assert :ambiguous ==
               OnboardingWriter.verify_restored_config(
                 link,
                 snap_identical,
                 receipt_identical,
                 :worker_lost
               )

      # :missing snapshot: absent -> :restored; receipt present -> :not_restored; modified -> :ambiguous.
      absent_path = Path.join(root, "absent_config.exs")
      assert {:ok, :missing} = OnboardingWriter.snapshot(absent_path)

      assert :restored ==
               OnboardingWriter.verify_restored_config(absent_path, :missing, nil, :noproc)

      assert {:ok, absent_receipt} =
               OnboardingWriter.write_with_receipt(%{theme: :catppuccin_latte},
                 path: absent_path,
                 mode: :managed,
                 expected_snapshot: :missing
               )

      assert :not_restored ==
               OnboardingWriter.verify_restored_config(
                 absent_path,
                 :missing,
                 absent_receipt,
                 :helper_terminated
               )

      File.write!(absent_path, "use Minga.Config\nset :tab_width, 4\n")

      assert :ambiguous ==
               OnboardingWriter.verify_restored_config(
                 absent_path,
                 :missing,
                 absent_receipt,
                 :helper_terminated
               )

      File.rm!(absent_path)

      assert {:ok, absent_receipt2} =
               OnboardingWriter.write_with_receipt(%{theme: :catppuccin_latte},
                 path: absent_path,
                 mode: :managed,
                 expected_snapshot: :missing
               )

      File.chmod!(absent_path, 0o644)

      assert :ambiguous ==
               OnboardingWriter.verify_restored_config(
                 absent_path,
                 :missing,
                 absent_receipt2,
                 :helper_terminated
               )

      File.rm!(absent_path)

      assert :restored ==
               OnboardingWriter.verify_restored_config(
                 absent_path,
                 :missing,
                 absent_receipt,
                 :noproc
               )

      # {:missing_target, target} symlink: absent target -> :restored; receipt present -> :not_restored.
      dangling_target = Path.join(root, "dangling_target.exs")
      dangling_link = Path.join(root, "dangling_config.exs")
      File.ln_s!(dangling_target, dangling_link)

      assert {:ok, {:missing_target, resolved_dangling_target} = dangling_snap} =
               OnboardingWriter.snapshot(dangling_link)

      assert Path.basename(resolved_dangling_target) == "dangling_target.exs"

      assert :restored ==
               OnboardingWriter.verify_restored_config(dangling_link, dangling_snap, nil, :noproc)

      assert {:ok, dangling_receipt} =
               OnboardingWriter.write_with_receipt(%{theme: :catppuccin_latte},
                 path: dangling_link,
                 mode: :managed,
                 expected_snapshot: dangling_snap
               )

      assert :not_restored ==
               OnboardingWriter.verify_restored_config(
                 dangling_link,
                 dangling_snap,
                 dangling_receipt,
                 :helper_terminated
               )

      File.rm!(resolved_dangling_target)

      assert :restored ==
               OnboardingWriter.verify_restored_config(
                 dangling_link,
                 dangling_snap,
                 dangling_receipt,
                 :noproc
               )
    end
  end

  describe "format_rollback_error/5" do
    test "includes failure details and recovery instructions for missing, symlinked, and regular snapshots" do
      msg_missing =
        OnboardingWriter.format_rollback_error(
          "/tmp/config.exs",
          :missing,
          :eacces,
          "/tmp/gui_settings.exs",
          :enospc
        )

      assert msg_missing =~ "no space left on device"
      assert msg_missing =~ "permission denied"
      assert msg_missing =~ "Recovery: remove /tmp/config.exs"

      msg_incomplete =
        OnboardingWriter.format_rollback_error(
          "/tmp/config.exs",
          :missing,
          {:incomplete_rollback, "/tmp/config.exs"},
          "/tmp/gui_settings.exs",
          :eacces
        )

      assert msg_incomplete =~ "incomplete rollback"
      assert msg_incomplete =~ "left in place"
      assert msg_incomplete =~ "Recovery: inspect /tmp/config.exs (left in place)"

      msg_incomplete_dangling =
        OnboardingWriter.format_rollback_error(
          "/tmp/config.exs",
          {:missing_target, "/tmp/dotfiles/config.exs"},
          {:incomplete_rollback, "/tmp/dotfiles/config.exs"},
          "/tmp/gui_settings.exs",
          :eacces
        )

      assert msg_incomplete_dangling =~ "incomplete rollback"
      assert msg_incomplete_dangling =~ "Recovery: inspect /tmp/dotfiles/config.exs"
      assert msg_incomplete_dangling =~ "linked from /tmp/config.exs"

      msg_conflict_missing =
        OnboardingWriter.format_rollback_error(
          "/tmp/config.exs",
          :missing,
          :rollback_conflict,
          "/tmp/gui_settings.exs",
          :eacces
        )

      assert msg_conflict_missing =~ "newer changes that were preserved"
      assert msg_conflict_missing =~ "Recovery: /tmp/config.exs contains newer changes"
      refute msg_conflict_missing =~ "remove"

      msg_conflict_dangling =
        OnboardingWriter.format_rollback_error(
          "/tmp/config.exs",
          {:missing_target, "/tmp/dotfiles/config.exs"},
          :rollback_conflict,
          "/tmp/gui_settings.exs",
          :eacces
        )

      assert msg_conflict_dangling =~ "/tmp/dotfiles/config.exs (linked from /tmp/config.exs)"
      assert msg_conflict_dangling =~ "newer changes that were preserved"
      refute msg_conflict_dangling =~ "remove"

      msg_ambig_stopped =
        OnboardingWriter.format_ambiguous_rollback_error(
          "/tmp/config.exs",
          :missing,
          :eacces,
          "/tmp/gui_settings.exs",
          :eacces
        )

      assert msg_ambig_stopped =~ "without verifying its contents"
      assert msg_ambig_stopped =~ "Recovery: inspect /tmp/config.exs"
      refute msg_ambig_stopped =~ "remove"

      msg_pair =
        OnboardingWriter.format_pair_mismatch_error(
          "/tmp/config.exs",
          "/tmp/gui_settings.exs",
          :write_target_changed
        )

      assert msg_pair =~ "Cleared /tmp/gui_settings.exs"
      assert msg_pair =~ "/tmp/config.exs changed before setup finished"
      assert msg_pair =~ "Recovery: inspect /tmp/config.exs"

      msg_symlink =
        OnboardingWriter.format_rollback_error(
          "/tmp/config.exs",
          {:existing,
           %{
             target_path: "/tmp/dotfiles/config.exs",
             symlink?: true,
             bytes: "",
             stat: %File.Stat{},
             identity: {0, 0, 1, :regular}
           }},
          :eacces,
          "/tmp/gui_settings.exs",
          :noproc
        )

      assert msg_symlink =~ "settings writer process is not running"
      assert msg_symlink =~ "/tmp/dotfiles/config.exs"
      assert msg_symlink =~ "linked from /tmp/config.exs"
      assert msg_symlink =~ "still holds your previous settings"
    end

    test "caps huge paths and reasons safely below the 65535-byte wire limit and preserves Recovery text" do
      huge_config = "/" <> String.duplicate("very_long_segment/", 4_000) <> "config.exs"
      huge_gui = "/" <> String.duplicate("another_long_dir/", 4_000) <> "gui_settings.exs"
      huge_reason = {:unexpected_failure, String.duplicate("x", 80_000)}

      err = OnboardingWriter.format_error(huge_config, huge_reason)
      assert byte_size(err) <= 4_096
      assert err =~ "config.exs"
      refute String.contains?(err, "detacnurt")
      assert String.valid?(err)

      rollback_err =
        OnboardingWriter.format_rollback_error(
          huge_config,
          :missing,
          huge_reason,
          huge_gui,
          huge_reason
        )

      assert byte_size(rollback_err) <= 4_096
      assert rollback_err =~ "Recovery:"
      assert rollback_err =~ "config.exs"
      assert rollback_err =~ "gui_settings.exs"
      refute String.contains?(rollback_err, "detacnurt")
      assert String.valid?(rollback_err)

      ambig_cfg =
        OnboardingWriter.format_ambiguous_config_error(huge_config, huge_gui, huge_reason)

      assert byte_size(ambig_cfg) <= 4_096
      assert ambig_cfg =~ "Recovery:"
      assert ambig_cfg =~ "config.exs"
      refute String.contains?(ambig_cfg, "detacnurt")

      ambig_settings =
        OnboardingWriter.format_ambiguous_settings_error(huge_config, huge_gui, huge_reason)

      assert byte_size(ambig_settings) <= 4_096
      assert ambig_settings =~ "Recovery:"
      assert ambig_settings =~ "gui_settings.exs"
      refute String.contains?(ambig_settings, "detacnurt")

      unconf_rb =
        OnboardingWriter.format_unconfirmed_rollback_error(
          huge_config,
          :missing,
          huge_gui,
          huge_reason
        )

      assert byte_size(unconf_rb) <= 4_096
      assert unconf_rb =~ "rollback status of"
      assert unconf_rb =~ "could not be confirmed"
      assert unconf_rb =~ "Recovery:"
      refute unconf_rb =~ "failed ("
      refute String.contains?(unconf_rb, "detacnurt")

      onb =
        MingaEditor.State.Onboarding.new(
          config_path: "/tmp/config.exs",
          gui_settings_path: "/tmp/gui_settings.exs",
          rollback_snapshot: %{
            editing_model: :vim,
            theme: :catppuccin_frappe,
            font_family: "Menlo",
            font_size: 13,
            font_ligatures: true,
            font_size_override: nil
          }
        )
        |> MingaEditor.State.Onboarding.set_save_error(rollback_err)

      model = MingaEditor.RenderModel.UI.OnboardingBuilder.build_model(onb, nil, :macos)
      assert is_binary(Minga.Frontend.Adapter.GUI.OnboardingEncoder.encode_command(model))
    end
  end

  describe "write/2 syntax and encoding guards" do
    test "returns an error and leaves existing bytes untouched when config.exs is invalid UTF-8" do
      path = tmp_path("invalid-utf8/config.exs")
      File.mkdir_p!(Path.dirname(path))
      File.chmod!(Path.dirname(path), 0o755)
      original = <<0x23, 0x20, 0xFF, 0xFE, 0x0A>>
      File.write!(path, original)

      assert {:error, :invalid_utf8} =
               OnboardingWriter.write(%{theme: :astrodark}, path: path, mode: :managed)

      assert File.read!(path) == original
    end

    test "returns an error and leaves existing bytes untouched when config.exs has a syntax error" do
      path = tmp_path("invalid-syntax/config.exs")
      File.mkdir_p!(Path.dirname(path))
      File.chmod!(Path.dirname(path), 0o755)

      original = """
      doc = \"\"\"
      # BEGIN minga onboarding (managed by :setup)  
      keep this heredoc line intact
      \"\"\"

      broken = (

      # BEGIN minga onboarding (managed by :setup)
      set :theme, :old
      # END minga onboarding
      """

      File.write!(path, original)

      assert {:error, :invalid_syntax} =
               OnboardingWriter.write(%{theme: :astrodark}, path: path, mode: :managed)

      assert File.read!(path) == original
    end

    test "write_with_outcome/2 captures staged_identity and rejects external identical-bytes replacement" do
      root = tmp_dir("onboarding-staged-identity")
      path = Path.join(root, "config.exs")
      original = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(path, original)
      File.chmod!(path, 0o600)
      assert {:ok, snap} = OnboardingWriter.snapshot(path)

      # Case 1: write_with_outcome binds staged_identity; identical external copies fail receipt/restore.
      assert {:ok, receipt} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: snap
               )

      assert {_, _, _, :regular} = receipt.staged_identity
      assert :ok = OnboardingWriter.verify_written_receipt(path, receipt)

      {:ok, info} = Minga.Config.Writer.inspect_target(path)
      written_bytes = File.read!(path)
      assert :ok = Minga.Config.Writer.write_target_preserving(info, written_bytes)

      assert {:error, :write_target_changed} =
               OnboardingWriter.verify_written_receipt(path, receipt)

      assert {:error, :rollback_conflict} =
               OnboardingWriter.restore(path, snap, expected_receipt: receipt)

      # Case 2: Replacement between commit and stamp returns :write_target_changed; reconcile stays :ambiguous.
      File.write!(path, original)
      File.chmod!(path, 0o600)
      assert {:ok, snap2} = OnboardingWriter.snapshot(path)

      assert {:error, {:post_commit_stamp_error, :write_target_changed, intended2}} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: snap2,
                 stamp_fn: fn target ->
                   {:ok, t_info} = Minga.Config.Writer.inspect_target(target)
                   :ok = Minga.Config.Writer.write_target_preserving(t_info, File.read!(target))
                   Minga.Project.WriteTarget.file_stamp(target)
                 end
               )

      assert {_, _, _, :regular} = intended2.staged_identity

      assert :ambiguous ==
               OnboardingWriter.verify_written_config(path, snap2, intended2, :committed)

      # Case 3: External byte-identical write on :worker_lost without verified staged_identity stays :ambiguous.
      File.write!(path, original)
      File.chmod!(path, 0o600)
      assert {:ok, snap3} = OnboardingWriter.snapshot(path)

      assert {:error, {:write_outcome_unconfirmed, intended3}} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: path,
                 mode: :managed,
                 expected_snapshot: snap3,
                 write_fn: fn target_info, bytes, _stat, _opts ->
                   File.write!(target_info.target_path, bytes)
                   {:error, :write_outcome_unconfirmed}
                 end
               )

      assert intended3.staged_identity == nil

      assert :ambiguous ==
               OnboardingWriter.verify_written_config(path, snap3, intended3, :worker_lost)
    end

    test "verify_committed_config_target/2 recovers receipt for original target when config symlink moved" do
      root = tmp_dir("onboarding-retarget-intended")
      target_a = Path.join(root, "config_a.exs")
      target_b = Path.join(root, "config_b.exs")
      link = Path.join(root, "config.exs")
      original_a = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      stale_b = "use Minga.Config\nset :theme, :catppuccin_frappe\n"

      File.write!(target_a, original_a)
      File.write!(target_b, stale_b)
      File.chmod!(target_a, 0o600)
      File.chmod!(target_b, 0o600)
      File.ln_s!(target_a, link)

      assert {:ok, snap} = OnboardingWriter.snapshot(link)

      assert {:error, {:write_outcome_unconfirmed, intended}} =
               OnboardingWriter.write_with_outcome(%{theme: :astrodark},
                 path: link,
                 mode: :managed,
                 expected_snapshot: snap,
                 write_fn: fn target_info, bytes, stat, opts ->
                   :ok =
                     Minga.Config.Writer.write_target_preserving(target_info, bytes, stat, opts)

                   File.rm!(link)
                   File.ln_s!(target_b, link)
                   {:error, :write_outcome_unconfirmed}
                 end
               )

      assert {_, _, _, :regular} = intended.staged_identity

      assert :ambiguous ==
               OnboardingWriter.verify_written_config(link, snap, intended, :worker_lost)

      assert {:ok, recovered_receipt} =
               OnboardingWriter.verify_committed_config_target(snap, intended)

      assert recovered_receipt.target_path == intended.target_path
      assert recovered_receipt.staged_identity == intended.staged_identity

      {restore_target, restore_snap, restore_receipt} =
        OnboardingWriter.original_target_rollback_spec(snap, recovered_receipt)

      assert :ok =
               OnboardingWriter.restore(restore_target, restore_snap,
                 expected_receipt: restore_receipt
               )

      assert File.read!(target_a) == original_a
      assert File.read!(target_b) == stale_b
    end
  end

  describe "preview_lines/2" do
    test "marks active step lines with syntax tones and no twist gutter marks" do
      lines =
        OnboardingWriter.preview_lines(
          %{editing_model: :vim, theme: :catppuccin_frappe, font_size: 14},
          :appearance
        )

      assert [use_line, model_line, theme_line, size_line] = lines
      assert use_line.line_number == 1
      refute use_line.is_active_step?
      assert use_line.twist_kind == :none

      refute model_line.is_active_step?
      assert model_line.twist_kind == :none

      assert theme_line.is_active_step?
      assert theme_line.twist_kind == :none

      assert size_line.is_active_step?
      assert size_line.twist_kind == :none
      assert Enum.any?(size_line.tokens, &(&1.tone == :syntax_number and &1.text == "14"))
    end
  end

  defp tmp_dir(prefix) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "#{prefix}-#{suffix}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "managed-block preservation and Step 3 declarations (#6172)" do
    alias Minga.Config.OnboardingExtensions

    test "reopening and changing only font preserves untouched model_gateway, extensions, and unknown lines verbatim" do
      existing = """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:editing_model, :vim)
      Elixir.Minga.Config.set(:theme, :catppuccin_frappe)
      Elixir.Minga.Config.set(:font_size, 13)
      Elixir.Minga.Config.extension(:claude_bridge, git: "https://github.com/getminga/minga-claude-bridge")
      Elixir.Minga.Config.model_gateway(:work, base_url: "https://gw.example.com/v1")
      Elixir.Minga.Config.set(:mcp_server, :read_only)
      # END minga onboarding
      """

      {:ok, updated} =
        OnboardingWriter.plan_source(existing, %{options: %{font_size: 16}})

      assert updated =~ "Elixir.Minga.Config.set(:font_size, 16)"
      assert updated =~ "Elixir.Minga.Config.set(:editing_model, :vim)"
      assert updated =~ "Elixir.Minga.Config.set(:theme, :catppuccin_frappe)"

      assert updated =~
               ~s|Elixir.Minga.Config.extension(:claude_bridge, git: "https://github.com/getminga/minga-claude-bridge")|

      assert updated =~
               ~s|Elixir.Minga.Config.model_gateway(:work, base_url: "https://gw.example.com/v1")|

      assert updated =~ "Elixir.Minga.Config.set(:mcp_server, :read_only)"
    end

    test "clearing wizard-owned :agent_model removes only that directive" do
      existing = """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:theme, :catppuccin_frappe)
      Elixir.Minga.Config.set(:agent_model, "apple:system")
      Elixir.Minga.Config.model_gateway(:corp, base_url: "https://corp.example/v1")
      # END minga onboarding
      """

      {:ok, updated} =
        OnboardingWriter.plan_source(existing, %{
          options: %{theme: :catppuccin_frappe},
          clear_options: [:agent_model]
        })

      refute updated =~ ":agent_model"
      assert updated =~ "Elixir.Minga.Config.set(:theme, :catppuccin_frappe)"

      assert updated =~
               ~s|Elixir.Minga.Config.model_gateway(:corp, base_url: "https://corp.example/v1")|
    end

    test "exact curated extension catalog identity and ADR-0003 restart summary" do
      assert {:ok, claude} = OnboardingExtensions.fetch(:claude_bridge)
      assert claude.app == :minga_claude_bridge
      assert claude.hex == "minga_claude_bridge"
      assert claude.version == "~> 0.1"
      assert claude.git == "https://github.com/getminga/minga-claude-bridge"
      assert claude.cli_name == "claude"

      assert {:ok, [hex: "minga_claude_bridge", app: :minga_claude_bridge, version: "~> 0.1"]} =
               OnboardingExtensions.hex_opts(:claude_bridge)

      assert {:ok, agy} = OnboardingExtensions.fetch(:minga_antigravity)
      assert agy.hex == "minga_antigravity"
      assert agy.git == "https://github.com/getminga/minga-antigravity"
      assert agy.cli_name == "agy"

      assert OnboardingExtensions.restart_summary([:claude_bridge]) ==
               "Restart Minga (SPC q r) to activate Claude Code before starting a chat from Home."

      assert OnboardingExtensions.restart_summary([:minga_antigravity]) ==
               "Restart Minga (SPC q r) to activate Antigravity before starting a chat from Home."
    end

    test "build_gateway validates through ModelGateway.new/2 and rejects duplicate names and invalid manual limits" do
      dir = Path.dirname(tmp_path("config.exs"))
      File.mkdir_p!(dir)
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(
        config_path,
        ~s|use Minga.Config\nmodel_gateway :existing, base_url: "https://existing.example/v1"\n|
      )

      opts = [
        config_path: config_path,
        gui_settings_path: gui_path,
        route_registry: nil,
        credential_opts: [config_dir: dir]
      ]

      assert {:error, msg} =
               OnboardingWriter.build_gateway(
                 %{name: "existing", base_url: "https://new.example/v1"},
                 opts
               )

      assert msg =~ "already configured"

      assert {:error, limit_err} =
               OnboardingWriter.build_gateway(
                 %{
                   name: "acme",
                   base_url: "https://acme.example/v1",
                   manual_models: [
                     %{id: "m1", context_window: 4096, max_output: 4096, tools?: true}
                   ]
                 },
                 opts
               )

      assert limit_err =~ "max_output"

      assert {:error, _http_err} =
               OnboardingWriter.build_gateway(
                 %{name: "acme", base_url: "http://insecure.example/v1"},
                 opts
               )

      assert {:ok, gw} =
               OnboardingWriter.build_gateway(
                 %{
                   name: "acme",
                   base_url: "https://acme.example/v1",
                   manual_models: [
                     %{id: "m1", context_window: 8192, max_output: 2048, tools?: true}
                   ]
                 },
                 opts
               )

      decl = OnboardingWriter.format_gateway_declaration(gw)
      assert decl =~ "Elixir.Minga.Config.model_gateway(:acme"
      assert decl =~ "max_output: 2048"
      assert decl =~ "context_window: 8192"
    end

    test "preview_lines/3 computes twist markers for active :ai step lines" do
      lines =
        OnboardingWriter.preview_lines(
          %{editing_model: :vim, theme: :catppuccin_frappe, agent_model: "apple:system"},
          :ai,
          changes: %{
            options: %{
              editing_model: :vim,
              theme: :catppuccin_frappe,
              agent_model: "apple:system"
            },
            add_extensions: [:claude_bridge]
          }
        )

      ai_lines = Enum.filter(lines, & &1.is_active_step?)
      assert Enum.map(ai_lines, & &1.twist_kind) == [:head, :last]
    end

    test "hydrates, preserves without duplicating, and removes formatted multiline extension declarations" do
      source = """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.extension(
        :claude_bridge,
        git: "https://example.com/fork/claude_bridge.git",
        ref: "main"
      )
      # END minga onboarding
      """

      hydrated = OnboardingWriter.hydrate_source(source)
      assert Map.has_key?(hydrated.extensions, :claude_bridge)
      assert hydrated.extensions.claude_bridge =~ "https://example.com/fork/claude_bridge.git"

      {:ok, reselected} =
        OnboardingWriter.plan_source(source, %{add_extensions: [:claude_bridge]})

      assert [_single] = Regex.scan(~r/:claude_bridge/, reselected)
      assert reselected =~ "https://example.com/fork/claude_bridge.git"

      {:ok, removed} =
        OnboardingWriter.plan_source(source, %{remove_extensions: [:claude_bridge]})

      refute removed =~ ":claude_bridge"
      refute removed =~ "example.com/fork"
    end

    test "external_agent_model_source/2 honors source order and explicit nil" do
      dir = tmp_path("precedence")
      File.mkdir_p!(dir)
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      after_path = Path.join(dir, "after.exs")

      # Earlier external directive before a managed :agent_model does NOT shadow it.
      File.write!(config_path, """
      use Minga.Config
      set :agent_model, "anthropic:claude-sonnet-4"

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:agent_model, "apple:system")
      # END minga onboarding
      """)

      assert OnboardingWriter.external_agent_model_source(config_path, gui_path) == :none

      # Explicit nil in after.exs DOES override the managed block.
      File.write!(after_path, "use Minga.Config\nset :agent_model, nil\n")

      assert OnboardingWriter.external_agent_model_source(config_path, gui_path) ==
               {:ok, nil, "after.exs"}

      # Remove after.exs; explicit assignment AFTER managed block in config.exs overrides it.
      File.rm!(after_path)

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:agent_model, "apple:system")
      # END minga onboarding

      set :agent_model, "openai:gpt-4.1"
      """)

      assert {:ok, "openai:gpt-4.1", _label} =
               OnboardingWriter.external_agent_model_source(config_path, gui_path)
    end

    test "non-literal model_gateway expression blocks new gateway planning and validation" do
      dir = tmp_path("dynamic_gateway")
      File.mkdir_p!(dir)
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      after_path = Path.join(dir, "after.exs")

      dynamic_source = """
      use Minga.Config
      gw = :corp
      model_gateway(gw, base_url: "https://corp.example/v1")
      """

      {:ok, new_gw} = MingaAgent.ModelGateway.new("acme", base_url: "https://acme.example/v1")

      assert {:error, :unresolvable_gateway_names} =
               OnboardingWriter.plan_source(dynamic_source, %{new_gateway: new_gw})

      File.write!(config_path, "use Minga.Config\n")
      File.write!(after_path, dynamic_source)

      assert {:error, message} =
               OnboardingWriter.validate_new_gateway_name("acme",
                 config_path: config_path,
                 gui_settings_path: gui_path,
                 route_registry: nil,
                 credential_opts: [config_dir: dir]
               )

      assert message =~ "dynamic model_gateway"

      capture_source = """
      use Minga.Config
      f = &model_gateway/2
      f.(:corp, base_url: "https://corp.example/v1")
      """

      apply_source = """
      use Minga.Config
      apply(Minga.Config, :model_gateway, [:corp, [base_url: "https://corp.example/v1"]])
      """

      assert {:error, :unresolvable_gateway_names} =
               OnboardingWriter.plan_source(capture_source, %{new_gateway: new_gw})

      assert {:error, :unresolvable_gateway_names} =
               OnboardingWriter.plan_source(apply_source, %{new_gateway: new_gw})
    end
  end

  describe "Step 4 :mcp_server managed block and Twist preview" do
    test "hydrates, preserves when untouched, clears overlay key, and emits Twist tokens on :integrations" do
      existing = """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:editing_model, :vim)
      Elixir.Minga.Config.set(:mcp_server, :read_only)
      # END minga onboarding
      """

      hydrated = OnboardingWriter.hydrate_source(existing)
      assert hydrated.options.mcp_server == :read_only

      {:ok, preserved} = OnboardingWriter.plan_source(existing, %{options: %{theme: :astrodark}})
      assert preserved =~ "Elixir.Minga.Config.set(:mcp_server, :read_only)"
      assert preserved =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      assert :mcp_server in OnboardingWriter.overlay_keys_to_clear(%{mcp_server: :sessions})

      lines = OnboardingWriter.preview_lines(%{mcp_server: :read_only}, :integrations)
      mcp_line = Enum.find(lines, & &1.is_active_step?)
      assert mcp_line != nil
      assert mcp_line.twist_kind == :single
      assert Enum.map_join(mcp_line.tokens, "", & &1.text) =~ ":mcp_server"
    end
  end

  describe "Step 5 Extras options, catalog-driven extensions, and source switching" do
    test "catalog offers :hex only where a compatible Hex release is confirmed" do
      assert OnboardingExtensions.supports_hex?(:claude_bridge)
      refute OnboardingExtensions.supports_hex?(:minga_antigravity)
      refute OnboardingExtensions.supports_hex?(:minga_git_extended)
      refute OnboardingExtensions.supports_hex?(:minga_org)
      refute OnboardingExtensions.supports_hex?(:minga_knowledge_graph)

      assert {:ok, [hex: "minga_claude_bridge", app: :minga_claude_bridge, version: "~> 0.1"]} =
               OnboardingExtensions.default_opts(:claude_bridge, :hex)

      assert {:ok, [git: "https://github.com/getminga/minga-antigravity"]} =
               OnboardingExtensions.default_opts(:minga_antigravity, :hex)

      assert {:ok, [git: "https://github.com/getminga/minga-git-extended"]} =
               OnboardingExtensions.default_opts(:minga_git_extended, :hex)
    end

    test "hydrates, preserves untouched safety policies, switches extension sources, and computes Step 5 twist" do
      existing = """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:editing_model, :vim)
      Elixir.Minga.Config.set(:agent_tool_approval, :all)
      Elixir.Minga.Config.set(:agent_sandbox_enabled, true)
      Elixir.Minga.Config.extension(:claude_bridge, hex: "minga_claude_bridge", app: :minga_claude_bridge, version: "~> 0.1")
      Elixir.Minga.Config.extension(:minga_org, git: "https://github.com/getminga/minga-org")
      # END minga onboarding
      """

      hydrated = OnboardingWriter.hydrate_source(existing)
      assert hydrated.options.agent_tool_approval == :all
      assert hydrated.options.agent_sandbox_enabled == true
      assert OnboardingExtensions.source_of_line(hydrated.extensions.claude_bridge) == :hex
      assert OnboardingExtensions.source_of_line(hydrated.extensions.minga_org) == :git

      # Font-only edit leaves safety policies and extension sources verbatim.
      {:ok, preserved} = OnboardingWriter.plan_source(existing, %{options: %{font_size: 16}})
      assert preserved =~ "Elixir.Minga.Config.set(:agent_tool_approval, :all)"
      assert preserved =~ "Elixir.Minga.Config.set(:agent_sandbox_enabled, true)"
      assert preserved =~ ~s(hex: "minga_claude_bridge")
      assert preserved =~ ~s(git: "https://github.com/getminga/minga-org")

      # Explicit source switch replaces only the named extension.
      {:ok, switched} =
        OnboardingWriter.plan_source(existing, %{
          switch_extensions: [:claude_bridge],
          extension_source: :git,
          add_extensions: [:minga_git_extended]
        })

      assert switched =~ ~s(git: "https://github.com/getminga/minga-claude-bridge")
      refute switched =~ ~s(hex: "minga_claude_bridge")
      assert switched =~ ~s(git: "https://github.com/getminga/minga-git-extended")

      assert :agent_tool_approval in OnboardingWriter.overlay_keys_to_clear(%{
               agent_tool_approval: :destructive
             })

      assert :agent_sandbox_enabled in OnboardingWriter.overlay_keys_to_clear(%{
               agent_sandbox_enabled: false
             })

      lines =
        OnboardingWriter.preview_lines(
          %{agent_tool_approval: :destructive, agent_sandbox_enabled: true},
          :extras,
          changes: %{
            options: %{agent_tool_approval: :destructive, agent_sandbox_enabled: true},
            add_extensions: [:minga_git_extended],
            extension_source: :git
          }
        )

      extras_lines = Enum.filter(lines, & &1.is_active_step?)
      assert Enum.map(extras_lines, & &1.twist_kind) == [:head, :body, :last]
    end
  end

  defp tmp_path(rel) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    root = Path.join(System.tmp_dir!(), "minga-onboarding-writer-#{suffix}")
    File.mkdir_p!(root)
    File.chmod!(root, 0o755)
    on_exit(fn -> File.rm_rf(root) end)
    Path.join(root, rel)
  end
end
