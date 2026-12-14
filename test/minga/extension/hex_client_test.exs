defmodule Minga.Extension.HexClientTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.HexClient

  test "picks newest release compatible with running minga_sdk and skips newer incompatible ones" do
    plug = fn conn ->
      case conn.request_path do
        "/api/packages/minga_snippets" ->
          Req.Test.json(conn, %{
            "releases" => [
              %{"version" => "0.4.0"},
              %{"version" => "0.3.2"},
              %{"version" => "0.3.1"},
              %{"version" => "0.3.0"}
            ]
          })

        "/api/packages/minga_snippets/releases/0.4.0" ->
          Req.Test.json(conn, %{
            "requirements" => %{"minga_sdk" => %{"requirement" => "~> 0.3"}}
          })

        "/api/packages/minga_snippets/releases/0.3.2" ->
          Req.Test.json(conn, %{
            "requirements" => %{"minga_sdk" => %{"requirement" => "~> 0.2"}}
          })
      end
    end

    assert {:ok, %{installed_version: "0.3.0", latest_version: "0.3.2"}} =
             HexClient.latest_compatible("minga_snippets", "0.3.0", nil,
               plug: plug,
               sdk_version: "0.2.1"
             )
  end

  test "respects config version constraint and skips retired releases" do
    plug = fn conn ->
      case conn.request_path do
        "/api/packages/minga_snippets" ->
          Req.Test.json(conn, %{
            "releases" => [
              %{"version" => "1.0.0"},
              %{"version" => "0.3.5", "retired" => %{"reason" => "security"}},
              %{"version" => "0.3.4"},
              %{"version" => "0.3.0"}
            ]
          })

        "/api/packages/minga_snippets/releases/0.3.4" ->
          Req.Test.json(conn, %{
            "requirements" => %{"minga_sdk" => %{"requirement" => "~> 0.2"}}
          })
      end
    end

    assert {:ok, %{installed_version: "0.3.0", latest_version: "0.3.4"}} =
             HexClient.latest_compatible("minga_snippets", "0.3.0", "~> 0.3",
               plug: plug,
               sdk_version: "0.2.1"
             )
  end

  test "returns :up_to_date when no newer compatible release exists" do
    plug = fn conn ->
      case conn.request_path do
        "/api/packages/minga_snippets" ->
          Req.Test.json(conn, %{
            "releases" => [
              %{"version" => "0.4.0"},
              %{"version" => "0.3.0"}
            ]
          })

        "/api/packages/minga_snippets/releases/0.4.0" ->
          Req.Test.json(conn, %{
            "requirements" => %{"minga_sdk" => %{"requirement" => "~> 0.3"}}
          })
      end
    end

    assert :up_to_date =
             HexClient.latest_compatible("minga_snippets", "0.3.0", nil,
               plug: plug,
               sdk_version: "0.2.1"
             )
  end

  test "returns error when Hex API fails" do
    plug = fn conn ->
      Plug.Conn.send_resp(conn, 503, "unavailable")
    end

    assert {:error, msg} =
             HexClient.latest_compatible("minga_snippets", "0.3.0", nil,
               plug: plug,
               sdk_version: "0.2.1"
             )

    assert msg =~ "503"
  end
end
