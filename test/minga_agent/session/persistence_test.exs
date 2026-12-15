defmodule MingaAgent.Session.PersistenceTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.Persistence

  test "disabled persistence is inert across all lifecycle operations" do
    persistence = Persistence.new(false)
    token = make_ref()
    timer_ref = make_ref()

    assert {^persistence, nil} = Persistence.changed(persistence)
    assert {:error, :disabled} = Persistence.scheduled(persistence, token, timer_ref)
    assert :stale = Persistence.save_due(persistence, token)
    assert {:error, :disabled} = Persistence.begin_save(persistence)
    assert {:error, :disabled} = Persistence.saved(persistence)
    assert {:error, :disabled} = Persistence.failed(persistence)
    assert {^persistence, nil} = Persistence.cancel(persistence)
    assert {^persistence, nil} = Persistence.restored(persistence)
    refute Persistence.dirty?(persistence)
    refute Persistence.saving?(persistence)
    refute Persistence.enabled?(persistence)
  end

  test "change, schedule, due, and success handle one correlated save and reject invalid guards" do
    token = make_ref()
    timer_ref = make_ref()
    clean = Persistence.new(true)

    assert {:error, :not_dirty} = Persistence.scheduled(clean, token, timer_ref)
    assert {:error, :not_saving} = Persistence.saved(clean)
    assert {:error, :not_saving} = Persistence.failed(clean)
    assert {^clean, nil} = Persistence.restored(clean)

    {changed, nil} = Persistence.changed(clean)
    assert {:ok, scheduled} = Persistence.scheduled(changed, token, timer_ref)

    assert {:error, :already_scheduled} =
             Persistence.scheduled(scheduled, make_ref(), make_ref())

    assert Persistence.dirty?(scheduled)
    assert scheduled.timer == {token, timer_ref}
    assert :stale = Persistence.save_due(scheduled, make_ref())
    assert {:save, saving} = Persistence.save_due(scheduled, token)
    assert Persistence.saving?(saving)
    assert saving.timer == nil
    assert :stale = Persistence.save_due(saving, token)
    assert {:error, :saving} = Persistence.scheduled(saving, make_ref(), make_ref())

    assert {:ok, saved} = Persistence.saved(saving)
    refute Persistence.saving?(saved)
    refute Persistence.dirty?(saved)
    assert saved.retry_count == 0
  end

  test "changes arriving during an in-flight save remain dirty after save completion" do
    token = make_ref()
    timer_ref = make_ref()

    {changed, nil} = Persistence.new(true) |> Persistence.changed()
    {:ok, scheduled} = Persistence.scheduled(changed, token, timer_ref)
    {:save, saving} = Persistence.save_due(scheduled, token)

    {dirty_during_save, nil} = Persistence.changed(saving)
    assert Persistence.saving?(dirty_during_save)
    assert dirty_during_save.dirty_during_save?

    {:ok, saved} = Persistence.saved(dirty_during_save)
    refute Persistence.saving?(saved)
    assert Persistence.dirty?(saved)
    refute saved.dirty_during_save?
  end

  test "failed saves require active saving state, remain dirty, and use capped retry delays" do
    {persistence, nil} = Persistence.new(true) |> Persistence.changed()
    assert {:error, :not_saving} = Persistence.failed(persistence)

    {delays, final} =
      Enum.map_reduce(1..8, persistence, fn _attempt, current ->
        token = make_ref()
        {:ok, scheduled} = Persistence.scheduled(current, token, make_ref())
        {:save, saving} = Persistence.save_due(scheduled, token)
        {:ok, next, delay} = Persistence.failed(saving)
        {delay, next}
      end)

    assert Enum.take(delays, 3) == [5_000, 10_000, 20_000]
    assert Persistence.dirty?(final)
    refute Persistence.saving?(final)
    assert final.retry_count == 8
    assert Enum.at(delays, -1) == 60_000
    assert Enum.max(delays) == 60_000
  end

  test "a newer change cancels the installed retry timer and resets retry count" do
    token = make_ref()
    timer_ref = make_ref()

    persistence = Persistence.new(true)
    {persistence, nil} = Persistence.changed(persistence)
    {:ok, scheduled} = Persistence.scheduled(persistence, token, timer_ref)
    {:save, saving} = Persistence.save_due(scheduled, token)
    {:ok, persistence, _delay} = Persistence.failed(saving)

    retry_token = make_ref()
    retry_timer_ref = make_ref()
    {:ok, persistence} = Persistence.scheduled(persistence, retry_token, retry_timer_ref)

    assert {changed, {^retry_token, ^retry_timer_ref}} = Persistence.changed(persistence)
    assert changed.retry_count == 0
    assert Persistence.dirty?(changed)
    assert changed.timer == nil
  end

  test "cancel and restore return timer effects while installing pure bookkeeping" do
    token = make_ref()
    timer_ref = make_ref()

    persistence = Persistence.new(true)
    {persistence, nil} = Persistence.changed(persistence)
    {:ok, persistence} = Persistence.scheduled(persistence, token, timer_ref)

    assert {canceled, {^token, ^timer_ref}} = Persistence.cancel(persistence)
    assert canceled.timer == nil
    assert Persistence.dirty?(canceled)

    {:ok, rescheduled} = Persistence.scheduled(canceled, token, timer_ref)
    assert {restored, {^token, ^timer_ref}} = Persistence.restored(rescheduled)
    refute Persistence.dirty?(restored)
    refute Persistence.saving?(restored)
    assert restored.timer == nil
  end
end
