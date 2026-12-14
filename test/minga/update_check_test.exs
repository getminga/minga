defmodule Minga.UpdateCheckTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias Minga.UpdateCheck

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
        cache_path: Path.join(dir, "update_check.json"),
        current_version: "0.1.0-dev.10",
        now: 1_800_000_000,
        os_type: {:unix, :darwin},
        backend: :headless
      ],
      overrides
    )
  end

  describe "version parsing and ordering" do
    test "orders rolling builds numerically and sorts stable release newer than any -dev.N" do
      assert UpdateCheck.compare_versions("0.1.0-dev.9", "0.1.0-dev.10") == {:ok, :lt}
      assert UpdateCheck.compare_versions("0.1.0-dev.10", "0.1.0") == {:ok, :lt}
      assert UpdateCheck.compare_versions("0.1.0", "0.1.0-dev.999") == {:ok, :gt}
      assert UpdateCheck.compare_versions("0.1.0", "0.1.0") == {:ok, :eq}
      assert UpdateCheck.compare_versions("v0.1.0-dev.9", "v0.1.0") == {:ok, :lt}
      assert UpdateCheck.compare_versions("0.1.0", "0.2.0-dev.1") == {:ok, :lt}

      assert UpdateCheck.newer_version?("0.1.0-dev.9", "0.1.0-dev.10")
      assert UpdateCheck.newer_version?("0.1.0-dev.10", "0.1.0")
      refute UpdateCheck.newer_version?("0.1.0", "0.1.0-dev.10")
      refute UpdateCheck.newer_version?("0.1.0", "0.1.0")
    end

    test "rejects invalid version strings safely" do
      assert UpdateCheck.parse_version("") == :error
      assert UpdateCheck.parse_version("not-a-version") == :error
      assert UpdateCheck.parse_version(nil) == :error
      refute UpdateCheck.newer_version?("0.1.0", "invalid")
      refute UpdateCheck.newer_version?("invalid", "0.1.0")
    end
  end

  describe "source-build suppression and opt-out gates" do
    test "default test build never enables remote update checks" do
      refute UpdateCheck.release_build?()
      refute UpdateCheck.enabled?()
      assert UpdateCheck.check() == :skipped
    end

    test "suppresses dev, test, source-launcher, and non-release environments" do
      refute UpdateCheck.release_build?(build_env: :dev, env: @release_env)
      refute UpdateCheck.release_build?(build_env: :test, env: @release_env)

      refute UpdateCheck.release_build?(
               build_env: :prod,
               env: Map.put(@release_env, "MIX_ENV", "dev")
             )

      refute UpdateCheck.release_build?(
               build_env: :prod,
               env: Map.put(@release_env, "MIX_ENV", "test")
             )

      refute UpdateCheck.release_build?(
               build_env: :prod,
               env: Map.put(@release_env, "MINGA_DEV_PROFILE", "/tmp/dev-profile")
             )

      refute UpdateCheck.release_build?(build_env: :prod, env: %{})
      refute UpdateCheck.release_build?(build_env: :prod, env: %{"RELEASE_ROOT" => "/opt/minga"})

      assert UpdateCheck.release_build?(build_env: :prod, env: @release_env)
    end

    test "respects MINGA_NO_UPDATE_CHECK environment variable" do
      for val <- ["1", "true", "TRUE", "yes", " 1 "] do
        env = Map.put(@release_env, "MINGA_NO_UPDATE_CHECK", val)
        assert UpdateCheck.disabled_by_env?(env)
        refute UpdateCheck.enabled?(build_env: :prod, env: env)
      end

      for val <- ["0", "false", ""] do
        env = Map.put(@release_env, "MINGA_NO_UPDATE_CHECK", val)
        refute UpdateCheck.disabled_by_env?(env)
        assert UpdateCheck.enabled?(build_env: :prod, env: env)
      end
    end

    test "respects :update_check config option", %{tmp_dir: dir} do
      options = start_supervised!({Options, name: nil})
      assert Options.get(options, :update_check) == true

      test_pid = self()

      plug = fn conn ->
        send(test_pid, :http_called)
        Req.Test.json(conn, %{"version" => "0.2.0"})
      end

      assert {:ok, false} = Options.set(options, :update_check, false)

      assert :skipped ==
               UpdateCheck.check(base_opts(dir, options_server: options, plug: plug))

      refute_received :http_called
    end
  end

  describe "cache TTL gating and per-version deduplication" do
    test "fetches when cache is absent, skips within 24h TTL, and suppresses repeat notice across TTL",
         %{tmp_dir: dir} do
      test_pid = self()
      cache_file = Path.join(dir, "update_check.json")

      plug = fn conn ->
        send(test_pid, {:http_called, conn.host, conn.request_path})
        Req.Test.json(conn, %{"version" => "0.1.0"})
      end

      assert {:update_available, info} =
               UpdateCheck.check(base_opts(dir, plug: plug, now: 1_800_000_000))

      assert_received {:http_called, "packages.mingacode.dev", "/repo.json"}
      assert info.current_version == "0.1.0-dev.10"
      assert info.latest_version == "0.1.0"
      assert info.upgrade_command == "brew upgrade minga"

      saved = UpdateCheck.read_cache(cache_file)
      assert saved.last_checked_at == 1_800_000_000
      assert saved.latest_version == "0.1.0"
      assert saved.notified_version == "0.1.0"

      # Second launch 1 hour later: within 24h TTL -> no HTTP call, no repeat notice.
      assert :skipped ==
               UpdateCheck.check(base_opts(dir, plug: plug, now: 1_800_000_000 + 3_600))

      refute_received {:http_called, _, _}

      # Third launch 24 hours later with the same latest version: refreshes timestamp, suppresses notice.
      assert :up_to_date ==
               UpdateCheck.check(base_opts(dir, plug: plug, now: 1_800_000_000 + 86_400))

      assert_received {:http_called, "packages.mingacode.dev", "/repo.json"}
      refreshed = UpdateCheck.read_cache(cache_file)
      assert refreshed.last_checked_at == 1_800_000_000 + 86_400
      assert refreshed.notified_version == "0.1.0"

      # Fourth launch 24 hours later after a newer version (0.2.0) ships: notifies again.
      newer_plug = fn conn ->
        send(test_pid, :newer_http_called)
        Req.Test.json(conn, %{"version" => "0.2.0"})
      end

      assert {:update_available, newer_info} =
               UpdateCheck.check(
                 base_opts(dir, plug: newer_plug, now: 1_800_000_000 + 2 * 86_400)
               )

      assert_received :newer_http_called
      assert newer_info.latest_version == "0.2.0"
      assert UpdateCheck.read_cache(cache_file).notified_version == "0.2.0"
    end

    test "treats clock skew (last_checked_at in the future) as stale" do
      cache = %{last_checked_at: 2_000, latest_version: "0.1.0", notified_version: nil}
      assert UpdateCheck.stale?(cache, 1_000, 86_400)
      refute UpdateCheck.stale?(cache, 2_500, 86_400)
      assert UpdateCheck.stale?(cache, 2_000 + 86_400, 86_400)
    end

    test "returns :up_to_date when current build already matches or exceeds latest", %{
      tmp_dir: dir
    } do
      plug = fn conn -> Req.Test.json(conn, %{"version" => "0.1.0-dev.10"}) end

      assert :up_to_date ==
               UpdateCheck.check(
                 base_opts(dir,
                   current_version: "0.1.0",
                   plug: plug
                 )
               )
    end
  end

  describe "HTTP fallback and silent failure" do
    test "falls back to GitHub Releases API when repo.json fails", %{tmp_dir: dir} do
      plug = fn conn ->
        case conn.host do
          "packages.mingacode.dev" ->
            Plug.Conn.send_resp(conn, 503, "unavailable")

          "api.github.com" ->
            Req.Test.json(conn, [
              %{"tag_name" => "v0.1.0-dev.99", "draft" => true},
              %{"tag_name" => "v0.1.0-dev.12", "draft" => false},
              %{"tag_name" => "v0.1.0-dev.11", "draft" => false}
            ])
        end
      end

      assert {:update_available, info} =
               UpdateCheck.check(base_opts(dir, plug: plug))

      assert info.latest_version == "0.1.0-dev.12"
    end

    test "fails silently without corrupting existing cache when all endpoints fail", %{
      tmp_dir: dir
    } do
      cache_file = Path.join(dir, "update_check.json")

      existing = %{
        last_checked_at: 1_700_000_000,
        latest_version: "0.1.0-dev.9",
        notified_version: "0.1.0-dev.9"
      }

      :ok = UpdateCheck.write_cache(cache_file, existing)

      plug = fn conn -> Plug.Conn.send_resp(conn, 500, "error") end

      assert :error == UpdateCheck.check(base_opts(dir, plug: plug))
      assert UpdateCheck.read_cache(cache_file) == existing
    end

    test "handles transport exceptions silently" do
      fetcher = fn _opts -> raise RuntimeError, "network unreachable" end
      assert {:error, _reason} = UpdateCheck.fetch_latest_version(fetcher: fetcher)
    end
  end

  describe "platform upgrade commands" do
    test "formats macOS Homebrew formula and cask commands" do
      assert UpdateCheck.upgrade_command(os_type: {:unix, :darwin}, backend: :headless, env: %{}) ==
               "brew upgrade minga"

      assert UpdateCheck.upgrade_command(os_type: {:unix, :darwin}, backend: :gui, env: %{}) ==
               "brew upgrade --cask minga-mac"

      assert UpdateCheck.upgrade_command(
               os_type: {:unix, :darwin},
               backend: :headless,
               env: %{"RELEASE_NAME" => "minga_macos"}
             ) == "brew upgrade --cask minga-mac"
    end

    test "formats Linux package manager commands from os-release metadata" do
      ubuntu = "ID=ubuntu\nID_LIKE=debian\n"
      fedora = "ID=fedora\n"
      arch = "ID=omarchy\nID_LIKE=arch\n"
      unknown = "ID=alpine\n"

      assert UpdateCheck.upgrade_command(
               os_type: {:unix, :linux},
               backend: :headless,
               os_release: ubuntu
             ) == "sudo apt update && sudo apt install minga-headless"

      assert UpdateCheck.upgrade_command(
               os_type: {:unix, :linux},
               backend: :gtk,
               os_release: ubuntu
             ) == "sudo apt update && sudo apt install minga"

      assert UpdateCheck.upgrade_command(
               os_type: {:unix, :linux},
               backend: :headless,
               os_release: fedora
             ) == "sudo dnf upgrade minga-headless"

      assert UpdateCheck.upgrade_command(
               os_type: {:unix, :linux},
               backend: :headless,
               os_release: arch
             ) == "sudo pacman -Syu minga-headless"

      assert UpdateCheck.upgrade_command(
               os_type: {:unix, :linux},
               backend: :headless,
               os_release: unknown
             ) == "Download the latest release from https://github.com/getminga/minga/releases"
    end
  end
end
