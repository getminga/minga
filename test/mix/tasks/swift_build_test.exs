defmodule Mix.Tasks.Swift.BuildTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Swift.Build

  describe "build_xcodebuild_args/3" do
    test "defaults to macos/DerivedData with index store disabled, P-core job cap, and local CAS" do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "minga-swift-build-test-#{System.unique_integer([:positive])}"
        )

      env = %{"XDG_CACHE_HOME" => tmp}

      args =
        Build.build_xcodebuild_args([], env,
          create_dir: false,
          os_type: {:unix, :darwin},
          perf_cores: 4,
          total_cores: 8
        )

      assert "-derivedDataPath" in args
      assert "macos/DerivedData" in args
      assert "COMPILER_INDEX_STORE_ENABLE=NO" in args
      assert ["-jobs", "4"] == Enum.slice(args, Enum.find_index(args, &(&1 == "-jobs")), 2)
      assert "COMPILATION_CACHE_ENABLE_CACHING=YES" in args
      assert "COMPILATION_CACHE_CAS_PATH=#{Path.join([tmp, "minga", "xcode-cas"])}" in args
    end

    test "skips CAS and job cap in CI and respects XCODE_XCCONFIG_FILE" do
      ci_args =
        Build.build_xcodebuild_args([], %{"CI" => "true"},
          create_dir: false,
          os_type: {:unix, :darwin},
          perf_cores: 4,
          total_cores: 8
        )

      refute "-jobs" in ci_args
      refute Enum.any?(ci_args, &String.starts_with?(&1, "COMPILATION_CACHE_"))

      xcconfig_args =
        Build.build_xcodebuild_args([], %{"XCODE_XCCONFIG_FILE" => "/tmp/ci.xcconfig"},
          create_dir: false,
          os_type: {:unix, :darwin},
          perf_cores: 4,
          total_cores: 8
        )

      refute Enum.any?(xcconfig_args, &String.starts_with?(&1, "COMPILATION_CACHE_"))
      assert "-jobs" in xcconfig_args
    end

    test "honors explicit overrides and leaves query invocations untouched" do
      args =
        Build.build_xcodebuild_args(
          ["--", "-project", "macos/Minga.xcodeproj", "-scheme", "Minga", "build"],
          %{"MINGA_XCODEBUILD_JOBS" => "auto", "MINGA_XCODE_CAS_DIR" => "off"},
          create_dir: false,
          os_type: {:unix, :darwin},
          perf_cores: 4,
          total_cores: 8
        )

      assert "COMPILER_INDEX_STORE_ENABLE=NO" in args
      refute "-jobs" in args
      refute Enum.any?(args, &String.starts_with?(&1, "COMPILATION_CACHE_"))

      assert ["-version"] ==
               Build.build_xcodebuild_args(["--", "-version"], %{}, create_dir: false)
    end
  end

  describe "build_command/4" do
    test "wraps xcodebuild with lockf -k outside CI and skips lock in CI, opt-out, or queries" do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "minga-swift-lock-test-#{System.unique_integer([:positive])}"
        )

      env = %{"XDG_CACHE_HOME" => tmp}
      expected_lock = Path.join([tmp, "minga", "xcodebuild.lock"])

      assert {"/usr/bin/lockf", ["-k", ^expected_lock, "/usr/bin/xcodebuild" | _]} =
               Build.build_command("/usr/bin/xcodebuild", [], env,
                 create_dir: false,
                 lockf: "/usr/bin/lockf",
                 os_type: {:unix, :darwin},
                 perf_cores: 4,
                 total_cores: 8
               )

      assert {"/usr/bin/xcodebuild", _} =
               Build.build_command("/usr/bin/xcodebuild", [], %{"CI" => "true"},
                 create_dir: false,
                 lockf: "/usr/bin/lockf"
               )

      assert {"/usr/bin/xcodebuild", _} =
               Build.build_command(
                 "/usr/bin/xcodebuild",
                 [],
                 %{"MINGA_XCODEBUILD_LOCK" => "off"},
                 create_dir: false,
                 lockf: "/usr/bin/lockf"
               )

      assert {"/usr/bin/xcodebuild", ["-version"]} =
               Build.build_command("/usr/bin/xcodebuild", ["--", "-version"], env,
                 create_dir: false,
                 lockf: "/usr/bin/lockf"
               )
    end
  end
end
