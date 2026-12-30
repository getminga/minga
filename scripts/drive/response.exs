Code.require_file("profile.exs", __DIR__)
Code.require_file("instance.exs", __DIR__)

defmodule Drive.Response do
  @moduledoc false

  @root Path.expand("../..", __DIR__)

  @spec main() :: no_return()
  def main do
    owner = self()

    for signal <- [:sigterm, :sighup] do
      {:ok, _} =
        System.trap_signal(signal, fn ->
          # OTP's default SIGTERM handler stops the VM when this trap returns.
          ref = Process.monitor(owner)
          send(owner, :stop_external)

          receive do
            {:DOWN, ^ref, :process, ^owner, _reason} -> :ok
          end
        end)
    end

    status = :stdio |> IO.read(:eof) |> JSON.decode!() |> replay!()
    System.halt(status)
  rescue
    error in [ArgumentError, File.Error, RuntimeError] ->
      IO.puts(:stderr, "response replay: #{Exception.message(error)}")
      System.halt(2)
  end

  defp replay!(%{
         "out" => out,
         "source" => source,
         "sample" => sample_text,
         "config" => config_text,
         "env" => renderer_env,
         "trace" => trace,
         "pixels" => pixels,
         "timeout_ms" => timeout_ms
       }) do
    mix = System.find_executable("mix") || raise "mix is not on PATH"
    workspace = workspace!()

    try do
      project = Path.join(workspace, "project")
      sample = Path.join(project, if(source, do: "wrapped.exs", else: "numbered.txt"))
      File.mkdir!(project)
      File.write!(sample, sample_text)

      profile_env =
        Drive.Profile.instance_env(
          Path.join(workspace, "profile"),
          Path.join(workspace, "driver.sock")
        )

      env =
        renderer_env
        |> Map.merge(profile_env)
        |> Map.merge(%{
          "MINGA_LAUNCH_DIR" => project,
          "MINGA_RESPONSE_OUTPUT" => out,
          "MINGA_RESPONSE_TRACE" => flag(trace),
          "MINGA_RESPONSE_PIXELS" => flag(pixels)
        })

      config = Path.join(Map.fetch!(env, "XDG_CONFIG_HOME"), "minga/config.exs")
      File.mkdir!(Path.dirname(config))
      File.write!(config, config_text)

      Drive.Instance.run_external!(
        @root,
        workspace,
        out,
        env,
        mix,
        ["run", "--no-start", "--no-compile", "bench/visible_response.exs", sample],
        timeout_ms
      )
    after
      # Instance preserves profile logs before deletion; setup can also fail before it takes over.
      File.rm_rf!(workspace)
    end
  end

  defp workspace! do
    template = Path.join(System.tmp_dir!(), "response-XXXXXXXX")

    case System.cmd("mktemp", ["-d", template], stderr_to_stdout: true) do
      {path, 0} ->
        String.trim_trailing(path, "\n")

      {problem, _} ->
        raise "could not create the private response workspace: #{String.trim(problem)}"
    end
  end

  defp flag(true), do: "1"
  defp flag(false), do: "0"
end

Drive.Response.main()
