defmodule Minga.Extension.UpdateCheckTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias Minga.Extension.Entry
  alias Minga.Extension.Manifest
  alias Minga.Extension.UpdateCheck, as: ExtUpdateCheck

  @moduletag :tmp_dir

  @release_env %{
    "RELEASE_ROOT" => "/usr/lib/minga",
    "RELEASE_VSN" => "0.1.0"
  }

  defp base_opts(dir, overrides) do
    Keyword.merge(
      [
        build_env: :prod,
        env: @release_env,
        cache_path: Path.join(dir, "extension_update_check.json"),
        now: 1_800_000_000,
        sdk_version: "0.2.1"
      ],
      overrides
    )
  end

  defp hex_entry(name, version \\ nil) do
    entry = Entry.from_hex(Atom.to_string(name), name, version: version)
    {name, %{entry | manifest: %Manifest{name: name, source: :hex, version: "0.3.0"}}}
  end

  defp git_entry(name, opts \\ []) do
    {name, Entry.from_git("https://example.com/#{name}.git", opts)}
  end

  test "respects MINGA_NO_UPDATE_CHECK and :update_check option", %{tmp_dir: dir} do
    options = start_supervised!({Options, name: nil})
    entries = [hex_entry(:minga_snippets)]

    env_disabled = Map.put(@release_env, "MINGA_NO_UPDATE_CHECK", "1")
    assert :skipped = ExtUpdateCheck.check(base_opts(dir, env: env_disabled, entries: entries))

    assert {:ok, false} = Options.set(options, :update_check, false)

    assert :skipped =
             ExtUpdateCheck.check(base_opts(dir, options_server: options, entries: entries))
  end

  test "announces compatible Hex and git updates once, suppresses dismissed release, and announces newer release",
       %{tmp_dir: dir} do
    entries = [
      hex_entry(:minga_snippets),
      git_entry(:minga_git_ext),
      git_entry(:pinned_ext, ref: "v1.0.0")
    ]

    hex_checker = fn "minga_snippets", "0.3.0", _constraint, _opts ->
      {:ok, %{installed_version: "0.3.0", latest_version: "0.3.1"}}
    end

    git_checker = fn :minga_git_ext, _git_opts ->
      {:ok,
       %{
         name: :minga_git_ext,
         old_ref: "1111111",
         new_ref: "2222222",
         commit_count: 2,
         branch: "main"
       }}
    end

    # First check announces both unpinned extensions (pinned_ext is ignored)
    assert {:update_available, updates} =
             ExtUpdateCheck.check(
               base_opts(dir,
                 entries: entries,
                 hex_checker: hex_checker,
                 git_checker: git_checker
               )
             )

    assert Enum.map(updates, & &1.name) == [:minga_snippets, :minga_git_ext]

    # Within 24h TTL: skipped
    assert :skipped =
             ExtUpdateCheck.check(
               base_opts(dir,
                 now: 1_800_001_000,
                 entries: entries,
                 hex_checker: hex_checker,
                 git_checker: git_checker
               )
             )

    # After 24h TTL with same releases: already notified, so :up_to_date
    assert :up_to_date =
             ExtUpdateCheck.check(
               base_opts(dir,
                 now: 1_800_090_000,
                 entries: entries,
                 hex_checker: hex_checker,
                 git_checker: git_checker
               )
             )

    # After 24h TTL with newer Hex release: announces only the new release
    newer_hex_checker = fn "minga_snippets", "0.3.0", _constraint, _opts ->
      {:ok, %{installed_version: "0.3.0", latest_version: "0.3.2"}}
    end

    assert {:update_available, [%{name: :minga_snippets, new_ref: "0.3.2"}]} =
             ExtUpdateCheck.check(
               base_opts(dir,
                 now: 1_800_180_000,
                 entries: entries,
                 hex_checker: newer_hex_checker,
                 git_checker: git_checker
               )
             )
  end

  test "failed check returns error and does not advance cache timestamp so it retries later", %{
    tmp_dir: dir
  } do
    entries = [hex_entry(:minga_snippets)]
    failing_hex = fn _pkg, _inst, _req, _opts -> {:error, "network timeout"} end

    assert {:error, [{:minga_snippets, "network timeout"}]} =
             ExtUpdateCheck.check(base_opts(dir, entries: entries, hex_checker: failing_hex))

    # Next check 10 seconds later retries because last_checked_at was not updated
    succeeding_hex = fn "minga_snippets", _inst, _req, _opts ->
      {:ok, %{installed_version: "0.3.0", latest_version: "0.3.1"}}
    end

    assert {:update_available, [%{name: :minga_snippets, new_ref: "0.3.1"}]} =
             ExtUpdateCheck.check(
               base_opts(dir, now: 1_800_000_010, entries: entries, hex_checker: succeeding_hex)
             )
  end
end
