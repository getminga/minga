defmodule MingaAgent.ModelSelectionTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Credential.{ApiKey, OAuth, RouteOwned}
  alias MingaAgent.Test.ModelSelectionFixture

  test "route_label/1 strips URL userinfo and query secrets" do
    base = ModelSelectionFixture.selection()

    exec = %{
      base.route.execution
      | base_url: "https://user:pass@api.example.com/v1?api_key=sk-secret"
    }

    selection = %{base | route: %{base.route | execution: exec}}

    label = ModelSelection.route_label(selection)
    assert label =~ "api.example.com"
    refute label =~ "user"
    refute label =~ "pass"
    refute label =~ "sk-secret"
    refute label =~ "api_key"
  end

  test "credential_profile/1 formats every credential variant without secrets" do
    base = ModelSelectionFixture.selection()

    assert ModelSelection.credential_profile(%{base | credential: ApiKey.new("openai", :env)}) ==
             "openai · API key (env)"

    assert ModelSelection.credential_profile(%{base | credential: ApiKey.new("anthropic", :file)}) ==
             "anthropic · API key (credentials file)"

    assert ModelSelection.credential_profile(%{base | credential: OAuth.new("acct_123")}) ==
             "OAuth · openai-codex (acct_123)"

    assert ModelSelection.credential_profile(%{
             base
             | credential: RouteOwned.new("custom-route", nil)
           }) == "Route-owned (custom-route)"

    assert ModelSelection.credential_profile(%{
             base
             | credential: RouteOwned.new("custom-route", "acct_ro")
           }) == "Route-owned (custom-route · acct_ro)"

    assert ModelSelection.credential_profile(%{
             base
             | credential:
                 RouteOwned.new(
                   "gateway:1",
                   "https://user:pass@gw.example.com/private/path?api_key=sk-secret"
                 )
           }) == "Route-owned (gateway:1 · gw.example.com)"

    assert ModelSelection.credential_profile(%{base | credential: :none}) ==
             "Local (no credentials)"
  end
end
