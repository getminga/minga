defmodule MingaEditor.State.FeedbackTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.NotificationCenter

  defp drift_notification(host, remote_version, local_version) do
    Notification.new(
      id: Feedback.remote_version_drift_notification_id(host),
      level: :info,
      title: "#{host} running Minga #{remote_version}",
      body: "Local is #{local_version}",
      source: "Remote",
      actions: [
        %{id: "upgrade_remote", label: "Upgrade", dispatch: {:command, {:remote_upgrade, host}}}
      ],
      dismissable: true
    )
  end

  describe "remote upgrade required" do
    test "records and clears API-incompatible hosts in sorted order" do
      feedback =
        %Feedback{}
        |> Feedback.report_remote_upgrade_required("west-gpu", :version_mismatch)
        |> Feedback.report_remote_upgrade_required("dev-gpu", :version_mismatch)

      assert Feedback.upgrade_required_hosts(feedback) == ["dev-gpu", "west-gpu"]

      cleared = Feedback.clear_remote_upgrade_required(feedback, "dev-gpu")
      assert Feedback.upgrade_required_hosts(cleared) == ["west-gpu"]
    end

    test "report_remote_version clears prior upgrade_required entry when versions match" do
      feedback =
        %Feedback{}
        |> Feedback.report_remote_upgrade_required("dev-gpu", :version_mismatch)
        |> Feedback.report_remote_version("dev-gpu", "0.2.0", "0.2.0", 0)

      assert Feedback.upgrade_required_hosts(feedback) == []
      assert feedback.remote_versions == %{}
    end
  end

  describe "maybe_notify_remote_version_drift/5" do
    test "deduplicates notifications per {host, remote_version, local_version} pair" do
      note = drift_notification("dev-gpu", "0.1.0", "0.2.0")

      feedback =
        Feedback.maybe_notify_remote_version_drift(%Feedback{}, "dev-gpu", "0.1.0", "0.2.0", note)

      assert NotificationCenter.find(
               feedback.notifications,
               Feedback.remote_version_drift_notification_id("dev-gpu")
             ) != nil

      # Dismissing the notification does not re-notify for the exact same version pair.
      dismissed =
        Feedback.dismiss_notification(
          feedback,
          Feedback.remote_version_drift_notification_id("dev-gpu")
        )

      still_dismissed =
        Feedback.maybe_notify_remote_version_drift(dismissed, "dev-gpu", "0.1.0", "0.2.0", note)

      assert NotificationCenter.find(
               still_dismissed.notifications,
               Feedback.remote_version_drift_notification_id("dev-gpu")
             ) == nil

      # A new local version triggers a fresh notification once.
      newer_note = drift_notification("dev-gpu", "0.1.0", "0.3.0")

      re_notified =
        Feedback.maybe_notify_remote_version_drift(
          still_dismissed,
          "dev-gpu",
          "0.1.0",
          "0.3.0",
          newer_note
        )

      assert NotificationCenter.find(
               re_notified.notifications,
               Feedback.remote_version_drift_notification_id("dev-gpu")
             ).body == "Local is 0.3.0"
    end
  end

  describe "try_auto_upgrade/5" do
    test "triggers once when lagging and active_tasks == 0, and rejects duplicates or busy hosts" do
      # Busy host does not trigger.
      assert :skip = Feedback.try_auto_upgrade(%Feedback{}, "dev-gpu", "0.1.0", "0.2.0", 2)

      # Non-lagging host does not trigger.
      assert :skip = Feedback.try_auto_upgrade(%Feedback{}, "dev-gpu", "0.3.0", "0.2.0", 0)
      assert :skip = Feedback.try_auto_upgrade(%Feedback{}, "dev-gpu", "0.2.0", "0.2.0", 0)

      # Lagging and idle host triggers once.
      assert {:trigger, feedback} =
               Feedback.try_auto_upgrade(%Feedback{}, "dev-gpu", "0.1.0", "0.2.0", 0)

      # Duplicate auto-upgrade for the same version pair is blocked even after upgrade finishes.
      assert :skip = Feedback.try_auto_upgrade(feedback, "dev-gpu", "0.1.0", "0.2.0", 0)

      finished = Feedback.finish_remote_upgrade(feedback, "dev-gpu")
      assert :skip = Feedback.try_auto_upgrade(finished, "dev-gpu", "0.1.0", "0.2.0", 0)

      # A new version pair can trigger again once not in flight.
      assert {:trigger, _next} =
               Feedback.try_auto_upgrade(finished, "dev-gpu", "0.1.0", "0.3.0", 0)
    end

    test "manual begin_remote_upgrade prevents concurrent auto-upgrade for the same host" do
      assert {:ok, feedback} = Feedback.begin_remote_upgrade(%Feedback{}, "dev-gpu")
      assert :already_in_flight = Feedback.begin_remote_upgrade(feedback, "dev-gpu")
      assert :skip = Feedback.try_auto_upgrade(feedback, "dev-gpu", "0.1.0", "0.2.0", 0)
    end
  end
end
