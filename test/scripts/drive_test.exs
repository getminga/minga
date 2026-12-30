# CI runs the driver checks before installing Mix dependencies. Under Mix each case is discovered independently.
unless Process.whereis(ExUnit.Server) do
  ExUnit.start(assert_receive_timeout: 30_000)
  Code.require_file("../../scripts/drive/load.exs", __DIR__)

  for file <- Path.wildcard(Path.join(__DIR__, "drive/*_test.exs")) do
    Code.require_file(file)
  end
end
