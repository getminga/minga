defmodule MingaAgent.Tools.GitSigningSandboxTest do
  # Starts real Git, ssh-keygen and sandbox processes, and swaps the global Git backend to the real one.
  use ExUnit.Case, async: false

  alias Minga.Test.SandboxProbe
  alias MingaAgent.Tools.Git, as: GitTools
  alias MingaAgent.Tools.SigningBroker

  # Real Bubblewrap (or sandbox-exec) and the real Git and ssh-keygen. Skipped where the host cannot run the sandbox; required in CI.
  @moduletag :sandbox_os
  @moduletag timeout: 120_000

  setup do
    previous = Application.get_env(:minga, :git_module)
    Application.put_env(:minga, :git_module, Minga.Git.System)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:minga, :git_module, previous),
        else: Application.delete_env(:minga, :git_module)
    end)

    home = Minga.Test.TempDir.create!() |> MingaAgent.Tools.SandboxPolicy.canonical_path()
    root = Minga.Test.TempDir.create!()
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.mkdir_p!(Path.join(home, ".config/git"))

    key = Path.join(home, ".ssh/id_ed25519_signing_personal")

    {_, 0} =
      System.cmd("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "signer", "-f", key])

    public = key |> Kernel.<>(".pub") |> File.read!() |> String.trim()

    File.write!(Path.join(home, ".config/git/allowed_signers"), "agent@example.com #{public}\n")

    File.write!(
      Path.join(home, ".gitconfig"),
      "[include]\n\tpath = ~/.config/git/base.gitconfig\n"
    )

    File.write!(Path.join(home, ".config/git/base.gitconfig"), """
    [user]
    \tname = Agent Tester
    \temail = agent@example.com
    \tsigningkey = ~/.ssh/id_ed25519_signing_personal.pub
    [commit]
    \tgpgsign = true
    [gpg]
    \tformat = ssh
    [gpg "ssh"]
    \tallowedSignersFile = ~/.config/git/allowed_signers
    """)

    git!(home, root, ["init", "-q", "."])
    File.write!(Path.join(root, "file.txt"), "one\n")

    %{
      home: home,
      root: root,
      key: key,
      opts: [sandbox_backend: SandboxProbe.backend(), home: home, xdg_config_home: nil]
    }
  end

  defp git!(home, root, args) do
    {output, 0} =
      System.cmd("git", args,
        cd: root,
        env: [{"HOME", home}, {"XDG_CONFIG_HOME", nil}],
        stderr_to_stdout: true
      )

    output
  end

  defp install_hook(root, name, body) do
    path = Path.join([root, ".git", "hooks", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp commit!(ctx) do
    {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)
    GitTools.commit(ctx.root, "signed work", ctx.opts)
  end

  describe "signing from the user's own git config" do
    test "an agent commit is signed with the configured SSH key and verifies", ctx do
      assert {:ok, "Committed " <> _} = commit!(ctx)

      assert git!(ctx.home, ctx.root, ["log", "-1", "--format=%an <%ae>"]) ==
               "Agent Tester <agent@example.com>\n"

      assert git!(ctx.home, ctx.root, ["cat-file", "-p", "HEAD"]) =~
               "gpgsig -----BEGIN SSH SIGNATURE-----"

      assert git!(ctx.home, ctx.root, ["verify-commit", "HEAD"]) =~ ""
      assert git!(ctx.home, ctx.root, ["log", "-1", "--format=%G?"]) == "G\n"
    end

    test "a gitconfig that is a symlink into a dotfiles directory still applies", ctx do
      dotfiles = Minga.Test.TempDir.create!()
      File.rename!(Path.join(ctx.home, ".gitconfig"), Path.join(dotfiles, "gitconfig"))
      File.ln_s!(Path.join(dotfiles, "gitconfig"), Path.join(ctx.home, ".gitconfig"))

      assert {:ok, "Committed " <> _} = commit!(ctx)
      assert git!(ctx.home, ctx.root, ["log", "-1", "--format=%G?"]) == "G\n"
    end

    test "with the key's directory under :agent_sandbox_deny_read, a hook cannot read it but signing still works",
         ctx do
      deny_read!([Path.dirname(ctx.key)])

      install_hook(ctx.root, "pre-commit", """
      cat #{ctx.key} > leaked.txt 2>&1
      ls -a #{Path.dirname(ctx.key)} >> leaked.txt 2>&1
      exit 0
      """)

      assert {:ok, "Committed " <> _} = commit!(ctx)

      leaked = File.read!(Path.join(ctx.root, "leaked.txt"))
      refute leaked =~ "PRIVATE KEY"
      assert leaked =~ "No such file or directory"
      assert git!(ctx.home, ctx.root, ["log", "-1", "--format=%G?"]) == "G\n"
    end

    test "credential files are readable by default, as in Claude Code and Codex", ctx do
      install_hook(ctx.root, "pre-commit", """
      cat #{ctx.key} > leaked.txt 2>&1
      exit 0
      """)

      assert {:ok, "Committed " <> _} = commit!(ctx)
      assert File.read!(Path.join(ctx.root, "leaked.txt")) =~ "PRIVATE KEY"
    end

    test "the broker refuses requests that are not Git signing requests", ctx do
      install_hook(ctx.root, "pre-commit", """
      shim=$(git config gpg.ssh.program)
      echo "shim=$shim" > refusals.txt
      printf 'tree x\\nauthor a\\ncommitter c\\n' > payload.txt
      "$shim" -Y sign -n other -f #{ctx.key}.pub payload.txt 2>>refusals.txt; echo "namespace=$?" >> refusals.txt
      "$shim" -Y sign -n git -f /etc/hostname payload.txt 2>>refusals.txt; echo "otherkey=$?" >> refusals.txt
      echo garbage > junk.txt
      "$shim" -Y sign -n git -f #{ctx.key}.pub junk.txt 2>>refusals.txt; echo "payload=$?" >> refusals.txt
      "$shim" -Y export-ssh 2>>refusals.txt; echo "subcommand=$?" >> refusals.txt
      exit 0
      """)

      assert {:ok, "Committed " <> _} = commit!(ctx)

      refusals = File.read!(Path.join(ctx.root, "refusals.txt"))
      assert refusals =~ "minga-sign-shim"
      for check <- ~w(namespace otherkey payload subcommand), do: assert(refusals =~ "#{check}=1")
      refute File.exists?(Path.join(ctx.root, "payload.txt.sig"))
      refute File.exists?(Path.join(ctx.root, "junk.txt.sig"))
    end

    test "a request outside a git call has no channel", ctx do
      assert {:ok, "Committed " <> _} = commit!(ctx)
      shim = Path.join(:code.priv_dir(:minga), "minga-sign-shim")

      assert {output, 1} =
               System.cmd(shim, ["-Y", "sign", "-n", "git", "-f", ctx.key <> ".pub", "x"],
                 stderr_to_stdout: true
               )

      assert output =~ "no signing channel"
    end

    test "the channel directory is removed after the call", ctx do
      before = channel_dirs()
      assert {:ok, _} = commit!(ctx)
      assert channel_dirs() == before
    end
  end

  describe "when signing is not configured or is off" do
    test "a commit with signing off works and is unsigned", ctx do
      File.write!(Path.join(ctx.home, ".config/git/base.gitconfig"), """
      [user]
      \tname = Plain Author
      \temail = plain@example.com
      """)

      before = channel_dirs()
      assert {:ok, "Committed " <> _} = commit!(ctx)

      assert git!(ctx.home, ctx.root, ["log", "-1", "--format=%an"]) == "Plain Author\n"
      refute git!(ctx.home, ctx.root, ["cat-file", "-p", "HEAD"]) =~ "gpgsig"
      assert channel_dirs() == before
    end

    test "gpgsign explicitly false overrides nothing and stays unsigned", ctx do
      File.write!(Path.join(ctx.home, ".config/git/base.gitconfig"), """
      [user]
      \tname = Plain Author
      \temail = plain@example.com
      \tsigningkey = ~/.ssh/id_ed25519_signing_personal.pub
      [commit]
      \tgpgsign = false
      [gpg]
      \tformat = ssh
      """)

      assert {:ok, "Committed " <> _} = commit!(ctx)
      refute git!(ctx.home, ctx.root, ["cat-file", "-p", "HEAD"]) =~ "gpgsig"
    end
  end

  describe "validate/3" do
    @expectation %{format: :ssh, signing_key: "~/.ssh/key.pub", program: "ssh-keygen"}
    @commit "tree abc\nauthor a <a> 1 +0000\ncommitter c <c> 1 +0000\n\nmsg\n"

    defp request(argv, payload \\ @commit, keyfile \\ nil),
      do: %{cwd: "/work", argv: argv, payload: payload, keyfile: keyfile}

    test "accepts exactly Git's ssh signing invocation" do
      assert {:ok, {:ssh, ["-f", _key]}} =
               SigningBroker.validate(
                 request(["-Y", "sign", "-n", "git", "-f", "/home/u/.ssh/key.pub", "buf"]),
                 @expectation,
                 "/home/u"
               )
    end

    test "refuses everything else" do
      for argv <- [
            ["-Y", "sign", "-n", "git", "-f", "/home/u/.ssh/other.pub", "buf"],
            ["-Y", "sign", "-n", "file", "-f", "/home/u/.ssh/key.pub", "buf"],
            ["-Y", "check-novalidate", "-n", "git", "-s", "sig"],
            ["-Y", "sign", "-n", "git", "-f", "/home/u/.ssh/key.pub", "-O", "x", "buf"],
            ["-t", "ed25519"],
            ["--status-fd=2", "-bsau", "KEY"]
          ] do
        assert {:error, _reason} = SigningBroker.validate(request(argv), @expectation, "/home/u")
      end
    end

    test "refuses a payload that is not a Git object" do
      assert {:error, "the payload is not a Git commit or tag object"} =
               SigningBroker.validate(
                 request(
                   ["-Y", "sign", "-n", "git", "-f", "/home/u/.ssh/key.pub", "buf"],
                   "anything"
                 ),
                 @expectation,
                 "/home/u"
               )
    end

    test "openpgp accepts only its signing shape" do
      expectation = %{format: :openpgp, signing_key: "ABCD", program: "gpg"}

      assert {:ok, {:gpg, _}} =
               SigningBroker.validate(
                 request(["--status-fd=2", "-bsau", "ABCD"]),
                 expectation,
                 "/h"
               )

      assert {:error, _} =
               SigningBroker.validate(
                 request(["--status-fd=2", "-bsau", "OTHER"]),
                 expectation,
                 "/h"
               )

      assert {:error, _} =
               SigningBroker.validate(request(["--verify", "sig", "-"]), expectation, "/h")
    end
  end

  defp channel_dirs do
    System.tmp_dir!()
    |> File.ls!()
    |> Enum.filter(&String.starts_with?(&1, "minga-sign-"))
    |> Enum.sort()
  end

  # The suite runs with the sandbox on; the paths come from the same option a user would set.
  defp deny_read!(paths) do
    {:ok, _} = Minga.Config.Options.set(:agent_sandbox_deny_read, paths)
    on_exit(fn -> Minga.Config.Options.set(:agent_sandbox_deny_read, []) end)
  end
end
