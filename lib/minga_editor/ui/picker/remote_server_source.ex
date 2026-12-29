defmodule MingaEditor.UI.Picker.RemoteServerSource do
  @moduledoc "Picker source for choosing a local or remote host for agent sessions and remote message inspection."

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Commands.Agent
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Commands.RemoteCredentials
  alias MingaEditor.Commands.RemoteMessages
  alias MingaEditor.Effects.RemoteUpgrade
  alias MingaEditor.Remote.HostDrift
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.Source

  @impl true
  @spec title() :: String.t()
  def title, do: "Start agent"

  @impl true
  @spec row_layout() :: Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "start"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = ctx) do
    picker_ctx = picker_context(ctx)
    intent = Map.get(picker_ctx, :intent, :agent)
    nodes = picker_nodes(picker_ctx)
    destinations = Map.get_lazy(picker_ctx, :destinations, &ConnectionManager.destinations/0)
    offers = Map.new(destinations, &{{&1.name, &1.node}, &1})

    case intent do
      :messages ->
        nodes
        |> Enum.filter(fn {_name, _node, status} -> status == :connected end)
        |> Enum.map(fn {name, node, status} ->
          remote_item({:remote_messages, name}, name, node, status, ctx, offers)
        end)

      intent when intent in [:send_credentials, :remove_credentials] ->
        transfer_opts = Map.get(picker_ctx, :transfer_opts, [])

        nodes
        |> Enum.map(fn {name, node, status} ->
          item = remote_item({intent, name}, name, node, status, ctx, offers)
          %{item | meta: Map.put(item.meta, :transfer_opts, transfer_opts)}
        end)

      _other ->
        local = %Item{id: :local, label: "Local", description: "Start on this machine"}

        remote =
          nodes
          |> Enum.filter(fn {_name, _node, status} ->
            status in [:connected, :upgrade_required]
          end)
          |> Enum.map(fn {name, node, status} ->
            remote_item({:remote, name}, name, node, status, ctx, offers)
          end)

        [local | remote]
    end
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: :local}, state), do: Agent.new_agent_session(state)

  def on_select(%Item{id: {:remote, name}, meta: %{status: :upgrade_required, node: node}}, state) do
    package = Feedback.remote_package_managed(state.feedback, name, node)

    case HostDrift.terminal_upgrade_command(name, package) do
      nil ->
        NoticeWorkflow.publish(
          state,
          Minga.Remote.Bootstrap.format_package_managed_error(package)
        )

      command ->
        NoticeWorkflow.publish(state, "Run in a terminal: #{command}")
    end
  end

  def on_select(%Item{id: {:remote, _}} = item, state), do: on_action(:start_agent, item, state)

  def on_select(%Item{id: {:remote_messages, _}} = item, state),
    do: on_action(:messages, item, state)

  def on_select(%Item{id: {:send_credentials, server_name}, meta: meta}, state) do
    RemoteCredentials.open_send_for_server(state, server_name, transfer_opts: transfer_opts(meta))
  end

  def on_select(%Item{id: {:remove_credentials, server_name}, meta: meta}, state) do
    RemoteCredentials.open_remove_for_server(state, server_name,
      transfer_opts: transfer_opts(meta)
    )
  end

  @impl true
  @spec actions(Item.t()) :: [{String.t(), atom()}]
  def actions(%Item{id: :local}), do: [{"Start agent session", :start_agent}]

  def actions(%Item{id: {:remote, _server_name}, meta: %{status: :upgrade_required}}) do
    [{"Show upgrade instructions", :show_upgrade_instructions}]
  end

  def actions(%Item{id: {:remote, _server_name}}) do
    [
      {"Start agent session", :start_agent},
      {"Send provider credentials…", :send_credentials},
      {"Remove remote provider credential…", :remove_credentials},
      {"Inspect remote messages", :messages},
      {"Upgrade remote host", :upgrade}
    ]
  end

  def actions(%Item{id: {:remote_messages, _server_name}}) do
    [{"Inspect remote messages", :messages}]
  end

  def actions(%Item{id: {:send_credentials, _server_name}}) do
    [{"Send provider credentials…", :send_credentials}]
  end

  def actions(%Item{id: {:remove_credentials, _server_name}}) do
    [{"Remove remote provider credential…", :remove_credentials}]
  end

  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(
        _action,
        %Item{id: {:remote, _}, meta: %{status: :upgrade_required}} = item,
        state
      ),
      do: on_select(item, state)

  def on_action(:start_agent, %Item{id: :local}, state), do: Agent.new_agent_session(state)

  def on_action(action, %Item{id: {_, name}, meta: meta}, state)
      when action in [:start_agent, :messages, :upgrade] and is_binary(name) do
    row = Map.get(meta || %{}, :destination)

    if row && ConnectionManager.offered?(row) do
      case action do
        :start_agent -> AgentSession.start_remote_session(state, name, row)
        :messages -> RemoteMessages.open_on_node(state, name, row.node, destination: row)
        :upgrade -> RemoteUpgrade.schedule(state, name, destination: row)
      end
    else
      NoticeWorkflow.publish(
        state,
        "Remote server #{name} is disconnected. Refresh Remote Hosts."
      )
    end
  end

  def on_action(:send_credentials, %Item{id: {_tag, server_name}, meta: meta}, state)
      when is_binary(server_name) do
    RemoteCredentials.open_send_for_server(state, server_name, transfer_opts: transfer_opts(meta))
  end

  def on_action(:remove_credentials, %Item{id: {_tag, server_name}, meta: meta}, state)
      when is_binary(server_name) do
    RemoteCredentials.open_remove_for_server(state, server_name,
      transfer_opts: transfer_opts(meta)
    )
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(:upgrade, _item), do: :stay_open
  def action_disposition(_action, _item), do: :close

  @spec picker_context(Context.t()) :: map()
  defp picker_context(%Context{picker_ui: %{context: context}}) when is_map(context), do: context
  defp picker_context(%Context{}), do: %{}

  @spec picker_nodes(map()) :: [ConnectionManager.connected_node()]
  defp picker_nodes(%{nodes: nodes}) when is_list(nodes), do: nodes

  defp picker_nodes(_picker_ctx) do
    Minga.Telemetry.span([:minga, :agent, :connected_remote_servers], %{}, fn ->
      ConnectionManager.connected_nodes()
    end)
  end

  defp transfer_opts(meta) do
    Keyword.put(
      Map.get(meta || %{}, :transfer_opts, []),
      :destination,
      Map.get(meta || %{}, :destination)
    )
  end

  @spec remote_item(term(), String.t(), node(), atom(), Context.t(), map()) :: Item.t()
  defp remote_item(id, name, node, status, ctx, offers) do
    {chip, search_text} = remote_status(name, status, ctx)

    %Item{
      id: id,
      label: name,
      description: Atom.to_string(node),
      status: chip,
      search_text: search_text,
      meta: %{status: status, node: node, destination: offers[{name, node}]}
    }
  end

  @spec remote_status(String.t(), atom(), Context.t()) :: {Status.t() | nil, String.t()}
  defp remote_status(_name, :upgrade_required, _ctx) do
    {Status.new(:error, "upgrade"), "upgrade required"}
  end

  defp remote_status(name, :connected, %Context{} = ctx) do
    cond do
      Map.has_key?(ctx.remote_upgrade_required, name) ->
        {Status.new(:error, "upgrade"), "upgrade required"}

      match?(%{lagging?: true}, Map.get(ctx.remote_versions, name)) ->
        {Status.new(:warn, "update"), "update available"}

      true ->
        {nil, ""}
    end
  end

  defp remote_status(_name, _status, _ctx), do: {nil, ""}
end
