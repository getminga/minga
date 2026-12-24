defmodule Minga.Config.OnboardingWriterAclTest do
  # Uses /bin/chmod to attach an OS ACL and minga-atomic-save Port to detect it.
  use ExUnit.Case, async: false

  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Writer

  @moduletag :tmp_dir

  if :os.type() == {:unix, :darwin} do
    test "declines config.exs and gui_settings.exs targets with unsupported macOS ACLs", %{
      tmp_dir: tmp_dir
    } do
      config_path = Path.join(tmp_dir, "config.exs")
      gui_path = Path.join(tmp_dir, "gui_settings.exs")

      File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      assert {_, 0} = System.cmd("/bin/chmod", ["+a", "everyone allow read", config_path])

      assert {:error, :unsupported_acl} =
               OnboardingWriter.write(%{theme: :astrodark}, path: config_path, mode: :managed)

      assert File.read!(config_path) == "use Minga.Config\nset :theme, :catppuccin_latte\n"

      File.write!(gui_path, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      assert {_, 0} = System.cmd("/bin/chmod", ["+a", "everyone allow read", gui_path])

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      assert {:error, :unsupported_acl} = Writer.clear_options(writer, [:theme])
      assert File.read!(gui_path) =~ "set :theme, :catppuccin_latte"
    end

    test "Finish leaves config.exs inode untouched when gui_settings.exs has an unsupported macOS ACL",
         %{tmp_dir: tmp_dir} do
      config_path = Path.join(tmp_dir, "config.exs")
      gui_path = Path.join(tmp_dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.chmod!(config_path, 0o600)
      original_inode = File.stat!(config_path).inode

      File.write!(gui_path, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      File.chmod!(gui_path, 0o600)
      assert {_, 0} = System.cmd("/bin/chmod", ["+a", "everyone allow read", gui_path])

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      effect =
        MingaEditor.Effects.OnboardingSave.request(
          config_path,
          gui_path,
          %{theme: :astrodark},
          writer
        )

      assert {:error, {:save_error, msg}} = MingaEditor.Effects.OnboardingSave.run(effect.effect)
      assert msg =~ "access control lists"
      assert File.stat!(config_path).inode == original_inode
      assert File.read!(config_path) == original_config
    end
  end
end
