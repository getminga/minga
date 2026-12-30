defmodule Minga.Config.ThemeRegistryTest do
  @moduledoc "Tests for the theme registry owner and its fallback."
  use ExUnit.Case, async: true

  alias Minga.Config.ThemeRegistry
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extensions.ThemePacks

  @workers 64
  @rounds 5

  setup do
    callbacks = :ets.new(:theme_cleanup, [:public])

    registry =
      ThemeRegistry.new(__MODULE__, fn family, callback ->
        :ets.insert(callbacks, {family, callback})
        :ok
      end)

    start_supervised!({ThemeRegistry, registry: registry})

    for pack <- ThemePacks.packs() do
      :ok = ThemePacks.register_pack(pack, registry)
    end

    %{registry: registry, callbacks: callbacks}
  end

  test "fallback present after disabling all packs", %{registry: registry} do
    for pack <- ThemePacks.packs() do
      :ok = ThemePacks.unregister_pack(pack, registry)
    end

    available = ThemeRegistry.available(registry)
    assert :minga_default in available
    assert :error = ThemeRegistry.get_theme(:minga_default, registry)
  end

  test "a restarted owner adopts the published themes and available names", %{registry: registry} do
    themes = ThemeRegistry.stored_themes(registry)
    names = ThemeRegistry.available(registry)

    assert :ok = stop_supervised(ThemeRegistry)
    assert ThemeRegistry.available(registry) == names
    start_supervised!({ThemeRegistry, registry: registry})

    assert :minga_default in names
    assert map_size(ThemeRegistry.stored_sources(registry)) == map_size(themes)
    assert ThemeRegistry.available(registry) == names
    assert ThemeRegistry.stored_themes(registry) == themes

    assert :ok = ThemeRegistry.register_themes(%{after_restart: :data}, :config, registry)
    assert Map.delete(ThemeRegistry.stored_themes(registry), :after_restart) == themes
  end

  test "concurrent registrations and removals from many processes never lose an update", %{
    registry: registry
  } do
    for round <- 1..@rounds do
      prefix = "theme_conc_#{round}_"
      items = for i <- 1..@workers, do: {i, String.to_atom(prefix <> Integer.to_string(i))}

      run_concurrently(items, fn {i, name} ->
        source = {:extension, name}
        :ok = ThemeRegistry.register_themes(%{name => {:data, i}}, source, registry)
        if rem(i, 2) == 1, do: :ok = ThemeRegistry.unregister_source(source, registry)
        :ok
      end)

      expected = for {i, name} <- items, rem(i, 2) == 0, into: MapSet.new(), do: name

      registered =
        ThemeRegistry.available(registry)
        |> Enum.filter(&String.starts_with?(Atom.to_string(&1), prefix))
        |> MapSet.new()

      assert registered == expected

      assert Enum.all?(items, fn {i, name} ->
               rem(i, 2) == 0 ==
                 match?({:ok, {:data, ^i}}, ThemeRegistry.get_theme(name, registry))
             end)

      assert :catppuccin_frappe in ThemeRegistry.available(registry)
    end
  end

  test "available includes pack themes after registration", %{registry: registry} do
    available = ThemeRegistry.available(registry)
    assert :catppuccin_frappe in available
    assert :catppuccin_latte in available
    assert :astrodark in available
    assert :minga_default in available
  end

  test "a rejected replacement keeps the existing batch and registers cleanup", %{
    registry: registry,
    callbacks: callbacks
  } do
    owner = {:extension, :theme_registry_owner_test}
    attempted = {:extension, :theme_registry_attempted_test}

    assert :ok = ThemeRegistry.register_themes(%{registry_conflict: nil}, owner, registry)

    assert :ok =
             ThemeRegistry.register_themes(%{registry_retained: :original}, attempted, registry)

    names = ThemeRegistry.available(registry)
    :ets.delete(callbacks, :themes)

    assert {:error, {:duplicate_name, :registry_conflict, ^owner, ^attempted}} =
             ThemeRegistry.register_themes(
               %{registry_conflict: :new, registry_unpublished: :new},
               attempted,
               registry
             )

    assert ThemeRegistry.available(registry) == names

    assert %{registry_conflict: nil, registry_retained: :original} =
             ThemeRegistry.stored_themes(registry)

    assert %{registry_conflict: ^owner, registry_retained: ^attempted} =
             ThemeRegistry.stored_sources(registry)

    assert :error = ThemeRegistry.get_theme(:registry_unpublished, registry)
    assert [{:themes, callback}] = :ets.lookup(callbacks, :themes)

    assert :ok =
             ContributionCleanup.finalize_source(attempted, :themes,
               callbacks: %{themes: callback}
             )

    assert :error = ThemeRegistry.get_theme(:registry_retained, registry)
    assert {:ok, nil} = ThemeRegistry.get_theme(:registry_conflict, registry)
  end

  test "removing a config override does not restore the displaced extension theme", %{
    registry: registry
  } do
    extension = {:extension, :theme_registry_displaced_test}

    assert :ok =
             ThemeRegistry.register_themes(
               %{registry_displaced: :extension_data},
               extension,
               registry
             )

    assert :ok =
             ThemeRegistry.register_themes(%{registry_displaced: :config_data}, :config, registry)

    assert {:ok, :config_data} = ThemeRegistry.get_theme(:registry_displaced, registry)
    assert %{registry_displaced: :config} = ThemeRegistry.stored_sources(registry)

    names = ThemeRegistry.available(registry)
    assert :registry_displaced in names
    assert names == Enum.sort(Enum.uniq(names))

    assert :ok = ThemeRegistry.register_themes(%{}, :config, registry)
    assert :error = ThemeRegistry.get_theme(:registry_displaced, registry)
    refute :registry_displaced in ThemeRegistry.available(registry)
    refute Map.has_key?(ThemeRegistry.stored_sources(registry), :registry_displaced)
  end

  @spec run_concurrently([term()], (term() -> :ok)) :: :ok
  defp run_concurrently(items, fun) do
    parent = self()

    tasks =
      Enum.map(items, fn item ->
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> fun.(item)
          end
        end)
      end)

    Enum.each(tasks, fn %Task{pid: pid} -> assert_receive {:ready, ^pid} end)
    Enum.each(tasks, fn %Task{pid: pid} -> send(pid, :go) end)
    Enum.each(tasks, &Task.await(&1, wait_timeout()))
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
