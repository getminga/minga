defmodule MingaEditor.RemoteOAuthFlowTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Distribution.ConnectionManager
  alias Minga.Test.Call
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaEditor.Agent.{ConnectionSetup, UIState}
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Effects.RemoteOAuth
  alias MingaEditor.PromptUI
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.UI.Picker.{Context, RemoteOAuthSource}
  alias MingaEditor.UI.Prompt.RemoteOAuthConfirm

  defp start_manager(servers) do
    registry = :"remote_oauth_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    start_supervised!(
      {ConnectionManager,
       name: nil,
       servers: servers,
       events_registry: registry,
       connect_fun: fn _node -> true end,
       set_cookie_fun: fn _node, _cookie -> true end}
    )
  end

  defp connect_servers(manager, names_to_connect) do
    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, rows}}

    for row <- rows, row.name in names_to_connect do
      ConnectionManager.connect(row, {:dial, row.name}, manager)
      assert_receive {:remote_hosts, {:dial, _name}, {:connected, _connected_row}}
    end

    ConnectionManager.destinations(manager)
  end

  defp state_with_local_oauth_conversation(state, manager) do
    id = "local-oauth-conv"
    session = self()
    target = %ConnectionTarget{session_id: id, session: session, epoch: 1}

    snapshot = %ConnectionSnapshot{
      target: target,
      operation: :idle,
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :ready,
      problem: nil
    }

    ui =
      state.interaction.options_server
      |> UIState.new()
      |> UIState.project_connection(snapshot)

    conv =
      Conversation.new(id, ui)
      |> Map.put(:session, session)

    state =
      state
      |> Conversations.open(conv)
      |> Conversations.remember(id)
      |> Conversations.open_in_split(id)
      |> Map.put(:last_conversation, id)
      |> Map.put(:remote, %{state.remote | manager: manager})

    {state, target}
  end

  describe "ConnectionSetup.oauth_saved/2 post-reauth trigger" do
    test "leaves modal closed when no remote servers are connected (disconnected servers are excluded)" do
      ctx = start_editor("hello")
      base = Call.state(ctx.editor)

      manager =
        start_manager([
          %{
            name: "offline-box",
            node: :"minga_server@100.64.0.10",
            cookie: :abcdefghijklmnopqrstuvwxyz123456
          }
        ])

      {state, target} = state_with_local_oauth_conversation(base, manager)
      updated = ConnectionSetup.oauth_saved(state, target)

      assert updated.shell_runtime.state.modal == :none
      assert updated.shell_runtime.state.notice.message == "OpenAI sign-in saved."
    end

    test "opens RemoteOAuthConfirm for the one connected server while ignoring disconnected hosts, and never clobbers an open modal" do
      ctx = start_editor("hello")
      base = %{Call.state(ctx.editor) | effect_scheduler: nil}

      manager =
        start_manager([
          %{
            name: "devbox",
            node: :"minga_server@100.64.0.11",
            cookie: :abcdefghijklmnopqrstuvwxyz123456
          },
          %{
            name: "offline-box",
            node: :"minga_server@100.64.0.12",
            cookie: :abcdefghijklmnopqrstuvwxyz123456
          }
        ])

      connect_servers(manager, ["devbox"])
      {state, target} = state_with_local_oauth_conversation(base, manager)

      # 1. Opens review_confirm prompt naming only the connected server.
      opened = ConnectionSetup.oauth_saved(state, target)

      assert {:prompt, %{prompt_ui: %{kind: :review_confirm, generation: gen} = prompt_ui}} =
               opened.shell_runtime.state.modal

      assert prompt_ui.handler == RemoteOAuthConfirm
      assert prompt_ui.label =~ "devbox"
      refute prompt_ui.label =~ "offline-box"
      assert prompt_ui.context.destination.name == "devbox"

      # Raw `y` does not confirm a `:review_confirm` prompt.
      {after_raw_y, nil} = PromptUI.handle_key(opened, ?y, 0)
      assert {:prompt, %{prompt_ui: %{generation: ^gen}}} = after_raw_y.shell_runtime.state.modal

      # Esc cancels cleanly with no remote calls.
      {after_esc, nil} = PromptUI.handle_key(opened, 27, 0)
      assert after_esc.shell_runtime.state.modal == :none
      assert after_esc.shell_runtime.state.notice.message =~ "Skipped OpenAI sign-in for devbox"

      # Confirming invokes RemoteOAuth.start (effect_scheduler is nil in this fixture, proving dispatch reached start/3).
      after_yes = PromptUI.activate(opened, gen, "Yes")

      assert after_yes.shell_runtime.state.notice.message =~
               "Remote OpenAI sign-in is unavailable"

      # 2. If another modal is already open, oauth_saved/2 must not clobber it.
      existing_modal_state =
        PromptUI.open(state, RemoteOAuthConfirm,
          kind: :review_confirm,
          label: "Existing prompt"
        )

      after_with_modal = ConnectionSetup.oauth_saved(existing_modal_state, target)

      assert {:prompt, %{prompt_ui: %{label: "Existing prompt"}}} =
               after_with_modal.shell_runtime.state.modal
    end

    test "opens RemoteOAuthSource picker when two or more remote servers are connected, excluding disconnected servers" do
      ctx = start_editor("hello")
      base = %{Call.state(ctx.editor) | effect_scheduler: nil}

      manager =
        start_manager([
          %{
            name: "gpu-box",
            node: :"minga_server@100.64.0.21",
            cookie: :abcdefghijklmnopqrstuvwxyz123456
          },
          %{
            name: "devbox",
            node: :"minga_server@100.64.0.22",
            cookie: :abcdefghijklmnopqrstuvwxyz123456
          },
          %{
            name: "offline-box",
            node: :"minga_server@100.64.0.23",
            cookie: :abcdefghijklmnopqrstuvwxyz123456
          }
        ])

      connect_servers(manager, ["devbox", "gpu-box"])
      {state, target} = state_with_local_oauth_conversation(base, manager)

      opened = ConnectionSetup.oauth_saved(state, target)

      assert {:picker, %{picker_ui: %{source: RemoteOAuthSource, context: picker_ctx}}} =
               opened.shell_runtime.state.modal

      items = RemoteOAuthSource.candidates(Context.from_editor_state(opened, picker_ctx))

      assert Enum.map(items, & &1.label) == ["All connected servers", "devbox", "gpu-box"]
      [all_item, devbox_item, gpu_item] = items
      assert Enum.map(all_item.meta.destinations, & &1.name) == ["devbox", "gpu-box"]
      assert Enum.map(devbox_item.meta.destinations, & &1.name) == ["devbox"]
      assert Enum.map(gpu_item.meta.destinations, & &1.name) == ["gpu-box"]

      # Selecting a single server dispatches RemoteOAuth.start for that server.
      after_single = RemoteOAuthSource.on_select(devbox_item, base)

      assert after_single.shell_runtime.state.notice.message =~
               "Remote OpenAI sign-in is unavailable"

      # Selecting "All connected servers" dispatches RemoteOAuth.start for all connected servers.
      after_all = RemoteOAuthSource.on_select(all_item, base)

      assert after_all.shell_runtime.state.notice.message =~
               "Remote OpenAI sign-in is unavailable"
    end

    test "does not offer remote OAuth modal for a remote-originated oauth_saved event" do
      ctx = start_editor("hello")
      base = Call.state(ctx.editor)

      manager =
        start_manager([
          %{
            name: "devbox",
            node: :"minga_server@100.64.0.24",
            cookie: :abcdefghijklmnopqrstuvwxyz123456
          }
        ])

      connect_servers(manager, ["devbox"])
      {state, target} = state_with_local_oauth_conversation(base, manager)

      remote_state =
        Conversations.update(
          state,
          target.session_id,
          &Conversation.set_remote_session(
            &1,
            RemoteSession.new("devbox", target.session_id, :connected)
          )
        )

      updated = ConnectionSetup.oauth_saved(remote_state, target)
      assert updated.shell_runtime.state.modal == :none
    end
  end

  describe "RemoteOAuth effect batch execution and formatting" do
    defp fake_row(name, peer) do
      %{
        name: name,
        node: peer,
        owner: self(),
        revision: make_ref(),
        attempt: make_ref(),
        retrying?: false,
        status: :connected,
        error: nil
      }
    end

    test "runs single host successfully and reports older daemon upgrade guidance cleanly" do
      ctx = start_editor("hello")
      state = Call.state(ctx.editor)
      devbox = fake_row("devbox", :"devbox@100.64.0.1")

      # 1. Single host success.
      ok_effect = %RemoteOAuth{
        destinations: [devbox],
        opts: [
          offered_fun: fn _row -> true end,
          flow_fun: fn begin_fun, complete_fun, _opts ->
            assert {:ok, "https://auth.openai.com/oauth/authorize?state=s", "ref-1"} =
                     begin_fun.(1455)

            assert {:ok, :openai} = complete_fun.("ref-1", "code-secret#s")
            {:ok, :openai}
          end,
          begin_fun: fn _node, _pid, [port: 1455] ->
            {:ok, "https://auth.openai.com/oauth/authorize?state=s", "ref-1"}
          end,
          complete_fun: fn _node, "ref-1", "code-secret#s", _pid -> {:ok, :openai} end
        ]
      }

      assert {:ok, %{results: [{"devbox", :ok}]}} = RemoteOAuth.run(ok_effect)

      req = Request.new(ok_effect, :remote_oauth, Policy.fifo(0))

      {applied, _} =
        RemoteOAuth.apply(state, Outcome.completed(req, %{results: [{"devbox", :ok}]}))

      assert applied.shell_runtime.state.notice.message ==
               "Signed in devbox with OpenAI. Local login is unchanged."

      refute applied.shell_runtime.state.notice.message =~ "code-secret"

      # 2. Older daemon returning :unsupported reports upgrade guidance cleanly.
      old_effect = %RemoteOAuth{
        destinations: [devbox],
        opts: [
          offered_fun: fn _row -> true end,
          flow_fun: fn begin_fun, _complete_fun, _opts ->
            case begin_fun.(1455) do
              {:error, reason} -> {:error, {:begin_failed, reason}}
            end
          end,
          begin_fun: fn _node, _pid, _opts -> {:error, :unsupported} end
        ]
      }

      assert {:ok, %{results: [{"devbox", {:error, :upgrade_required}}]}} =
               RemoteOAuth.run(old_effect)

      {applied_old, _} =
        RemoteOAuth.apply(
          state,
          Outcome.completed(req, %{results: [{"devbox", {:error, :upgrade_required}}]})
        )

      assert applied_old.shell_runtime.state.notice.message =~ "minga remote upgrade"
      assert applied_old.shell_runtime.state.notice.message =~ "/login --manual"
    end

    test "continues past immediate per-host failures and halts remaining hosts on browser timeout" do
      parent = self()
      old_box = fake_row("old-box", :"old@100.64.0.1")
      dropped_box = fake_row("dropped-box", :"dropped@100.64.0.2")
      devbox = fake_row("devbox", :"devbox@100.64.0.3")
      slow_box = fake_row("slow-box", :"slow@100.64.0.4")
      never_box = fake_row("never-box", :"never@100.64.0.5")

      effect = %RemoteOAuth{
        destinations: [old_box, dropped_box, devbox, slow_box, never_box],
        opts: [
          offered_fun: fn row -> row.name != "dropped-box" end,
          flow_fun: fn begin_fun, complete_fun, _opts ->
            case begin_fun.(1455) do
              {:ok, "timeout", _ref} -> {:error, :timeout}
              {:ok, _url, ref} -> complete_fun.(ref, "c#s")
              {:error, reason} -> {:error, {:begin_failed, reason}}
            end
          end,
          begin_fun: fn node, _pid, _opts ->
            send(parent, {:begin_called, node})

            case node do
              :"old@100.64.0.1" -> {:error, :unsupported}
              :"devbox@100.64.0.3" -> {:ok, "ok-url", "ref-dev"}
              :"slow@100.64.0.4" -> {:ok, "timeout", "ref-slow"}
              :"never@100.64.0.5" -> {:ok, "never-url", "ref-never"}
            end
          end,
          complete_fun: fn _node, _ref, _pasted, _pid -> {:ok, :openai} end
        ]
      }

      assert {:ok, %{results: results}} = RemoteOAuth.run(effect)

      assert results == [
               {"old-box", {:error, :upgrade_required}},
               {"dropped-box", {:error, :disconnected}},
               {"devbox", :ok},
               {"slow-box", {:error, :timeout}},
               {"never-box", :skipped}
             ]

      assert_receive {:begin_called, :"old@100.64.0.1"}
      refute_received {:begin_called, :"dropped@100.64.0.2"}
      assert_receive {:begin_called, :"devbox@100.64.0.3"}
      assert_receive {:begin_called, :"slow@100.64.0.4"}
      refute_received {:begin_called, :"never@100.64.0.5"}

      summary = RemoteOAuth.format_summary(results)
      assert summary =~ "Signed in: devbox."

      assert summary =~
               "Failed: old-box (upgrade required), dropped-box (disconnected), slow-box (timed out)."

      assert summary =~ "Skipped: never-box."
      assert summary =~ "Local login is unchanged."
    end

    test "halts remaining hosts on browser denial (:authorization_denied) and re-validates destination before complete_fun" do
      parent = self()
      devbox = fake_row("devbox", :"devbox@100.64.0.10")
      gpu_box = fake_row("gpu-box", :"gpu@100.64.0.11")

      # 1. Browser Cancel/Deny (:authorization_denied) stops remaining hosts.
      denied_effect = %RemoteOAuth{
        destinations: [devbox, gpu_box],
        opts: [
          offered_fun: fn _row -> true end,
          flow_fun: fn begin_fun, _complete_fun, _opts ->
            {:ok, _url, _ref} = begin_fun.(1455)
            {:error, :authorization_denied}
          end,
          begin_fun: fn node, _pid, _opts ->
            send(parent, {:denied_begin, node})
            {:ok, "url", "ref"}
          end
        ]
      }

      assert {:ok,
              %{results: [{"devbox", {:error, :authorization_denied}}, {"gpu-box", :skipped}]}} =
               RemoteOAuth.run(denied_effect)

      assert_receive {:denied_begin, :"devbox@100.64.0.10"}
      refute_received {:denied_begin, :"gpu@100.64.0.11"}

      # 2. Disconnecting while the browser tab is open prevents complete_fun from redialing.
      offered_agent = start_supervised!({Agent, fn -> true end})

      dropped_mid_flow = %RemoteOAuth{
        destinations: [devbox],
        opts: [
          offered_fun: fn _row -> Agent.get(offered_agent, & &1) end,
          flow_fun: fn begin_fun, complete_fun, _opts ->
            assert {:ok, _url, ref} = begin_fun.(1455)
            # Server disconnects while user is in the browser.
            Agent.update(offered_agent, fn _ -> false end)

            case complete_fun.(ref, "code#state") do
              {:ok, :openai} -> {:ok, :openai}
              {:error, reason} -> {:error, {:complete_failed, reason}}
            end
          end,
          begin_fun: fn _node, _pid, _opts -> {:ok, "url", "ref-mid"} end,
          complete_fun: fn node, ref, pasted, _pid ->
            send(parent, {:unexpected_complete, node, ref, pasted})
            {:ok, :openai}
          end
        ]
      }

      assert {:ok, %{results: [{"devbox", {:error, :disconnected}}]}} =
               RemoteOAuth.run(dropped_mid_flow)

      refute_received {:unexpected_complete, _, _, _}

      # 3. Effect results keep only typed atom error reasons (no raw launcher or provider strings).
      typed_error_effect = %RemoteOAuth{
        destinations: [devbox],
        opts: [
          offered_fun: fn _row -> true end,
          flow_fun: fn _begin_fun, _complete_fun, _opts -> {:error, :browser_launch_failed} end
        ]
      }

      assert {:ok, %{results: [{"devbox", {:error, reason}}]}} =
               RemoteOAuth.run(typed_error_effect)

      assert is_atom(reason) and reason == :browser_launch_failed
    end

    test "SessionClient host OAuth helpers refuse disconnected nodes without dialing them" do
      unconnected = :"never_dial_me@127.0.0.1"

      assert {:error, {:remote_unavailable, :noconnection}} =
               SessionClient.begin_host_oauth(unconnected, self(), port: 1455)

      assert {:error, {:remote_unavailable, :noconnection}} =
               SessionClient.complete_host_oauth(unconnected, "ref", "code#state", self())

      refute unconnected in Node.list(:connected)
    end
  end
end
