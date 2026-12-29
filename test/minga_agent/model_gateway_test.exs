defmodule MingaAgent.ModelGatewayTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options, as: ConfigOptions
  alias MingaAgent.Config
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.InferenceRoute.{ConversationRef, Options, Request}
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelGateway.Route
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.ProviderPacks.Native
  alias MingaAgent.Session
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
    assert {:ok, work_model} = ModelResolver.resolve("gateway-work:gpt-4o", opts)
    assert {:ok, lab_model} = ModelResolver.resolve("gateway-lab:gpt-4o", opts)

    assert ["lab", "work"] ==
             opts
             |> ModelResolver.candidates()
             |> Enum.map(& &1.selection.route.provider_label)
             |> Enum.sort()

    assert work_model.route.execution.provider_model_id == "gpt-4o"
    refute ModelSelection.tools?(work_model)
    assert work_model.policy.limits.context == 32_768
    assert work_model.policy.limits.output == 4_096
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
  test "an opaque default still resolves when its gateway loads between registry reads", %{
    tmp_dir: tmp
  } do
    opts = [config_dir: tmp]
    gateway = gateway!(:work, "https://gateway.example.invalid/v1")
    :ok = connect(gateway, @work_token, ["model"], opts)

    registry = registry!()
    :ok = ModelGateway.install(registry, [gateway], opts)

    assert {:ok, selection} =
             ModelResolver.resolve("gateway-work:model", resolution_opts(registry))

    restarted = registry!()
    :ok = ModelGateway.install(restarted, [gateway], opts)
    lookups = :atomics.new(1, [])

    # Publish after candidates observed the empty registration and before fallback lists it again.
    before_lookup = fn ->
      if :atomics.add_get(lookups, 1, 1) == 2 do
        assert [%{models: [%{id: "model"}]}] =
                 InferenceRouteRegistry.refresh_availability(restarted,
                   route_credential_fn: &Credentials.route_credential(&1, opts)
                 )
      end
    end

    route_registry = {:via, __MODULE__, {restarted, before_lookup}}
    id = ModelSelection.id(selection)

    assert {:ok, restored} = ModelResolver.resolve(id, resolution_opts(route_registry))
    assert ModelSelection.id(restored) == id
  end

  @tag :tmp_dir
  test "the saved gateway default starts a new conversation without opening the picker", %{
    tmp_dir: tmp
  } do
    registry = registry!()
    opts = [config_dir: tmp, oauth_path: Path.join(tmp, "oauth.json"), env: %{}]
    work = gateway!(:work, "https://work.example.invalid/v1")
    lab = gateway!(:lab, "https://lab.example.invalid/v1")
    :ok = connect(work, @work_token, ["model"], opts)
    :ok = connect(lab, @lab_token, ["model"], opts)
    :ok = ModelGateway.install(registry, [work, lab], opts)

    assert {:ok, lab_model} =
             ModelResolver.resolve("gateway-lab:model", resolution_opts(registry))

    reference = ModelResolver.default_reference(lab_model)

    test = self()
    credential_path = Credentials.credentials_path(opts)

    deferred_opts =
      Keyword.put(opts, :credentials_reader, fn path ->
        send(test, {:read_credentials, path})
        path |> File.read!() |> JSON.decode()
      end)

    restarted = registry!()
    :ok = ModelGateway.install(restarted, [lab, work], deferred_opts)
    resolver = resolution_opts(restarted)

    refute_received {:read_credentials, _path}

    assert {:ok, %{models: []}} =
             InferenceRouteRegistry.lookup(restarted, ModelGateway.route_id(lab))

    assert {:ok, reopened} = ModelResolver.resolve(%{"model" => reference}, resolver)
    assert ModelSelection.id(reopened) == ModelSelection.id(lab_model)
    assert_received {:read_credentials, ^credential_path}
    refute_received {:read_credentials, _path}

    assert {:ok, %{models: []}} =
             InferenceRouteRegistry.lookup(restarted, ModelGateway.route_id(work))

    restarted_session = registry!()
    :ok = ModelGateway.install(restarted_session, [lab, work], opts)
    config = start_supervised!({ConfigOptions, name: nil})
    assert {:ok, _} = ConfigOptions.set(config, :agent_model, reference)

    session =
      start_supervised!(
        {Session,
         provider: MingaAgent.Providers.Native,
         options_server: config,
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false,
         provider_opts: [
           mcp_enabled?: false,
           credential_opts: opts,
           model_resolver_opts: resolution_opts(restarted_session)
         ]}
      )

    assert %{model_selection: %ModelSelection{} = active} =
             Session.editor_snapshot(session).connection

    assert ModelSelection.id(active) == ModelSelection.id(lab_model)

    :ok = connect(lab, @lab_token, ["replacement"], opts)
    :ok = ModelGateway.install(restarted, [lab, work], opts)

    assert {:error, {:selection_correction_required, _message}} =
             ModelResolver.resolve(reference, resolver)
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
  test "manual entries enable tools for a discovered ID or add an unlisted alias", %{tmp_dir: tmp} do
    registry = registry!()
    opts = [config_dir: tmp]

    {:ok, gateway} =
      ModelGateway.new(:work,
        base_url: "https://gateway.example/v1",
        models: [
          {"team/custom-code",
           context_window: 64_000,
           max_output: 8_000,
           tools: true,
           reasoning_levels: ["off", "low", "medium", "high"]},
          {"gpt-4o", context_window: 48_000, max_output: 6_000, tools: true}
        ]
      )

    :ok = connect(gateway, @work_token, ["gpt-4o", "opaque-model"], opts)
    :ok = ModelGateway.install(registry, [gateway], opts)

    assert {:ok, manual} =
             ModelResolver.resolve("gateway-work:team/custom-code", resolution_opts(registry))

    assert manual.route.execution.provider_model_id == "team/custom-code"
    assert manual.policy.limits.context == 64_000
    assert manual.policy.limits.output == 8_000
    assert ModelSelection.tools?(manual)
    assert manual.policy.reasoning.options == ["off", "low", "medium", "high"]
    assert manual.policy.reasoning.effort == "off"

    assert {:ok, thinking} =
             ModelResolver.resolve(
               %{
                 "model" => "gateway-work:team/custom-code",
                 "reasoning_effort" => "high"
               },
               resolution_opts(registry)
             )

    assert thinking.policy.reasoning.effort == "high"

    assert {:ok, restored} =
             ModelResolver.restore(ModelSelection.encode(thinking), resolution_opts(registry))

    assert restored.policy.reasoning == thinking.policy.reasoning

    assert {:ok, discovered} =
             ModelResolver.resolve("gateway-work:opaque-model", resolution_opts(registry))

    refute ModelSelection.tools?(discovered)
    assert discovered.policy.reasoning.options == ["off"]

    assert {:ok, overridden} =
             ModelResolver.resolve("gateway-work:gpt-4o", resolution_opts(registry))

    assert ModelSelection.tools?(overridden)
    assert overridden.policy.limits.context == 48_000
  end

  test "explicit gateway models validate reasoning level declarations" do
    url = "https://gateway.example.invalid/v1"
    limits = [context_window: 32_768, max_output: 4_096]

    for levels <- [[], ["off", ""], ["off", 1], "high"] do
      opts = Keyword.put(limits, :reasoning_levels, levels)

      assert {:error, reason} =
               ModelGateway.new(:work, base_url: url, models: [{"model", opts}])

      assert reason =~ "reasoning_levels"
    end

    assert {:ok, gateway} =
             ModelGateway.new(:work,
               base_url: url,
               models: [{"model", Keyword.put(limits, :reasoning_levels, ["off", "high", "low"])}]
             )

    assert gateway.models["model"].reasoning_levels == ["off", "high", "low"]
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
    assert {:ok, %{models: []} = pending} = InferenceRouteRegistry.lookup(registry, id)
    assert {:ok, initial} = InferenceRouteRegistry.read_initial_catalog(pending)

    # Model discovery installs a result only if the credential file still has its original identity.
    assert :ok = Credentials.remember_gateway_catalog(gateway, credential, ["after"], opts)

    assert [{:accepted, %{models: [%{id: "after"}]}, _guard}] =
             InferenceRouteRegistry.refresh_availability_results(registry,
               route_credential_fn: fn ^id -> {:ok, credential} end,
               generation_check: fn -> File.stat!(path).inode == original_inode end
             )

    assert {:ok, %{models: [%{id: "after"}]}} =
             InferenceRouteRegistry.install_initial_catalog(registry, pending, initial)

    restarted = registry!()
    :ok = ModelGateway.install(restarted, [gateway], opts)
    assert {:ok, %{models: []}} = InferenceRouteRegistry.lookup(restarted, id)

    assert {:ok, %{route: %{model_id: "after"}}} =
             ModelResolver.resolve("#{id}:after", resolution_opts(restarted))

    :ok = ModelGateway.install(registry, [gateway], opts)

    assert {:error, :not_found} =
             InferenceRouteRegistry.install_initial_catalog(registry, pending, initial)
  end

  @tag :tmp_dir
  test "both legacy persisted catalog sources enforce the model count and ID limits", %{
    tmp_dir: tmp
  } do
    opts = [config_dir: tmp]
    gateway = gateway!(:work, "https://gateway.example.invalid/v1")
    route_id = ModelGateway.route_id(gateway)
    :ok = connect(gateway, @work_token, ["initial"], opts)

    edge = String.duplicate("é", 127) <> "x"
    accepted = [edge | Enum.map(1..511, &"saved-#{&1}")]

    legacy_ids =
      Enum.concat([[edge <> "x", "secret-#{@work_token}", edge], accepted, ["past-limit"]])

    credential_path = Credentials.credentials_path(opts)

    data =
      credential_path
      |> File.read!()
      |> JSON.decode!()
      |> put_in(
        ["routes", route_id, "env", "MINGA_GATEWAY_MODELS"],
        JSON.encode!(legacy_ids)
      )

    File.write!(credential_path, JSON.encode!(data))
    assert {:ok, credential} = Credentials.route_credential(route_id, opts)
    assert {^accepted, _checked_at} = Credentials.gateway_catalog(gateway, credential, opts)

    connection = get_in(data, ["routes", route_id, "env", "MINGA_GATEWAY_CONNECTION"])
    cache_path = Path.join(Path.dirname(credential_path), route_id <> ".catalog.json")

    File.write!(
      cache_path,
      JSON.encode!(%{connection: connection, checked_at: 123, ids: legacy_ids})
    )

    assert {^accepted, 123} = Credentials.gateway_catalog(gateway, credential, opts)

    # An oversized cache must not mask the usable initial catalog for this exact connection.
    File.write!(cache_path, [:binary.copy(" ", 2 * 1024 * 1024 + 4_097), "{}"])
    assert {^accepted, checked_at} = Credentials.gateway_catalog(gateway, credential, opts)
    assert checked_at != 123
  end

  test "too many explicit declarations or an overlong ID fail config validation" do
    url = "https://gateway.example.invalid/v1"
    limits = [context_window: 32_768, max_output: 4_096]
    declarations = Enum.map(1..513, &{"configured-#{&1}", limits})
    assert {:error, count} = ModelGateway.new(:work, base_url: url, models: declarations)
    assert count =~ "at most 512"

    assert {:ok, _gateway} =
             ModelGateway.new(:work, base_url: url, models: Enum.take(declarations, 512))

    id = String.duplicate("é", 128)
    assert {:error, size} = ModelGateway.new(:work, base_url: url, models: [{id, limits}])
    assert size =~ "255 UTF-8 bytes"
    refute size =~ id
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

  @doc false
  @spec whereis_name({pid(), (-> term())}) :: pid()
  def whereis_name({registry, before_lookup}) do
    before_lookup.()
    registry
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
    do: Credentials.store_gateway(gateway, token, ids, opts)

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
