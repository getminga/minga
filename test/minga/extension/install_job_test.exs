defmodule Minga.Extension.InstallJobTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.InstallJob

  test "stages only move forward while the install runs" do
    job = InstallJob.new(:minga_org, :hex, make_ref()) |> InstallJob.start(0)

    job = InstallJob.advance(job, :downloading)
    assert job.stage == :downloading
    assert InstallJob.advance(job, :resolving).stage == :downloading
    assert InstallJob.advance(job, :compiling).stage == :compiling
  end

  test "a failed install counts its failures and goes back to waiting on retry" do
    job =
      InstallJob.new(:minga_org, :hex, make_ref())
      |> InstallJob.start(100)
      |> InstallJob.fail("no network", 400)

    assert %InstallJob{stage: :failed, failures: 1, reason: "no network", duration_ms: 300} = job
    refute InstallJob.active?(job)

    retried = InstallJob.retry(job)
    assert %InstallJob{stage: :waiting, failures: 1} = retried
    assert InstallJob.active?(retried)
    assert InstallJob.advance(InstallJob.ready(retried, 0), :compiling).stage == :ready
  end
end
