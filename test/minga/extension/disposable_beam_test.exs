defmodule Minga.Extension.DisposableBeamTest do
  # The worker is a small shell script standing in for `erl`, so these tests run no BEAM and install nothing.
  use ExUnit.Case, async: true

  alias Minga.Extension.DisposableBeam
  alias Minga.Extension.HexIsolatedInstall

  @moduletag :tmp_dir

  defp worker(dir, body) do
    path = Path.join(dir, "worker-#{System.unique_integer([:positive])}")
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  defp lines_to(test_pid), do: fn line -> send(test_pid, {:line, line}) end

  defp received_lines(acc \\ []) do
    receive do
      {:line, line} -> received_lines([line | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a line longer than the port's pieces arrives whole, so a credential across the cut is redacted",
       %{tmp_dir: dir} do
    # 1020 bytes of padding put the URL across the port's 1024-byte cut.
    padding = String.duplicate("x", 1020)

    script =
      worker(
        dir,
        "printf '%s %s\\n' '#{padding}' 'https://deploy:s3cret-token@git.example.com/r'"
      )

    test_pid = self()
    on_line = &send(test_pid, {:line, HexIsolatedInstall.redact_url_credentials(&1)})

    assert :ok =
             DisposableBeam.run(:hex_installer, %{}, dir, 5_000,
               executable: script,
               on_line: on_line
             )

    assert [line] = received_lines()
    assert line == "#{padding} https://[REDACTED]@git.example.com/r\n"
  end

  test "a line over the record limit is left out whole instead of cut", %{tmp_dir: dir} do
    script = worker(dir, "printf 'short\\n%s\\nafter\\n' '#{String.duplicate("y", 100)}'")

    assert :ok =
             DisposableBeam.run(:hex_installer, %{}, dir, 5_000,
               executable: script,
               on_line: lines_to(self()),
               max_record_bytes: 64
             )

    assert received_lines() == [
             "short\n",
             "[a line longer than 64 bytes was left out]\n",
             "after\n"
           ]
  end

  test "line ends count against the output budget", %{tmp_dir: dir} do
    # Ten one-byte lines: 10 bytes of text, 20 bytes sent.
    script = worker(dir, "for i in 1 2 3 4 5 6 7 8 9 0; do echo a; done")

    assert {:error, :output_limit_exceeded} =
             DisposableBeam.run(:hex_installer, %{}, dir, 5_000,
               executable: script,
               output_limit: 15
             )
  end

  test "output waiting in the mailbox cannot hold the deadline off", %{tmp_dir: dir} do
    script = worker(dir, "yes flood")
    test_pid = self()

    # A slow reader lets the worker's output pile up faster than it is handled.
    slow = fn line ->
      Process.sleep(20)
      send(test_pid, {:line, line})
    end

    assert {:error, :timeout} =
             DisposableBeam.run(:hex_installer, %{}, dir, 200,
               executable: script,
               on_line: slow,
               output_limit: 1_000_000_000
             )

    # Without the check before each receive, the flood keeps a message waiting forever and this never returns. With
    # it, handling stops at the deadline: each handled line takes 20 ms, so a 200 ms deadline allows about ten. The
    # bound counts handled lines rather than wall time, because killing the worker's process tree afterwards is slow
    # on a loaded machine and says nothing about the deadline.
    assert count_lines(0) < 50
  end

  defp count_lines(count) do
    receive do
      {:line, _line} -> count_lines(count + 1)
    after
      0 -> count
    end
  end
end
