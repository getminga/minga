defmodule Minga.DoneGateTest do
  # System.cmd launches shell commands and Git in isolated temporary repositories.
  use ExUnit.Case, async: false

  alias Minga.Test.TempDir

  @moduletag :heavy
  @moduletag timeout: 60_000
  @root Path.expand("../..", __DIR__)
  @git_env [
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_AUTHOR_NAME", "Gate Test"},
    {"GIT_AUTHOR_EMAIL", "gate@example.com"},
    {"GIT_COMMITTER_NAME", "Gate Test"},
    {"GIT_COMMITTER_EMAIL", "gate@example.com"},
    {"CREDO_CHANGED_BASE_REF", "main"}
  ]

  setup_all do
    root = TempDir.create!()
    template = Path.join(root, "template")
    swift_bin = Path.join(root, "swift-bin")
    build_fixture!(template)
    install_swift_tools!(swift_bin)
    {:ok, root: root, template: template, swift_bin: swift_bin}
  end

  setup %{root: root, template: template, swift_bin: swift_bin} = ctx do
    dir = Path.join(root, "test-#{System.unique_integer([:positive])}")
    File.cp_r!(template, dir)
    bin = Path.join(dir, "bin")
    path = if ctx[:swift_tools], do: "#{swift_bin}:#{bin}", else: bin
    {:ok, dir: dir, env: [{"PATH", path}]}
  end

  defp build_fixture!(dir) do
    File.mkdir_p!(Path.join(dir, "scripts/lib"))

    for path <- [
          "scripts/lint",
          "scripts/credo_changed",
          "scripts/test_macos_unit",
          "scripts/xcode_build_settings.py",
          "scripts/lib/changed_files.sh"
        ] do
      File.cp!(Path.join(@root, path), Path.join(dir, path))
    end

    File.cp!(Path.join(@root, ".tool-versions"), Path.join(dir, ".tool-versions"))
    git!(dir, ["-c", "init.templateDir=", "init", "-b", "main"])
    git!(dir, ["config", "core.hooksPath", "/dev/null"])
    write!(dir, ".gitignore", "bin/\nresults/\n")
    write!(dir, "lib/deleted.ex", "baseline\n")
    write!(dir, "macos/source.swift", "baseline\n")
    write!(dir, "docs/protocol_schema.toml", "baseline\n")
    install_site!(dir)

    for path <- [
          "macos/Sources/AccountingFixture.swift",
          "macos/TestSupport/AccountingFixture.swift",
          "macos/.generated/AccountingFixture.swift",
          "macos/Packages/MingaProtocol/Package.swift",
          "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolOpcodes.generated.swift",
          "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolEnums.generated.swift",
          "macos/Packages/MingaRustCore/Package.swift",
          "macos/Packages/MingaRustCore/Sources/AccountingFixture.swift",
          "rust/target/release/libminga_macos_core.a",
          "macos/project.yml",
          "macos/Minga.xcodeproj/project.pbxproj"
        ] do
      write!(dir, path, "Synthetic native accounting fixture, not UI evidence.\n")
    end

    commit!(dir)
    git!(dir, ["checkout", "-b", "feature"])

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for command <- ~w(bash git awk tr mktemp date cat rm mkdir grep jq) do
      File.ln_s!(System.find_executable(command), Path.join(bin, command))
    end

    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable)"])
    File.ln_s!(String.trim(python), Path.join(bin, "python3"))

    executable!(bin, "elixir", "printf '%s\\n' '#{System.version()}'")

    executable!(bin, "mix", """
    case "$1" in
      compile) exit "${COMPILE_EXIT:-0}" ;;
      test.llm)
        if [ "${EXPECT_PROTOCOL_READY:-0}" = "1" ] && [ ! -f results/protocol-ready ]; then
          echo 'ExUnit started before protocol codegen finished'
          exit 65
        fi
        echo 'ExUnit failure detail'
        exit "${TEST_EXIT:-0}"
        ;;
      protocol.gen)
        echo 'protocol generation diagnostic'
        if [ "${PROTOCOL_EXIT:-0}" = "0" ]; then
          : > results/protocol-ready
        fi
        exit "${PROTOCOL_EXIT:-0}"
        ;;
      swift.build) echo 'The native gate must not build the app twice'; exit 65 ;;
    esac
    """)
  end

  test "both change formats include all four sources and preserve unusual paths", %{dir: dir} do
    write!(dir, "lib/branch.ex", "branch\n")
    commit!(dir)
    git!(dir, ["checkout", "main"])
    write!(dir, "base-only.txt", "not a feature change\n")
    commit!(dir)
    git!(dir, ["checkout", "feature"])
    File.rm!(Path.join(dir, "lib/deleted.ex"))
    git!(dir, ["add", "-u"])
    write!(dir, ".tool-versions", "unstaged\n")
    write!(dir, "macos/naïve name.swift", "untracked\n")
    write!(dir, "lib/line\nbreak.ex", "untracked\n")

    {nul, 0} = shell(dir, "source scripts/lib/changed_files.sh; changed_files_z")

    {lines, 0} =
      shell(dir, """
      source scripts/lib/changed_files.sh
      paths=$(changed_files) &&
        elixir_changed "$paths" &&
        macos_changed "$paths" &&
        ! macos_changed 'macos-not-relevant.swift' &&
        elixir_changed 'docs/protocol_schema.toml' &&
        macos_changed 'docs/protocol_schema.toml' &&
        printf '%s\\n' "$paths"
      """)

    assert MapSet.new(String.split(nul, <<0>>, trim: true)) ==
             MapSet.new([
               "lib/branch.ex",
               "lib/deleted.ex",
               ".tool-versions",
               "macos/naïve name.swift",
               "lib/line\nbreak.ex"
             ])

    assert lines == String.replace(nul, <<0>>, "\n")
  end

  test "base override works and an invalid base fails instead of omitting changes", %{dir: dir} do
    write!(dir, "lib/branch.ex", "branch\n")
    commit!(dir)

    assert {"", 0} =
             shell(dir, "source scripts/lib/changed_files.sh; changed_files", [
               {"CREDO_CHANGED_BASE_REF", "HEAD"}
             ])

    for command <- [
          "source scripts/lib/changed_files.sh; changed_files",
          "scripts/credo_changed",
          "scripts/lint done"
        ] do
      {output, status} = shell(dir, command, [{"CREDO_CHANGED_BASE_REF", "missing-base"}])
      assert status != 0
      assert output =~ "Could not determine changed files against missing-base"
    end
  end

  test "renames out of macOS inputs retain both old and new paths", %{dir: dir} do
    renames = [
      {"macos/source.swift", "moved.swift"},
      {"docs/protocol_schema.toml", "schema.toml"}
    ]

    for {source, destination} <- renames do
      File.rename!(Path.join(dir, source), Path.join(dir, destination))
    end

    git!(dir, ["add", "-A"])
    expected = MapSet.new(Enum.flat_map(renames, &Tuple.to_list/1))

    for base <- ["HEAD", "HEAD~1"] do
      if base == "HEAD~1", do: git!(dir, ["commit", "-m", "rename files"])

      {paths, 0} =
        shell(dir, "source scripts/lib/changed_files.sh; changed_files_z", [
          {"CREDO_CHANGED_BASE_REF", base}
        ])

      assert MapSet.new(String.split(paths, <<0>>, trim: true)) == expected
    end
  end

  test "full lint does not need a comparison base", ctx do
    {output, 0} =
      shell(ctx.dir, "scripts/lint full", [
        {"CREDO_CHANGED_BASE_REF", "missing-base"} | ctx.env
      ])

    assert output =~ "[pass] compile"
    assert output =~ "[pass] dialyzer"
    assert output =~ "[pass] reach"
    refute output =~ "Could not determine changed files"
  end

  test "gate preserves failures while running independent stages and explicitly skipping Swift",
       ctx do
    write!(ctx.dir, "lib/change.ex", "changed\n")
    {output, 1} = gate(ctx, [{"COMPILE_EXIT", "1"}, {"TEST_EXIT", "1"}])

    assert output =~ "[FAIL] compile"
    assert output =~ "[FAIL] test.llm"
    assert output =~ "ExUnit failure detail"
    assert output =~ "[skip] dialyzer"
    assert output =~ "compile failed"
    assert output =~ "[skip] swift.test"
    assert output =~ "no macOS-relevant file changed"
    refute output =~ "All local review checks passed"
  end

  test "macOS changes explicitly skip the native check without xcodebuild", ctx do
    write!(ctx.dir, "macos/project.yml", "changed\n")
    {output, 0} = gate(ctx)
    assert output =~ "[skip] swift.test"
  end

  @tag :swift_tools
  test "a protocol schema change generates inputs before ExUnit and builds the app once", ctx do
    write!(ctx.dir, "docs/protocol_schema.toml", "changed\n")
    scripts = Path.join(ctx.dir, "scripts")
    runner = Path.join(scripts, "test_macos_unit")
    File.rename!(runner, runner <> ".real")

    executable!(scripts, "test_macos_unit", """
    test -f results/protocol-ready &&
      test "$MINGA_APP_PROTOCOL_PREGENERATED" = 1 &&
      exec "$0.real" "$@"
    """)

    {output, 0} = gate(ctx, [{"EXPECT_PROTOCOL_READY", "1"}])
    assert output =~ "[pass] test.llm"
    assert output =~ "[pass] swift.test"

    bundle =
      Path.join(
        ctx.dir,
        "macos/DerivedData/Build/Products/Debug/MingaTestHost.app/Contents/PlugIns/MingaHostedTests.xctest"
      )

    assert File.dir?(bundle)
    assert %{"success" => true, "actions" => [_, _, _, _, _, geometry]} = native_results(ctx.dir)
    assert geometry["command"] == []
  end

  @tag :swift_tools
  test "Swift failures report qualified names for a bundle and retain logs when a launch produces no bundle",
       ctx do
    {output, 1} = native_runner(ctx, [{"SWIFT_EXIT", "65"}, {"NO_HOSTED_RESULT", "1"}])

    evidence = native_results(ctx.dir)
    [ordinary, _layout, policy, replay | _] = evidence["actions"]
    results_dir = Path.join(ctx.dir, "results/native-unit")
    bundle = Path.join(results_dir, ordinary["result_bundle"])
    log = Path.join(results_dir, ordinary["log"])
    assert output =~ "xcresult: #{bundle}"
    assert output =~ "RenderingTests/testCaret()"
    refute output =~ "testPassing"
    refute output =~ "NOISY"
    assert File.dir?(bundle)
    assert File.read!(log) =~ "NOISY TEST OUTPUT"

    assert policy["executed"]
    assert policy["exit_code"] == 65
    refute replay["executed"]

    for action <- [policy, replay] do
      refute File.exists?(Path.join(results_dir, action["result_bundle"]))
    end

    reason = "No xcresult bundle was produced; inspect the retained test log"
    assert reason in policy["validation_errors"]

    [_, policy_and_replay] = String.split(output, "FAIL focus-policy: xcresult:", parts: 2)
    [policy_output, _] = String.split(policy_and_replay, "FAIL focus-replay: xcresult:", parts: 2)
    policy_log = Path.join(results_dir, policy["log"])
    assert policy_output =~ "Test log: #{policy_log}"
    assert policy_output =~ reason
    assert File.read!(policy_log) =~ "NOISY TEST OUTPUT"

    refute evidence["success"]
  end

  @tag :swift_tools
  test "Swift protocol generation failure stops before Xcode and retains the diagnostic", ctx do
    write!(ctx.dir, "docs/protocol_schema.toml", "changed\n")
    {output, 1} = gate(ctx, [{"PROTOCOL_EXIT", "65"}])
    assert output =~ "[FAIL] swift.test"
    assert output =~ "Swift protocol generation failed"

    assert File.read!(Path.join(ctx.dir, "results/swift-protocol.log")) =~
             "protocol generation diagnostic"

    refute File.exists?(Path.join(ctx.dir, "results/native-unit/results.json"))
  end

  @tag :swift_tools
  test "artifact setup failure preserves earlier stage failures", ctx do
    write!(ctx.dir, "macos/project.yml", "changed\n")

    {output, status} =
      gate(ctx, [
        {"MINGA_DONE_DIR", Path.join(ctx.dir, ".tool-versions")},
        {"TEST_EXIT", "1"}
      ])

    assert status != 0
    assert output =~ "[FAIL] test.llm"
    assert output =~ "ExUnit failure detail"
    assert output =~ "[FAIL] swift.test"
  end

  @tag :swift_tools
  test "a failed unit build retains its diagnostic log and leaves all test runners unexecuted",
       ctx do
    write!(ctx.dir, "macos/project.yml", "changed\n")
    {output, 1} = gate(ctx, [{"HOSTED_BUILD_EXIT", "65"}])
    evidence = native_results(ctx.dir)
    [ordinary, layout, policy, replay, transcript_copy, geometry] = evidence["actions"]
    assert output =~ "[FAIL] swift.test"
    assert output =~ "Unit build-for-testing exited 65"

    assert File.read!(
             Path.join([ctx.dir, "results/native-unit", evidence["build"]["build"]["log"]])
           ) =~
             "native linker failure"

    assert geometry["success"]
    assert ["xcodebuild", "build" | _] = geometry["command"]
    assert policy["execution_identity"]["build"]["exit_code"] == 65

    for action <- [ordinary, layout, policy, replay, transcript_copy] do
      refute action["success"]
      refute action["executed"]
      assert action["exit_code"] == 125
      assert action["summary"] == nil
      assert action["tests"] == nil
    end

    refute evidence["success"]
  end

  @tag :swift_tools
  test "a failed isolated layout launch fails the native runner but retains the other results",
       ctx do
    {output, 1} = native_runner(ctx, [{"ISOLATED_LAYOUT_EXIT", "65"}])
    evidence = native_results(ctx.dir)
    [ordinary, layout, policy, replay, transcript_copy, geometry] = evidence["actions"]
    assert output =~ "FAIL isolated-layout: xcresult:"
    assert layout["executed"]
    assert layout["exit_code"] == 65
    refute layout["success"]
    refute evidence["success"]
    assert Enum.all?([ordinary, policy, replay, transcript_copy, geometry], & &1["success"])
  end

  test "site-only changes skip Elixir and Swift gates and run site checks", ctx do
    write!(ctx.dir, "wrangler.jsonc", "{\"name\":\"mingacode-site\"}\n")
    {output, 0} = gate(ctx)

    assert output =~ "[skip] format"
    assert output =~ "[skip] credo"
    assert output =~ "[skip] ex-dna"
    assert output =~ "[skip] compile"
    assert output =~ "[skip] dialyzer"
    assert output =~ "[skip] reach"
    assert output =~ "[skip] test.llm"
    assert output =~ "site-only changes"
    assert output =~ "[pass] site.test"
    assert output =~ "[pass] site"
    assert output =~ "[skip] swift.test"
  end

  test "site check failures fail the gate on site-only changes", ctx do
    write!(ctx.dir, "site/index.html", "<html></html>\n")
    {output, 1} = gate(ctx, [{"SITE_CHECK_EXIT", "1"}])

    assert output =~ "[skip] test.llm"
    assert output =~ "[FAIL] site"
    assert output =~ "broken site link"
    refute output =~ "All local review checks passed"
  end

  test "mixed site and Elixir changes run both Elixir and site gates", ctx do
    write!(ctx.dir, "site/index.html", "<html></html>\n")
    write!(ctx.dir, "lib/change.ex", "changed\n")
    {output, 0} = gate(ctx)

    assert output =~ "[pass] format"
    assert output =~ "[pass] compile"
    assert output =~ "[pass] test.llm"
    assert output =~ "[pass] site.test"
    assert output =~ "[pass] site"
  end

  test "serial mode runs lint checks synchronously via --serial and MINGA_LINT_SERIAL", ctx do
    write!(ctx.dir, "lib/change.ex", "changed\n")

    {output, 0} =
      command(ctx.dir, Path.join(ctx.dir, "scripts/lint"), ["--serial", "fast"], ctx.env)

    assert output =~ "[pass] format"
    assert output =~ "[pass] credo"
    assert output =~ "[pass] ex-dna"
    assert output =~ "[pass] compile"
    assert output =~ "[pass] dialyzer"
    assert output =~ "[pass] reach"
    assert output =~ "fast lint checks passed"

    {env_output, 0} =
      command(
        ctx.dir,
        Path.join(ctx.dir, "scripts/lint"),
        ["fast"],
        [{"MINGA_LINT_SERIAL", "1"} | ctx.env]
      )

    assert env_output =~ "fast lint checks passed"
  end

  defp install_site!(dir) do
    write!(dir, "test/scripts/check_site_links_test.py", """
    import unittest

    class StubSiteLinksTest(unittest.TestCase):
        def test_ok(self):
            self.assertTrue(True)
    """)

    build_script = Path.join(dir, "scripts/build_site.sh")
    write!(dir, "scripts/build_site.sh", "#!/usr/bin/env bash\nmkdir -p \"$1\"\n")
    File.chmod!(build_script, 0o755)

    write!(dir, "scripts/check_site_links.py", """
    import os, sys
    if os.environ.get("SITE_CHECK_EXIT", "0") != "0":
        print("broken site link", file=sys.stderr)
        sys.exit(int(os.environ["SITE_CHECK_EXIT"]))
    """)
  end

  defp install_swift_tools!(bin) do
    File.mkdir_p!(bin)
    fixture = Path.join(bin, "native-approval-geometry-fixture")
    File.cp!(Path.join(@root, "test/fixtures/native_approval_geometry_observer.py"), fixture)
    File.chmod!(fixture, 0o755)

    python = ~S"""
    import json, os, plistlib, shutil, sys
    from pathlib import Path
    args = sys.argv[1:]
    derived = Path(args[args.index("-derivedDataPath") + 1]) if "-derivedDataPath" in args else Path.cwd() / "DerivedData"
    products = derived / "Build/Products"
    host = products / "Debug/MingaTestHost.app/Contents/MacOS/MingaTestHost"
    approval_host = products / "Debug/MingaApprovalHost.app/Contents/MacOS/MingaApprovalHost"
    bare_bundle = products / "Debug/MingaTests.xctest"
    hosted_bundle = products / "Debug/MingaTestHost.app/Contents/PlugIns/MingaHostedTests.xctest"
    def build_geometry_products():
        observer = products / "Debug/minga-approval-geometry"
        observer.parent.mkdir(parents=True, exist_ok=True)
        fixture = Path(__file__).with_name("native-approval-geometry-fixture")
        shutil.copyfile(fixture, observer)
        observer.chmod(0o755)
        approval_host.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(fixture, approval_host)
        approval_host.chmod(0o755)
        framework = products / "Debug/MingaUI.framework"
        framework.mkdir(exist_ok=True)
        (framework / "AccountingFixture").touch()

    if "MingaApprovalGeometry" in args and "-showBuildSettings" not in args:
        build_geometry_products()
        sys.exit(0)
    if "-showBuildSettings" in args:
        if "build-for-testing" not in args:
            print(json.dumps([{"target":"Minga","action":"build","buildSettings":{}}]))
            sys.exit(0)
        print(json.dumps([
            {"target":"MingaTests","buildSettings":{"TARGET_BUILD_DIR":str(bare_bundle.parent),"FULL_PRODUCT_NAME":bare_bundle.name}},
            {"target":"MingaHostedTests","buildSettings":{"TEST_HOST":str(host),"BUNDLE_LOADER":str(host),"TARGET_BUILD_DIR":str(hosted_bundle.parent),"FULL_PRODUCT_NAME":hosted_bundle.name}},
        ]))
        sys.exit(0)
    if "build-for-testing" in args:
        status = int(os.environ.get("HOSTED_BUILD_EXIT", "0"))
        if status == 0:
            build_geometry_products()
            bare_bundle.mkdir(parents=True, exist_ok=True)
            hosted_bundle.mkdir(parents=True, exist_ok=True)
            host.parent.mkdir(parents=True, exist_ok=True)
            host.touch()
            bare_target = {"BlueprintName":"MingaTests","TestHostPath":"__PLATFORMS__/MacOSX.platform/Developer/Library/Xcode/Agents/xctest","TestBundlePath":"__TESTROOT__/Debug/MingaTests.xctest","EnvironmentVariables":{"MINGA_TEST_PRODUCTION_APP_PATH":"__TESTROOT__/Debug/Minga.app"}}
            hosted_target = {"BlueprintName":"MingaHostedTests","IsAppHostedTestBundle":True,"TestHostPath":"__TESTROOT__/Debug/MingaTestHost.app","TestBundlePath":"__TESTHOST__/Contents/PlugIns/MingaHostedTests.xctest","EnvironmentVariables":{"MINGA_TEST_PRODUCTION_APP_PATH":"__TESTROOT__/Debug/Minga.app"}}
            (products / "MingaUnitTests_macosx.xctestrun").write_bytes(plistlib.dumps({"__xctestrun_metadata__":{"FormatVersion":1},"MingaTests":bare_target,"MingaHostedTests":hosted_target}))
        else:
            print("native linker failure")
        sys.exit(status)
    layout = any(arg.startswith("-only-testing:MingaTests/") for arg in args)
    bare = layout or "-only-testing:MingaTests" in args
    if "test-without-building" in args:
        if bare and not bare_bundle.is_dir():
            print("Missing bare test product")
            sys.exit(70)
        if bare:
            cases = json.loads((Path(__file__).parent / "xcresults/isolated-layout/tests.json").read_text())["testNodes"][0]["children"]
            suites = {case["nodeIdentifier"].split("/")[0] for case in cases}
            prefix = "-only-testing:" if layout else "-skip-testing:"
            expected = {f"{prefix}MingaTests/{suite}" for suite in suites}
            if not layout:
                expected.add("-only-testing:MingaTests")
            selectors = {arg for arg in args if arg.startswith(("-only-testing:MingaTests", "-skip-testing:MingaTests"))}
            if selectors != expected:
                print(f"Unexpected bare selectors: missing={sorted(expected - selectors)}, extra={sorted(selectors - expected)}")
                sys.exit(70)
        if not bare and (not hosted_bundle.is_dir() or not host.is_file()):
            print("Missing hosted test product")
            sys.exit(70)
    print("NOISY TEST OUTPUT")
    policy = "-only-testing:MingaHostedTests/EditorFocusPolicyTests" in args
    if bare:
        print("xctest[4100:123] native runtime")
    else:
        pid = 4101 if policy else 4102
        print(f"[MingaTestHost] didFinishLaunching pid={pid} bundle=com.minga.test-host executable={host}")
        print(f"[Focus application native fixture] startup pid={pid}")
    if bare or os.environ.get("NO_HOSTED_RESULT") != "1":
        Path(args[args.index("-resultBundlePath") + 1]).mkdir(parents=True)
    status = int(os.environ.get("ISOLATED_LAYOUT_EXIT" if layout else "SWIFT_EXIT", os.environ.get("SWIFT_EXIT", "0")))
    sys.exit(status)
    """

    executable!(bin, "xcodebuild", python, "#!/usr/bin/env python3")

    executable!(bin, "xcrun", ~S"""
    bundle=${!#}
    action=${bundle##*/}
    action=${action%.xcresult}
    if [[ $action == ordinary && ${SWIFT_EXIT:-0} != 0 ]]; then
      action=ordinary-failed
    fi

    kind=tests
    if [[ $4 == summary ]]; then
      kind=summary
    fi
    exec cat "${0%/*}/xcresults/$action/$kind.json"
    """)

    write_xcresult_fixtures!(bin)
  end

  defp write_xcresult_fixtures!(bin) do
    policy =
      Enum.map(
        ~w(pickerBeforeKeyWindow promptAfterNativeModal inlineHierarchyRebuild keyframeRestoresOwner
           nativeFieldDefersOwner dismantlingFieldAppliesPendingOwner markedTextDefersOwner
           lifecycleAppliesOnlyDecodedOwner
           inlineStemSelectionPrecedesTyping productionInlineRebuildDoesNotCommit productionFieldsRegisterAfterLateInjection
           actMenuReclaimsAndReturnsQueryFocus hoverSelectionHandsOffToFind pendingPasteWaitsAcrossFocus),
        &test_case("EditorFocusPolicyTests/#{&1}()")
      )

    arguments =
      for name <- ~w(picker_open_close search_open_close rename_confirm rename_cancel
                     agent_toggle reattach_keyframe hover_and_empty) do
        %{nodeType: "Arguments", name: name, result: "Passed"}
      end

    replay = [
      test_case("FocusReplayWindowTests/corpusIsEnumerated()"),
      Map.put(test_case("FocusReplayWindowTests/replay(_:)"), :children, arguments)
    ]

    write_xcresult!(bin, "focus-policy", policy, "EditorFocusPolicyTests")
    write_xcresult!(bin, "focus-replay", replay, "FocusReplayWindowTests")

    transcript_copy =
      Enum.map(
        ~w(multilineCodeBlockSelectionCopiesNewlines transcriptCopyMatchesContextMenu transcriptSelectionHandsOffCleanly transcriptSelectionReleasesOnKeyAndDeselect),
        &test_case("AgentTranscriptCopyTests/#{&1}()")
      )

    write_xcresult!(bin, "transcript-copy", transcript_copy, "AgentTranscriptCopyTests")

    layouts =
      for suite <-
            ~w(AgentChatViewTests AgentConversationListInvalidationTests AgentQuestionCardTests AgentQueueTests AgentWorkspaceNarrowLayoutTests ChromeTokenGuardrailTests EditorAccessibilityTests GUIObservationGuardrailTests HomeHubViewTests RendererResidentSliceTests SidebarContainerViewTests TemporalOffscreenMetalTests TitleBarTests WhichKeyOverlayViewTests) do
        test_case("#{suite}/layout()")
      end

    write_xcresult!(bin, "isolated-layout", layouts)

    packages =
      for suite <- [
            "Latency Recorder",
            "Native render performance gate",
            "Protocol Schema: Swift Constants Match",
            "Render performance comparator",
            "Semantic Protocol Types",
            "Core committed state",
            "Inbound framer and settlement",
            "Prepared packets",
            "MingaRustCore integration"
          ] do
        %{
          nodeType: "Test Suite",
          name: suite,
          result: "Passed",
          children: [test_case("testPassing()")]
        }
      end

    write_xcresult!(
      bin,
      "ordinary",
      [test_case("RenderingTests/testCaret()"), test_case("RenderingTests/testPassing()")] ++
        packages
    )

    write_xcresult!(bin, "ordinary-failed", [
      test_case("RenderingTests/testCaret()", "Failed"),
      test_case("RenderingTests/testPassing()")
    ])
  end

  defp test_case(identifier, result \\ "Passed"),
    do: %{nodeType: "Test Case", nodeIdentifier: identifier, result: result}

  defp write_xcresult!(bin, name, cases, identifier \\ nil) do
    total = length(cases)
    failed = Enum.count(cases, &(&1.result == "Failed"))
    result = if failed == 0, do: "Passed", else: "Failed"
    suite = %{nodeType: "Test Suite", result: result, children: cases}
    suite = if identifier, do: Map.put(suite, :nodeIdentifier, identifier), else: suite

    summary = %{
      totalTestCount: total,
      passedTests: total - failed,
      failedTests: failed,
      result: result
    }

    write!(bin, "xcresults/#{name}/summary.json", Jason.encode!(summary))
    write!(bin, "xcresults/#{name}/tests.json", Jason.encode!(%{testNodes: [suite]}))
  end

  defp native_results(dir) do
    dir
    |> Path.join("results/native-unit/results.json")
    |> File.read!()
    |> Jason.decode!()
  end

  defp gate(ctx, extra_env \\ []) do
    command(ctx.dir, Path.join(ctx.dir, "scripts/lint"), ["done"], [
      {"MINGA_DONE_DIR", Path.join(ctx.dir, "results")} | extra_env ++ ctx.env
    ])
  end

  defp native_runner(ctx, env) do
    command(
      ctx.dir,
      Path.join(ctx.dir, "scripts/test_macos_unit"),
      ["--output-dir", Path.join(ctx.dir, "results/native-unit")],
      [{"MINGA_APP_PROTOCOL_PREGENERATED", "1"} | env ++ ctx.env]
    )
  end

  defp shell(dir, script, env \\ []) do
    command(dir, "bash", ["-o", "pipefail", "-c", script], env)
  end

  defp command(dir, executable, args, env) do
    System.cmd(executable, args,
      cd: dir,
      env: Map.to_list(Map.merge(Map.new(@git_env), Map.new(env))),
      stderr_to_stdout: true
    )
  end

  defp executable!(bin, name, body, shebang \\ "#!/usr/bin/env bash") do
    path = Path.join(bin, name)
    File.write!(path, "#{shebang}\n#{body}\n")
    File.chmod!(path, 0o755)
  end

  defp write!(dir, path, content) do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp commit!(dir) do
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "--allow-empty", "-m", "fixture"])
  end

  defp git!(dir, args) do
    {output, status} = System.cmd("git", args, cd: dir, env: @git_env, stderr_to_stdout: true)
    assert status == 0, output
  end
end
