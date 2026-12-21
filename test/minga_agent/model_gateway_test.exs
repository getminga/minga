defmodule MingaAgent.ModelGatewayTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Config
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.{Secret, Snapshot}
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.InferenceRoute.{ConversationRef, Options, Request}
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelGateway.Route
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.ProviderPacks.Native
  alias MingaAgent.Session.{Continuation, ContinuationCodec, Prefix, PrefixStore}
  alias MingaAgent.Test.FixtureInferenceRoute

  @work_token "work_fixture_token"
  @lab_token "lab_fixture_token"

  @tag :tmp_dir
  test "two gateways with the same model keep their own group, default, and token across registration",
       %{tmp_dir: tmp} do
    registry = registry!()
    credential_opts = [config_dir: tmp]
    work = gateway!(:work, "https://work.example/v1")
    lab = gateway!(:lab, "https://lab.example/api")
    :ok = connect(work, @work_token, ["gpt-4o"], credential_opts)
    :ok = connect(lab, @lab_token, ["gpt-4o"], credential_opts)
    :ok = ModelGateway.install(registry, [work, lab], credential_opts)

    opts = resolution_opts(registry)

    assert ["lab", "work"] ==
             opts
             |> ModelResolver.candidates()
             |> Enum.map(& &1.selection.route.provider_label)
             |> Enum.sort()

    assert {:ok, work_model} = ModelResolver.resolve("gateway-work:gpt-4o", opts)
    assert {:ok, lab_model} = ModelResolver.resolve("gateway-lab:gpt-4o", opts)
    assert work_model.route.execution.provider_model_id == "gpt-4o"
    assert ModelSelection.tools?(work_model)
    assert work_model.policy.limits.context > work_model.policy.limits.output
    refute ModelSelection.id(work_model) == ModelSelection.id(lab_model)

    default = ModelSelection.id(lab_model)
    saved = lab_model |> ModelSelection.encode() |> JSON.encode!()
    refute saved =~ @work_token
    refute saved =~ @lab_token

    # Rebuilding the registry uses what survived on disk, with no network request at startup.
    restarted = registry!()
    :ok = ModelGateway.install(restarted, [lab, work], credential_opts)
    assert {:ok, reopened} = ModelResolver.resolve(default, resolution_opts(restarted))
    assert reopened.credential == lab_model.credential

    assert {:ok, [route_credential: credential]} =
             Credentials.request_options(reopened.credential, credential_opts)

    assert ModelGateway.bound_token(lab, credential) == {:ok, @lab_token}
    assert ModelGateway.bound_token(work, credential) == {:error, :not_connected}
    refute inspect(credential) =~ @lab_token

    assert Bitwise.band(File.stat!(Credentials.credentials_path(credential_opts)).mode, 0o777) ==
             0o600
  end

  @tag :tmp_dir
  test "an endpoint change refuses an old choice and never passes the old token to the new endpoint",
       %{tmp_dir: tmp} do
    registry = registry!()
    credential_opts = [config_dir: tmp]
    work = gateway!(:work, "https://gateway.example/old")
    moved = gateway!(:work, "https://gateway.example/new")
    :ok = connect(work, @work_token, ["gpt-4o"], credential_opts)
    :ok = ModelGateway.install(registry, [work], credential_opts)
    {:ok, selection} = ModelResolver.resolve("gateway-work:gpt-4o", resolution_opts(registry))

    {:ok, [route_credential: old]} =
      Credentials.request_options(selection.credential, credential_opts)

    {:ok, entry} = InferenceRouteRegistry.lookup(registry, ModelGateway.route_id(work))
    {:ok, model} = InferenceRouteRegistry.Entry.model(entry, "gpt-4o")

    :ok = ModelGateway.install(registry, [moved], credential_opts)

    assert {:error, {:route_unavailable, remedy}} =
             ModelResolver.restore(ModelSelection.encode(selection), resolution_opts(registry))

    assert remedy =~ moved.base_url

    assert {:ok, replacement} =
             InferenceRouteRegistry.lookup(registry, ModelGateway.route_id(moved))

    assert {{:unavailable, :not_connected, ^remedy}, []} = Route.discover(replacement.config, old)

    request = %Request{
      model: model,
      messages: [],
      tools: [],
      options: %Options{max_output_tokens: 64, reasoning: "off"},
      conversation: %ConversationRef{
        session_id: "test",
        owner: self(),
        epoch_id: "epoch",
        conversation_revision: 0,
        request_id: make_ref(),
        purpose: :turn
      },
      credential: old,
      config: replacement.config
    }

    assert Route.stream(request) == {:error, :not_connected}

    :ok = connect(moved, @lab_token, ["gpt-4o"], credential_opts)
    :ok = ModelGateway.install(registry, [moved], credential_opts)

    assert {:error, {:route_unavailable, _}} =
             Credentials.request_options(selection.credential, credential_opts)

    assert {:error, {:route_unavailable, _}} =
             Credentials.bind_request(selection.credential, nil, credential_opts)

    assert {:error, _reason} =
             ModelResolver.resolve(ModelSelection.id(selection), resolution_opts(registry))

    assert {:error, _reason} =
             ModelResolver.restore(ModelSelection.encode(selection), resolution_opts(registry))
  end

  @tag :tmp_dir
  test "replacing a token at the same endpoint keeps the model default but breaks replay continuity",
       %{tmp_dir: tmp} do
    registry = registry!()
    opts = [config_dir: tmp]
    gateway = gateway!(:work, "https://gateway.example/v1")
    :ok = connect(gateway, @work_token, ["gpt-4o"], opts)
    :ok = ModelGateway.install(registry, [gateway], opts)
    {:ok, selection} = ModelResolver.resolve("gateway-work:gpt-4o", resolution_opts(registry))
    {:ok, original} = Credentials.bind_request(selection.credential, nil, opts)
    {:ok, reopened} = Credentials.bind_request(selection.credential, nil, opts)
    assert reopened.identity == original.identity

    identity = ModelSelection.replay_identity(selection, original.identity)
    {:ok, prefix} = PrefixStore.candidate("Fixture instructions", [], identity)
    {:ok, :applied, continuation} = Continuation.change_prefix(Continuation.new(), prefix)
    json = continuation |> ContinuationCodec.encode() |> JSON.encode!()
    refute json =~ @work_token
    assert {:ok, restored} = json |> JSON.decode!() |> ContinuationCodec.decode()

    assert %{identity: ^identity} =
             PrefixStore.resolve(restored.prefixes, restored.prefixes.selected)

    :ok = connect(gateway, @lab_token, ["gpt-4o"], opts)
    :ok = ModelGateway.install(registry, [gateway], opts)

    assert {:ok, same_model} =
             ModelResolver.resolve(ModelSelection.id(selection), resolution_opts(registry))

    {:ok, replacement} = Credentials.bind_request(same_model.credential, original, opts)
    current = ModelSelection.replay_identity(same_model, replacement.identity)
    assert current.selection_id == identity.selection_id
    refute current == identity
    refute Prefix.requalifies_replay_identity?(identity, current)
  end

  @tag :tmp_dir
  test "a manual entry can supply policy for an alias omitted by discovery", %{tmp_dir: tmp} do
    registry = registry!()
    opts = [config_dir: tmp]

    {:ok, gateway} =
      ModelGateway.new(:work,
        base_url: "https://gateway.example/v1",
        models: [{"team/custom-code", context_window: 64_000, max_output: 8_000, tools: true}]
      )

    :ok = connect(gateway, @work_token, ["opaque-model"], opts)
    :ok = ModelGateway.install(registry, [gateway], opts)

    assert {:ok, manual} =
             ModelResolver.resolve("gateway-work:team/custom-code", resolution_opts(registry))

    assert manual.route.execution.provider_model_id == "team/custom-code"
    assert manual.policy.limits.context == 64_000
    assert manual.policy.limits.output == 8_000
    assert ModelSelection.tools?(manual)

    assert {:ok, discovered} =
             ModelResolver.resolve("gateway-work:opaque-model", resolution_opts(registry))

    refute ModelSelection.tools?(discovered)
  end

  @tag :tmp_dir
  test "a late catalog refresh cannot overwrite a replacement credential", %{tmp_dir: tmp} do
    opts = [config_dir: tmp]
    gateway = gateway!(:work, "https://gateway.example/v1")
    id = ModelGateway.route_id(gateway)
    :ok = connect(gateway, @work_token, ["before"], opts)
    {:ok, old} = Credentials.route_credential(id, opts)
    :ok = connect(gateway, @lab_token, ["replacement"], opts)
    assert :ok = Credentials.remember_gateway_catalog(gateway, old, ["stale"], opts)
    {:ok, current} = Credentials.route_credential(id, opts)
    assert {["replacement"], _checked_at} = Credentials.gateway_catalog(gateway, current, opts)
    assert ModelGateway.bound_token(gateway, current) == {:ok, @lab_token}
  end

  @tag :tmp_dir
  test "refreshing the catalog installs changed models without rewriting the credential file", %{
    tmp_dir: tmp
  } do
    registry = registry!()
    opts = [config_dir: tmp]
    gateway = gateway!(:work, "https://network-not-needed.example.invalid/v1")
    :ok = connect(gateway, @work_token, ["before"], opts)
    :ok = ModelGateway.install(registry, [gateway], opts)
    path = Credentials.credentials_path(opts)
    original_inode = File.stat!(path).inode
    id = ModelGateway.route_id(gateway)
    {:ok, credential} = Credentials.route_credential(id, opts)

    # Model discovery installs a result only if the credential file still has its original identity.
    assert :ok = Credentials.remember_gateway_catalog(gateway, credential, ["after"], opts)

    assert [{:accepted, %{models: [%{id: "after"}]}, _guard}] =
             InferenceRouteRegistry.refresh_availability_results(registry,
               route_credential_fn: fn ^id -> {:ok, credential} end,
               generation_check: fn -> File.stat!(path).inode == original_inode end
             )

    restarted = registry!()
    :ok = ModelGateway.install(restarted, [gateway], opts)
    assert {:ok, %{models: [%{id: "after"}]}} = InferenceRouteRegistry.lookup(restarted, id)
  end

  test "cleartext and credential-bearing URLs are refused before registration" do
    for url <- [
          "http://example.test/v1",
          "https://user:pw@example.test/v1",
          "https://example.test:0/v1",
          "https://example.test:65536/v1",
          "https://example.test/v1?key=x",
          "https://example.test/v1#auth"
        ] do
      assert {:error, reason} = ModelGateway.new(:work, base_url: url)
      assert reason =~ "HTTPS"
      refute reason =~ url
    end
  end

  test "an extension cannot inherit a gateway's reserved route ID" do
    assert {:error, {:invalid_spec, :reserved_id}} =
             InferenceRouteRegistry.register(registry!(),
               source: {:extension, :fixture},
               id: "gateway-work",
               module: FixtureInferenceRoute,
               display_name: "Fixture"
             )
  end

  defp registry! do
    name = :"gateway_registry_#{System.unique_integer([:positive])}"
    start_supervised!(Supervisor.child_spec({InferenceRouteRegistry, name: name}, id: name))
  end

  defp gateway!(name, url) do
    {:ok, gateway} = ModelGateway.new(name, base_url: url)
    gateway
  end

  defp connect(gateway, token, ids, opts),
    do: Secret.write_gateway(Secret.new(token), gateway, ids, opts)

  defp resolution_opts(registry) do
    [
      backend_spec: Native.spec(),
      credential_snapshot: Snapshot.new(%{}, nil),
      config: %Config{max_tokens: 4_096},
      models: [],
      providers: [],
      inference_routes: registry
    ]
  end
end
