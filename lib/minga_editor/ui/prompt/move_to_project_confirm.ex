defmodule MingaEditor.UI.Prompt.MoveToProjectConfirm do
  @moduledoc """
  Single `y/n` confirmation prompt asking whether to move files from a non-empty scratch workspace into the destination project directory.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias Minga.UserPaths
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec label() :: String.t()
  def label, do: "Move scratch files into target project? (y/n): "

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(text, state), do: confirm(text, state, pending_from(nil, state))

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(text, state, context), do: confirm(text, state, pending_from(context, state))

  @impl true
  @spec on_cancel(EditorState.t()) :: EditorState.t()
  def on_cancel(state), do: NoticeWorkflow.publish(state, "Move to project cancelled.")

  @impl true
  @spec on_cancel(EditorState.t(), map() | nil) :: EditorState.t()
  def on_cancel(state, context) do
    case pending_from(context, state) do
      nil -> on_cancel(state)
      pending -> ProjectMove.cancel_scratch_confirm(state, pending)
    end
  end

  @spec confirm(String.t(), EditorState.t(), ProjectMove.pending_target() | nil) ::
          EditorState.t()
  defp confirm(_text, state, nil),
    do: NoticeWorkflow.publish(state, "Move to project cancelled.")

  defp confirm(text, state, pending) do
    answer = text |> String.trim() |> String.downcase()

    cond do
      answer in ["y", "yes"] ->
        ProjectMove.confirm_scratch_move(state, pending, true)

      answer in ["n", "no"] ->
        ProjectMove.confirm_scratch_move(state, pending, false)

      true ->
        target = UserPaths.collapse_home(elem(pending.target, 1))
        ProjectMove.cancel_scratch_confirm(state, pending, "Move to #{target} cancelled.")
    end
  end

  @spec pending_from(map() | nil, EditorState.t()) :: ProjectMove.pending_target() | nil
  defp pending_from(%{pending: pending}, _state) when is_map(pending), do: pending

  defp pending_from(_context, %{
         shell_runtime: %{
           state: %{modal: {:prompt, %{prompt_ui: %{context: %{pending: pending}}}}}
         }
       })
       when is_map(pending),
       do: pending

  defp pending_from(_context, _state), do: nil
end
