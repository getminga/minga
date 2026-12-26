defmodule MingaEditor.State.Onboarding.Integrations do
  @moduledoc """
  BEAM-owned Step 4 (`:integrations`) state for the `Servus.` onboarding wizard (#6174).

  Owns local MCP server mode (`:off | :read_only | :sessions`), canonical file-backed vs CLI-backed MCP harness rows, SSH remote target draft validation preserving unspecified vs explicit ports as distinct endpoint identities, per-harness Finish results, and reduction-hold state so harness registration waits until an access reduction is confirmed.
  """

  alias Minga.Remote.SessionURL
  alias Minga.RenderModel.UI.Onboarding.IntegrationsSection
  alias Minga.RenderModel.UI.Onboarding.McpHarness
  alias Minga.RenderModel.UI.Onboarding.RemoteHost

  @type mcp_mode :: :off | :read_only | :sessions
  @type harness_kind :: :cli | :json

  @type harness_spec :: %{
          id: String.t(),
          label: String.t(),
          kind: harness_kind(),
          install_hint: String.t()
        }

  @harness_specs [
    %{
      id: "claude",
      label: "Claude Code",
      kind: :cli,
      install_hint:
        "Install the Claude Code CLI (`claude` on PATH) to enable automatic MCP setup."
    },
    %{
      id: "antigravity",
      label: "Antigravity",
      kind: :json,
      install_hint: ""
    },
    %{
      id: "codex",
      label: "Codex",
      kind: :cli,
      install_hint: "Install the Codex CLI (`codex` on PATH) to enable automatic MCP setup."
    },
    %{
      id: "cursor",
      label: "Cursor",
      kind: :json,
      install_hint: ""
    }
  ]

  @invalid_remote_message "Enter a valid SSH target like user@devbox or user@host.tailnet."
  @invalid_port_message "Port must be between 1 and 65535."

  @type t :: %__MODULE__{
          mcp_mode: mcp_mode(),
          mcp_touched?: boolean(),
          saved_wizard_mcp_mode: mcp_mode() | nil,
          initial_mcp_mode: mcp_mode(),
          mcp_probe_ref: reference() | nil,
          harnesses: [McpHarness.t()],
          remote_hosts: [RemoteHost.t()],
          added_remote_ids: MapSet.t(String.t()),
          dispatched_remote_ids: MapSet.t(String.t()),
          remote_draft: String.t(),
          remote_focused?: boolean(),
          can_add_remote?: boolean(),
          remote_error: String.t(),
          mcp_live_mode: mcp_mode() | nil,
          mcp_reconfigure_error: String.t() | nil,
          mcp_registration_held?: boolean(),
          mcp_held_reason: :reduction | :increase | nil,
          pending_mcp_targets: [String.t()]
        }

  defstruct mcp_mode: :off,
            mcp_touched?: false,
            saved_wizard_mcp_mode: nil,
            initial_mcp_mode: :off,
            mcp_probe_ref: nil,
            harnesses: [],
            remote_hosts: [],
            added_remote_ids: MapSet.new(),
            dispatched_remote_ids: MapSet.new(),
            remote_draft: "",
            remote_focused?: false,
            can_add_remote?: false,
            remote_error: "",
            mcp_live_mode: nil,
            mcp_reconfigure_error: nil,
            mcp_registration_held?: false,
            mcp_held_reason: nil,
            pending_mcp_targets: []

  @doc "Constructs initial Step 4 state hydrated from existing managed `:mcp_server` and optional saved remote hosts."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    saved_mcp = normalize_mcp_mode(Keyword.get(opts, :saved_wizard_mcp_mode))
    snapshot_mcp = normalize_mcp_mode(Keyword.get(opts, :current_mcp_mode)) || :off
    effective_mcp = saved_mcp || snapshot_mcp
    remote_hosts = Keyword.get(opts, :remote_hosts, [])

    %__MODULE__{
      mcp_mode: effective_mcp,
      mcp_touched?: false,
      saved_wizard_mcp_mode: saved_mcp,
      initial_mcp_mode: snapshot_mcp,
      harnesses: default_harnesses(),
      remote_hosts: remote_hosts
    }
  end

  @doc "Returns the four canonical Step 4 MCP harness specifications."
  @spec harness_specs() :: [harness_spec()]
  def harness_specs, do: @harness_specs

  @doc "Returns the default MCP harness rows before async `inspect_setup/1` completes."
  @spec default_harnesses() :: [McpHarness.t()]
  def default_harnesses do
    Enum.map(@harness_specs, fn spec ->
      file_backed? = spec.kind == :json

      %McpHarness{
        id: spec.id,
        label: spec.label,
        detected?: false,
        selectable?: file_backed?,
        selected?: false,
        install_hint: if(file_backed?, do: "", else: spec.install_hint),
        result: :none,
        result_detail: ""
      }
    end)
  end

  @doc "Returns the access rank for an MCP server mode (`:off < :read_only < :sessions`)."
  @spec access_rank(mcp_mode()) :: 0 | 1 | 2
  def access_rank(:off), do: 0
  def access_rank(:read_only), do: 1
  def access_rank(:sessions), do: 2

  @doc "Returns true when moving from `current` to `target` reduces MCP access."
  @spec reduction?(mcp_mode(), mcp_mode()) :: boolean()
  def reduction?(current, target)
      when current in [:off, :read_only, :sessions] and target in [:off, :read_only, :sessions] do
    access_rank(target) < access_rank(current)
  end

  @doc "Returns true when moving from `current` to `target` increases MCP access."
  @spec increase?(mcp_mode(), mcp_mode()) :: boolean()
  def increase?(current, target)
      when current in [:off, :read_only, :sessions] and target in [:off, :read_only, :sessions] do
    access_rank(target) > access_rank(current)
  end

  @doc "Maps wire enum integer `0..2` to an MCP mode atom."
  @spec mode_from_wire(0 | 1 | 2) :: mcp_mode()
  def mode_from_wire(0), do: :off
  def mode_from_wire(1), do: :read_only
  def mode_from_wire(2), do: :sessions

  @doc "Returns the plain-English BEAM-owned summary for an MCP server mode."
  @spec mcp_summary(mcp_mode()) :: String.t()
  def mcp_summary(:off),
    do: "Local MCP server is off. External AI tools cannot connect to Minga."

  def mcp_summary(:read_only),
    do: "Agents can inspect open buffers, diagnostics, and project files in read-only mode."

  def mcp_summary(:sessions),
    do: "Agents can read open buffers and manage editor sessions over local MCP."

  @doc "Returns a human-friendly mode label."
  @spec mode_label(mcp_mode()) :: String.t()
  def mode_label(:off), do: "off"
  def mode_label(:read_only), do: "read-only"
  def mode_label(:sessions), do: "sessions"

  @doc "Updates the drafted `:mcp_server` mode and marks `:mcp_server` as touched."
  @spec set_mcp_mode(t(), mcp_mode()) :: t()
  def set_mcp_mode(%__MODULE__{} = state, mode) when mode in [:off, :read_only, :sessions] do
    %{state | mcp_mode: mode, mcp_touched?: true}
  end

  @doc "Applies an async `MingaEditor.Effects.McpSetup.inspect_setup/1` report matching `ref`."
  @spec apply_mcp_probe(t(), reference(), {:ok, map(), String.t()} | {:error, String.t()}) :: t()
  def apply_mcp_probe(%__MODULE__{mcp_probe_ref: ref} = state, ref, {:ok, report, _exe})
      when is_reference(ref) and is_map(report) do
    by_id =
      report
      |> Map.get("harnesses", [])
      |> Map.new(fn entry -> {Map.get(entry, "id", ""), entry} end)

    harnesses =
      Enum.map(state.harnesses, fn %McpHarness{id: id} = existing ->
        spec = spec_for_id(id)
        entry = Map.get(by_id, id)
        merge_harness_probe(existing, spec, entry)
      end)

    %{state | harnesses: harnesses, mcp_probe_ref: nil}
  end

  def apply_mcp_probe(%__MODULE__{mcp_probe_ref: ref} = state, ref, {:error, _reason})
      when is_reference(ref) do
    # Keep file-backed targets selectable if the probe fails; CLI targets stay blocked with hints.
    %{state | mcp_probe_ref: nil}
  end

  def apply_mcp_probe(%__MODULE__{} = state, _stale_ref, _result), do: state

  @spec merge_harness_probe(McpHarness.t(), harness_spec() | nil, map() | nil) :: McpHarness.t()
  defp merge_harness_probe(existing, nil, _entry), do: existing

  defp merge_harness_probe(%McpHarness{} = existing, %{kind: :json}, entry) do
    detected? = is_map(entry) and Map.get(entry, "detected") == true

    %McpHarness{
      existing
      | detected?: detected?,
        selectable?: true,
        install_hint: ""
    }
  end

  defp merge_harness_probe(%McpHarness{} = existing, %{kind: :cli} = spec, entry) do
    cli_available? = is_map(entry) and Map.get(entry, "cli_available") == true

    if cli_available? do
      %McpHarness{
        existing
        | detected?: true,
          selectable?: true,
          install_hint: ""
      }
    else
      %McpHarness{
        existing
        | detected?: false,
          selectable?: false,
          selected?: false,
          install_hint: spec.install_hint
      }
    end
  end

  @doc "Toggles selection for a selectable MCP harness by ID."
  @spec toggle_harness(t(), String.t()) :: t()
  def toggle_harness(%__MODULE__{} = state, harness_id) when is_binary(harness_id) do
    harnesses =
      Enum.map(state.harnesses, fn
        %McpHarness{id: ^harness_id, selectable?: true, selected?: selected?} = h ->
          %{h | selected?: not selected?}

        other ->
          other
      end)

    %{state | harnesses: harnesses}
  end

  @doc "Returns the IDs of all selected, selectable harnesses in display order."
  @spec selected_harness_ids(t()) :: [String.t()]
  def selected_harness_ids(%__MODULE__{harnesses: harnesses}) do
    for %McpHarness{id: id, selectable?: true, selected?: true} <- harnesses, do: id
  end

  @doc "Returns the IDs of harnesses whose latest Finish result was `:failed`."
  @spec failed_harness_ids(t()) :: [String.t()]
  def failed_harness_ids(%__MODULE__{harnesses: harnesses}) do
    for %McpHarness{id: id, result: :failed} <- harnesses, do: id
  end

  @doc "Applies per-harness results from a `minga-mcp setup --apply --json` report without overwriting prior non-retried successes."
  @spec apply_harness_results(t(), [map()]) :: t()
  def apply_harness_results(%__MODULE__{} = state, report_harnesses)
      when is_list(report_harnesses) do
    by_id = Map.new(report_harnesses, fn entry -> {Map.get(entry, "id", ""), entry} end)

    harnesses =
      Enum.map(state.harnesses, fn %McpHarness{id: id} = existing ->
        case Map.get(by_id, id) do
          nil -> existing
          entry -> put_harness_outcome(existing, entry)
        end
      end)

    %{state | harnesses: harnesses}
  end

  @spec put_harness_outcome(McpHarness.t(), map()) :: McpHarness.t()
  defp put_harness_outcome(existing, entry) do
    status = Map.get(entry, "status")
    err = Map.get(entry, "error", "")
    target = Map.get(entry, "target", "")

    case status do
      "configured" ->
        detail =
          if is_binary(target) and target != "", do: "Updated #{target}", else: "Configured"

        %{existing | result: :configured, result_detail: detail}

      "failed" ->
        detail = if is_binary(err) and err != "", do: err, else: "Configuration failed"
        %{existing | result: :failed, result_detail: detail}

      "skipped" ->
        detail = if is_binary(err) and err != "", do: err, else: "Skipped"
        %{existing | result: :skipped, result_detail: detail}

      _other ->
        existing
    end
  end

  @doc "Updates focus state for the Step 4 SSH target input field."
  @spec set_remote_focus(t(), boolean()) :: t()
  def set_remote_focus(%__MODULE__{} = state, focused?) when is_boolean(focused?) do
    %{state | remote_focused?: focused?}
  end

  @doc "Updates the SSH target draft and recomputes `can_add_remote?` and `remote_error`."
  @spec set_remote_draft(t(), String.t()) :: t()
  def set_remote_draft(%__MODULE__{} = state, draft) when is_binary(draft) do
    case validate_remote_draft(draft, state.remote_hosts) do
      {:ok, _host} ->
        %{state | remote_draft: draft, can_add_remote?: true, remote_error: ""}

      {:error, :blank} ->
        %{state | remote_draft: draft, can_add_remote?: false, remote_error: ""}

      {:error, message} ->
        %{state | remote_draft: draft, can_add_remote?: false, remote_error: message}
    end
  end

  @doc "Validates and appends the current SSH target draft, preserving unspecified vs explicit ports as distinct identities."
  @spec add_remote_host(t()) :: t()
  def add_remote_host(%__MODULE__{} = state) do
    case validate_remote_draft(state.remote_draft, state.remote_hosts) do
      {:ok, %RemoteHost{id: id} = host} ->
        %{
          state
          | remote_hosts: Enum.reverse([host | Enum.reverse(state.remote_hosts)]),
            added_remote_ids: MapSet.put(state.added_remote_ids, id),
            remote_draft: "",
            can_add_remote?: false,
            remote_error: ""
        }

      {:error, :blank} ->
        %{state | can_add_remote?: false, remote_error: @invalid_remote_message}

      {:error, message} ->
        %{state | can_add_remote?: false, remote_error: message}
    end
  end

  @doc "Removes a remote host by exact endpoint ID (keeping other port variants intact) and revalidates the current draft."
  @spec remove_remote_host(t(), String.t()) :: t()
  def remove_remote_host(%__MODULE__{} = state, host_id) when is_binary(host_id) do
    hosts = Enum.reject(state.remote_hosts, &(&1.id == host_id))
    added = MapSet.delete(state.added_remote_ids, host_id)
    dispatched = MapSet.delete(state.dispatched_remote_ids, host_id)

    %{state | remote_hosts: hosts, added_remote_ids: added, dispatched_remote_ids: dispatched}
    |> set_remote_draft(state.remote_draft)
  end

  @doc "Returns added remote host IDs that have not yet been handed off to `Bootstrap.setup/2`."
  @spec pending_bootstrap_hosts(t()) :: [String.t()]
  def pending_bootstrap_hosts(%__MODULE__{} = state) do
    state.remote_hosts
    |> Enum.map(& &1.id)
    |> Enum.filter(fn id ->
      MapSet.member?(state.added_remote_ids, id) and
        not MapSet.member?(state.dispatched_remote_ids, id)
    end)
  end

  @doc "Marks the given remote host IDs as dispatched to background bootstrap tasks."
  @spec mark_hosts_dispatched(t(), [String.t()]) :: t()
  def mark_hosts_dispatched(%__MODULE__{} = state, host_ids) when is_list(host_ids) do
    %{
      state
      | dispatched_remote_ids: MapSet.union(state.dispatched_remote_ids, MapSet.new(host_ids))
    }
  end

  @doc "Records the outcome of an MCP access reduction or increase attempt."
  @spec record_mcp_reconfigure(
          t(),
          mcp_mode() | nil,
          String.t() | nil,
          boolean(),
          [String.t()],
          :reduction | :increase | nil
        ) :: t()
  def record_mcp_reconfigure(
        %__MODULE__{} = state,
        live_mode,
        error,
        held?,
        pending_targets,
        held_reason \\ nil
      ) do
    %{
      state
      | mcp_live_mode: live_mode,
        mcp_reconfigure_error: error,
        mcp_registration_held?: held?,
        mcp_held_reason: if(held?, do: held_reason, else: nil),
        pending_mcp_targets: pending_targets
    }
  end

  @doc "Converts Step 4 editor state into its semantic render model struct."
  @spec to_render_model(t()) :: IntegrationsSection.t()
  def to_render_model(%__MODULE__{} = state) do
    %IntegrationsSection{
      mcp_mode: state.mcp_mode,
      mcp_summary: mcp_summary(state.mcp_mode),
      harnesses: state.harnesses,
      remote_hosts: state.remote_hosts,
      remote_draft: state.remote_draft,
      can_add_remote?: state.can_add_remote?,
      remote_error: state.remote_error
    }
  end

  @doc "Validates an SSH target draft string against syntax, port bounds (`1..65535`), and duplicate endpoint identity."
  @spec validate_remote_draft(String.t(), [RemoteHost.t()]) ::
          {:ok, RemoteHost.t()} | {:error, :blank | String.t()}
  def validate_remote_draft(raw, existing_hosts)
      when is_binary(raw) and is_list(existing_hosts) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:error, :blank}
    else
      with {:ok, url} <- parse_remote_target(trimmed),
           id = SessionURL.server_name(url),
           :ok <- check_unique_host(id, existing_hosts) do
        {:ok,
         %RemoteHost{
           id: id,
           display: id,
           host: url.host,
           user: url.user || "",
           has_port?: url.port != nil,
           port: url.port || 0
         }}
      end
    end
  end

  @spec parse_remote_target(String.t()) :: {:ok, SessionURL.t()} | {:error, String.t()}
  defp parse_remote_target(trimmed) do
    with {:ok, authority} <- extract_authority(trimmed),
         {:ok, user, host, port} <- split_authority(authority),
         :ok <- validate_user(user),
         :ok <- validate_host(host),
         {:ok, parsed_port} <- validate_port(port) do
      url_str = build_ssh_url(user, host, parsed_port)

      case SessionURL.parse(url_str, require_path?: false) do
        {:ok, %SessionURL{} = url} -> {:ok, url}
        {:error, _reason} -> {:error, @invalid_remote_message}
      end
    end
  end

  @spec extract_authority(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp extract_authority("ssh://" <> rest) do
    if rest == "" or String.contains?(rest, ["/", "?", "#"]) do
      {:error, @invalid_remote_message}
    else
      {:ok, rest}
    end
  end

  defp extract_authority(trimmed) do
    if String.contains?(trimmed, ["://", "/", "?", "#"]) do
      {:error, @invalid_remote_message}
    else
      {:ok, trimmed}
    end
  end

  @spec split_authority(String.t()) ::
          {:ok, String.t() | nil, String.t(), String.t() | nil} | {:error, String.t()}
  defp split_authority(authority) do
    {user, host_port} =
      case String.split(authority, "@") do
        [single] -> {nil, single}
        [u, hp] when u != "" -> {u, hp}
        _other -> {:invalid, ""}
      end

    cond do
      user == :invalid ->
        {:error, @invalid_remote_message}

      String.starts_with?(host_port, "[") ->
        split_bracketed_ipv6(user, host_port)

      true ->
        split_host_and_port(user, host_port)
    end
  end

  @spec split_bracketed_ipv6(String.t() | nil, String.t()) ::
          {:ok, String.t() | nil, String.t(), String.t() | nil} | {:error, String.t()}
  defp split_bracketed_ipv6(user, host_port) do
    case Regex.run(~r/^\[([0-9A-Fa-f:.]+)\](?::(.*))?$/, host_port) do
      [_all, host] -> {:ok, user, host, nil}
      [_all, host, port] -> {:ok, user, host, port}
      _other -> {:error, @invalid_remote_message}
    end
  end

  @spec split_host_and_port(String.t() | nil, String.t()) ::
          {:ok, String.t() | nil, String.t(), String.t() | nil} | {:error, String.t()}
  defp split_host_and_port(user, host_port) do
    case String.split(host_port, ":") do
      [host] -> {:ok, user, host, nil}
      [host, port] -> {:ok, user, host, port}
      _other -> {:error, @invalid_remote_message}
    end
  end

  @spec validate_user(String.t() | nil) :: :ok | {:error, String.t()}
  defp validate_user(nil), do: :ok

  defp validate_user(user) do
    if byte_size(user) <= 128 and Regex.match?(~r/^[A-Za-z0-9_][A-Za-z0-9._-]*$/, user) do
      :ok
    else
      {:error, @invalid_remote_message}
    end
  end

  @spec validate_host(String.t()) :: :ok | {:error, String.t()}
  defp validate_host(""), do: {:error, @invalid_remote_message}

  defp validate_host(host) do
    valid_ipv6? = String.contains?(host, ":") and Regex.match?(~r/^[0-9A-Fa-f:.]+$/, host)

    valid_name? =
      byte_size(host) <= 253 and
        Regex.match?(~r/^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$/, host)

    if valid_ipv6? or valid_name? do
      :ok
    else
      {:error, @invalid_remote_message}
    end
  end

  @spec validate_port(String.t() | nil) :: {:ok, pos_integer() | nil} | {:error, String.t()}
  defp validate_port(nil), do: {:ok, nil}
  defp validate_port(""), do: {:error, @invalid_port_message}

  defp validate_port(raw) do
    if Regex.match?(~r/^\d+$/, raw) do
      port = String.to_integer(raw)

      if port in 1..65_535 do
        {:ok, port}
      else
        {:error, @invalid_port_message}
      end
    else
      {:error, @invalid_port_message}
    end
  end

  @spec build_ssh_url(String.t() | nil, String.t(), pos_integer() | nil) :: String.t()
  defp build_ssh_url(user, host, port) do
    formatted_host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    user_part = if user, do: "#{user}@", else: ""
    port_part = if port, do: ":#{port}", else: ""
    "ssh://#{user_part}#{formatted_host}#{port_part}"
  end

  @spec check_unique_host(String.t(), [RemoteHost.t()]) :: :ok | {:error, String.t()}
  defp check_unique_host(id, existing_hosts) do
    if Enum.any?(existing_hosts, &(&1.id == id)) do
      {:error, "Host \"#{id}\" is already in the list."}
    else
      :ok
    end
  end

  @spec spec_for_id(String.t()) :: harness_spec() | nil
  defp spec_for_id(id), do: Enum.find(@harness_specs, &(&1.id == id))

  @spec normalize_mcp_mode(term()) :: mcp_mode() | nil
  defp normalize_mcp_mode(mode) when mode in [:off, :read_only, :sessions], do: mode
  defp normalize_mcp_mode(_other), do: nil
end
