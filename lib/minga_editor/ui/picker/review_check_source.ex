defmodule MingaEditor.UI.Picker.ReviewCheckSource do
  @moduledoc "Native picker choices for an inspected review proposal or its active trial."

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.LiveDefinitionWorkflow
  alias MingaEditor.UI.Picker.{Context, Item}

  @impl true
  def title, do: "Review Check"

  @impl true
  def candidates(%Context{picker_ui: %{context: %{inspection: ref}}}) do
    [
      %Item{
        id: {:decide, ref, :decline},
        label: "Decline",
        description: "Leave the proposal inactive",
        meta: %{native_only?: true}
      },
      %Item{
        id: {:decide, ref, :try},
        label: "Try exact revision",
        description: "Compile and allow this review check in the current session",
        meta: %{native_only?: true}
      }
    ]
  end

  def candidates(%Context{picker_ui: %{context: %{trials: trials}}}),
    do: Enum.flat_map(trials, &trial_rows/1)

  def candidates(_context), do: []

  @impl true
  def on_select(%Item{id: {:decide, ref, decision}}, state),
    do: LiveDefinitionWorkflow.decide(state, ref, decision)

  def on_select(%Item{id: {:control, trial, action}}, state),
    do: LiveDefinitionWorkflow.control(state, trial, action)

  def on_select(_item, state), do: state

  defp trial_rows(trial) do
    actions =
      if trial.group,
        do: [{:complete, "Activate completed source group"}, {:abort, "Abort source group"}],
        else: [{:begin, "Begin grouped source save"}]

    actions =
      if trial.previous?, do: [{:restore, "Restore previous revision"} | actions], else: actions

    Enum.map(Enum.reverse([{:remove, "Remove trial"} | Enum.reverse(actions)]), fn {action, label} ->
      %Item{
        id: {:control, trial, action},
        label: label,
        description: trial.description,
        meta: %{native_only?: true}
      }
    end)
  end
end
