defmodule MingaEditor.Onboarding.FinishRunner do
  @moduledoc """
  Shared save, rollback, reload, and restart-honesty runner for the `Servus.` onboarding wizard (#6172).

  Reused by Slice 2 (`#6172`), Slice 3 (`#6174`), and Slice 4 (`#6177`). Keeps strict separation between:
  - **Save failures** (`phase: :failed`, `apply_outcome: :pending`, `can_open_home: false`, `can_continue_to_home: false`), restoring `config.exs`, `gui_settings.exs`, and only the newly claimed gateway credential written by this attempt.
  - **Saved for next launch** (`phase: :completed`, `apply_outcome: :saved_for_next_launch`, `can_open_home: true`), reserved strictly for recognized restart requirements (ADR-0003 extension declarations, user modules, or pending artifact restarts) including extension changes saved in an earlier Finish.
  - **Rejected / partially applied reloads** after a successful Save, reporting honestly what was saved vs what took effect and allowing `Continue to Home` and `Retry failed`.
  """

  alias Minga.Config.Loader
  alias Minga.Config.OnboardingExtensions
  alias Minga.Config.OnboardingWriter
  alias Minga.Log
  alias Minga.Config.Writer
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaEditor.Effects.OnboardingSave
  alias MingaEditor.State.Onboarding

  @type gateway_commit :: %{
          gateway: ModelGateway.t(),
          token: Secret.t(),
          discovered_ids: [String.t()]
        }

  @type request :: %{
          required(:config_path) => String.t(),
          required(:gui_settings_path) => String.t(),
          required(:changes) => OnboardingWriter.managed_changes(),
          required(:overlay_keys) => [OnboardingWriter.managed_option_key()],
          optional(:gateway_commit) => gateway_commit() | nil,
          optional(:changed_extensions) => [OnboardingExtensions.extension_id()],
          optional(:added_extensions) => [OnboardingExtensions.extension_id()],
          optional(:removed_extensions) => [OnboardingExtensions.extension_id()],
          optional(:switched_extensions) => [OnboardingExtensions.extension_id()]
        }

  @type outcome ::
          {:ok, FinishResult.t()}
          | {:error, FinishResult.t(), String.t()}

  @doc "Runs the shared save/rollback/reload/restart sequence and returns the resulting `FinishResult`."
  @spec run(request(), keyword()) :: outcome()
  def run(request, opts \\ []) when is_map(request) do
    {outcome, _saved_digest} = run_with_digest(request, opts)
    outcome
  end

  @doc "Runs `run/2` and also returns the SHA-256 digest of the saved `config.exs` bytes when Save succeeded."
  @spec run_with_digest(request(), keyword()) :: {outcome(), binary() | nil}
  def run_with_digest(request, opts \\ []) when is_map(request) do
    writer_server = Keyword.get(opts, :writer_server, Writer)
    loader_server = Keyword.get(opts, :loader_server, Loader)
    route_registry = Keyword.get(opts, :route_registry, InferenceRouteRegistry)
    cred_opts = Keyword.get(opts, :credential_opts, [])
    after_credential_hook = Keyword.get(opts, :after_credential_hook)
    claim_gateway_fun = Keyword.get(opts, :claim_gateway_fun, &Secret.claim_new_gateway/4)
    on_saved_fun = Keyword.get(opts, :on_saved_fun)
    reload_fun = Keyword.get(opts, :reload_fun)
    restart_reason_fun = Keyword.get(opts, :restart_reason_fun)

    config_path = request.config_path
    gui_settings_path = request.gui_settings_path
    changes = request.changes
    overlay_keys = request.overlay_keys
    gateway_commit = Map.get(request, :gateway_commit)
    changed_extensions = Map.get(request, :changed_extensions, [])
    added_extensions = Map.get(request, :added_extensions, changed_extensions)
    removed_extensions = Map.get(request, :removed_extensions, [])
    switched_extensions = Map.get(request, :switched_extensions, [])

    gw_opts = [
      config_path: config_path,
      gui_settings_path: gui_settings_path,
      route_registry: route_registry,
      credential_opts: cred_opts
    ]

    save_result =
      with :ok <- recheck_gateway_name(gateway_commit, gw_opts),
           {:ok, config_snap} <- snapshot_config(config_path),
           :ok <- preflight_config_source(config_snap, changes, config_path),
           {:ok, claimed_conn_id} <-
             claim_gateway_before_save(gateway_commit, cred_opts, claim_gateway_fun),
           {:ok, saved_digest, clear_receipt} <-
             run_onboarding_save_or_rollback_gateway(
               %{
                 config_path: config_path,
                 gui_settings_path: gui_settings_path,
                 changes: changes,
                 overlay_keys: overlay_keys,
                 writer_server: writer_server
               },
               gateway_commit,
               claimed_conn_id,
               cred_opts
             ),
           :ok <-
             run_post_save_hook_or_rollback(
               after_credential_hook,
               gateway_commit,
               claimed_conn_id,
               cred_opts,
               %{
                 config_path: config_path,
                 config_snap: config_snap,
                 saved_digest: saved_digest,
                 writer_server: writer_server,
                 clear_receipt: clear_receipt
               }
             ) do
        {:ok, saved_digest}
      end

    case save_result do
      {:ok, saved_digest} ->
        if is_function(on_saved_fun, 1), do: on_saved_fun.(saved_digest)
        proposed_source = read_proposed_source(config_path)

        ext_changes = %{
          added: added_extensions,
          removed: removed_extensions,
          switched: switched_extensions
        }

        outcome =
          apply_after_save(
            config_path,
            proposed_source,
            ext_changes,
            loader_server,
            reload_fun,
            restart_reason_fun,
            saved_digest
          )

        {outcome, saved_digest}

      {:error, message, rb_errors} ->
        result = save_failed_result(message, rb_errors)
        {{:error, result, result.recovery_text}, nil}

      {:error, message} ->
        result = save_failed_result(message, [])
        {{:error, result, result.recovery_text}, nil}
    end
  end

  @spec read_proposed_source(String.t()) :: String.t()
  defp read_proposed_source(config_path) do
    case File.read(config_path) do
      {:ok, bytes} -> bytes
      {:error, _reason} -> ""
    end
  end

  @doc """
  Re-runs ONLY the Apply phase against the already-saved `config.exs`, skipping Save and duplicate-name rechecks.

  When `expected_digest` is provided, rejects Apply-only Retry if `config.exs` cannot be read or no longer matches the saved attempt.
  """
  @spec apply_saved(
          %{
            required(:config_path) => String.t(),
            optional(:expected_digest) => binary() | nil,
            optional(:changed_extensions) => [OnboardingExtensions.extension_id()],
            optional(:added_extensions) => [OnboardingExtensions.extension_id()],
            optional(:removed_extensions) => [OnboardingExtensions.extension_id()],
            optional(:switched_extensions) => [OnboardingExtensions.extension_id()]
          },
          keyword()
        ) :: outcome()
  def apply_saved(request, opts \\ []) when is_map(request) do
    loader_server = Keyword.get(opts, :loader_server, Loader)
    reload_fun = Keyword.get(opts, :reload_fun)
    restart_reason_fun = Keyword.get(opts, :restart_reason_fun)
    changed_extensions = Map.get(request, :changed_extensions, [])
    added_extensions = Map.get(request, :added_extensions, changed_extensions)
    removed_extensions = Map.get(request, :removed_extensions, [])
    switched_extensions = Map.get(request, :switched_extensions, [])
    expected_digest = Map.get(request, :expected_digest)

    case verify_saved_config(request.config_path, expected_digest) do
      {:ok, source} ->
        ext_changes = %{
          added: added_extensions,
          removed: removed_extensions,
          switched: switched_extensions
        }

        apply_after_save(
          request.config_path,
          source,
          ext_changes,
          loader_server,
          reload_fun,
          restart_reason_fun,
          expected_digest
        )

      {:error, message} ->
        {:error, retry_conflict_result(message), message}
    end
  end

  @spec verify_saved_config(String.t(), binary() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  defp verify_saved_config(config_path, expected_digest) do
    case File.read(config_path) do
      {:ok, bytes} ->
        if is_binary(expected_digest) and :crypto.hash(:sha256, bytes) != expected_digest do
          {:error,
           "#{OnboardingWriter.display_path(config_path)} changed on disk after Setup saved it. Save again instead of retrying Apply."}
        else
          {:ok, bytes}
        end

      {:error, reason} ->
        {:error,
         "Could not read saved #{OnboardingWriter.display_path(config_path)} to retry Apply: #{inspect(reason)}"}
    end
  end

  @spec retry_conflict_result(String.t()) :: FinishResult.t()
  defp retry_conflict_result(message) do
    %FinishResult{
      phase: :failed,
      apply_outcome: :rejected,
      status_text: "Saved file changed before retry",
      recovery_text: message,
      restart_summary: "",
      can_retry?: false,
      can_open_home?: false,
      can_continue_to_home?: true
    }
  end

  # ── Save phase helpers ────────────────────────────────────────────────────

  @spec recheck_gateway_name(gateway_commit() | nil, keyword()) :: :ok | {:error, String.t()}
  defp recheck_gateway_name(nil, _gw_opts), do: :ok

  defp recheck_gateway_name(%{gateway: %ModelGateway{name: name}}, gw_opts) do
    OnboardingWriter.validate_new_gateway_name(name, gw_opts)
  end

  @spec snapshot_config(String.t()) :: {:ok, OnboardingWriter.snapshot()} | {:error, String.t()}
  defp snapshot_config(config_path) do
    case OnboardingWriter.snapshot_with_target(config_path) do
      {:ok, _target_info, snap} -> {:ok, snap}
      {:error, reason} -> {:error, OnboardingWriter.format_error(config_path, reason)}
    end
  end

  @spec preflight_config_source(
          OnboardingWriter.snapshot(),
          OnboardingWriter.managed_changes(),
          String.t()
        ) :: :ok | {:error, String.t()}
  defp preflight_config_source(config_snap, changes, config_path) do
    existing =
      case config_snap do
        {:existing, %{bytes: bytes}} -> bytes
        _missing -> :missing
      end

    case OnboardingWriter.plan_source(existing, changes) do
      {:ok, _planned} -> :ok
      {:error, reason} -> {:error, OnboardingWriter.format_error(config_path, reason)}
    end
  end

  @spec claim_gateway_before_save(
          gateway_commit() | nil,
          keyword(),
          (Secret.t(), ModelGateway.t(), [String.t()], keyword() ->
             {:ok, String.t()} | {:error, term()})
        ) :: {:ok, String.t() | nil} | {:error, String.t()}
  defp claim_gateway_before_save(nil, _cred_opts, _claim_gateway_fun), do: {:ok, nil}

  defp claim_gateway_before_save(
         %{gateway: gateway, token: token, discovered_ids: ids},
         cred_opts,
         claim_gateway_fun
       ) do
    case claim_gateway_fun.(token, gateway, ids, cred_opts) do
      {:ok, connection_id} ->
        {:ok, connection_id}

      {:error, :already_exists} ->
        {:error,
         "Gateway \"#{gateway.name}\" already has a saved credential. Choose an unused name or rotate its token in /model."}

      {:error, reason} ->
        {:error, "Could not save gateway credential: #{inspect(reason)}"}
    end
  end

  @spec run_onboarding_save_or_rollback_gateway(
          %{
            config_path: String.t(),
            gui_settings_path: String.t(),
            changes: OnboardingWriter.managed_changes(),
            overlay_keys: [OnboardingWriter.managed_option_key()],
            writer_server: GenServer.server()
          },
          gateway_commit() | nil,
          String.t() | nil,
          keyword()
        ) :: {:ok, binary(), Writer.clear_receipt() | nil} | {:error, String.t(), [String.t()]}
  defp run_onboarding_save_or_rollback_gateway(
         %{
           config_path: config_path,
           gui_settings_path: gui_settings_path,
           changes: changes,
           overlay_keys: overlay_keys,
           writer_server: writer_server
         },
         gateway_commit,
         claimed_conn_id,
         cred_opts
       ) do
    effect = %OnboardingSave{
      config_path: config_path,
      gui_settings_path: gui_settings_path,
      draft: Map.get(changes, :options, %{}),
      writer_server: writer_server,
      started_seq: System.unique_integer([:monotonic, :positive]),
      changes: changes,
      overlay_keys: overlay_keys
    }

    case OnboardingSave.run_with_digest(effect) do
      {:ok, %{config_digest: digest, clear_receipt: clear_receipt}} ->
        {:ok, digest, clear_receipt}

      {:error, {:save_error, message}} ->
        gw_errors =
          collect_rollback_errors([rollback_gateway(gateway_commit, claimed_conn_id, cred_opts)])

        rb =
          if Onboarding.rollback_conflict_error?(message),
            do: [message | gw_errors],
            else: gw_errors

        {:error, append_rollback_errors(message, gw_errors), rb}
    end
  end

  @spec run_post_save_hook_or_rollback(
          (-> :ok | {:error, term()}) | nil,
          gateway_commit() | nil,
          String.t() | nil,
          keyword(),
          %{
            config_path: String.t(),
            config_snap: OnboardingWriter.snapshot(),
            saved_digest: binary(),
            writer_server: GenServer.server(),
            clear_receipt: Writer.clear_receipt() | nil
          }
        ) :: :ok | {:error, String.t(), [String.t()]}
  defp run_post_save_hook_or_rollback(
         nil,
         _gateway_commit,
         _connection_id,
         _cred_opts,
         _tx
       ),
       do: :ok

  defp run_post_save_hook_or_rollback(
         hook,
         gateway_commit,
         connection_id,
         cred_opts,
         %{
           config_path: config_path,
           config_snap: config_snap,
           saved_digest: saved_digest,
           writer_server: writer_server,
           clear_receipt: clear_receipt
         }
       )
       when is_function(hook, 0) do
    case hook.() do
      :ok ->
        :ok

      {:error, reason} ->
        rb_errors =
          collect_rollback_errors([
            rollback_gateway(gateway_commit, connection_id, cred_opts),
            rollback_gui_overlay(writer_server, clear_receipt),
            rollback_config(config_path, config_snap, saved_digest)
          ])

        msg = "Could not finish saving setup: #{inspect(reason)}"
        {:error, append_rollback_errors(msg, rb_errors), rb_errors}
    end
  end

  @spec rollback_config(String.t(), OnboardingWriter.snapshot(), binary()) ::
          :ok | {:error, String.t()}
  defp rollback_config(config_path, config_snap, saved_digest) do
    display = OnboardingWriter.display_path(config_path)

    case File.read(config_path) do
      {:ok, current_bytes} ->
        if :crypto.hash(:sha256, current_bytes) == saved_digest do
          restore_config_snapshot(config_path, display, config_snap)
        else
          detail =
            "#{display} changed concurrently during Finish; preserved the current file instead of overwriting it"

          Log.warning(:config, "Rollback error: #{detail}")
          {:error, detail}
        end

      {:error, reason} ->
        detail = "failed to roll back #{display}: #{inspect(reason)}"
        Log.warning(:config, "Rollback error: #{detail}")
        {:error, detail}
    end
  end

  @spec restore_config_snapshot(String.t(), String.t(), OnboardingWriter.snapshot()) ::
          :ok | {:error, String.t()}
  defp restore_config_snapshot(config_path, display, config_snap) do
    case OnboardingWriter.restore(config_path, config_snap) do
      :ok ->
        :ok

      {:error, reason} ->
        detail = "failed to roll back #{display}: #{inspect(reason)}"
        Log.warning(:config, "Rollback error: #{detail}")
        {:error, detail}
    end
  end

  @spec rollback_gui_overlay(GenServer.server(), Writer.clear_receipt() | nil) ::
          :ok | {:error, String.t()}
  defp rollback_gui_overlay(_writer_server, nil), do: :ok
  defp rollback_gui_overlay(_writer_server, %{noop?: true}), do: :ok

  defp rollback_gui_overlay(writer_server, clear_receipt) do
    case Writer.restore_cleared_overlay(writer_server, clear_receipt) do
      :ok ->
        :ok

      {:error, reason} ->
        detail = "failed to roll back gui_settings overlay: #{inspect(reason)}"
        Minga.Log.warning(:config, "Rollback error: #{detail}")
        {:error, detail}
    end
  end

  @spec rollback_gateway(gateway_commit() | nil, String.t() | nil, keyword()) ::
          :ok | {:error, String.t()}
  defp rollback_gateway(%{gateway: gateway}, connection_id, cred_opts)
       when is_binary(connection_id) do
    case Credentials.rollback_new_gateway(gateway, connection_id, cred_opts) do
      :ok ->
        :ok

      {:error, reason} ->
        detail = "failed to roll back gateway credential #{gateway.name}: #{inspect(reason)}"
        Minga.Log.warning(:config, "Rollback error: #{detail}")
        {:error, detail}
    end
  end

  defp rollback_gateway(_gateway_commit, _connection_id, _cred_opts), do: :ok

  @spec collect_rollback_errors([:ok | {:error, String.t()}]) :: [String.t()]
  defp collect_rollback_errors(results) do
    Enum.flat_map(results, fn
      :ok -> []
      {:error, detail} -> [detail]
    end)
  end

  @spec append_rollback_errors(String.t(), [String.t()]) :: String.t()
  defp append_rollback_errors(message, []), do: message

  defp append_rollback_errors(message, errors) do
    "#{message} Rollback also failed: #{Enum.join(errors, "; ")}."
  end

  # ── Apply phase helpers ───────────────────────────────────────────────────

  @spec apply_after_save(
          String.t(),
          String.t(),
          %{
            added: [OnboardingExtensions.extension_id()],
            removed: [OnboardingExtensions.extension_id()],
            switched: [OnboardingExtensions.extension_id()]
          },
          GenServer.server() | nil,
          (-> Loader.reload_outcome()) | nil,
          (String.t() -> String.t() | nil) | nil,
          binary() | nil
        ) :: outcome()
  defp apply_after_save(
         config_path,
         proposed_source,
         ext_changes,
         loader_server,
         reload_fun,
         restart_reason_fun,
         expected_digest
       ) do
    case verify_for_apply(config_path, proposed_source, expected_digest) do
      {:ok, verified_source} ->
        reason = check_restart_reason(verified_source, loader_server, restart_reason_fun)

        if is_binary(reason) do
          {:ok,
           saved_for_next_launch_result(
             reason,
             ext_changes.added,
             ext_changes.removed,
             ext_changes.switched
           )}
        else
          execute_reload(
            loader_server,
            reload_fun,
            ext_changes.added,
            ext_changes.removed,
            ext_changes.switched,
            expected_digest
          )
        end

      {:error, message} ->
        {:error, retry_conflict_result(message), message}
    end
  end

  @spec verify_for_apply(String.t(), String.t(), binary() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  defp verify_for_apply(_config_path, proposed_source, nil), do: {:ok, proposed_source}

  defp verify_for_apply(config_path, _proposed_source, expected_digest),
    do: verify_saved_config(config_path, expected_digest)

  @spec check_restart_reason(
          String.t(),
          GenServer.server() | nil,
          (String.t() -> String.t() | nil) | nil
        ) :: String.t() | nil
  defp check_restart_reason(proposed_source, _loader_server, fun) when is_function(fun, 1),
    do: fun.(proposed_source)

  defp check_restart_reason(_proposed_source, nil, _fun), do: nil

  defp check_restart_reason(proposed_source, loader_server, _fun) do
    Loader.pending_restart_reason(loader_server, proposed_source)
  end

  @spec execute_reload(
          GenServer.server() | nil,
          (-> Loader.reload_outcome()) | nil,
          [OnboardingExtensions.extension_id()],
          [OnboardingExtensions.extension_id()],
          [OnboardingExtensions.extension_id()],
          binary() | nil
        ) :: outcome()
  defp execute_reload(
         nil,
         nil,
         _added_extensions,
         _removed_extensions,
         _switched_extensions,
         _expected_digest
       ) do
    {:ok,
     %FinishResult{
       phase: :completed,
       apply_outcome: :applied,
       status_text: "Setup saved",
       recovery_text: "",
       restart_summary: "",
       can_retry?: false,
       can_open_home?: true,
       can_continue_to_home?: false
     }}
  end

  defp execute_reload(
         loader_server,
         reload_fun,
         added_extensions,
         removed_extensions,
         switched_extensions,
         expected_digest
       ) do
    outcome =
      cond do
        is_function(reload_fun, 0) -> reload_fun.()
        loader_server != nil -> safe_reload_outcome(loader_server, expected_digest)
        true -> {:evaluated, :ok, nil, nil}
      end

    classify_reload_outcome(outcome, added_extensions, removed_extensions, switched_extensions)
  end

  @spec safe_reload_outcome(GenServer.server(), binary() | nil) :: Loader.reload_outcome()
  defp safe_reload_outcome(loader_server, expected_digest) do
    Loader.reload_outcome(loader_server, :same, expected_digest)
  catch
    :exit, reason -> {:rejected, "Config loader unavailable: #{inspect(reason)}"}
  end

  @spec classify_reload_outcome(
          Loader.reload_outcome(),
          [OnboardingExtensions.extension_id()],
          [OnboardingExtensions.extension_id()],
          [OnboardingExtensions.extension_id()]
        ) :: outcome()
  defp classify_reload_outcome(
         {:evaluated, :ok, nil, _project_msg},
         _added_extensions,
         _removed_extensions,
         _switched_extensions
       ) do
    {:ok,
     %FinishResult{
       phase: :completed,
       apply_outcome: :applied,
       status_text: "Setup saved",
       recovery_text: "",
       restart_summary: "",
       can_retry?: false,
       can_open_home?: true,
       can_continue_to_home?: false
     }}
  end

  defp classify_reload_outcome(
         {:evaluated, {:error, err}, eval_failure, _project_msg},
         _added_extensions,
         _removed_extensions,
         _switched_extensions
       ) do
    recovery =
      if eval_failure != nil do
        "Your config.exs changes were saved, but reloading hit an evaluation error that may affect routes even though their files were preserved: #{err}"
      else
        "Your config.exs changes were saved, but only part of the reload applied: #{err}"
      end

    {:error,
     %FinishResult{
       phase: :failed,
       apply_outcome: :partially_applied,
       status_text: "Setup saved; apply partially failed",
       recovery_text: recovery,
       restart_summary: "",
       can_retry?: true,
       can_open_home?: false,
       can_continue_to_home?: true
     }, recovery}
  end

  defp classify_reload_outcome(
         {:rejected, message},
         added_extensions,
         removed_extensions,
         switched_extensions
       ) do
    if recognized_restart_message?(message) do
      {:ok,
       saved_for_next_launch_result(
         message,
         added_extensions,
         removed_extensions,
         switched_extensions
       )}
    else
      recovery =
        "Your config.exs changes were saved on disk, but live reload was rejected: #{message}"

      {:error,
       %FinishResult{
         phase: :failed,
         apply_outcome: :rejected,
         status_text: "Setup saved; reload rejected",
         recovery_text: recovery,
         restart_summary: "",
         can_retry?: true,
         can_open_home?: false,
         can_continue_to_home?: true
       }, recovery}
    end
  end

  @spec recognized_restart_message?(String.t()) :: boolean()
  defp recognized_restart_message?(message) when is_binary(message) do
    String.contains?(message, "Extension declarations changed; restart Minga") or
      String.contains?(message, "Extension restart required before config reload") or
      String.contains?(message, "User module restart required before config reload")
  end

  @spec saved_for_next_launch_result(
          String.t(),
          [OnboardingExtensions.extension_id()],
          [OnboardingExtensions.extension_id()],
          [OnboardingExtensions.extension_id()]
        ) :: FinishResult.t()
  defp saved_for_next_launch_result(
         reason,
         added_extensions,
         removed_extensions,
         switched_extensions
       ) do
    restart_summary =
      case {added_extensions, removed_extensions, switched_extensions} do
        {[], [], []} ->
          reason

        {added, removed, switched} ->
          OnboardingExtensions.restart_summary(added, removed, switched)
      end

    %FinishResult{
      phase: :completed,
      apply_outcome: :saved_for_next_launch,
      status_text: "Saved for next launch",
      recovery_text:
        "Your config.exs changes were saved. Restart Minga (SPC q r) to apply pending changes.",
      restart_summary: restart_summary,
      can_retry?: false,
      can_open_home?: true,
      can_continue_to_home?: false
    }
  end

  @spec save_failed_result(String.t(), [String.t()]) :: FinishResult.t()
  defp save_failed_result(message, []) do
    conflict? = Onboarding.rollback_conflict_error?(message)

    %FinishResult{
      phase: :failed,
      apply_outcome: :pending,
      status_text:
        if(conflict?,
          do: "Save failed; rollback needs review",
          else: "Could not save configuration"
        ),
      recovery_text:
        if(conflict?,
          do: message,
          else:
            "#{message} Your previous config.exs and gui_settings.exs were preserved. Retry or cancel."
        ),
      restart_summary: "",
      can_retry?: not conflict?,
      can_open_home?: false,
      can_continue_to_home?: false
    }
  end

  defp save_failed_result(message, _rb_errors) do
    %FinishResult{
      phase: :failed,
      apply_outcome: :pending,
      status_text: "Save failed; rollback needs review",
      recovery_text:
        "#{message} Review the files reported above on disk before trying setup again.",
      restart_summary: "",
      can_retry?: false,
      can_open_home?: false,
      can_continue_to_home?: false
    }
  end
end
