defmodule MingaEditor.Frontend.AssetChannelTest do
  use ExUnit.Case, async: true

  alias Minga.Protocol.Opcodes
  alias MingaEditor.Frontend.AssetChannel

  test "sends each asset once per connection, re-sends after reset, and releases when unreferenced" do
    sha = String.duplicate("a", 64)
    bytes = "png-bytes"
    fetch = fn ^sha -> {:ok, {"image/png", bytes}} end

    channel = AssetChannel.new()
    {channel, releases} = AssetChannel.reconcile(channel, MapSet.new([sha]), fetch)
    assert releases == []
    assert AssetChannel.known?(channel, sha)
    assert AssetChannel.pending_count(channel) == 1

    {channel, put_cmd} = AssetChannel.pop_chunk(channel)
    assert <<op, _rest::binary>> = put_cmd
    assert op == Opcodes.asset_put()
    assert AssetChannel.pending_count(channel) == 0

    # Re-reconciling the same referenced asset does not re-queue it.
    {channel, releases} = AssetChannel.reconcile(channel, MapSet.new([sha]), fetch)
    assert releases == []
    assert AssetChannel.pending_count(channel) == 0

    # Reset (reconnect) clears known state so the asset is queued again.
    channel = AssetChannel.reset(channel)
    refute AssetChannel.known?(channel, sha)
    {channel, []} = AssetChannel.reconcile(channel, MapSet.new([sha]), fetch)
    assert AssetChannel.pending_count(channel) == 1

    # Dropping the reference discards unsent chunks and emits asset_release.
    {channel, [release_cmd]} = AssetChannel.reconcile(channel, MapSet.new(), fetch)
    assert <<rel_op, _rest::binary>> = release_cmd
    assert rel_op == Opcodes.asset_release()
    assert AssetChannel.pending_count(channel) == 0
    refute AssetChannel.known?(channel, sha)
  end

  test "splits large assets into chunks of at most 256 KiB and pops one chunk per step" do
    sha = String.duplicate("b", 64)
    total = AssetChannel.chunk_bytes() * 3 + 17
    bytes = :binary.copy(<<0x42>>, total)
    fetch = fn ^sha -> {:ok, {"image/png", bytes}} end

    {channel, []} = AssetChannel.reconcile(AssetChannel.new(), MapSet.new([sha]), fetch)
    assert AssetChannel.pending_count(channel) == 4

    {channel, cmd1} = AssetChannel.pop_chunk(channel)
    assert is_binary(cmd1)
    assert AssetChannel.pending_count(channel) == 3

    {channel, cmd2} = AssetChannel.pop_chunk(channel)
    assert is_binary(cmd2)
    assert AssetChannel.pending_count(channel) == 2

    {channel, cmd3} = AssetChannel.pop_chunk(channel)
    assert is_binary(cmd3)
    assert AssetChannel.pending_count(channel) == 1

    {channel, cmd4} = AssetChannel.pop_chunk(channel)
    assert is_binary(cmd4)
    assert AssetChannel.pending_count(channel) == 0

    {channel, nil} = AssetChannel.pop_chunk(channel)
    assert AssetChannel.pending_count(channel) == 0
  end

  test "plan_async deduplicates in-flight loads and drops results for unreferenced assets" do
    sha = String.duplicate("c", 64)

    {channel, missing, releases} = AssetChannel.plan_async(AssetChannel.new(), MapSet.new([sha]))
    assert missing == [sha]
    assert releases == []

    # Second plan while in flight does not re-request the same hash.
    {channel, missing2, []} = AssetChannel.plan_async(channel, MapSet.new([sha]))
    assert missing2 == []

    # Unreferencing before the async read completes drops the late payload.
    {channel, [], []} = AssetChannel.plan_async(channel, MapSet.new())
    {channel, enqueued?} = AssetChannel.enqueue_loaded(channel, sha, "image/png", "late")
    refute enqueued?
    assert AssetChannel.pending_count(channel) == 0
    refute AssetChannel.known?(channel, sha)

    # Re-referencing after drop requests it again and accepts the loaded bytes.
    {channel, [^sha], []} = AssetChannel.plan_async(channel, MapSet.new([sha]))
    {channel, enqueued?} = AssetChannel.enqueue_loaded(channel, sha, "image/png", "fresh")
    assert enqueued?
    assert AssetChannel.pending_count(channel) == 1
    assert AssetChannel.known?(channel, sha)
  end

  test "mark_load_failed clears in-flight state so a later sync retries" do
    sha = String.duplicate("d", 64)
    {channel, [^sha], []} = AssetChannel.plan_async(AssetChannel.new(), MapSet.new([sha]))
    channel = AssetChannel.mark_load_failed(channel, sha)
    {_channel, missing, []} = AssetChannel.plan_async(channel, MapSet.new([sha]))
    assert missing == [sha]
  end

  test "peek_chunk keeps the head chunk until drop_chunk is called" do
    sha = String.duplicate("e", 64)
    bytes = :binary.copy(<<0x11>>, AssetChannel.chunk_bytes() + 5)
    fetch = fn ^sha -> {:ok, {"image/png", bytes}} end

    {channel, []} = AssetChannel.reconcile(AssetChannel.new(), MapSet.new([sha]), fetch)
    assert AssetChannel.pending_count(channel) == 2

    # Repeated peeks return the same head chunk (preserving it under backpressure).
    assert {:ok, first} = AssetChannel.peek_chunk(channel)
    assert {:ok, ^first} = AssetChannel.peek_chunk(channel)
    assert AssetChannel.pending_count(channel) == 2

    channel = AssetChannel.drop_chunk(channel)
    assert AssetChannel.pending_count(channel) == 1
    assert {:ok, second} = AssetChannel.peek_chunk(channel)
    refute second == first

    channel = AssetChannel.drop_chunk(channel)
    assert :empty = AssetChannel.peek_chunk(channel)
    assert AssetChannel.pending_count(channel) == 0
  end
end
