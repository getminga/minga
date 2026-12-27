defmodule MingaEditor.UI.Prompt.RemoteCredentialConfirm do
  @moduledoc """
  Explicit confirmation prompt handler for sending or removing one provider credential on a verified remote headless Minga server.

  Never displays any secret. Confirming a transfer when a remote key already exists opens a separate confirmation prompt specifically authorizing replacement.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias Minga.Remote.CredentialTransfer.Plan
  alias MingaEditor.Effects.RemoteCredentialTransfer
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @max_prompt_bytes 255
  @ellipsis "…"

  @impl true
  @spec label() :: String.t()
  def label, do: "Confirm remote provider credential change? (y/n): "

  @doc "Builds the secret-free confirmation prompt for the current `%Plan{}` state, preserving the full SSH host key fingerprint."
  @spec label(Plan.t()) :: String.t()
  def label(%Plan{state: :pending_transfer} = plan) do
    existing =
      if plan.existing_in_file?, do: "existing remote key present", else: "no remote key yet"

    fit_with_server(
      "Send #{plan.label} API key to ",
      plan.host_trust.server_name,
      " (#{plan.host_trust.primary_fingerprint}; #{existing})? Grants API access; local login unchanged. (y/n): "
    )
  end

  def label(%Plan{state: :pending_replacement} = plan) do
    fit_with_server(
      "Replace existing #{plan.label} credential on ",
      plan.host_trust.server_name,
      " (#{plan.host_trust.primary_fingerprint})? Overwrites remote copy only. (y/n): "
    )
  end

  def label(%Plan{state: :pending_removal} = plan) do
    fit_with_server(
      "Remove stored #{plan.label} credential from ",
      plan.host_trust.server_name,
      " (#{plan.host_trust.primary_fingerprint})? Local login unchanged. (y/n): "
    )
  end

  def label(%Plan{}), do: label()

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(_text, state),
    do: NoticeWorkflow.publish(state, "No remote credential operation pending.")

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(text, state, %{plan: %Plan{} = plan} = ctx) do
    if confirmed?(text) do
      advance_plan(state, plan, Map.get(ctx, :transfer_opts, []))
    else
      cancel_plan(state, plan)
    end
  end

  def on_submit(text, state, _context), do: on_submit(text, state)

  @impl true
  @spec on_cancel(EditorState.t()) :: EditorState.t()
  def on_cancel(state),
    do:
      NoticeWorkflow.publish(
        state,
        "Remote credential operation cancelled. Existing credentials preserved."
      )

  @impl true
  @spec on_cancel(EditorState.t(), map() | nil) :: EditorState.t()
  def on_cancel(state, %{plan: %Plan{} = plan}), do: cancel_plan(state, plan)
  def on_cancel(state, _context), do: on_cancel(state)

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec advance_plan(EditorState.t(), Plan.t(), keyword()) :: EditorState.t()
  defp advance_plan(state, %Plan{state: :pending_replacement} = plan, transfer_opts) do
    case Plan.confirm_replacement(plan) do
      {:ok, %Plan{state: :confirmed} = confirmed} ->
        RemoteCredentialTransfer.execute(state, confirmed, transfer_opts)

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "Replacement confirmation was no longer valid.")
    end
  end

  defp advance_plan(state, %Plan{} = plan, transfer_opts) do
    case Plan.confirm(plan) do
      {:ok, %Plan{state: :pending_replacement} = next_plan} ->
        PromptUI.open(state, __MODULE__,
          kind: :confirm,
          label: label(next_plan),
          context: %{plan: next_plan, transfer_opts: transfer_opts}
        )

      {:ok, %Plan{state: :confirmed} = confirmed} ->
        RemoteCredentialTransfer.execute(state, confirmed, transfer_opts)

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "Confirmation was no longer valid.")
    end
  end

  @spec cancel_plan(EditorState.t(), Plan.t()) :: EditorState.t()
  defp cancel_plan(state, %Plan{} = plan) do
    _cancelled = Plan.cancel(plan)

    msg =
      case plan.state do
        :pending_replacement ->
          "Cancelled replacing #{plan.label} credential on #{plan.host_trust.server_name}. Existing credentials on both ends were preserved."

        :pending_removal ->
          "Cancelled removing #{plan.label} credential from #{plan.host_trust.server_name}. Existing credentials were preserved."

        _other ->
          "Cancelled sending #{plan.label} credential to #{plan.host_trust.server_name}. Existing credentials on both ends were preserved."
      end

    NoticeWorkflow.publish(state, msg)
  end

  # In PromptUI `kind: :confirm`, pressing `y`/`Y` or activating "Yes" invokes `on_submit` with `""`.
  @spec confirmed?(String.t()) :: boolean()
  defp confirmed?(text) when is_binary(text) do
    normalized = text |> String.trim() |> String.downcase()
    normalized in ["", "y", "yes"]
  end

  @spec fit_with_server(String.t(), String.t(), String.t()) :: String.t()
  defp fit_with_server(prefix, server_name, suffix) do
    full = prefix <> server_name <> suffix

    if byte_size(full) <= @max_prompt_bytes do
      full
    else
      budget = @max_prompt_bytes - byte_size(prefix) - byte_size(suffix)

      if budget > byte_size(@ellipsis) do
        prefix <>
          truncate_bytes(server_name, budget - byte_size(@ellipsis)) <> @ellipsis <> suffix
      else
        truncate_bytes(full, @max_prompt_bytes - byte_size(@ellipsis)) <> @ellipsis
      end
    end
  end

  @spec truncate_bytes(String.t(), non_neg_integer()) :: String.t()
  defp truncate_bytes(text, budget) do
    {kept, _used} =
      text
      |> String.graphemes()
      |> Enum.reduce_while({"", 0}, fn grapheme, {acc, used} ->
        next = used + byte_size(grapheme)
        if next <= budget, do: {:cont, {acc <> grapheme, next}}, else: {:halt, {acc, used}}
      end)

    kept
  end
end
