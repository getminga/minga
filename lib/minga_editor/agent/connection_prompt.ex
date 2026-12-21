defmodule MingaEditor.Agent.ConnectionPrompt do
  @moduledoc "The exact named conversation and setup operation waiting for local credential input."

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaAgent.Credentials.Secret
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaEditor.Agent.{ConnectionInput, ConnectionSetup}
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:target, :operation_ref, :kind]
  defstruct [:target, :operation_ref, :kind, :authorization_url]

  @type t :: %__MODULE__{
          target: ConnectionTarget.t(),
          operation_ref: reference(),
          kind: ConnectionInput.input_kind(),
          authorization_url: String.t() | nil
        }

  @doc "Checks whether the derived Session connection still owns this input request."
  @spec current?(t(), ConnectionSnapshot.t() | nil) :: boolean()
  def current?(%__MODULE__{target: target, operation_ref: ref}, %ConnectionSnapshot{
        target: target,
        operation: {:connecting, ref}
      }),
      do: true

  def current?(%__MODULE__{}, _connection), do: false

  @impl true
  @spec label() :: String.t()
  def label, do: "API key: "

  @doc "Labels the masked input for the exact setup method."
  @spec label(t()) :: String.t()
  def label(%__MODULE__{kind: {:api_key, provider}}),
    do: "#{String.capitalize(provider)} API key: "

  def label(%__MODULE__{kind: {:gateway_token, gateway}}),
    do: "#{gateway.name} token (#{gateway.base_url}): "

  def label(%__MODULE__{kind: {:oauth_manual, _, _}}), do: "OpenAI authorization redirect: "

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(_text, state),
    do: NoticeWorkflow.publish(state, "Open Models and connections to enter an API key.")

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(text, state, %__MODULE__{} = prompt),
    do: ConnectionSetup.submit(state, prompt, Secret.new(text))

  def on_submit(text, state, _context), do: on_submit(text, state)

  @impl true
  @spec on_cancel(EditorState.t(), map() | nil) :: EditorState.t()
  def on_cancel(state, %__MODULE__{} = prompt), do: ConnectionSetup.cancel(state, prompt)
  def on_cancel(state, _context), do: state
end
