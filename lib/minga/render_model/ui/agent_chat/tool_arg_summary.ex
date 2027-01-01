defmodule Minga.RenderModel.UI.AgentChat.ToolArgSummary do
  @moduledoc """
  Shared one-line summaries for agent tool arguments.

  Builders resolve tool calls into semantic `AgentChat.ToolCallView` structs before encoding. Keeping argument summaries here prevents the builder and adapter encoder from growing parallel tool-name tables.
  """

  @doc "A one-line summary of a tool's arguments, always text: a model can send any JSON for an argument, and a value that is not text names nothing."
  @spec summarize(String.t(), map()) :: String.t()
  def summarize(name, args) do
    case raw_summary(name, args) do
      text when is_binary(text) -> compact_home_paths(text)
      _other -> ""
    end
  end

  @doc "The literal command text for a shell tool without home-path compaction, so expanded command details stay copy-pasteable."
  @spec raw_command(String.t(), map()) :: String.t()
  def raw_command(name, args) when name in ["shell", "bash", "run_command"] and is_map(args) do
    case raw_summary(name, args) do
      text when is_binary(text) -> text
      _other -> ""
    end
  end

  @spec raw_summary(String.t(), map()) :: term()
  defp raw_summary("ask_user", _args), do: "Clarification"

  defp raw_summary(name, args) when name in ["shell", "bash", "run_command"],
    do: arg(args, ["command", :command, "CommandLine", :CommandLine, "cmd", :cmd])

  defp raw_summary("read_file", args) do
    path = arg(args, ["path", :path, "Path", :Path])
    start_line = arg(args, ["start_line", :start_line, "StartLine", :StartLine])
    end_line = arg(args, ["end_line", :end_line, "EndLine", :EndLine])
    format_read_target(path, start_line, end_line)
  end

  defp raw_summary(name, args)
       when name in [
              "list_directory",
              "write_file",
              "edit_file",
              "delete_file",
              "multi_edit_file",
              "apply_diff",
              "rename",
              "code_actions"
            ],
       do: arg(args, ["path", :path, "Path", :Path, "TargetFile", :TargetFile])

  defp raw_summary("find", args) do
    what = arg(args, ["name", :name, "Name", :Name, "pattern", :pattern, "Pattern", :Pattern])
    where = arg(args, ["path", :path, "Path", :Path, "SearchDirectory", :SearchDirectory])
    if is_nil(what), do: where, else: located(what, where)
  end

  defp raw_summary("grep", args) do
    what = arg(args, ["pattern", :pattern, "Pattern", :Pattern, "query", :query, "Query", :Query])
    where = arg(args, ["path", :path, "Path", :Path, "SearchPath", :SearchPath])
    located(what, where)
  end

  defp raw_summary("manage_task", args) do
    action = arg(args, ["action", :action, "Action", :Action])
    task_id = arg(args, ["task_id", :task_id, "TaskId", :TaskId])
    format_task_target(action, task_id)
  end

  defp raw_summary("subagent", args), do: arg(args, ["task", :task, "Task", :Task])

  defp raw_summary("task", %{"tasks" => [%{"task" => task}]}) when is_binary(task),
    do: Minga.RenderModel.UI.SubagentPeek.task_summary(task)

  defp raw_summary("task", %{"tasks" => [_, _ | _] = tasks}), do: "#{length(tasks)} subagents"
  defp raw_summary("task", _args), do: "subagents"

  defp raw_summary("git_stage", args) do
    case arg(args, ["paths", :paths]) do
      paths when is_list(paths) -> listed(paths)
      _other -> nil
    end
  end

  defp raw_summary("git_commit", args), do: arg(args, ["message", :message])

  defp raw_summary("fetch_url", args) do
    case arg(args, ["url", :url]) do
      url when is_binary(url) -> url_label(url)
      _other -> nil
    end
  end

  defp raw_summary(_name, args) when map_size(args) == 0, do: ""

  # Any other tool reads as its plain arguments, never as an Elixir map: one
  # argument is its value, several are `key: value` pairs. Nested values are left out.
  defp raw_summary(_name, args) do
    case args |> Enum.sort_by(&to_string(elem(&1, 0))) |> Enum.flat_map(&plain_arg/1) do
      [{_key, value}] -> value
      pairs -> Enum.map_join(pairs, ", ", fn {key, value} -> "#{key}: #{value}" end)
    end
  end

  @spec arg(map(), [String.t() | atom()]) :: term()
  defp arg(args, keys) do
    Enum.find_value(keys, &Map.get(args, &1))
  end

  @spec format_read_target(term(), term(), term()) :: String.t() | nil
  defp format_read_target(path, start_line, end_line)
       when is_binary(path) and is_integer(start_line) and is_integer(end_line),
       do: "#{path} (#{start_line}-#{end_line})"

  defp format_read_target(path, _start_line, end_line)
       when is_binary(path) and is_integer(end_line),
       do: "#{path} (1-#{end_line})"

  defp format_read_target(path, start_line, _end_line)
       when is_binary(path) and is_integer(start_line),
       do: "#{path} (#{start_line}-)"

  defp format_read_target(path, _start_line, _end_line) when is_binary(path), do: path
  defp format_read_target(_path, _start_line, _end_line), do: nil

  @spec format_task_target(term(), term()) :: String.t()
  defp format_task_target(action, task_id) when is_binary(action) and is_binary(task_id),
    do: "#{action} #{task_id}"

  defp format_task_target(action, _task_id) when is_binary(action), do: action
  defp format_task_target(_action, task_id) when is_binary(task_id), do: task_id
  defp format_task_target(_action, _task_id), do: ""

  @spec compact_home_paths(String.t()) :: String.t()
  defp compact_home_paths(text) do
    Regex.replace(~r{(?:^|(?<=[\s"'=:,]))/Users/[^/\s"']+(?=/|$|\s)}, text, "~")
  end

  # What was looked for and where. A place that is not text is left out; a
  # subject that is not text names nothing.
  @spec located(term(), term()) :: String.t() | nil
  defp located(what, where) when is_binary(what) and is_binary(where), do: what <> " in " <> where
  defp located(what, _where) when is_binary(what), do: what
  defp located(_what, _where), do: nil

  @spec listed([term()]) :: String.t() | nil
  defp listed(items) do
    if Enum.all?(items, &is_binary/1), do: Enum.join(items, ", ")
  end

  @spec plain_arg({atom() | String.t(), term()}) :: [{String.t(), String.t()}]
  defp plain_arg({_key, nil}), do: []
  defp plain_arg({key, value}) when is_binary(value), do: [{to_string(key), value}]

  defp plain_arg({key, value}) when is_number(value) or is_boolean(value) or is_atom(value),
    do: [{to_string(key), to_string(value)}]

  defp plain_arg({key, values}) when is_list(values) do
    if values != [] and Enum.all?(values, &is_binary/1),
      do: [{to_string(key), Enum.join(values, ", ")}],
      else: []
  end

  defp plain_arg(_nested), do: []

  @spec url_label(String.t()) :: String.t()
  defp url_label(url) do
    trimmed = String.trim(url)

    case URI.parse(trimmed) do
      %URI{host: host} = uri when is_binary(host) and host != "" ->
        format_host_port(host, uri.port, uri.scheme) <> format_url_path(uri.path)

      _other ->
        strip_url_userinfo(trimmed)
    end
  end

  @doc "Strips query, fragment, and any authority userinfo from a URL string that failed host parsing."
  @spec strip_url_userinfo(String.t()) :: String.t()
  def strip_url_userinfo(url) when is_binary(url) do
    url
    |> String.split(["?", "#"], parts: 2)
    |> hd()
    |> strip_userinfo()
  end

  @spec strip_userinfo(String.t()) :: String.t()
  defp strip_userinfo(text) do
    case String.split(text, "://", parts: 2) do
      [scheme, rest] -> strip_authority_userinfo(rest, scheme <> "://")
      [rest] -> strip_authority_userinfo(rest, "")
    end
  end

  @spec strip_authority_userinfo(String.t(), String.t()) :: String.t()
  defp strip_authority_userinfo(rest, prefix) do
    case String.split(rest, "/", parts: 2) do
      [authority, path] -> prefix <> drop_at_userinfo(authority) <> "/" <> path
      [authority] -> prefix <> drop_at_userinfo(authority)
    end
  end

  @spec drop_at_userinfo(String.t()) :: String.t()
  defp drop_at_userinfo(authority) do
    case :string.find(authority, "@", :trailing) do
      "@" <> host -> host
      :nomatch -> authority
    end
  end

  @spec format_host_port(String.t(), :inet.port_number() | nil, String.t() | nil) :: String.t()
  defp format_host_port(host, port, scheme) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    if is_nil(port) or (is_binary(scheme) and URI.default_port(scheme) == port) do
      host
    else
      "#{host}:#{port}"
    end
  end

  @spec format_url_path(String.t() | nil) :: String.t()
  defp format_url_path(path) when path in [nil, "", "/"], do: ""
  defp format_url_path(path), do: String.trim_trailing(path, "/")
end
