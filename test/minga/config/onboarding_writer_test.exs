defmodule Minga.Config.OnboardingWriterTest do
  use ExUnit.Case, async: true

  alias Minga.Config.OnboardingWriter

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

    test "replaces markers that have trailing spaces or tabs" do
      existing =
        "# BEGIN minga onboarding (managed by :setup)  \t\n" <>
          "set :theme, :catppuccin_frappe\n" <>
          "# END minga onboarding\t  \n"

      merged =
        OnboardingWriter.merge_existing(existing, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, merged)
      assert [_single_end] = Regex.scan(~r/# END minga onboarding/, merged)
      refute merged =~ "set :theme, :catppuccin_frappe"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert {:ok, _ast} = Code.string_to_quoted(merged)
    end

    test "preserves annotated legacy closers (parenthesized or colon-suffixed) and rejects pairs that span another opener" do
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

        second =
          OnboardingWriter.merge_existing(first, %{
            editing_model: :vim,
            theme: :catppuccin_latte
          })

        assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, second)

        assert [_single_end] =
                 Regex.scan(~r/# END minga onboarding#{Regex.escape(closer_suffix)}/, second)

        assert second =~ "Minga.Config.set(:tab_width, 4)"
        assert second =~ "Elixir.Minga.Config.set(:theme, :catppuccin_latte)"
        refute second =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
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

    test "ignores marker comments inside a single parenthesized unary not expression" do
      for expr <- [
            "(\n# BEGIN minga onboarding\nnot\nMinga.Config.set(:tab_width, 6)\n# END minga onboarding\n)",
            "(\n# BEGIN minga onboarding\nnot\nMinga.Config.set(:tab_width, 6)\n# END minga onboarding\n)\n"
          ] do
        merged =
          OnboardingWriter.merge_existing(expr, %{
            editing_model: :cua,
            theme: :astrodark
          })

        assert merged =~ "Minga.Config.set(:tab_width, 6)"
        assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
        assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
        assert {:ok, _ast} = Code.string_to_quoted(merged)
      end
    end

    test "ignores markers separated by indented standalone and UTF-8 comments inside parenthesized unary expressions" do
      existing = """
      (
      # BEGIN minga onboarding
        # café indented comment before inner expression
      not
      (Minga.Config.set(:tab_width, 6) != :ok) # café inline comment
        # indented comment before closer
      # END minga onboarding
      )

      # BEGIN minga onboarding (managed by :setup)
      set :theme, :old_theme
      # END minga onboarding
      """

      merged =
        OnboardingWriter.merge_existing(existing, %{
          editing_model: :cua,
          theme: :astrodark
        })

      assert merged =~ "Minga.Config.set(:tab_width, 6)"
      assert merged =~ "café indented comment before inner expression"
      refute merged =~ "set :theme, :old_theme"
      assert merged =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert merged =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert {:ok, _ast} = Code.string_to_quoted(merged)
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
      original = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(path, original)

      assert {:ok, snap} = OnboardingWriter.snapshot(path)
      assert :ok = OnboardingWriter.write(%{theme: :astrodark}, path: path, mode: :managed)
      assert File.read!(path) =~ ":astrodark"

      assert :ok = OnboardingWriter.restore(path, snap)
      assert File.read!(path) == original
    end

    test "deletes newly created file on rollback" do
      path = tmp_path("new/config.exs")

      assert {:ok, :missing} = OnboardingWriter.snapshot(path)
      assert :ok = OnboardingWriter.write(%{theme: :astrodark}, path: path, mode: :managed)
      assert File.exists?(path)

      assert :ok = OnboardingWriter.restore(path, :missing)
      refute File.exists?(path)
    end

    test "returns an error and leaves existing bytes untouched when config.exs is invalid UTF-8" do
      path = tmp_path("invalid-utf8/config.exs")
      File.mkdir_p!(Path.dirname(path))
      original = <<0x23, 0x20, 0xFF, 0xFE, 0x0A>>
      File.write!(path, original)

      assert {:error, :invalid_utf8} =
               OnboardingWriter.write(%{theme: :astrodark}, path: path, mode: :managed)

      assert File.read!(path) == original
    end

    test "returns an error and leaves existing bytes untouched when config.exs has a syntax error" do
      path = tmp_path("invalid-syntax/config.exs")
      File.mkdir_p!(Path.dirname(path))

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
               "Restart Minga to activate Claude Code before starting a chat from Home."

      assert OnboardingExtensions.restart_summary([:minga_antigravity]) ==
               "Restart Minga to activate Antigravity before starting a chat from Home."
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

      assert length(Regex.scan(~r/:claude_bridge/, reselected)) == 1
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

  defp tmp_path(rel) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    Path.join([System.tmp_dir!(), "minga-onboarding-writer-#{suffix}", rel])
  end
end
