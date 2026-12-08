defmodule Minga.Remote.ReleaseResolverTest do
  use ExUnit.Case, async: true

  alias Minga.Remote.ReleaseResolver

  @moduletag :tmp_dir

  describe "validate_platform/1" do
    test "accepts supported linux glibc and macos arm64 targets" do
      assert :ok =
               ReleaseResolver.validate_platform(%{os: "linux", arch: "x86_64", libc: "glibc"})

      assert :ok =
               ReleaseResolver.validate_platform(%{os: "linux", arch: "aarch64", libc: "glibc"})

      assert :ok =
               ReleaseResolver.validate_platform(%{os: "macos", arch: "aarch64", libc: "system"})
    end

    test "rejects musl/Alpine and unsupported targets with OS, arch, and libc diagnostic" do
      platform = %{os: "linux", arch: "x86_64", libc: "musl"}

      assert {:error, {:unsupported_platform, ^platform}} =
               ReleaseResolver.validate_platform(platform)

      message = ReleaseResolver.format_unsupported_platform(platform)
      assert message =~ "os=linux"
      assert message =~ "arch=x86_64"
      assert message =~ "libc=musl"
    end
  end

  describe "select_asset_from_release/2" do
    test "matches rolling release asset and extracts sha256 digest" do
      sha = String.duplicate("c", 64)

      release = %{
        "tag_name" => "v0.1.0-dev.3442",
        "assets" => [
          %{
            "name" => "minga_0.1.0-dev.3442_linux_x86_64.tar.gz",
            "browser_download_url" => "https://example.com/linux.tar.gz",
            "digest" => "sha256:#{sha}"
          }
        ]
      }

      assert {:ok,
              %{
                version: "0.1.0-dev.3442",
                filename: "minga_0.1.0-dev.3442_linux_x86_64.tar.gz",
                url: "https://example.com/linux.tar.gz",
                sha256: ^sha
              }} =
               ReleaseResolver.select_asset_from_release(release, %{
                 os: "linux",
                 arch: "x86_64",
                 libc: "glibc"
               })
    end
  end

  describe "resolve/2 with local archive" do
    test "computes sha256 and reads version from start_erl.data", %{tmp_dir: dir} do
      minga_dir = Path.join([dir, "src", "minga", "releases"])
      File.mkdir_p!(minga_dir)
      File.write!(Path.join(minga_dir, "start_erl.data"), "16.0 0.9.1-dev.7")

      archive = Path.join(dir, "custom.tar.gz")
      {_, 0} = System.cmd("tar", ["-C", Path.join(dir, "src"), "-czf", archive, "minga"])

      {:ok, expected_sha} = ReleaseResolver.sha256_file(archive)

      assert {:ok,
              %{
                version: "0.9.1-dev.7",
                sha256: ^expected_sha,
                archive_path: ^archive
              }} =
               ReleaseResolver.resolve(
                 %{os: "linux", arch: "x86_64", libc: "glibc"},
                 archive: archive
               )

      assert {:error, {:sha256_mismatch, _}} =
               ReleaseResolver.resolve(
                 %{os: "linux", arch: "x86_64", libc: "glibc"},
                 archive: archive,
                 sha256: String.duplicate("0", 64)
               )
    end
  end

  describe "download_local/3" do
    test "verifies sha256 and removes file on mismatch", %{tmp_dir: dir} do
      payload = "tarball-bytes"
      expected_sha = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)

      assert {:ok, path} =
               ReleaseResolver.download_local("https://example.com/a.tar.gz", expected_sha,
                 tmp_dir: dir,
                 download_fun: fn _url, dest -> File.write(dest, payload) end
               )

      assert File.read!(path) == payload

      assert {:error, {:sha256_mismatch, _}} =
               ReleaseResolver.download_local(
                 "https://example.com/a.tar.gz",
                 String.duplicate("f", 64),
                 tmp_dir: dir,
                 download_fun: fn _url, dest -> File.write(dest, payload) end
               )
    end
  end
end
