Code.require_file(Path.expand("../../mix/release_erts.ex", __DIR__))
Code.require_file(Path.expand("../../mix/tasks/release.headless.ex", __DIR__))

defmodule Minga.ReleaseERTSTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]

  alias Minga.ReleaseERTS
  alias Mix.Tasks.Release.Headless

  @repo Path.expand("../..", __DIR__)
  @moduletag :tmp_dir
  @executables ~w(Install erts-17.1.2/bin/erl erts-17.1.2/bin/erlexec erts-17.1.2/bin/beam.smp)
  @files ~w(usr/include/ei.h usr/include/erl_nif.h usr/lib/libei.a erts-17.1.2/include/erl_nif.h lib/kernel-1/ebin/kernel.app lib/stdlib-1/ebin/stdlib.app lib/crypto-1/ebin/crypto.app lib/crypto-1/priv/lib/crypto.so)

  setup_all do
    # Synthetic runtime files below prove only the consumer filesystem boundary.

    manifest =
      Path.join(@repo, "scripts/release_erts_sources.json") |> File.read!() |> JSON.decode!()

    dir = Minga.Test.TempDir.create!()
    path = Path.join(dir, "receipt.json")
    target = native_target()
    root = "otp-29.1.3-#{target.os}-#{target.arch}"
    tree = Path.join(dir, "tree")
    write_fixture_tree!(tree, root)

    fixture = %{
      manifest: manifest,
      recipe_sha: sha(File.read!(Path.join(@repo, "scripts/build-release-erts.py")))
    }

    receipt = receipt(fixture, target, root)
    context = %{tmp_dir: dir, path: path, tree: tree, root: root, receipt: receipt}
    archive!(context)

    %{
      target: target,
      root: root,
      receipt: read_receipt(context),
      archive_bytes: File.read!(Path.join(dir, "erts.tar.gz"))
    }
  end

  setup %{tmp_dir: dir} do
    %{path: Path.join(dir, "receipt.json"), tree: Path.join(dir, "tree")}
  end

  defp write_fixture_tree!(tree, root) do
    for dir <- ~w(releases misc), do: File.mkdir_p!(Path.join([tree, root, dir]))

    for file <- @files ++ @executables do
      full = Path.join([tree, root, file])
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, "consumer filesystem fixture; not an OTP runtime\n")
      File.chmod!(full, if(file in @executables, do: 0o755, else: 0o644))
    end
  end

  test "supplies a fresh private ERTS path and complete OTP root only within the callback",
       context do
    write_fixture_tree!(context.tree, context.root)
    install_archive!(context)

    first =
      ReleaseERTS.with_verified_runtime(
        fn erts ->
          otp = Path.dirname(erts)
          parent = Path.dirname(otp)
          assert Path.type(erts) == :absolute
          assert Path.basename(erts) == "erts-17.1.2"
          assert File.ls!(parent) == [context.root]
          assert band(File.stat!(parent).mode, 0o777) == 0o700
          assert File.stat!(parent).uid == File.stat!(context.tmp_dir).uid

          staged_file = Path.join(otp, "usr/lib/libei.a")
          source_file = Path.join([context.tree, context.root, "usr/lib/libei.a"])
          File.write!(source_file, "mutated producer tree")
          assert File.read!(staged_file) =~ "consumer filesystem fixture"
          File.write!(staged_file, "mutated first extraction")

          ReleaseERTS.with_verified_runtime(
            fn other ->
              refute other == erts
              assert File.read!(staged_file) == "mutated first extraction"

              assert File.read!(Path.join(Path.dirname(other), "usr/lib/libei.a")) =~
                       "consumer filesystem fixture"
            end,
            receipt: context.path
          )

          assert File.dir?(erts)
          erts
        end,
        receipt: context.path
      )

    refute File.exists?(first |> Path.dirname() |> Path.dirname())
  end

  test "requires an explicit absolute receipt and rejects absent or malformed inputs", context do
    for path <- [nil, "", "receipt.json", Path.join(context.tmp_dir, "absent.json")] do
      assert_invalid_runtime(path)
    end

    File.write!(context.path, "{bad json")
    assert_invalid_runtime(context.path)
  end

  test "rejects nonnative receipts before invoking the callback", context do
    base = context.receipt
    other_arch = if context.target.arch == "aarch64", do: "x86_64", else: "aarch64"
    other_os = if context.target.os == "macos", do: "linux", else: "macos"

    for {key, other} <- [{"arch", other_arch}, {"os", other_os}] do
      write_receipt(context, Map.put(base, key, other))
      assert_invalid_runtime(context.path, "receipt target differs")
    end
  end

  test "rejects receipt target, version, source, recipe and ABI waivers", context do
    base = context.receipt

    {environment_error, abi_error} = native_receipt_errors(context.target.os)

    for {key, value, message} <- [
          {"version", 1, "unsupported source-build receipt"},
          {"kind", "precompiled", "unsupported source-build receipt"},
          {"arch", "wrong", "receipt target differs"},
          {"os", "wrong", "receipt target differs"},
          {"otp_version", "29.1.1", "receipt version pins differ"},
          {"erts_version", "17.1.0", "receipt version pins differ"},
          {"openssl_version", "3.5.1", "receipt version pins differ"},
          {"sources", %{}, "receipt source identities differ"},
          {"recipe_sha256", String.duplicate("0", 64), "producer recipe SHA256 differs"},
          {"checks", [], "missing completed qualification checks"},
          {"build_environment", %{}, environment_error},
          {"abi", %{}, abi_error},
          {"minimum_macos", "15.0", abi_error}
        ] do
      write_receipt(context, Map.put(base, key, value))
      assert_invalid_runtime(context.path, message)
    end
  end

  test "rejects changed toolchain identities and unbounded or missing observed facts", context do
    base = context.receipt

    keys =
      if context.target.os == "macos",
        do:
          ~w(kind host_arch developer_dir xcode_version xcode_build clang_version sdk_version host_os_version),
        else: ~w(kind host_arch os_id os_version glibc_version cc_version)

    for key <- keys, value <- ["", "different", nil, String.duplicate("x", 4097)] do
      changed = put_in(base, ["build_environment", key], value)
      # Observed version strings are facts, not another compiler allowlist.
      if value != "different" or
           key not in ~w(clang_version sdk_version host_os_version cc_version) do
        error =
          cond do
            key in ~w(clang_version sdk_version host_os_version cc_version) ->
              "missing bounded native tool fact #{key}"

            key in ~w(developer_dir xcode_version xcode_build) ->
              "macOS toolchain #{key} differs"

            true ->
              {error, _abi} = native_receipt_errors(context.target.os)
              error
          end

        write_receipt(context, changed)
        assert_invalid_runtime(context.path, error)
      end
    end
  end

  test "rejects special archive members, privileged modes and oversized expansion", context do
    for {type, size, mode} <- [
          {?1, 0, 0o644},
          {?2, 0, 0o644},
          {?3, 0, 0o644},
          {?4, 0, 0o644},
          {?6, 0, 0o644},
          {?0, 0, 0o4755},
          {?0, 1_073_741_825, 0o644}
        ] do
      archive = raw_member(context.root <> "/member", type, size, mode)
      File.write!(Path.join(context.tmp_dir, "erts.tar.gz"), :zlib.gzip(archive))
      update_archive_receipt!(context)
      assert_invalid_runtime(context.path)
    end
  end

  test "rejects altered archive identity, exact bytes and missing archive", context do
    archive = install_archive!(context)
    base = context.receipt

    for {key, value} <- [
          {"file", "../other.tar.gz"},
          {"root", "other"},
          {"bytes", 0},
          {"bytes", 2_147_483_649},
          {"bytes", base["archive"]["bytes"] + 1},
          {"sha256", String.duplicate("0", 64)}
        ] do
      write_receipt(context, put_in(base, ["archive", key], value))
      assert_invalid_runtime(context.path)
    end

    write_receipt(context, base)
    <<first, rest::binary>> = context.archive_bytes
    File.write!(archive, <<Bitwise.bxor(first, 1), rest::binary>>)
    assert_invalid_runtime(context.path, "archive SHA256 differs")
    File.rm!(archive)
    assert_invalid_runtime(context.path)
  end

  test "rejects unsafe paths, extra roots, duplicate members and invalid archives", context do
    for entries <- [
          [{String.to_charlist(context.root <> "/../outside"), "bad"}],
          [{~c"/absolute", "bad"}],
          [{~c"other/file", "bad"}],
          [
            {String.to_charlist(context.root <> "/file"), "a"},
            {String.to_charlist(context.root <> "/file"), "b"}
          ]
        ] do
      path = Path.join(context.tmp_dir, "erts.tar.gz")
      :ok = :erl_tar.create(String.to_charlist(path), entries, [:compressed])
      update_archive_receipt!(context)
      assert_invalid_runtime(context.path)
    end

    File.write!(Path.join(context.tmp_dir, "erts.tar.gz"), "not a tar archive")
    update_archive_receipt!(context)
    assert_invalid_runtime(context.path)
  end

  test "rejects an archive with a missing runtime library or a symbolic link", context do
    write_fixture_tree!(context.tree, context.root)

    otp = Path.join(context.tree, context.root)
    link = Path.join(otp, "usr/lib/link")
    File.ln_s!("libei.a", link)
    archive!(context)
    assert_invalid_runtime(context.path)
    File.rm!(link)

    File.rm!(Path.join(otp, "lib/crypto-1/priv/lib/crypto.so"))
    archive!(context)

    assert_invalid_runtime(
      context.path,
      "missing runtime library lib/crypto-*/priv/lib/crypto.so"
    )
  end

  test "the staged layout requires every runtime input and executable permissions", context do
    write_fixture_tree!(context.tree, context.root)
    parked = Path.join(context.tmp_dir, "runtime-input")

    for file <- @executables ++ @files do
      full = Path.join([context.tree, context.root, file])
      File.rename!(full, parked)

      if String.starts_with?(file, "lib/") do
        assert_raise Mix.Error, ~r/missing runtime library/, fn ->
          ReleaseERTS.verify_layout!(context.tree, context.root)
        end
      else
        assert %{path: ^full, reason: :enoent} =
                 assert_raise(File.Error, fn ->
                   ReleaseERTS.verify_layout!(context.tree, context.root)
                 end)
      end

      File.rename!(parked, full)
    end

    File.chmod!(Path.join([context.tree, context.root, "erts-17.1.2/bin/beam.smp"]), 0o644)

    assert_raise Mix.Error,
                 "Release ERTS: missing executable mode on erts-17.1.2/bin/beam.smp",
                 fn ->
                   ReleaseERTS.verify_layout!(context.tree, context.root)
                 end
  end

  test "rejects missing qualification and ABI evidence", context do
    base = context.receipt
    abi = base["abi"]
    {_environment, abi_error} = native_receipt_errors(context.target.os)

    waivers =
      if context.target.os == "linux" do
        [first | rest] = abi["external_dependencies"]

        [
          {"interpreter", "/tmp/libc-musl-helper.so", abi_error},
          {"interpreter", nil, abi_error},
          {"external_dependencies", [], :unambiguous},
          {"external_dependencies", [first, first | rest], :unambiguous},
          {"external_dependencies", [%{first | "file" => "../beam.smp"} | rest], :unqualified},
          {"external_dependencies", [%{first | "libraries" => []} | rest], :unambiguous},
          {"external_dependencies", [%{first | "libraries" => ["libssl.so.3"]} | rest],
           :unqualified}
        ]
      else
        [{"minimum_macos", "15.0", abi_error}, {"interpreter", "/unexpected/loader", abi_error}]
      end

    for {key, value, reason} <- waivers do
      expected =
        case reason do
          :unambiguous -> "native dependency inventory lacks an unambiguous glibc VM/launcher"
          :unqualified -> "unqualified native dependency inventory entry"
          message -> message
        end

      write_receipt(context, put_in(base, ["abi", key], value))
      assert_invalid_runtime(context.path, expected)
    end

    extra_check = if context.target.os == "linux", do: "host-interpreter", else: "minimum-macos"
    write_receipt(context, Map.update!(base, "checks", &List.delete(&1, extra_check)))
    assert_invalid_runtime(context.path, "missing completed qualification checks")
  end

  test "cleans the private path on callback failure without replacing its error", context do
    install_archive!(context)

    assert_raise RuntimeError, "assembly failed", fn ->
      ReleaseERTS.with_verified_runtime(
        fn erts ->
          send(self(), {:staging, erts |> Path.dirname() |> Path.dirname()})
          raise "assembly failed"
        end,
        receipt: context.path
      )
    end

    assert_received {:staging, path}
    refute File.exists?(path)
  end

  test "rejects accessing the headless task include_erts callback outside its scope" do
    assert_raise Mix.Error, ~r/mix release.headless/, fn ->
      Headless.erts_path!()
    end
  end

  test "rejects Mix falling back to host OTP but accepts Elixir and normal dependency paths",
       context do
    otp_root = Path.join(context.tree, context.root)

    release = %Mix.Release{
      erts_source: String.to_charlist(Path.join(otp_root, "erts-17.1.2")),
      applications: %{
        crypto: [path: Path.join(otp_root, "lib/crypto-1")],
        elixir: [path: :code.lib_dir(:elixir)],
        req: [path: Path.join(context.tmp_dir, "_build/prod/lib/req")]
      }
    }

    assert Headless.verify_otp_apps!(release) == release

    fallback = put_in(release.applications[:crypto][:path], :code.lib_dir(:crypto))

    assert_raise Mix.Error, ~r/Mix resolved them from the host: crypto/, fn ->
      Headless.verify_otp_apps!(fallback)
    end
  end

  defp native_receipt_errors("linux"),
    do: {"native Linux build environment differs", "Linux glibc ABI evidence differs"}

  defp native_receipt_errors("macos"),
    do: {"native macOS build environment differs", "macOS minimum-version ABI evidence differs"}

  defp assert_invalid_runtime(receipt, message \\ ~r/./) do
    expected = if is_binary(message), do: "Release ERTS: " <> message, else: message

    assert_raise Mix.Error, expected, fn ->
      ReleaseERTS.with_verified_runtime(fn _ -> flunk("invalid runtime reached the callback") end,
        receipt: receipt
      )
    end
  end

  defp install_archive!(context) do
    path = Path.join(context.tmp_dir, "erts.tar.gz")
    File.write!(path, context.archive_bytes)
    write_receipt(context, context.receipt)
    path
  end

  defp receipt(context, target, root) do
    linux? = target.os == "linux"

    interpreter =
      get_in(context.manifest, ["linux_build_environment", "interpreters", target.arch])

    dependencies =
      for name <- ~w(beam.smp erlexec) do
        %{"file" => "erts-17.1.2/bin/#{name}", "libraries" => ["libc.so.6"]}
      end

    %{
      "version" => 2,
      "kind" => "local-source-build",
      "os" => target.os,
      "arch" => target.arch,
      "otp_version" => "29.1.3",
      "erts_version" => "17.1.2",
      "openssl_version" => "3.5.9",
      "minimum_macos" => if(linux?, do: nil, else: "26.0"),
      "archive" => %{
        "file" => "erts.tar.gz",
        "root" => root,
        "bytes" => 1,
        "sha256" => sha("fixture")
      },
      "recipe_sha256" => context.recipe_sha,
      "sources" =>
        Map.new(~w(otp openssl), &{&1, Map.take(context.manifest[&1], ~w(url sha256))}),
      "build_environment" => build_environment(context.manifest, target),
      "abi" => %{
        "interpreter" => if(linux?, do: interpreter, else: nil),
        "external_dependencies" => if(linux?, do: dependencies, else: []),
        "minimum_macos" => if(linux?, do: nil, else: "26.0")
      },
      "checks" =>
        ~w(otp-version erts-version native-architecture crypto-result native-library-closure) ++
          if(linux?, do: ~w(host-interpreter), else: ~w(minimum-macos))
    }
  end

  defp build_environment(manifest, %{os: "macos", arch: arch}) do
    Map.merge(manifest["macos_build_environment"], %{
      "kind" => "native-macos",
      "host_arch" => arch,
      "clang_version" => "filesystem fixture only",
      "sdk_version" => "filesystem fixture only",
      "host_os_version" => "filesystem fixture only"
    })
  end

  defp build_environment(manifest, %{os: "linux", arch: arch}) do
    manifest["linux_build_environment"]
    |> Map.take(~w(os_id os_version glibc_version))
    |> Map.merge(%{
      "kind" => "native-ubuntu",
      "host_arch" => arch,
      "cc_version" => "filesystem fixture only"
    })
  end

  defp archive!(context) do
    path = Path.join(context.tmp_dir, "erts.tar.gz")
    {:ok, archive} = :erl_tar.open(String.to_charlist(path), [:write, :compressed])

    :ok =
      :erl_tar.add(
        archive,
        String.to_charlist(Path.join(context.tree, context.root)),
        String.to_charlist(context.root),
        []
      )

    :ok = :erl_tar.close(archive)
    update_archive_receipt!(context)
  end

  defp update_archive_receipt!(context) do
    bytes = File.read!(Path.join(context.tmp_dir, "erts.tar.gz"))

    receipt = %{
      context.receipt
      | "archive" =>
          Map.merge(context.receipt["archive"], %{
            "bytes" => byte_size(bytes),
            "sha256" => sha(bytes)
          })
    }

    write_receipt(context, receipt)
  end

  defp raw_member(name, type, size, mode) do
    header =
      IO.iodata_to_binary([
        String.pad_trailing(name, 100, <<0>>),
        octal(mode, 8),
        octal(0, 8),
        octal(0, 8),
        octal(size, 12),
        octal(0, 12),
        "        ",
        <<type>>,
        :binary.copy(<<0>>, 100),
        "ustar",
        <<0>>,
        "00",
        :binary.copy(<<0>>, 32 + 32),
        octal(0, 8),
        octal(0, 8),
        :binary.copy(<<0>>, 155 + 12)
      ])

    checksum =
      header
      |> :binary.bin_to_list()
      |> Enum.sum()
      |> Integer.to_string(8)
      |> String.pad_leading(6, "0")

    <<prefix::binary-size(148), _::binary-size(8), suffix::binary>> = header
    prefix <> checksum <> <<0>> <> " " <> suffix <> :binary.copy(<<0>>, 1024)
  end

  defp octal(value, width),
    do: String.pad_leading(Integer.to_string(value, 8), width - 1, "0") <> <<0>>

  defp native_target do
    arch = :erlang.system_info(:system_architecture) |> to_string() |> String.split("-") |> hd()

    os =
      case :os.type() do
        {:unix, :darwin} -> "macos"
        {:unix, :linux} -> "linux"
      end

    %{os: os, arch: arch}
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  defp read_receipt(context), do: context.path |> File.read!() |> JSON.decode!()
  defp write_receipt(context, receipt), do: File.write!(context.path, JSON.encode!(receipt))
end
