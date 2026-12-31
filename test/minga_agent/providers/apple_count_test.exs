defmodule MingaAgent.Providers.AppleCountTest do
  # Spawns the real Apple Intelligence helper as an OS process.
  use MingaAgent.Test.PrefixSessionCase, async: false

  alias MingaAgent.Providers.Apple
  alias MingaAgent.Providers.Native.ReqLLMAdapter
  alias MingaAgent.Test.AppleHelpFixture
  alias MingaAgent.Tools
  alias ReqLLM.Context

  @moduletag :apple_inference
  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime
  @moduletag :share_builtin_tool_registry

  setup_all do
    case Apple.availability() do
      {:ok, _context} -> :ok
      {:error, reason} -> flunk("MINGA_APPLE_INFERENCE=1 needs a ready Apple model: #{reason}")
    end
  end

  defp apple_tools do
    Tools.all()
    |> Enum.filter(&(&1.name in ~w(read_file find grep edit_file write_file minga_help)))
    |> Enum.map(&ReqLLMAdapter.tool(&1, :registry))
  end

  test "count separates the fixed prefix from the transcript without generating" do
    tools = apple_tools()
    system = Context.system("You are an AI coding assistant inside Minga.")

    assert {:ok, %{instructions: prefix, transcript: total, context: context}} =
             Apple.count([system, Context.user("hi")], tools, 512)

    assert prefix > 0 and prefix < total
    assert context > 0

    assert {:ok, %{instructions: longer_prefix, transcript: longer_total}} =
             Apple.count([system, Context.user(String.duplicate("word ", 200))], tools, 512)

    # Only the prompt grew, so only the transcript count moved.
    assert longer_prefix == prefix
    assert longer_total > total

    assert {:ok, %{instructions: 0, transcript: bare}} =
             Apple.count([Context.user("hi")], [], 512)

    assert bare > 0
  end

  test "one count_prefixes call counts every candidate within the preview deadline" do
    parts = [
      "You are an AI coding assistant inside Minga.",
      "Use a tool only when needed.",
      String.duplicate(AppleHelpFixture.project_rules() <> "\n", 100)
    ]

    tools = apple_tools()

    {elapsed, result} =
      :timer.tc(
        fn -> Apple.count_prefixes(parts, [[0, 1], [0, 1, 2]], tools, 512) end,
        :millisecond
      )

    assert {:ok, %{counts: [required, full], context: context}} = result
    assert required < context and full > context

    # Native refuses a count that takes longer than 3 s; a cold start of this case is well inside it.
    assert elapsed < 3_000

    # The candidate equals the same prompt sent as an inference's single system message.
    assert {:ok, %{instructions: ^required}} =
             Apple.count(
               [Context.system(Enum.join(Enum.take(parts, 2), "\n\n")), Context.user("")],
               tools,
               512
             )
  end

  @tag share_builtin_tool_registry: false
  test "the installed tokenizer counts and admits the actual first and follow-up Help requests",
       context do
    counter = &Apple.count_prefixes/4
    measure = &Apple.count/3
    {five, nil} = AppleHelpFixture.capture(context, counter, measure, false)
    {six, follow_up} = AppleHelpFixture.capture(context, counter, measure, true)

    refute five.instructions =~ "## Extending Minga"
    assert six.instructions =~ "Inspect the running editor and installed Help first."
    assert six.instructions =~ AppleHelpFixture.project_rules()
    assert follow_up.instructions == six.instructions
    assert six.counts.instructions > five.counts.instructions
    assert six.counts.context - six.counts.instructions - 512 >= 1_536
    assert follow_up.counts.context - follow_up.counts.transcript - 512 >= 0

    oversized =
      AppleHelpFixture.project_rules() <>
        "\n" <> String.duplicate("Check current warehouse links. ", 1_800)

    {large, _follow_up} = AppleHelpFixture.capture(context, counter, measure, true, oversized)
    refute large.instructions =~ AppleHelpFixture.project_rules()
    assert large.instructions =~ "Inspect the running editor and installed Help first."
    assert large.counts.context - large.counts.instructions - 512 >= 1_536

    IO.puts(
      "Apple count: five-tool prefix #{five.counts.instructions}, six-tool prefix #{six.counts.instructions}, added #{six.counts.instructions - five.counts.instructions}, first-request headroom #{six.counts.context - six.counts.transcript - 512}, follow-up headroom #{follow_up.counts.context - follow_up.counts.transcript - 512}; omitted fixture #{byte_size(oversized)} bytes"
    )
  end

  test "count measures a prefix far beyond the context instead of refusing it" do
    instructions = String.duplicate("Always follow this project rule exactly.\n", 1_500)

    assert {:ok, %{instructions: prefix, context: context}} =
             Apple.count([Context.system(instructions), Context.user("")], apple_tools(), 512)

    assert prefix > context
  end
end
