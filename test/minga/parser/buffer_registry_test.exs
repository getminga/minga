defmodule Minga.Parser.BufferRegistryTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry

  test "a stale synchronization update cannot replace current identity or remove its monitor" do
    buffer = self()
    monitor = make_ref()
    config = %BufferConfig{language: "elixir"}
    {first_id, :new, registry} = BufferRegistry.register(BufferRegistry.new(), buffer, config, 0)
    {:ok, stale} = BufferRegistry.fetch(registry, buffer)
    registry = BufferRegistry.put_monitor(registry, buffer, monitor)
    replacement = %{config | highlight_query: "(identifier) @variable"}

    {new_id, {:replaced, ^first_id}, registry} =
      BufferRegistry.register(registry, buffer, replacement, 1)

    {:ok, current} = BufferRegistry.fetch(registry, buffer)
    updated = BufferRegistration.mark_dirty(current, 7)

    registry = BufferRegistry.put(registry, buffer, updated)

    for mismatched <- [
          stale,
          %{updated | id: first_id},
          %{updated | generation: stale.generation},
          %{updated | config: config}
        ] do
      result = registry |> BufferRegistry.put(buffer, mismatched) |> BufferRegistry.fetch(buffer)
      assert {:ok, ^updated} = result
    end

    assert BufferRegistry.buffer_id(registry, buffer) == new_id
    assert BufferRegistry.resolve(registry, first_id) == nil
    assert BufferRegistry.resolve(registry, new_id) == buffer
    assert {^new_id, ^monitor, registry} = BufferRegistry.unregister(registry, buffer)
    assert BufferRegistry.resolve(registry, new_id) == nil
  end

  test "eviction drops a registration with syntax off like any other" do
    config = %BufferConfig{language: "elixir"}
    [off, idle, protected] = for _ <- 1..3, do: spawn(fn -> :ok end)

    registry =
      Enum.reduce([off, idle, protected], BufferRegistry.new(), fn pid, registry ->
        {_id, :new, registry} = BufferRegistry.register(registry, pid, config, 0)
        registry
      end)

    {:ok, registration} = BufferRegistry.fetch(registry, off)

    {:ok, off_reg} =
      registration
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(1, 0, true)
      |> BufferRegistration.turn_syntax_off(1)

    registry = BufferRegistry.put(registry, off, off_reg)

    {evicted, registry} = BufferRegistry.evict_inactive(registry, [protected], 10, 1_000)

    assert evicted |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort([off, idle])
    assert BufferRegistry.fetch(registry, off) == :error
    assert {:ok, _kept} = BufferRegistry.fetch(registry, protected)
  end

  test "registering again with the same configuration allocates a fresh identity and turns syntax on" do
    config = %BufferConfig{language: "elixir"}
    buffer = spawn(fn -> :ok end)
    {id, :new, registry} = BufferRegistry.register(BufferRegistry.new(), buffer, config, 0)
    {:ok, registration} = BufferRegistry.fetch(registry, buffer)

    {:ok, off_reg} =
      registration
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(1, 0, true)
      |> BufferRegistration.turn_syntax_off(1)

    registry = BufferRegistry.put(registry, buffer, off_reg)

    assert [{^buffer, _off}] = BufferRegistry.syntax_off(registry)

    {new_id, {:replaced, ^id}, registry} =
      BufferRegistry.register(registry, buffer, config, 1, "lib/a.ex")

    assert new_id != id
    assert BufferRegistry.resolve(registry, id) == nil
    assert BufferRegistry.resolve(registry, new_id) == buffer

    assert {:ok,
            %BufferRegistration{id: ^new_id, generation: generation, label: "lib/a.ex"} = again} =
             BufferRegistry.fetch(registry, buffer)

    assert generation != registration.generation
    refute BufferRegistration.syntax_off?(again)
    assert BufferRegistry.syntax_off(registry) == []
  end

  test "turning syntax on for a manual restart clears it for every registration" do
    config = %BufferConfig{language: "elixir"}
    buffers = for _ <- 1..2, do: spawn(fn -> :ok end)

    registry =
      Enum.reduce(buffers, BufferRegistry.new(), fn pid, registry ->
        {_id, :new, registry} = BufferRegistry.register(registry, pid, config, 0)
        {:ok, registration} = BufferRegistry.fetch(registry, pid)

        {:ok, off_reg} =
          registration
          |> BufferRegistration.await_snapshot(make_ref())
          |> BufferRegistration.begin_parse(1, 0, true)
          |> BufferRegistration.turn_syntax_off(1)

        BufferRegistry.put(registry, pid, off_reg)
      end)

    assert [_, _] = BufferRegistry.syntax_off(registry)
    assert registry |> BufferRegistry.turn_syntax_on() |> BufferRegistry.syntax_off() == []
  end
end
