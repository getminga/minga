defmodule MingaEditor.MCP.Connection do
  @moduledoc """
  Authenticated `{:packet, 4}` AF_UNIX connection handler for the BEAM MCP server.

  Direct callers authenticate with `"hello"` and stdio bridges with `"bridge_hello"`. Both carry the current generation's `core_instance_id` and bearer `token`. Only the bridge advertises routing fields, which it removes before forwarding calls. All envelopes enforce `additionalProperties: false`, cap frames at 128 KiB (`131_072` bytes), and return closed-set error codes.
  """

  alias MingaEditor.MCP.Bridge
  alias MingaEditor.MCP.Identity
  alias MingaEditor.MCP.Tools

  @max_frame 131_072
  @auth_timeout_ms 10_000
  @protocol_version 1

  @type conn_ctx :: %{
          required(:identity) => Identity.t(),
          required(:editor) => pid(),
          required(:revoked_flag) => :atomics.atomics_ref(),
          optional(:server) => pid(),
          optional(:handshake) => String.t(),
          optional(:diagnostics_server) => GenServer.server(),
          optional(:messages_buffer) => pid() | nil
        }

  @doc "Returns the maximum wire frame size in bytes (128 KiB)."
  @spec max_frame() :: pos_integer()
  def max_frame, do: @max_frame

  @doc """
  Serves one accepted socket through authentication and persistent request handling.
  """
  @spec serve(port(), conn_ctx()) :: :ok
  def serve(socket, ctx) when is_port(socket) and is_map(ctx) do
    case :gen_tcp.recv(socket, 0, @auth_timeout_ms) do
      {:ok, payload} ->
        handle_hello(socket, payload, ctx)

      {:error, :emsgsize} ->
        send_error(socket, nil, :frame_too_large)

      {:error, _reason} ->
        :ok
    end
  end

  @spec handle_hello(port(), binary(), conn_ctx()) :: :ok
  defp handle_hello(socket, payload, ctx) do
    if revoked?(ctx.revoked_flag) do
      send_error(socket, nil, :server_stopped)
    else
      authenticate_hello(socket, payload, ctx)
    end
  end

  @spec authenticate_hello(port(), binary(), conn_ctx()) :: :ok
  defp authenticate_hello(socket, payload, ctx) do
    case decode_hello(payload) do
      {:ok, handshake, instance_id, token} ->
        if authenticate?(ctx.identity, instance_id, token) do
          ctx = Map.put(ctx, :handshake, handshake)
          send_hello_ok(socket, ctx)
          announce_client(ctx)
          request_loop(socket, ctx)
        else
          send_error(socket, nil, :authentication_failed)
        end

      {:error, code} ->
        send_error(socket, nil, code)
    end
  end

  # The server counts authenticated connections for the modeline ("MCP on · 1 client") until this process ends.
  @spec announce_client(conn_ctx()) :: :ok
  defp announce_client(%{server: server}) when is_pid(server) do
    send(server, {:mcp_client_connected, self()})
    :ok
  end

  defp announce_client(_ctx), do: :ok

  @spec request_loop(port(), conn_ctx()) :: :ok
  defp request_loop(socket, ctx) do
    if revoked?(ctx.revoked_flag) do
      send_error(socket, nil, :server_stopped)
    else
      case next_frame(socket) do
        {:ok, payload} ->
          handle_frame(socket, payload, ctx)

        {:error, :emsgsize} ->
          send_error(socket, nil, :frame_too_large)

        {:error, _reason} ->
          :ok
      end
    end
  end

  @spec next_frame(port()) :: {:ok, binary()} | {:error, term()}
  defp next_frame(socket) do
    receive do
      {:tcp, ^socket, payload} ->
        {:ok, payload}

      {:tcp_closed, ^socket} ->
        {:error, :closed}

      {:tcp_error, ^socket, reason} ->
        {:error, reason}
    after
      0 ->
        :gen_tcp.recv(socket, 0)
    end
  end

  @spec handle_frame(port(), binary(), conn_ctx()) :: :ok
  defp handle_frame(socket, payload, ctx) do
    if revoked?(ctx.revoked_flag) do
      send_error(socket, nil, :server_stopped)
    else
      dispatch_decoded_frame(socket, payload, ctx)
    end
  end

  @spec dispatch_decoded_frame(port(), binary(), conn_ctx()) :: :ok
  defp dispatch_decoded_frame(socket, payload, ctx) do
    with {:ok, %{} = frame} <- JSON.decode(payload),
         :ok <- dispatch_frame(socket, frame, ctx) do
      request_loop(socket, ctx)
    else
      :closed ->
        :ok

      _other ->
        send_error(socket, nil, :invalid_request)
        request_loop(socket, ctx)
    end
  end

  @spec dispatch_frame(port(), map(), conn_ctx()) :: :ok | :closed
  defp dispatch_frame(socket, %{"version" => @protocol_version, "type" => "ping"} = frame, _ctx) do
    case extract_optional_id(frame, ["version", "type", "id"]) do
      {:ok, id} ->
        send_json(socket, %{
          "version" => @protocol_version,
          "id" => id,
          "type" => "pong",
          "ok" => true
        })

      {:error, code} ->
        send_error(socket, nil, code)
    end
  end

  defp dispatch_frame(
         socket,
         %{"version" => @protocol_version, "type" => "list_tools"} = frame,
         ctx
       ) do
    case extract_optional_id(frame, ["version", "type", "id"]) do
      {:ok, id} ->
        send_json(socket, %{
          "version" => @protocol_version,
          "id" => id,
          "type" => "tools_list",
          "ok" => true,
          "tools" => catalog(ctx)
        })

      {:error, code} ->
        send_error(socket, nil, code)
    end
  end

  defp dispatch_frame(
         socket,
         %{
           "version" => @protocol_version,
           "type" => "tool_call",
           "tool" => tool,
           "arguments" => arguments
         } = frame,
         ctx
       )
       when is_binary(tool) do
    case extract_optional_id(frame, ["version", "type", "id", "tool", "arguments"]) do
      {:ok, id} -> execute_and_reply(socket, id, tool, arguments, tool_ctx(ctx))
      {:error, code} -> send_error(socket, nil, code)
    end
  end

  defp dispatch_frame(socket, frame, _ctx) do
    id = safe_id(Map.get(frame, "id"))
    send_error(socket, id, :invalid_request)
  end

  # Tools see only what a tool needs; the server pid and revocation flag stay with the connection.
  @spec tool_ctx(conn_ctx()) :: Tools.tool_ctx()
  defp tool_ctx(ctx),
    do: Map.take(ctx, [:identity, :editor, :diagnostics_server, :messages_buffer])

  @spec execute_and_reply(
          port(),
          String.t() | integer() | nil,
          String.t(),
          term(),
          Tools.tool_ctx()
        ) :: :ok | :closed
  defp execute_and_reply(socket, id, tool, arguments, ctx) do
    case run_tool_watching_socket(socket, fn -> Tools.execute(tool, arguments, ctx) end) do
      {:ok, {:ok, result}} ->
        send_bounded_tool_result(socket, id, tool, result)

      {:ok, {:error, code}} ->
        send_json(socket, %{
          "version" => @protocol_version,
          "id" => id,
          "type" => "tool_result",
          "ok" => false,
          "tool" => tool,
          "code" => Tools.error_code(code),
          "message" => Tools.error_message(code)
        })

      :closed ->
        :closed
    end
  end

  @spec run_tool_watching_socket(port(), (-> {:ok, map()} | {:error, Tools.error_code()})) ::
          {:ok, {:ok, map()} | {:error, Tools.error_code()}} | :closed
  defp run_tool_watching_socket(socket, fun) do
    case :inet.setopts(socket, active: :once) do
      :ok -> await_watched_tool(socket, fun)
      {:error, _reason} -> :closed
    end
  end

  @spec await_watched_tool(port(), (-> {:ok, map()} | {:error, Tools.error_code()})) ::
          {:ok, {:ok, map()} | {:error, Tools.error_code()}} | :closed
  defp await_watched_tool(socket, fun) do
    parent = self()
    tag = make_ref()
    {pid, mon} = Process.spawn(fn -> send(parent, {tag, fun.()}) end, [:monitor])

    receive do
      {^tag, outcome} ->
        Process.demonitor(mon, [:flush])
        _ = :inet.setopts(socket, active: false)
        {:ok, outcome}

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        _ = :inet.setopts(socket, active: false)
        {:ok, {:error, :internal_error}}

      {:tcp_closed, ^socket} ->
        Process.exit(pid, :kill)
        Process.demonitor(mon, [:flush])
        :closed

      {:tcp_error, ^socket, :emsgsize} ->
        Process.exit(pid, :kill)
        Process.demonitor(mon, [:flush])
        send_error(socket, nil, :frame_too_large)
        :closed

      {:tcp_error, ^socket, _reason} ->
        Process.exit(pid, :kill)
        Process.demonitor(mon, [:flush])
        :closed
    end
  end

  @spec send_bounded_tool_result(port(), String.t() | integer() | nil, String.t(), map()) :: :ok
  defp send_bounded_tool_result(socket, id, tool, result) do
    encoded =
      JSON.encode!(%{
        "version" => @protocol_version,
        "id" => id,
        "type" => "tool_result",
        "ok" => true,
        "tool" => tool,
        "result" => result
      })

    if byte_size(encoded) <= @max_frame do
      _ = :gen_tcp.send(socket, encoded)
      :ok
    else
      send_json(socket, %{
        "version" => @protocol_version,
        "id" => id,
        "type" => "tool_result",
        "ok" => false,
        "tool" => tool,
        "code" => Tools.error_code(:response_too_large),
        "message" => Tools.error_message(:response_too_large)
      })
    end
  end

  @spec catalog(conn_ctx()) :: [map()]
  defp catalog(%{identity: identity, handshake: handshake}) do
    tools = Tools.tool_definitions(identity.mode)

    case handshake do
      "hello" -> tools
      "bridge_hello" -> Enum.map(tools, &Bridge.editor_tool/1)
    end
  end

  @spec send_hello_ok(port(), conn_ctx()) :: :ok
  defp send_hello_ok(socket, %{identity: identity, handshake: handshake} = ctx) do
    send_json(socket, %{
      "version" => @protocol_version,
      "type" => handshake <> "_ok",
      "ok" => true,
      "core_instance_id" => identity.core_instance_id,
      "mode" => Atom.to_string(identity.mode),
      "platform" => Atom.to_string(identity.platform),
      "workspace_root" => identity.workspace_root,
      "tools" => catalog(ctx)
    })
  end

  @spec decode_hello(binary()) ::
          {:ok, String.t(), String.t(), String.t()}
          | {:error, :frame_too_large | :invalid_request}
  defp decode_hello(payload) when byte_size(payload) > @max_frame, do: {:error, :frame_too_large}

  defp decode_hello(payload) do
    case JSON.decode(payload) do
      {:ok,
       %{
         "version" => @protocol_version,
         "type" => handshake,
         "core_instance_id" => id,
         "token" => token
       } = frame}
      when handshake in ["hello", "bridge_hello"] and is_binary(id) and is_binary(token) ->
        if allowed_keys?(frame, ["version", "type", "core_instance_id", "token"]) do
          {:ok, handshake, id, token}
        else
          {:error, :invalid_request}
        end

      _other ->
        {:error, :invalid_request}
    end
  end

  @spec authenticate?(Identity.t(), String.t(), String.t()) :: boolean()
  defp authenticate?(%Identity{core_instance_id: expected_id, token: expected_token}, id, token) do
    constant_time_equal?(expected_id, id) and constant_time_equal?(expected_token, token)
  end

  @spec constant_time_equal?(String.t(), String.t()) :: boolean()
  defp constant_time_equal?(expected, actual)
       when is_binary(expected) and is_binary(actual) and byte_size(expected) > 0 and
              byte_size(actual) > 0 do
    expected_digest = :crypto.hash(:sha256, expected)
    actual_digest = :crypto.hash(:sha256, actual)

    :crypto.hash_equals(expected_digest, actual_digest) and
      byte_size(expected) == byte_size(actual)
  end

  defp constant_time_equal?(_expected, _actual), do: false

  @spec extract_optional_id(map(), [String.t()]) ::
          {:ok, String.t() | integer() | nil} | {:error, :invalid_request}
  defp extract_optional_id(frame, allowed_keys) do
    if allowed_keys?(frame, allowed_keys) do
      case Map.fetch(frame, "id") do
        :error -> {:ok, nil}
        {:ok, id} when is_binary(id) or is_integer(id) -> {:ok, id}
        _other -> {:error, :invalid_request}
      end
    else
      {:error, :invalid_request}
    end
  end

  @spec allowed_keys?(map(), [String.t()]) :: boolean()
  defp allowed_keys?(frame, allowed_keys) do
    Enum.all?(Map.keys(frame), fn key -> is_binary(key) and key in allowed_keys end)
  end

  @spec safe_id(term()) :: String.t() | integer() | nil
  defp safe_id(id) when is_binary(id) or is_integer(id), do: id
  defp safe_id(_other), do: nil

  @spec revoked?(:atomics.atomics_ref()) :: boolean()
  defp revoked?(ref), do: :atomics.get(ref, 1) == 1

  @spec send_error(port(), String.t() | integer() | nil, Tools.error_code()) :: :ok
  defp send_error(socket, id, code) do
    payload =
      %{
        "version" => @protocol_version,
        "type" => "error",
        "ok" => false,
        "code" => Tools.error_code(code),
        "message" => Tools.error_message(code)
      }
      |> maybe_put_id(id)

    send_json(socket, payload)
  end

  @spec maybe_put_id(map(), String.t() | integer() | nil) :: map()
  defp maybe_put_id(map, nil), do: map
  defp maybe_put_id(map, id), do: Map.put(map, "id", id)

  @spec send_json(port(), map()) :: :ok
  defp send_json(socket, map) do
    _ = :gen_tcp.send(socket, JSON.encode!(map))
    :ok
  end
end
