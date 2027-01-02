defmodule MingaEditor.UI.Prompt.AgentSessionStopConfirm do
  @moduledoc """
  Prompt handler that confirms stopping a running or waiting Agent session from the Sessions sidebar.

  Stopping a turn interrupts in-flight work on that exact session turn, so `y` confirms and `n` or `Esc` keeps it running.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, SessionsSidebarWorkflow}
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Prompt.Handler

  # Frontends take a prompt label of at most this many bytes.
  @max_prompt_bytes 255

  @type target ::
          {:turn, pid(), String.t() | nil, {String.t(), String.t()}}
          | {:child, pid(), pid(), String.t()}

  @type context :: %{
          required(:key) => String.t(),
          required(:title) => String.t(),
          required(:target) => target()
        }

  @impl true
  @spec label() :: String.t()
  def label, do: "Stop this session? y stop · n keep it running"

  @doc "Builds a confirmation prompt naming the session being stopped."
  @spec label(String.t() | nil) :: String.t()
  def label(title) when is_binary(title) and title != "" do
    prefix = "Stop “"
    suffix = "”? y stop · n keep it running"
    title_bytes = @max_prompt_bytes - byte_size(prefix) - byte_size(suffix)

    prefix <> Handler.fit_title(title, title_bytes) <> suffix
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
  def on_cancel(state), do: NoticeWorkflow.publish(state, "Kept running.")

  @impl true
  @spec on_cancel(EditorState.t(), context() | nil) :: EditorState.t()
  def on_cancel(state, %{title: title}),
    do: NoticeWorkflow.publish(state, kept_message(title))

  def on_cancel(state, _context), do: on_cancel(state)

  @spec confirm(String.t(), EditorState.t(), context() | nil) :: EditorState.t()
  defp confirm(_text, state, nil),
    do: NoticeWorkflow.publish(state, "No session selected.")

  defp confirm(text, state, %{target: _target} = context) do
    normalized = text |> String.trim() |> String.downcase()

    if normalized in ["", "y", "yes"] do
      SessionsSidebarWorkflow.confirm_stop(state, context)
    else
      NoticeWorkflow.publish(state, kept_message(Map.get(context, :title)))
    end
  end

  @spec context_from_state(EditorState.t()) :: context() | nil
  defp context_from_state(%{
         shell_runtime: %{
           state: %{modal: {:prompt, %{prompt_ui: %{context: %{target: _} = context}}}}
         }
       }),
       do: context

  defp context_from_state(_state), do: nil

  @spec kept_message(String.t() | nil) :: String.t()
  defp kept_message(title) when is_binary(title) and title != "",
    do: "Kept “#{Handler.short_title(title)}” running."

  defp kept_message(_title), do: "Kept running."
end
