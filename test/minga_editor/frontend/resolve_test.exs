defmodule MingaEditor.Frontend.ResolveTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Frontend.Resolve

  @moduletag :tmp_dir

  describe "renderer_path(:gtk)" do
    test "uses MINGA_GTK_RENDERER when set", %{tmp_dir: dir} do
      override = Path.join(dir, "custom-minga-gtk")
      get_env = fn "MINGA_GTK_RENDERER" -> override end

      assert Resolve.renderer_path(:gtk, priv_dir: dir, cwd: dir, get_env: get_env) ==
               Path.expand(override)
    end

    test "ignores empty MINGA_GTK_RENDERER and prefers installed priv binary", %{tmp_dir: dir} do
      priv_dir = Path.join(dir, "priv")
      File.mkdir_p!(priv_dir)
      priv_bin = Path.join(priv_dir, "minga-renderer-gtk")
      File.write!(priv_bin, "")
      get_env = fn "MINGA_GTK_RENDERER" -> "" end

      assert Resolve.renderer_path(:gtk, priv_dir: priv_dir, cwd: dir, get_env: get_env) ==
               priv_bin
    end

    test "falls back to rust/target/release/minga-gtk before debug when priv binary is missing",
         %{tmp_dir: dir} do
      priv_dir = Path.join(dir, "priv")
      release_bin = Path.join([dir, "rust", "target", "release", "minga-gtk"])
      debug_bin = Path.join([dir, "rust", "target", "debug", "minga-gtk"])
      File.mkdir_p!(Path.dirname(release_bin))
      File.mkdir_p!(Path.dirname(debug_bin))
      File.write!(release_bin, "")
      File.write!(debug_bin, "")
      get_env = fn _ -> nil end

      assert Resolve.renderer_path(:gtk, priv_dir: priv_dir, cwd: dir, get_env: get_env) ==
               release_bin
    end

    test "falls back to rust/target/debug/minga-gtk when release binary is missing", %{
      tmp_dir: dir
    } do
      priv_dir = Path.join(dir, "priv")
      debug_bin = Path.join([dir, "rust", "target", "debug", "minga-gtk"])
      File.mkdir_p!(Path.dirname(debug_bin))
      File.write!(debug_bin, "")
      get_env = fn _ -> nil end

      assert Resolve.renderer_path(:gtk, priv_dir: priv_dir, cwd: dir, get_env: get_env) ==
               debug_bin
    end
  end
end
