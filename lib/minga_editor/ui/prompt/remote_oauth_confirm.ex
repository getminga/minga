defmodule MingaEditor.UI.Prompt.RemoteOAuthConfirm do
  @moduledoc """
  Explicit confirmation prompt opened after local OpenAI OAuth succeeds when one remote headless Minga server is currently connected.

  Confirming runs local-browser-assisted OpenAI OAuth for that server so it mints its own independent refresh token. Canceling leaves the remote server untouched.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Effects.RemoteOAuth
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Prompt.Handler

  @impl true
  @spec label() :: String.t()
  def label, do: "Also sign in connected remote server with OpenAI?"

  @doc "Builds a bounded confirmation label naming the connected server."
  @spec label(ConnectionManager.destination()) :: String.t()
  def label(%{name: server_name}) when is_binary(server_name) do
    Handler.fit_with_name(
      "Also sign in ",
      server_name,
      " with OpenAI? Opens your browser once so it mints its own token."
    )
  end

  def label(_other), do: label()

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(_text, state),
    do: NoticeWorkflow.publish(state, "No remote OpenAI sign-in pending.")

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(text, state, %{destination: %{name: _} = row} = ctx) do
    if Handler.review_confirmed?(text) do
      RemoteOAuth.start(state, [row], Map.get(ctx, :oauth_opts, []))
    else
      on_cancel(state, ctx)
    end
  end

  def on_submit(text, state, _context), do: on_submit(text, state)

  @impl true
  @spec on_cancel(EditorState.t()) :: EditorState.t()
  def on_cancel(state),
    do: NoticeWorkflow.publish(state, "Skipped remote OpenAI sign-in. Local login is unchanged.")

  @impl true
  @spec on_cancel(EditorState.t(), map() | nil) :: EditorState.t()
  def on_cancel(state, %{destination: %{name: server_name}}) do
    NoticeWorkflow.publish(
      state,
      "Skipped OpenAI sign-in for #{server_name}. Local login is unchanged."
    )
  end

  def on_cancel(state, _context), do: on_cancel(state)
end
