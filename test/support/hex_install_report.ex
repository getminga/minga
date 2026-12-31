defmodule Minga.Test.HexInstallReport do
  @moduledoc false

  @doc "Writes an installer test executable that returns a prepared build report without starting Mix."
  @spec executable(Path.t(), map(), Path.t() | nil) :: Path.t()
  def executable(root, report, install_dir \\ nil) do
    path = Path.join(root, "fake-erl-#{System.unique_integer([:positive])}")

    File.write!(path <> ".json", JSON.encode!(%{report: report, template_root: install_dir}))

    File.write!(path, """
    #!/usr/bin/env python3
    import json
    from pathlib import Path
    from shutil import copytree
    from sys import argv

    request = json.loads(Path(argv[-1]).read_bytes())
    fixture = json.loads(Path(__file__ + ".json").read_bytes())
    report = fixture["report"]
    if fixture["template_root"] is not None and report["status"] == "ok":
        paths = []
        for path in report["ebin_paths"]:
            path = Path(path)
            relative = path.relative_to(fixture["template_root"])
            if relative.parts[0] == "generations":
                relative = Path(*relative.parts[2:])
            target = Path(request["install_dir"]) / relative
            copytree(path, target)
            paths.append(str(target))
        report["ebin_paths"] = paths
    Path(request["report_path"]).write_text(json.dumps(report))
    """)

    File.chmod!(path, 0o700)
    path
  end
end
