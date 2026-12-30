defmodule Minga.ConfigHelpRuntimeTest do
  # Starts real Elixir OS processes to exercise isolated profiles and a stripped runtime.
  use ExUnit.Case, async: false

  @moduletag timeout: 60_000

  @tag :tmp_dir
  test "runs the exact Help example in an isolated disposable profile", %{tmp_dir: dir} do
    alias Minga.Help.Reference

    assert {:ok, reference} = Reference.load()
    assert {:ok, command} = Reference.lookup(reference, "Minga.Config.command/3")
    config_dir = Path.join(dir, "config/minga")
    File.mkdir_p!(config_dir)
    File.write!(Path.join(config_dir, "config.exs"), command["examples"]["count_nonblank"])

    fixture = Path.expand("../fixtures/help/count_nonblank_check.exs", __DIR__)
    {output, status} = run_isolated_elixir([fixture], dir)
    assert status == 0, output
    assert output =~ "2 and 3 nonblank lines, captured text and unchanged disk bytes"
  end

  @tag :tmp_dir
  test "runs findings from the exact Help example without saving the source file", %{tmp_dir: dir} do
    alias Minga.Help.Reference

    assert {:ok, reference} = Reference.load()
    assert {:ok, findings} = Reference.lookup(reference, "Minga.API.findings/3")
    config_dir = Path.join(dir, "config/minga")
    File.mkdir_p!(config_dir)
    File.write!(Path.join(config_dir, "config.exs"), findings["examples"]["unfinished_comments"])

    fixture = Path.expand("../fixtures/help/unfinished_comments_check.exs", __DIR__)
    {output, status} = run_isolated_elixir([fixture], dir)
    assert status == 0, output
    assert output =~ "Quickfix lines 4 and 7, exact multibyte column, unchanged disk bytes"
  end

  @tag :tmp_dir
  test "the stripped runtime requires the exact reference bytes and a valid receipt", %{
    tmp_dir: dir
  } do
    alias Minga.Help.Reference
    alias Minga.Help.Search

    version = to_string(Application.spec(:minga, :vsn))
    original_ebin = Application.app_dir(:minga, "ebin")
    app_dir = Path.join(dir, "lib/minga-#{version}")
    ebin = Path.join(app_dir, "ebin")
    File.mkdir_p!(ebin)
    File.mkdir_p!(Path.join(app_dir, "priv"))

    for module <- [Reference, Search, Search.Index | Reference.modules()] do
      filename = "#{module}.beam"
      original = original_ebin |> Path.join(filename) |> File.read!()
      {:ok, {^module, stripped}} = :beam_lib.strip(original)
      assert :beam_lib.md5(original) == :beam_lib.md5(stripped)
      File.write!(Path.join(ebin, filename), stripped)
    end

    File.cp!(Path.join(original_ebin, "minga.app"), Path.join(ebin, "minga.app"))

    json = Reference.Builder.build!(original_ebin, version)
    json_path = Path.join(app_dir, "priv/help-reference.json")
    receipt_path = Path.join(app_dir, "help-reference.sha256")

    probe = ~S"""
    alias Minga.Help.Reference
    alias Minga.Help.Search
    :ok = Application.load(:minga)
    {:error, :chunk_not_found} = Code.fetch_docs(Minga.Config)

    case Reference.load() do
      {:ok, reference} ->
        {:ok, %{"kind" => "macro"}} = Reference.lookup(reference, "Minga.Config.command/3")
        {:ok, content} = Reference.lookup(reference, "Minga.API.content/0")
        {:ok, ^content} = Reference.lookup(reference, "Minga.API.content/1")
        {:matches, [^content]} = Search.query(reference, "read unsaved text", 1)
        IO.puts("reference loaded")

      {:error, :reference_unavailable} ->
        IO.puts("reference unavailable")
    end
    """

    digest = fn bytes -> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) end
    receipt = digest.(json)
    changed = String.replace(json, "Nonblank lines:", "Count:")
    malformed = ~s({"format_version":1)

    for {data, stored_digest, expected} <- [
          {json, receipt, "reference loaded"},
          {changed, receipt, "reference unavailable"},
          {malformed, digest.(malformed), "reference unavailable"},
          {json, "corrupt", "reference unavailable"},
          {json, nil, "reference unavailable"},
          {nil, nil, "reference unavailable"}
        ] do
      for {path, content} <- [{json_path, data}, {receipt_path, stored_digest}] do
        if content, do: File.write!(path, content), else: File.rm(path)
      end

      {output, status} =
        run_isolated_elixir(["-pa", ebin, "-e", probe], dir,
          extra_env: [{"RELEASE_ROOT", dir}],
          exclude_ebin: original_ebin
        )

      assert status == 0, output
      assert output =~ expected
    end
  end

  defp run_isolated_elixir(args, dir, opts \\ []) do
    elixir = Path.expand("../../bin/elixir", to_string(:code.lib_dir(:elixir)))
    build_lib = Application.app_dir(:minga) |> Path.dirname()
    excluded = Keyword.get(opts, :exclude_ebin)

    paths =
      Enum.flat_map(Path.wildcard(Path.join([build_lib, "*", "ebin"])), fn
        ^excluded -> []
        path -> ["-pa", path]
      end)

    profile =
      for {variable, folder} <- [
            {"XDG_CONFIG_HOME", "config"},
            {"XDG_DATA_HOME", "data"},
            {"XDG_CACHE_HOME", "cache"},
            {"XDG_STATE_HOME", "state"}
          ],
          do: {variable, Path.join(dir, folder)}

    System.cmd(elixir, ["--erl", "+S 2:2" | paths] ++ args,
      cd: dir,
      env: profile ++ Keyword.get(opts, :extra_env, []),
      stderr_to_stdout: true
    )
  end
end
