defmodule Minga.Session.Pane do
  @moduledoc """
  A saved layout leaf: a file with its cursor and scroll, or a conversation
  identified by its session ID and optional remote server.

  Remote panes persist an optional last applied event ID. Older panes omit it;
  recovery may then use the saved cursor for the same session on the same server.
  A chat's optional launcher index refers to a file leaf in the saved layout,
  not a live window, file path, or session identity.
  """

  @typedoc "A saved window."
  @type t :: %__MODULE__{
          file: String.t() | nil,
          session_id: String.t() | nil,
          server_name: String.t() | nil,
          endpoint: String.t() | nil,
          last_seen_event_id: non_neg_integer() | nil,
          launcher_pane: non_neg_integer() | nil,
          help_launcher: boolean(),
          fills_editor: boolean(),
          cursor_line: non_neg_integer(),
          cursor_col: non_neg_integer(),
          top: non_neg_integer()
        }

  defstruct file: nil,
            session_id: nil,
            server_name: nil,
            endpoint: nil,
            last_seen_event_id: nil,
            launcher_pane: nil,
            help_launcher: false,
            fills_editor: false,
            cursor_line: 0,
            cursor_col: 0,
            top: 0

  @doc "Encodes the pane as a JSON-ready map."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{session_id: id, server_name: server} = pane) when is_binary(id) do
    reference =
      %{"session_id" => id}
      |> put_optional("launcher_pane", pane.launcher_pane)
      |> put_flag("help_launcher", pane.help_launcher)
      |> put_flag("fills_editor", pane.fills_editor)

    if is_binary(server) do
      reference
      |> Map.put("server_name", server)
      |> put_optional("endpoint", pane.endpoint)
      |> put_optional("last_seen_event_id", pane.last_seen_event_id)
    else
      reference
    end
  end

  def to_map(%__MODULE__{} = pane) do
    %{
      "file" => pane.file,
      "cursor_line" => pane.cursor_line,
      "cursor_col" => pane.cursor_col,
      "top" => pane.top
    }
    |> put_flag("fills_editor", pane.fills_editor)
  end

  @doc "Decodes a file or conversation leaf from its JSON map."
  @spec from_map(term()) :: {:ok, t()} | :error
  def from_map(%{"session_id" => id} = map) when is_binary(id) and id != "" do
    launcher = optional_index(map["launcher_pane"])
    fills_editor = map["fills_editor"] == true

    case map["server_name"] do
      nil ->
        {:ok,
         %__MODULE__{
           session_id: id,
           launcher_pane: launcher,
           help_launcher: map["help_launcher"] == true,
           fills_editor: fills_editor
         }}

      server when is_binary(server) and server != "" ->
        {:ok,
         %__MODULE__{
           session_id: id,
           server_name: server,
           endpoint: if(is_binary(map["endpoint"]), do: map["endpoint"]),
           last_seen_event_id: optional_index(map["last_seen_event_id"]),
           launcher_pane: launcher,
           fills_editor: fills_editor
         }}

      _invalid ->
        :error
    end
  end

  def from_map(%{"file" => file} = map) when is_binary(file) and file != "" do
    {:ok,
     %__MODULE__{
       file: file,
       fills_editor: map["fills_editor"] == true,
       cursor_line: non_neg(map["cursor_line"]),
       cursor_col: non_neg(map["cursor_col"]),
       top: non_neg(map["top"])
     }}
  end

  def from_map(_other), do: :error

  @spec put_optional(map(), String.t(), non_neg_integer() | String.t() | nil) :: map()
  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  @spec put_flag(map(), String.t(), boolean()) :: map()
  defp put_flag(map, key, true), do: Map.put(map, key, true)
  defp put_flag(map, _key, false), do: map

  @spec optional_index(term()) :: non_neg_integer() | nil
  defp optional_index(value) when is_integer(value) and value >= 0, do: value
  defp optional_index(_value), do: nil

  @spec non_neg(term()) :: non_neg_integer()
  defp non_neg(value) when is_integer(value) and value >= 0, do: value
  defp non_neg(_value), do: 0
end
