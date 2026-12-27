defmodule MingaEditor.UI.Picker.RemoteCredentialSource do
  @moduledoc """
  Picker source for selecting one provider credential to send to (or remove from) a registered remote headless Minga server.

  Shows both exportable local credentials and non-exportable local providers/routes (such as ChatGPT OAuth rotating refresh tokens, environment-only API keys, and external CLI logins like `minga-antigravity`/`agy`) so selecting an unsupported credential explains why exporting is blocked and offers manual sign-in instructions. Never displays any secret.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Remote.CredentialPolicy
  alias Minga.Remote.CredentialPolicy.Candidate
  alias MingaAgent.Credentials
  alias MingaEditor.Effects.RemoteCredentialTransfer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.Source

  @impl true
  @spec title() :: String.t()
  def title, do: "Send provider credentials"

  @impl true
  @spec row_layout() :: Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "select"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = ctx) do
    picker_ctx = picker_context(ctx)
    server_name = Map.get(picker_ctx, :server_name, "")
    mode = Map.get(picker_ctx, :mode, :send)
    transfer_opts = Map.get(picker_ctx, :transfer_opts, [])

    case mode do
      :remove ->
        remove_candidates(server_name, transfer_opts)

      _send ->
        send_candidates(picker_ctx, server_name, transfer_opts)
    end
  end

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(
        %Item{
          meta: %{
            mode: :send,
            server_name: server_name,
            candidate: %Candidate{exportable?: true} = candidate,
            transfer_opts: transfer_opts
          }
        },
        state
      ) do
    RemoteCredentialTransfer.prepare(state, :send, server_name, candidate.provider, transfer_opts)
  end

  def on_select(
        %Item{
          meta: %{
            mode: :send,
            candidate: %Candidate{exportable?: false} = candidate
          }
        },
        state
      ) do
    NoticeWorkflow.publish(state, "#{candidate.explanation} #{candidate.manual_sign_in}")
  end

  def on_select(
        %Item{
          meta: %{
            mode: :remove,
            server_name: server_name,
            provider: provider,
            transfer_opts: transfer_opts
          }
        },
        state
      ) do
    RemoteCredentialTransfer.prepare(state, :remove, server_name, provider, transfer_opts)
  end

  def on_select(%Item{id: :no_local_credentials}, state) do
    NoticeWorkflow.publish(
      state,
      "No local provider credentials found. Configure one locally with /auth <provider>, or sign in directly on the remote host with /login --manual."
    )
  end

  def on_select(_item, state), do: state

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec send_candidates(map(), String.t(), keyword()) :: [Item.t()]
  defp send_candidates(picker_ctx, server_name, transfer_opts) do
    candidates =
      case Map.get(picker_ctx, :candidates) do
        list when is_list(list) -> list
        nil -> CredentialPolicy.local_candidates(transfer_opts)
      end

    case candidates do
      [] ->
        [
          %Item{
            id: :no_local_credentials,
            label: "No local credentials configured",
            description:
              "Use /auth <provider> locally first, or sign in directly on #{server_name} with /login --manual."
          }
        ]

      list ->
        Enum.map(list, &send_item(&1, server_name, transfer_opts))
    end
  end

  @spec send_item(Candidate.t(), String.t(), keyword()) :: Item.t()
  defp send_item(%Candidate{exportable?: true} = candidate, server_name, transfer_opts) do
    %Item{
      id: {:send_credential, server_name, candidate.provider},
      label: candidate.label,
      description: "Send stored API key to #{server_name} (verifies host & confirms first)",
      status: Status.new(:ready, "exportable"),
      group: "Exportable",
      search_text: "#{candidate.provider} #{candidate.label}",
      meta: %{
        mode: :send,
        server_name: server_name,
        candidate: candidate,
        transfer_opts: transfer_opts
      }
    }
  end

  defp send_item(%Candidate{exportable?: false} = candidate, server_name, transfer_opts) do
    %Item{
      id: {:unsupported_credential, server_name, candidate.provider},
      label: candidate.label,
      description: candidate.manual_sign_in,
      status: Status.new(:warn, "manual"),
      group: "Manual sign-in required",
      search_text: "#{candidate.provider} #{candidate.label}",
      meta: %{
        mode: :send,
        server_name: server_name,
        candidate: candidate,
        transfer_opts: transfer_opts
      }
    }
  end

  @spec remove_candidates(String.t(), keyword()) :: [Item.t()]
  defp remove_candidates(server_name, transfer_opts) do
    Credentials.known_providers()
    |> Enum.map(fn provider ->
      label = CredentialPolicy.provider_label(provider)

      %Item{
        id: {:remove_credential, server_name, provider},
        label: label,
        description: "Remove stored #{label} API key copy from #{server_name}",
        group: "Remove remote copy",
        search_text: "#{provider} #{label} remove revoke",
        meta: %{
          mode: :remove,
          server_name: server_name,
          provider: provider,
          transfer_opts: transfer_opts
        }
      }
    end)
  end

  @spec picker_context(Context.t()) :: map()
  defp picker_context(%Context{picker_ui: %{context: context}}) when is_map(context), do: context
  defp picker_context(%Context{}), do: %{}
end
