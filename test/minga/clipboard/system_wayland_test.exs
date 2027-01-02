defmodule Minga.Clipboard.SystemWaylandTest do
  use ExUnit.Case, async: true

  @moduletag :heavy

  if :os.type() == {:unix, :linux} do
    @tag :tmp_dir
    test "wl-paste requests --type text so image-only clipboards return nil instead of binary image bytes",
         %{tmp_dir: dir} do
      wl_copy = Path.join(dir, "wl-copy")
      wl_paste = Path.join(dir, "wl-paste")

      File.write!(wl_copy, "#!/bin/sh\nexit 0\n")

      File.write!(wl_paste, """
      #!/bin/sh
      expect_type=0
      for arg in "$@"; do
        if [ "$expect_type" -eq 1 ]; then
          if [ "$arg" = "text" ]; then
            echo "No suitable type of content copied" >&2
            exit 1
          fi
        fi
        if [ "$arg" = "--type" ]; then
          expect_type=1
        else
          expect_type=0
        fi
      done
      printf '\\211PNG\\r\\n\\032\\n'
      """)

      File.chmod!(wl_copy, 0o755)
      File.chmod!(wl_paste, 0o755)

      ebin = Application.app_dir(:minga, "ebin")
      path_env = "#{dir}:#{System.get_env("PATH", "")}"

      {output, 0} =
        System.cmd(
          "elixir",
          [
            "-pa",
            ebin,
            "-e",
            "IO.puts(\"RESULT=\" <> inspect(Minga.Clipboard.System.read()))"
          ],
          env: [{"PATH", path_env}]
        )

      assert String.trim(output) == "RESULT=nil"
    end
  end
end
