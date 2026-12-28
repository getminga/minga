defmodule MingaEditor.UI.Prompt.AgentSessionDeleteConfirm do
  @moduledoc """
  Prompt handler that confirms permanently deleting a saved Agent conversation.

  Deletion removes the saved transcript from disk and cannot be undone, so only `y` or `yes` proceeds.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, SessionsSidebarWorkflow}
  alias MingaEditor.State, as: EditorState

  @max_title_graphemes 60
  # Frontends take a prompt label of at most this many bytes.
  @max_prompt_bytes 255
  @ellipsis "…"

  @type context :: %{
          required(:session_id) => String.t(),
          required(:title) => String.t(),
          required(:pid) => pid() | nil,
          required(:config_dir) => String.t() | nil
        }

  @impl true
  @spec label() :: String.t()
  def label, do: "Delete this conversation? It cannot be undone. (y/n): "

  @doc "Builds a confirmation prompt naming the conversation being deleted."
  @spec label(String.t() | nil) :: String.t()
  def label(title) when is_binary(title) and title != "" do
    prefix = "Delete \""
    suffix = "\"? It cannot be undone. (y/n): "
    title_bytes = @max_prompt_bytes - byte_size(prefix) - byte_size(suffix)

    prefix <> fit(title, title_bytes) <> suffix
  end

  def label(_title), do: label()

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(text, state), do: confirm(text, state, context_from_state(state))

  @impl true
  @spec on_submit(String.t(), EditorState.t(), context() | nil) :: EditorState.t()
  def on_submit(text, state, nil), do: confirm(text, state, context_from_state(state))
  def on_submit(text, state, context), do: confirm(text, state, context)

  @impl true
  @spec on_cancel(EditorState.t()) :: EditorState.t()
  def on_cancel(state), do: NoticeWorkflow.publish(state, "Kept conversation.")

  @spec confirm(String.t(), EditorState.t(), context() | nil) :: EditorState.t()
  defp confirm(_text, state, nil),
    do: NoticeWorkflow.publish(state, "No conversation selected.")

  defp confirm(text, state, %{session_id: id} = context) when is_binary(id) do
    if String.downcase(String.trim(text)) in ["y", "yes"] do
      SessionsSidebarWorkflow.delete_session(state, context)
    else
      NoticeWorkflow.publish(state, kept_message(Map.get(context, :title)))
    end
  end

  @spec context_from_state(EditorState.t()) :: context() | nil
  defp context_from_state(%{
         shell_runtime: %{
           state: %{modal: {:prompt, %{prompt_ui: %{context: %{session_id: id} = context}}}}
         }
       })
       when is_binary(id),
       do: context

  defp context_from_state(_state), do: nil

  @spec kept_message(String.t() | nil) :: String.t()
  defp kept_message(title) when is_binary(title) and title != "",
    do: "Kept \"#{short_title(title)}\"."

  defp kept_message(_title), do: "Kept conversation."

  @spec short_title(String.t()) :: String.t()
  defp short_title(title) do
    if String.length(title) > @max_title_graphemes,
      do: String.slice(title, 0, @max_title_graphemes) <> @ellipsis,
      else: title
  end

  @spec fit(String.t(), non_neg_integer()) :: String.t()
  defp fit(text, max_bytes) do
    text = short_title(text)

    if byte_size(text) <= max_bytes,
      do: text,
      else: take_bytes(text, max(0, max_bytes - byte_size(@ellipsis))) <> @ellipsis
  end

  @spec take_bytes(String.t(), non_neg_integer()) :: String.t()
  defp take_bytes(text, budget) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({"", 0}, fn grapheme, {acc, bytes} ->
      next = bytes + byte_size(grapheme)
      if next <= budget, do: {:cont, {acc <> grapheme, next}}, else: {:halt, {acc, bytes}}
    end)
    |> elem(0)
  end
end
