defmodule MingaEditor.RemoteCredentialsFlowTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Remote.CredentialPolicy.Candidate
  alias Minga.Remote.CredentialTransfer.Plan
  alias Minga.Remote.HostTrust
  alias Minga.Remote.SessionURL
  alias Minga.Remote.Target
  alias Minga.Test.Call
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaEditor.Agent.TurnRequest
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.RemoteCredentials
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Effects.RemoteCredentialTransfer
  alias MingaEditor.Remote.Operation
  alias MingaEditor.PromptUI
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.{Conversation, Conversations}

  alias MingaEditor.UI.Picker.{
    AgentConnectionSource,
    AgentModelSource,
    Context,
    Item,
    RemoteCredentialSource,
    RemoteServerSource
  }

  alias MingaEditor.UI.Prompt.RemoteCredentialConfirm

  @secret_value "sk-ant-editor-ui-secret-never-display"

  defmodule StubModelSession do
    use GenServer

    @spec start_link([MingaAgent.ModelCandidate.t()]) :: GenServer.on_start()
    def start_link(candidates), do: GenServer.start_link(__MODULE__, candidates)

    @impl GenServer
    def init(candidates), do: {:ok, candidates}

    @impl GenServer
    def handle_call(:get_available_models, _from, candidates),
      do: {:reply, {:ok, candidates}, candidates}

    def handle_call(:inference_route_context, _from, candidates),
      do: {:reply, {:error, :unsupported}, candidates}
  end

  defp sample_plan(action, existing?) do
    url = %SessionURL{scheme: :ssh, user: "dev", host: "devbox", port: nil, path: nil}

    target = %Target{
      ssh_url: url,
      server_name: "devbox",
      server_entry: %{name: "devbox", node: :"minga_server@100.64.0.12", cookie: :c}
    }

    trust = %HostTrust{
      server_name: "devbox",
      ssh_target: "dev@devbox",
      host_lookup: "devbox",
      primary_fingerprint: "SHA256:verifiedHostKeyFingerprint123456",
      key_type: "ssh-ed25519",
      fingerprints: ["SHA256:verifiedHostKeyFingerprint123456"],
      known_hosts_path: "/home/dev/.ssh/known_hosts"
    }

    Plan.new(action, %{
      target: target,
      host_trust: trust,
      provider: "anthropic",
      label: "Anthropic",
      remote_node: :"minga_server@100.64.0.12",
      remote_user: "dev",
      remote_hostname: "devbox.internal",
      remote_os: "linux",
      remote_config_dir: "/home/dev/.config/minga",
      remote_data_dir: "/home/dev/.local/share/minga",
      existing_in_file?: existing?,
      daemon_status: if(existing?, do: :configured_file, else: :unconfigured)
    })
  end

  test "RemoteServerSource, AgentConnectionSource, and remote credentials_not_configured expose explicit recovery actions without auto-transfer" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    # 1. Registered remote server action opens RemoteCredentialSource.
    entry = %{name: "devbox", node: :devbox@remote, cookie: :abcdefghijklmnopqrstuvwxyz123456}

    manager =
      start_supervised!({Minga.Distribution.ConnectionManager, name: nil, servers: [entry]})

    Minga.Distribution.ConnectionManager.lookup(:credentials, manager)
    assert_receive {:remote_hosts, :credentials, {:ok, [row]}}
    state = %{state | remote: %{state.remote | manager: manager}}

    item = %Item{
      id: {:remote, "devbox"},
      label: "devbox",
      meta: %{status: row.status, destination: row}
    }

    opened = RemoteServerSource.on_action(:send_credentials, item, state)

    assert {:picker,
            %{
              picker_ui: %{
                source: RemoteCredentialSource,
                context: %{mode: :send, server_name: "devbox", transfer_opts: [destination: ^row]}
              }
            }} =
             opened.shell_runtime.state.modal

    # 2. AgentConnectionSource offers remote send, remove, and direct manual OAuth on remote sessions.
    origin = %{
      target: %ConnectionTarget{session_id: "remote-1", session: self(), epoch: 1},
      remote_server: "devbox"
    }

    labels =
      AgentConnectionSource.setup_items(origin, Snapshot.new(%{}, nil)) |> Enum.map(& &1.label)

    assert "Send provider credentials…" in labels
    assert "Remove remote provider credential…" in labels
    assert "Sign in with ChatGPT manually on devbox" in labels

    # 3. Remote credentials_not_configured refusal preserves draft and points to explicit recovery actions.
    remote_id = "remote-conv-1"
    local_id = "local-conv-1"

    remote_entry =
      remote_id
      |> Conversation.new(MingaEditor.Agent.UIState.new(state.interaction.options_server))
      |> Conversation.set_remote_session(RemoteSession.new("devbox", remote_id, :connected))

    local_entry =
      Conversation.new(local_id, MingaEditor.Agent.UIState.new(state.interaction.options_server))

    state =
      state
      |> Conversations.open(remote_entry)
      |> Conversations.open(local_entry)
      |> Map.put(:last_conversation, remote_id)

    # Focused local conversation is not misclassified as remote even when last_conversation is remote.
    assert RemoteCredentials.remote_server_for_conversation(state, local_id, self()) == nil
    assert RemoteCredentials.remote_server_for_conversation(state, remote_id, self()) == "devbox"

    req = %TurnRequest{
      conversation: remote_id,
      session: self(),
      token: make_ref(),
      transport: :unsent,
      work: {:send, :plain, "hello remote", "hello remote"}
    }

    settled = AgentCommands.settle_turn_request(state, req, {:error, :credentials_not_configured})
    notice = settled.shell_runtime.state.notice.message
    assert notice =~ "devbox"
    assert notice =~ "Send provider credentials…"
    assert notice =~ "/login --manual"
    assert notice =~ "prompt was preserved"
  end

  test "unsupported credentials explain why and offer manual sign-in, while confirm flow requires separate replacement confirmation and preserves fingerprints" do
    ctx = start_editor("hello")
    state = %{Call.state(ctx.editor) | effect_scheduler: nil}

    oauth = %Candidate{
      provider: "openai_codex",
      label: "ChatGPT (OpenAI OAuth)",
      kind: :oauth,
      source: :oauth,
      exportable?: false,
      unsupported_reason: :rotating_refresh_token_unsupported,
      explanation: "ChatGPT OAuth uses rotating refresh tokens bound to one machine.",
      manual_sign_in: "Sign in directly with /login --manual."
    }

    [oauth_item] =
      RemoteCredentialSource.candidates(
        Context.from_editor_state(state, %{
          mode: :send,
          server_name: "devbox",
          candidates: [oauth]
        })
      )

    after_oauth = RemoteCredentialSource.on_select(oauth_item, state)
    assert after_oauth.shell_runtime.state.notice.message =~ "rotating refresh tokens"
    assert after_oauth.shell_runtime.state.notice.message =~ "/login --manual"
    refute PromptUI.open?(after_oauth)

    # Existing credential: confirm opens separate replacement prompt, Esc cancels cleanly.
    existing_plan = sample_plan(:send, true)
    effect = %RemoteCredentialTransfer{operation: {:prepare, :send, "devbox", "anthropic"}}

    req =
      Request.new(
        effect,
        {:remote_credential_prepare, :send, "devbox", "anthropic"},
        Policy.latest_wins()
      )

    {after_prepare, _} =
      RemoteCredentialTransfer.apply(
        Operation.track_effect(state, req, node()),
        Outcome.completed(req, existing_plan)
      )

    assert {:prompt, %{prompt_ui: %{kind: :review_confirm, generation: gen1} = prompt_ui}} =
             after_prepare.shell_runtime.state.modal

    assert gen1 > 0
    assert prompt_ui.label =~ "SHA256:verifiedHostKeyFingerprint123456"
    assert prompt_ui.label =~ "existing remote key present"
    refute prompt_ui.label =~ @secret_value

    # Raw `y` key events do not confirm a `:review_confirm` prompt.
    {after_raw_y, nil} = PromptUI.handle_key(after_prepare, ?y, 0)
    assert {:prompt, %{prompt_ui: %{generation: ^gen1}}} = after_raw_y.shell_runtime.state.modal

    after_yes = PromptUI.activate(after_prepare, gen1, "Yes")

    assert {:prompt, %{prompt_ui: %{kind: :review_confirm, generation: gen2} = replace_ui}} =
             after_yes.shell_runtime.state.modal

    assert gen2 > 0 and gen2 != gen1
    assert replace_ui.context.plan.state == :pending_replacement
    assert replace_ui.label =~ "Replace existing Anthropic credential on devbox"

    # A repeated raw `y` or stale activation carrying the first prompt's generation cannot confirm replacement.
    {after_repeat_y, nil} = PromptUI.handle_key(after_yes, ?y, 0)

    assert {:prompt, %{prompt_ui: %{generation: ^gen2}}} =
             after_repeat_y.shell_runtime.state.modal

    after_stale_yes = PromptUI.activate(after_yes, gen1, "Yes")

    assert {:prompt, %{prompt_ui: %{generation: ^gen2}}} =
             after_stale_yes.shell_runtime.state.modal

    {after_esc, nil} = PromptUI.handle_key(after_yes, 27, 0)
    assert after_esc.shell_runtime.state.notice.message =~ "Cancelled replacing Anthropic"

    # Activating the replacement prompt's own generation reaches execution.
    after_confirm_replace = PromptUI.activate(after_yes, gen2, "Yes")

    assert after_confirm_replace.shell_runtime.state.notice.message =~
             "Remote credential transfer is unavailable in this session."

    # Long server_name preserves the full verified SSH host key fingerprint.
    long_plan = %{
      existing_plan
      | host_trust: %{existing_plan.host_trust | server_name: String.duplicate("long-host-", 20)}
    }

    long_label = RemoteCredentialConfirm.label(long_plan)
    assert byte_size(long_label) <= 255
    assert long_label =~ "SHA256:verifiedHostKeyFingerprint123456"

    # Removal completion reports provider-side revocation guidance.
    rm_plan = sample_plan(:remove, true)
    rm_effect = %RemoteCredentialTransfer{operation: {:execute, rm_plan}}

    rm_req =
      Request.new(
        rm_effect,
        {:remote_credential_execute, :remove, "devbox", "anthropic"},
        Policy.latest_wins()
      )

    rm_outcome = %{
      action: :remove,
      server_name: "devbox",
      provider: "anthropic",
      label: "Anthropic",
      removed?: true,
      existed_before?: true,
      daemon_verification: :cleared,
      daemon_still_configured_via_env?: false,
      provider_revocation_required?: true,
      revocation_guidance: "Rotate or revoke at https://console.anthropic.com/settings/keys.",
      local_unchanged?: true
    }

    {after_rm, _} =
      RemoteCredentialTransfer.apply(
        Operation.track_effect(state, rm_req, node()),
        Outcome.completed(rm_req, rm_outcome)
      )

    assert after_rm.shell_runtime.state.notice.message =~ "console.anthropic.com"

    assert after_rm.shell_runtime.state.notice.message =~
             "confirmed the running daemon no longer reads it"

    # Removal preflight with empty SSH file + daemon path mismatch warns instead of claiming no key exists.
    mismatch_plan = %{sample_plan(:remove, false) | daemon_status: :path_mismatch}

    mismatch_effect = %RemoteCredentialTransfer{
      operation: {:prepare, :remove, "devbox", "anthropic"}
    }

    mismatch_req =
      Request.new(
        mismatch_effect,
        {:remote_credential_prepare, :remove, "devbox", "anthropic"},
        Policy.latest_wins()
      )

    {after_mismatch, _} =
      RemoteCredentialTransfer.apply(
        Operation.track_effect(state, mismatch_req, node()),
        Outcome.completed(mismatch_req, mismatch_plan)
      )

    mismatch_notice = after_mismatch.shell_runtime.state.notice.message
    assert mismatch_notice =~ "different config directory"
    assert mismatch_notice =~ "directly on devbox"
    refute PromptUI.open?(after_mismatch)
  end

  test "AgentModelSource keeps Connect another provider… reachable for remote sessions with usable models" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    anthropic_models = LLMDB.models() |> Enum.filter(&(&1.provider == :anthropic)) |> Enum.take(1)

    [candidate | _] =
      MingaAgent.ModelResolver.candidates(
        backend_spec: MingaAgent.ProviderPacks.Native.spec(),
        credential_snapshot: Snapshot.new(%{"anthropic" => :file}, nil),
        models: anthropic_models
      )

    session = start_supervised!({StubModelSession, [candidate]})

    connection = %MingaAgent.Session.ConnectionSnapshot{
      target: %ConnectionTarget{session_id: "remote-1", session: session, epoch: 1},
      credential_readiness: :configured,
      model_selection: candidate.selection,
      provider_phase: :ready,
      problem: nil,
      operation: :idle
    }

    origin = %{
      target: connection.target,
      connection: connection,
      connection_prompt: nil,
      remote_server: "devbox",
      remote_revision: 1,
      rows: {:cached, [candidate], nil, {:remote, 1}}
    }

    {:ok, items, _meta} = AgentModelSource.async_fetch(Context.from_editor_state(state, origin))
    connect_row = Enum.find(items, &(&1.label == "Connect another provider…"))
    assert connect_row != nil

    assert {:stay_open, {:nested, AgentConnectionSource, nested_ctx}} =
             AgentModelSource.selection_disposition(connect_row, origin)

    {:ok, nested_items, _meta} =
      AgentConnectionSource.async_fetch(Context.from_editor_state(state, nested_ctx))

    assert Enum.any?(nested_items, &(&1.label == "Send provider credentials…"))
  end
end
