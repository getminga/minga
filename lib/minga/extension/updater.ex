defmodule Minga.Extension.Updater do
  @moduledoc """
  Orchestrates extension update checks and next-generation source staging.

  The update lifecycle has two phases:

  1. **Check** (background Task): check remote changes for all extensions
     (git fetch for git sources, Hex API for hex sources), build a list of
     compatible available updates, and report them.

  2. **Apply** (after user confirms): stage accepted source updates for the
     next BEAM VM generation. Running extension code is never recompiled or
     replaced in this process.

  All check functions run in a background `Task` so they don't block the
  editor. Results are communicated back via `Events` broadcasts.
  """

  alias Minga.Events
  alias Minga.Extension.Entry
  alias Minga.Extension.Git, as: ExtGit
  alias Minga.Extension.Hex, as: ExtHex
  alias Minga.Extension.HexClient
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Mode.ExtensionConfirmState

  @typedoc "Result of a single extension update attempt."
  @type update_result ::
          {:updated, atom(), String.t(), String.t()}
          | {:up_to_date, atom()}
          | {:rolled_back, atom(), String.t()}
          | {:error, atom(), String.t()}

  @typedoc "Summary of an extension update check across one or more entries."
  @type check_summary :: %{
          updates: [ExtensionConfirmState.update_entry()],
          errors: [{atom(), String.t()}]
        }

  # ── Public API: Check phase ────────────────────────────────────────────────

  @doc """
  Checks for updates on all extensions and sends results to the Editor
  for confirmation. Designed to run in a background Task.
  """
  @spec check_all(keyword()) :: :ok
  def check_all(opts \\ []) do
    registry = Keyword.get(opts, :registry, ExtRegistry)
    event_bus = Keyword.get(opts, :event_bus, Events.default_registry())
    entries = ExtRegistry.all(registry)
    %{updates: updates, errors: errors} = check_updates(entries, opts)

    Enum.each(errors, fn {name, reason} ->
      Minga.Log.warning(:config, "#{name}: #{reason}")
    end)

    cond do
      updates != [] ->
        Events.broadcast(
          :extension_updates_available,
          %Minga.Extension.UpdatesAvailableEvent{updates: updates},
          event_bus
        )

      errors != [] ->
        details = Enum.map_join(errors, "; ", fn {name, reason} -> "#{name}: #{reason}" end)

        Events.broadcast(
          :log_message,
          %Events.LogMessageEvent{
            text: "Extension update check failed: #{details}",
            level: :warning
          },
          event_bus
        )

      true ->
        Events.broadcast(
          :log_message,
          %Events.LogMessageEvent{
            text: "All extensions are up to date.",
            level: :info
          },
          event_bus
        )
    end

    :ok
  end

  @doc """
  Checks for updates on a single extension by name and sends results
  to the Editor for confirmation. Designed to run in a background Task.
  """
  @spec check_single(atom(), keyword()) :: :ok
  def check_single(name, opts \\ []) do
    registry = Keyword.get(opts, :registry, ExtRegistry)
    event_bus = Keyword.get(opts, :event_bus, Events.default_registry())

    entries = ExtRegistry.all(registry)

    case List.keyfind(entries, name, 0) do
      {^name, _entry} = named_entry ->
        %{updates: updates, errors: errors} = check_updates([named_entry], entries, opts)

        cond do
          updates != [] ->
            Events.broadcast(
              :extension_updates_available,
              %Minga.Extension.UpdatesAvailableEvent{updates: updates},
              event_bus
            )

          errors != [] ->
            [{^name, reason}] = errors

            Events.broadcast(
              :log_message,
              %Events.LogMessageEvent{
                text: "#{name}: update check failed: #{reason}",
                level: :warning
              },
              event_bus
            )

          true ->
            Events.broadcast(
              :log_message,
              %Events.LogMessageEvent{
                text: "#{name}: already up to date.",
                level: :info
              },
              event_bus
            )
        end

      nil ->
        Events.broadcast(
          :log_message,
          %Events.LogMessageEvent{
            text: "Extension #{name} not found in registry.",
            level: :info
          },
          event_bus
        )
    end

    :ok
  end

  @doc """
  Checks `entries` for compatible updates and returns both found updates and check errors.
  """
  @spec check_updates([{atom(), Entry.t()}], keyword()) :: check_summary()
  def check_updates(entries, opts \\ []) when is_list(entries) and is_list(opts) do
    check_updates(entries, entries, opts)
  end

  @spec check_updates([{atom(), Entry.t()}], [{atom(), Entry.t()}], keyword()) :: check_summary()
  defp check_updates(entries, declarations, opts) do
    candidates =
      Enum.map(entries, fn {_name, entry} = named -> {named, local_hex_version(entry)} end)

    off_path_apps = for {_entry, {:off_path, app}} <- candidates, uniq: true, do: app

    cached_versions =
      ExtHex.cached_versions(declarations, off_path_apps, Keyword.take(opts, [:install_dir]))

    Enum.reduce(candidates, %{updates: [], errors: []}, fn {entry, version}, acc ->
      case check_entry(entry, resolve_version(version, cached_versions), opts) do
        {:update, update} -> %{acc | updates: [update | acc.updates]}
        :up_to_date -> acc
        {:error, name, reason} -> %{acc | errors: [{name, reason} | acc.errors]}
      end
    end)
    |> then(fn %{updates: updates, errors: errors} ->
      %{updates: Enum.reverse(updates), errors: Enum.reverse(errors)}
    end)
  end

  # ── Public API: Apply phase ────────────────────────────────────────────────

  @doc """
  Applies the accepted updates from the confirmation dialog.

  Takes the confirmation state and applies updates for each accepted index.
  Runs in a background Task. Results are posted to `*Messages*`.
  """
  @spec apply_accepted(ExtensionConfirmState.t(), keyword()) :: :ok
  def apply_accepted(%ExtensionConfirmState{updates: updates, accepted: accepted}, opts \\ []) do
    event_bus = Keyword.get(opts, :event_bus, Events.default_registry())
    accepted_set = MapSet.new(accepted)

    {accepted_updates, skipped_results} =
      updates
      |> Enum.with_index()
      |> Enum.split_with(fn {_update, idx} -> MapSet.member?(accepted_set, idx) end)

    accepted_entries = Enum.map(accepted_updates, &elem(&1, 0))
    {hex_updates, git_updates} = Enum.split_with(accepted_entries, &(&1.source_type == :hex))

    git_results = Enum.map(git_updates, &apply_single_update(&1, opts, event_bus))
    hex_results = apply_hex_updates(hex_updates, opts, event_bus)

    results =
      (git_results ++
         hex_results ++ Enum.map(skipped_results, fn {u, _} -> {:up_to_date, u.name} end))
      |> Enum.reject(&match?({:up_to_date, _}, &1))

    report_results(results, event_bus)
  end

  @doc """
  Gets the git log details for an extension (for the `d` key in confirmation).

  Returns a formatted string of recent commit messages.
  """
  @spec details(atom()) :: String.t()
  def details(name) do
    dest = ExtGit.extension_path(name)

    if File.dir?(Path.join(dest, ".git")) do
      case System.cmd("git", ["log", "--oneline", "HEAD..FETCH_HEAD", "--max-count=20"],
             cd: dest,
             stderr_to_stdout: true
           ) do
        {output, 0} when output != "" ->
          "Recent commits for #{name}:\n#{output}"

        _ ->
          "No commit details available for #{name}."
      end
    else
      "#{name} is not a git extension."
    end
  end

  # ── Private: Checking entries ──────────────────────────────────────────────

  @spec check_entry({atom(), Entry.t()}, String.t() | nil, keyword()) ::
          {:update, ExtensionConfirmState.update_entry()}
          | :up_to_date
          | {:error, atom(), String.t()}
  defp check_entry({name, %{source: {:git, git_opts}}}, _version, opts) do
    git_checker = Keyword.get(opts, :git_checker, &ExtGit.fetch_updates/2)

    case git_checker.(name, git_opts) do
      {:ok, info} ->
        {:update,
         %{
           name: name,
           source_type: :git,
           old_ref: info.old_ref,
           new_ref: info.new_ref,
           commit_count: info.commit_count,
           branch: info.branch,
           pinned: git_opts.ref != nil
         }}

      :up_to_date ->
        :up_to_date

      {:error, reason} ->
        {:error, name, reason}
    end
  end

  defp check_entry({name, %{source: {:hex, hex_opts}}}, installed, opts) do
    with installed when is_binary(installed) <- installed,
         {:ok, _version} <- Version.parse(installed) do
      hex_checker = Keyword.get(opts, :hex_checker, &HexClient.latest_compatible/4)

      case hex_checker.(hex_opts.package, installed, hex_opts.version, opts) do
        {:ok, %{latest_version: latest}} ->
          {:update,
           %{
             name: name,
             source_type: :hex,
             old_ref: installed,
             new_ref: latest,
             commit_count: 0,
             branch: nil,
             pinned: false
           }}

        :up_to_date ->
          :up_to_date

        {:error, reason} ->
          {:error, name, reason}
      end
    else
      _unverified -> {:error, name, "could not verify the installed Hex version"}
    end
  end

  defp check_entry({_name, %{source: {source_type, _}}}, _version, _opts)
       when source_type in [:path, :module] do
    :up_to_date
  end

  @spec local_hex_version(Entry.t()) :: String.t() | nil | {:off_path, atom()}
  defp local_hex_version(%Entry{source: {:hex, %{app: app}}, manifest: manifest}) do
    case Application.spec(app, :vsn) do
      vsn when is_list(vsn) ->
        if List.ascii_printable?(vsn), do: List.to_string(vsn)

      vsn when is_binary(vsn) ->
        vsn

      nil ->
        case manifest do
          %{version: version} when is_binary(version) -> version
          _ -> code_path_version(app)
        end

      _unverified ->
        nil
    end
  end

  defp local_hex_version(_entry), do: nil

  @spec resolve_version(String.t() | nil | {:off_path, atom()}, %{optional(atom()) => String.t()}) ::
          String.t() | nil
  defp resolve_version({:off_path, app}, cached_versions), do: Map.get(cached_versions, app)
  defp resolve_version(version, _cached_versions), do: version

  @spec code_path_version(atom()) :: String.t() | nil | {:off_path, atom()}
  defp code_path_version(app) do
    case :code.lib_dir(app) do
      dir when is_list(dir) ->
        read_vsn_from_app_file(app, Path.join([List.to_string(dir), "ebin", "#{app}.app"]))

      {:error, _} ->
        {:off_path, app}
    end
  end

  @spec read_vsn_from_app_file(atom(), String.t()) :: String.t() | nil
  defp read_vsn_from_app_file(app, app_file) do
    case :file.consult(String.to_charlist(app_file)) do
      {:ok, [{:application, ^app, props}]} when is_list(props) ->
        vsn = if Keyword.keyword?(props), do: Keyword.get(props, :vsn)
        if is_list(vsn) and List.ascii_printable?(vsn), do: List.to_string(vsn)

      _unverified ->
        nil
    end
  end

  # ── Private: Applying updates ──────────────────────────────────────────────

  @spec apply_single_update(
          ExtensionConfirmState.update_entry(),
          keyword(),
          Events.registry()
        ) :: update_result()
  defp apply_single_update(%{pinned: true, name: name}, _opts, _event_bus),
    do: {:up_to_date, name}

  defp apply_single_update(%{source_type: :git, name: name}, opts, event_bus) do
    registry = Keyword.get(opts, :registry, ExtRegistry)

    case ExtRegistry.get(registry, name) do
      {:ok, entry} -> apply_git_update(name, entry, event_bus)
      :error -> {:error, name, "not found in registry"}
    end
  end

  @spec apply_hex_updates([ExtensionConfirmState.update_entry()], keyword(), Events.registry()) ::
          [update_result()]
  defp apply_hex_updates([], _opts, _event_bus), do: []

  defp apply_hex_updates(hex_updates, opts, event_bus) do
    registry = Keyword.get(opts, :registry, ExtRegistry)
    reinstaller = Keyword.get(opts, :hex_reinstaller, &ExtHex.stage_updates/2)

    case reinstaller.(registry, opts) do
      :ok ->
        Enum.map(hex_updates, &broadcast_hex_staged(&1, event_bus))

      {:error, reason} ->
        Enum.map(hex_updates, fn %{name: name} -> {:error, name, reason} end)
    end
  end

  @spec broadcast_hex_staged(ExtensionConfirmState.update_entry(), Events.registry()) ::
          update_result()
  defp broadcast_hex_staged(%{name: name, old_ref: old_ref, new_ref: new_ref}, event_bus) do
    Events.broadcast(
      :extension_restart_required,
      %Events.ExtensionRestartRequiredEvent{
        extension: name,
        reason: :updated,
        old_ref: old_ref,
        new_ref: new_ref
      },
      event_bus
    )

    {:updated, name, old_ref, new_ref}
  end

  @spec apply_git_update(atom(), Entry.t(), Events.registry()) :: update_result()
  defp apply_git_update(name, _entry, event_bus) do
    with {:ok, old_ref} <- ExtGit.current_ref(name),
         :ok <- ExtGit.apply_update(name),
         {:ok, new_ref} <- ExtGit.current_ref(name) do
      Events.broadcast(
        :extension_restart_required,
        %Events.ExtensionRestartRequiredEvent{
          extension: name,
          reason: :updated,
          old_ref: old_ref,
          new_ref: new_ref
        },
        event_bus
      )

      {:updated, name, old_ref, new_ref}
    else
      {:error, reason} when is_binary(reason) -> {:error, name, reason}
    end
  end

  # ── Private: Reporting ─────────────────────────────────────────────────────

  @spec report_results([update_result()], Events.registry()) :: :ok
  defp report_results([], event_bus) do
    Events.broadcast(
      :log_message,
      %Events.LogMessageEvent{
        text: "No updates applied.",
        level: :info
      },
      event_bus
    )
  end

  defp report_results(results, event_bus) do
    lines = Enum.map(results, &format_result/1)
    msg = Enum.join(["Extension update results:" | lines], "\n")
    Events.broadcast(:log_message, %Events.LogMessageEvent{text: msg, level: :info}, event_bus)
  end

  @spec format_result(update_result()) :: String.t()
  defp format_result({:updated, name, old_ref, new_ref}) do
    "  #{name}: staged #{old_ref} -> #{new_ref}; restart Minga to activate"
  end

  defp format_result({:up_to_date, name}) do
    "  #{name}: up to date"
  end

  defp format_result({:rolled_back, name, reason}) do
    "  #{name}: #{reason}"
  end

  defp format_result({:error, name, reason}) do
    "  #{name}: error: #{reason}"
  end
end
