defmodule Minga.Test.HexInstallReport do
  @moduledoc false

  @doc "Writes an installer test executable that returns a prepared build report without starting Mix."
  @spec executable(Path.t(), map()) :: Path.t()
  def executable(root, report) do
    path = Path.join(root, "fake-erl-#{System.unique_integer([:positive])}")

    File.write!(path, """
    #!/bin/sh
    for request do :; done
    report_path=$(sed -n 's/.*"report_path":"\\([^\"]*\\)".*/\\1/p' "$request")
    printf '%s' '#{JSON.encode!(report)}' > "$report_path"
    """)

    File.chmod!(path, 0o700)
    path
  end
end
