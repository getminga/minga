defmodule Minga.Test.Storyboard.Scenarios.Git do
  @moduledoc "Registry entries for the `git` journey."

  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @doc "Every `git` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("git.status.clean",
        start: [
          git_status: %{
            branch: "main",
            ahead: 0,
            behind: 0,
            entries: [],
            fixture_commands: [:git_log, :git_blame_line]
          }
        ],
        reach: "1",
        recognize: fn model ->
          Model.open?(model, :git_status) and
            match?(
              %{
                ui: %{
                  git_status: %{ahead: 0, behind: 0, empty: %{actions: [%{id: "git_log"} | _]}}
                }
              },
              model
            )
        end,
        checks: [
          Check.new(
            "a synchronized tree selects registered local inspection",
            fn model ->
              assert_empty_state(model,
                title: "Nothing to commit on main.",
                description: "Up to date with its upstream.",
                actions: [{"L", "Show log"}, {"B", "Blame line"}]
              )
            end
          ),
          Check.new("the sidebar owns keyboard focus", &assert_focus(&1, :git_status))
        ]
      ),
      Entry.built("git.status.clean_unavailable",
        start: [git_status: %{branch: "main", ahead: 0, behind: 0, entries: []}],
        reach: "1",
        recognize: fn model ->
          Model.open?(model, :git_status) and
            match?(
              %{
                ui: %{
                  git_status: %{ahead: 0, behind: 0, empty: %{actions: [%{id: "open_config"}]}}
                }
              },
              model
            )
        end,
        checks: [
          Check.new(
            "a synchronized tree without local history offers a real configuration remedy",
            fn model ->
              assert_empty_state(model,
                title: "Nothing to commit on main.",
                description: "Up to date with its upstream. Local history unavailable.",
                actions: [{"e", "Edit config"}]
              )
            end
          ),
          Check.new("the sidebar owns keyboard focus", &assert_focus(&1, :git_status))
        ]
      ),
      Entry.built("git.status.clean_ahead",
        start: [git_status: %{branch: "main", ahead: 2, entries: []}],
        reach: "1",
        recognize:
          &(Model.open?(&1, :git_status) and
              match?(%{ui: %{git_status: %{ahead: 2, empty: %{}}}}, &1)),
        checks: [
          Check.new(
            "a clean tree says so and offers the push that waits first, in the panel's own keys",
            fn model ->
              assert_empty_state(model,
                title: "Nothing to commit on main.",
                description: "2 commits to push.",
                actions: [
                  {"P", "Push to remote"},
                  {"l", "Pull updates"},
                  {"f", "Fetch updates"}
                ]
              )
            end
          ),
          Check.new(
            "the panel keeps the keyboard, so j and k move the steps",
            &assert_focus(&1, :git_status)
          )
        ]
      )
    ]
  end
end
