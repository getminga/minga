defmodule Minga.Test.HexInstallReport do
  @moduledoc false

  @doc "Writes an installer test executable that returns a prepared build report without starting Mix."
  @spec executable(Path.t(), map()) :: Path.t()
  def executable(root, report) do
    path = Path.join(root, "fake-erl-#{System.unique_integer([:positive])}")

    File.write!(path <> ".json", JSON.encode!(report))

    File.write!(path, """
    #!/usr/bin/env python3
    import json
    from pathlib import Path
    from shutil import copyfile
    from sys import argv

    request = json.loads(Path(argv[-1]).read_bytes())
    copyfile(__file__ + ".json", request["report_path"])
    """)

    File.chmod!(path, 0o700)
    path
  end
end
