defmodule MingaEditor.MCP.Operations do
  @moduledoc """
  Live external MCP operation discovery, offer minting/revalidation, execution, and verified receipts.

  Discovery and execution read live state from Minga's Elixir owners (`Minga.Command.Registry`,
  `MingaEditor.Commands`, `MingaEditor.MCP.Commands`, `MingaEditor.MCP.Control`,
  `MingaEditor.Control.Inspect`, `MingaEditor.Control.Navigate`, and `MingaEditor.FocusOwner`)
  without maintaining a second command registry or exposing private content.
  """

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Help.Lookup
  alias MingaEditor.Agent.MCPSessions
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.CommandFindingsWorkflow
  alias MingaEditor.Commands, as: EditorCommands
  alias MingaEditor.Control
  alias MingaEditor.Control.Command, as: ControlCommand
  alias MingaEditor.Control.Navigate, as: ControlNavigate
  alias MingaEditor.Control.Screen
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Input.Router
  alias MingaEditor.MCP.Commands, as: MCPCommands
  alias MingaEditor.MCP.Control, as: MCPControl
  alias MingaEditor.MCP.Tools
  alias MingaEditor.NativeIPC.NativePresentationObservation
  alias MingaEditor.PresentationTarget
  alias MingaEditor.Quickfix
  alias MingaEditor.Renderer
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Picker
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.Session, as: SessionState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @default_limit 20
  @max_limit 25
  @max_tabs 8
  @max_panes 8
  @max_sessions 16
  @max_label_bytes 256
  @offer_version 1

  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"
  @draft_07 "http://json-schema.org/draft-07/schema"
  @schema_meta_opts [resolver: [], atoms: false]
  @schema_build_opts [resolver: [], atoms: false, formats: true]
  @meta_2020_12 JSV.build!(%{"$ref" => @draft_2020_12}, @schema_meta_opts)
  @meta_07 JSV.build!(%{"$ref" => @draft_07}, @schema_meta_opts)

  @purposes ~w(navigation inspection extension config agent session ui)
  @availabilities ~w(all available unavailable)
  @per_session_ops ~w(send_prompt cancel_turn clear_session close_session)

  @human_waiting_modals MapSet.new([
                          :conflict,
                          :new_project,
                          :onboarding,
                          :quit_prompt,
                          :mode_prompt
                        ])

  @human_waiting_modes MapSet.new([
                         :delete_confirm,
                         :substitute_confirm,
                         :extension_confirm,
                         :tool_confirm
                       ])

  @type availability_status ::
          :available
          | :unavailable_here
          | :permission_required
          | :waiting_for_person
          | :unsupported

  @type discover_args :: %{
          query: String.t() | nil,
          purpose: String.t() | nil,
          target: String.t() | nil,
          availability: :all | :available | :unavailable,
          require_presented: boolean(),
          limit: pos_integer(),
          cursor: String.t() | nil
        }

  @type invoke_args :: %{
          operation: String.t(),
          offer: String.t(),
          arguments: map(),
          wait_for: :applied | :presented,
          require_presented: boolean(),
          timeout_ms: pos_integer()
        }

  @type discover_deps :: %{
          optional(:messages_available?) => boolean(),
          optional(:observe_focus) => (EditorState.t() -> EditorState.t())
        }

  @type invoke_reply ::
          {:ok, map()}
          | {:wait_presented, reference(), map()}
          | {:wait_operation, reference(), map()}
          | {:dispatch_off_mailbox, String.t(), map(), map()}
          | {:dispatch_session_tool, String.t(), map(), map()}

  @typep offer_payload :: %{
           v: pos_integer(),
           i: String.t(),
           op: String.t(),
           reg: String.t() | nil,
           tk: String.t(),
           tid: String.t() | nil,
           tt: String.t() | nil,
           tab: pos_integer() | nil,
           pane: pos_integer() | nil,
           doc: String.t() | nil,
           gen: pos_integer() | nil,
           ws: String.t() | nil,
           conv: String.t() | nil
         }

  @typep availability_verdict :: %{
           status: availability_status(),
           reason_code: String.t() | nil,
           reason: String.t() | nil,
           grant_hint: String.t() | nil
         }

  @typep invoke_ctx :: %{
           caller_pid: pid(),
           scope_id: String.t(),
           snap: snapshot(),
           offer: offer_payload(),
           args: invoke_args(),
           deps: discover_deps()
         }

  @typep snapshot :: %{
           scope_id: String.t(),
           mode: SessionState.mcp_mode(),
           workspace_root: String.t() | nil,
           project_root: String.t() | nil,
           workspace_token: String.t(),
           focus_owner: Minga.RenderModel.UI.FocusOwner.t(),
           exclusive_modal: FocusOwner.exclusive_modal(),
           waiting_for_person: {boolean(), String.t() | nil},
           active_tab_id: Tab.id() | nil,
           active_pane_id: Window.id(),
           active_conversation_id: String.t() | nil,
           focused_pane: map() | nil,
           focused_pane_token: String.t() | nil,
           focused_document_id: String.t() | nil,
           surfaces: [map()],
           targets: [map()],
           messages_available?: boolean(),
           supports_presented?: boolean(),
           commands_enabled?: boolean(),
           active_grants: [String.t()],
           authored_details: [CommandRegistry.external_detail()],
           discovery_revision: String.t(),
           presentation: map()
         }

  @doc "Returns the supported purpose filter values for `discover_operations`."
  @spec purposes() :: [String.t()]
  def purposes, do: @purposes

  @doc "Returns the supported availability filter values for `discover_operations`."
  @spec availabilities() :: [String.t()]
  def availabilities, do: @availabilities

  @doc "Returns the default and maximum page sizes for `discover_operations`."
  @spec page_limits() :: {pos_integer(), pos_integer()}
  def page_limits, do: {@default_limit, @max_limit}

  # ── Discovery ────────────────────────────────────────────────────────────────

  @doc """
  Discovers live instance context, visible surfaces, targets, and per-target operation eligibility inside the serialized `MingaEditor` process.
  """
  @spec discover(EditorState.t(), String.t(), discover_args(), discover_deps()) ::
          {:ok, map()} | {:error, :stale_cursor | :invalid_arguments}
  def discover(%EditorState{} = state, scope_id, args, deps \\ %{})
      when is_binary(scope_id) and is_map(args) do
    snap = build_snapshot(state, scope_id, deps)
    all_ops = build_operations(state, snap, args)
    filtered = filter_operations(all_ops, args)
    page_revision = page_eligibility_revision(scope_id, snap.discovery_revision, filtered)
    filter_fp = filter_fingerprint(args)

    with {:ok, offset} <- decode_cursor(args.cursor, page_revision, filter_fp) do
      total = length(filtered)

      page_ops =
        filtered
        |> Enum.slice(offset, args.limit)
        |> Enum.map(fn {op, offer_fields} ->
          Map.put(op, "offer", encode_offer(state, snap.scope_id, offer_fields))
        end)

      next_offset = offset + length(page_ops)
      truncated? = next_offset < total

      next_cursor =
        if truncated?,
          do: encode_cursor(page_revision, filter_fp, next_offset),
          else: nil

      {waiting?, waiting_reason} = snap.waiting_for_person

      {:ok,
       %{
         "instance" => %{
           "core_instance_id" => scope_id,
           "mode" => Atom.to_string(snap.mode),
           "platform" => Atom.to_string(state.frontend.capabilities.platform),
           "workspace_root" => snap.workspace_root,
           "editing_model" => Atom.to_string(state.interaction.editing_model),
           "editor_mode" => Atom.to_string(state.workspace.editing.mode),
           "capabilities" => Capabilities.to_map(state.frontend.capabilities)
         },
         "workspace" => %{
           "root" => snap.workspace_root,
           "project_root" => snap.project_root,
           "active_tab_id" => snap.active_tab_id,
           "active_pane_id" => snap.active_pane_id
         },
         "focus" => %{
           "surface" => Atom.to_string(snap.focus_owner.surface),
           "keymap_scope" => Atom.to_string(state.workspace.keymap_scope),
           "exclusive_modal" => Atom.to_string(snap.exclusive_modal),
           "waiting_for_person" => waiting?,
           "waiting_reason" => waiting_reason,
           "pane_id" => snap.active_pane_id,
           "pane_token" => snap.focused_pane_token,
           "document_id" => snap.focused_document_id
         },
         "surfaces" => snap.surfaces,
         "focused_pane" => snap.focused_pane,
         "targets" => snap.targets,
         "authorization" => %{
           "mode" => Atom.to_string(snap.mode),
           "commands_enabled" => snap.commands_enabled?,
           "granted_operations" => snap.active_grants
         },
         "discovery_revision" => page_revision,
         "presentation" => snap.presentation,
         "operations" => page_ops,
         "page" => %{
           "total" => total,
           "returned" => length(page_ops),
           "offset" => offset,
           "truncated" => truncated?,
           "next_cursor" => next_cursor
         }
       }}
    end
  end

  # ── Execution & Verification ─────────────────────────────────────────────────

  @doc """
  Revalidates the discovered offer, target, operation identity/registration, live eligibility, and grant before invoking one named operation inside `MingaEditor`.
  """
  @spec invoke(EditorState.t(), pid(), String.t(), invoke_args(), discover_deps()) ::
          {invoke_reply(), EditorState.t()}
  def invoke(%EditorState{} = state, caller_pid, scope_id, args, deps \\ %{})
      when is_pid(caller_pid) and is_binary(scope_id) and is_map(args) do
    snap = build_snapshot(state, scope_id, deps)

    case decode_and_verify_offer(state, scope_id, args.offer) do
      {:ok, offer} ->
        invoke_verified_offer(state, caller_pid, scope_id, snap, offer, args, deps)

      {:stale, reason_code, reason} ->
        {stale_receipt(state, scope_id, args.operation, reason_code, reason), state}
    end
  end

  @doc "Builds a completed receipt for an off-mailbox Layer-1 operation after its execution finishes."
  @spec finish_off_mailbox(map(), {:ok, map()} | {:error, atom()}) :: {:ok, map()}
  def finish_off_mailbox(meta, {:ok, result}) do
    operation = meta.operation
    audit(:info, operation, "applied", meta.target_summary, nil)

    {:ok,
     %{
       "status" => "applied",
       "ok" => true,
       "applied" => true,
       "presented" => false,
       "operation" => operation,
       "core_instance_id" => meta.core_instance_id,
       "affected" => meta.affected,
       "state" => result,
       "read_back" => meta.read_back,
       "presentation" => meta.presentation
     }}
  end

  def finish_off_mailbox(meta, {:error, code}) do
    code_str = Tools.error_code(code)
    message = Tools.error_message(code)

    status =
      if code in [
           :workspace_required,
           :path_outside_workspace,
           :sensitive_path_denied,
           :buffer_denied,
           :invalid_arguments,
           :capability_disabled
         ],
         do: "refused",
         else: "failed"

    audit(:warning, meta.operation, status, meta.target_summary, code_str)

    {:ok,
     %{
       "status" => status,
       "ok" => false,
       "applied" => false,
       "presented" => false,
       "operation" => meta.operation,
       "core_instance_id" => meta.core_instance_id,
       "reason_code" => code_str,
       "reason" => message,
       "presentation" => meta.presentation
     }}
  end

  @doc "Builds a completed receipt for a session operation after its async workflow finishes."
  @spec finish_session_tool(map(), {:ok, map()} | {:error, atom()}) :: {:ok, map()}
  def finish_session_tool(meta, {:ok, result}) do
    affected =
      meta.affected
      |> maybe_put_map("session_id", Map.get(result, "session_id"))
      |> maybe_put_map("turn_handle", Map.get(result, "turn_handle"))

    read_back = session_tool_read_back(meta, result)

    case classify_session_ok_result(meta.operation, result) do
      :applied ->
        audit(:info, meta.operation, "applied", meta.target_summary, nil)

        {:ok,
         %{
           "status" => "applied",
           "ok" => true,
           "applied" => true,
           "presented" => false,
           "operation" => meta.operation,
           "core_instance_id" => meta.core_instance_id,
           "affected" => affected,
           "state" => result,
           "read_back" => read_back,
           "presentation" => meta.presentation
         }}

      {:timeout, code, reason} ->
        audit(:warning, meta.operation, "timeout", meta.target_summary, code)

        {:ok,
         %{
           "status" => "timeout",
           "ok" => false,
           "applied" => false,
           "queued" => true,
           "presented" => false,
           "operation" => meta.operation,
           "core_instance_id" => meta.core_instance_id,
           "affected" => affected,
           "state" => result,
           "reason_code" => code,
           "reason" => reason,
           "read_back" => read_back,
           "presentation" => meta.presentation
         }}

      {:stale, code, reason} ->
        audit(:warning, meta.operation, "stale", meta.target_summary, code)

        {:ok,
         %{
           "status" => "stale",
           "ok" => false,
           "applied" => false,
           "presented" => false,
           "operation" => meta.operation,
           "core_instance_id" => meta.core_instance_id,
           "affected" => affected,
           "state" => result,
           "reason_code" => code,
           "reason" => reason,
           "rediscover" => true,
           "read_back" => read_back,
           "presentation" => meta.presentation
         }}

      {:failed, code, reason} ->
        audit(:warning, meta.operation, "failed", meta.target_summary, code)

        {:ok,
         %{
           "status" => "failed",
           "ok" => false,
           "applied" => false,
           "presented" => false,
           "operation" => meta.operation,
           "core_instance_id" => meta.core_instance_id,
           "affected" => affected,
           "state" => result,
           "reason_code" => code,
           "reason" => reason,
           "read_back" => read_back,
           "presentation" => meta.presentation
         }}
    end
  end

  def finish_session_tool(meta, {:error, code}) do
    code_str = Tools.error_code(code)
    message = Tools.error_message(code)

    status =
      cond do
        code in [:unknown_or_expired, :not_found] ->
          "stale"

        code in [
          :capability_disabled,
          :not_mcp_session,
          :session_busy,
          :submission_conflict,
          :invalid_arguments,
          :session_capacity,
          :waiter_capacity
        ] ->
          "refused"

        true ->
          "failed"
      end

    audit(:warning, meta.operation, status, meta.target_summary, code_str)

    {:ok,
     %{
       "status" => status,
       "ok" => false,
       "applied" => false,
       "presented" => false,
       "operation" => meta.operation,
       "core_instance_id" => meta.core_instance_id,
       "reason_code" => code_str,
       "reason" => message,
       "rediscover" => status == "stale",
       "presentation" => meta.presentation
     }}
  end

  @spec session_tool_read_back(map(), map()) :: map()
  defp session_tool_read_back(meta, result) do
    cond do
      is_binary(Map.get(result, "turn_handle")) ->
        %{"tool" => "read_turn", "arguments" => %{"turn_handle" => result["turn_handle"]}}

      is_binary(Map.get(result, "session_id")) ->
        %{"tool" => "list_sessions", "arguments" => %{"owner" => "mcp"}}

      true ->
        meta.read_back
    end
  end

  @spec classify_session_ok_result(String.t(), map()) ::
          :applied | {:timeout | :stale | :failed, String.t(), String.t()}
  defp classify_session_ok_result("session:send_prompt", %{"state" => "done"}), do: :applied

  defp classify_session_ok_result("session:send_prompt", %{"state" => "needs_you"}) do
    {:timeout, "waiting_for_person",
     "turn was admitted and is waiting for a person's decision; poll read_turn after the person responds"}
  end

  defp classify_session_ok_result("session:send_prompt", %{"state" => "failed"}) do
    {:failed, "turn_failed", "session turn failed before completing"}
  end

  defp classify_session_ok_result("session:send_prompt", %{"state" => "cancelled"}) do
    {:failed, "turn_cancelled", "session turn was cancelled before completing"}
  end

  defp classify_session_ok_result("session:send_prompt", _in_progress) do
    {:timeout, "turn_in_progress",
     "turn was admitted and is still running; admission is not completion; poll read_turn to verify the outcome"}
  end

  defp classify_session_ok_result("session:cancel_turn", %{"cancelled" => false}) do
    {:stale, "no_active_turn", "session had no active turn to cancel"}
  end

  defp classify_session_ok_result(_operation, _result), do: :applied

  @doc "Builds the final receipt when a presentation waiter receives its native observation."
  @spec finish_presented(map(), map()) :: {:ok, map()}
  def finish_presented(base_receipt, observation)
      when is_map(base_receipt) and is_map(observation) do
    presentation =
      base_receipt
      |> Map.get("presentation", %{})
      |> Map.merge(%{
        "status" => "presented",
        "observation" => observation,
        "last_receipt_frame_sequence" => Map.get(observation, "frame_sequence"),
        "last_receipt_revision" => Map.get(observation, "application_revision")
      })

    {:ok,
     Map.merge(base_receipt, %{
       "status" => "presented",
       "ok" => true,
       "applied" => true,
       "presented" => true,
       "presentation" => presentation
     })}
  end

  @doc "Builds an honest timeout receipt when presentation was not confirmed within `timeout_ms`."
  @spec finish_presentation_timeout(map()) :: {:ok, map()}
  def finish_presentation_timeout(base_receipt) when is_map(base_receipt) do
    presentation =
      base_receipt
      |> Map.get("presentation", %{})
      |> Map.put("status", "timeout")

    {:ok,
     Map.merge(base_receipt, %{
       "status" => "timeout",
       "ok" => false,
       "applied" => true,
       "presented" => false,
       "reason_code" => "presentation_timeout",
       "reason" =>
         "operation applied in Minga, but frontend presentation was not confirmed before timeout",
       "presentation" => presentation
     })}
  end

  @doc "Builds a pending-presentation base receipt once an asynchronous `CommandFindingsWorkflow` operation applies."
  @spec build_async_pending_presentation_receipt(map(), map()) :: map()
  def build_async_pending_presentation_receipt(meta, summary)
      when is_map(meta) and is_map(summary) do
    presentation =
      meta.presentation
      |> Map.put("status", "pending")
      |> maybe_put_map("expected_intent_revision", Map.get(summary, :intent_revision))
      |> maybe_put_map("latest_intent_revision", Map.get(summary, :latest_intent_revision))
      |> maybe_put_map("target_token", Map.get(summary, :target_token))
      |> maybe_put_map("window_id", Map.get(summary, :window_id))

    build_async_applied_receipt(meta, summary, presentation)
  end

  @doc "Builds a settled receipt from an asynchronous `CommandFindingsWorkflow` completion message."
  @spec finish_async_operation(map(), term()) :: {:ok, map()}
  def finish_async_operation(meta, {:applied, summary}) when is_map(summary) do
    presentation =
      meta.presentation
      |> maybe_put_map("expected_intent_revision", Map.get(summary, :intent_revision))

    {:ok, build_async_applied_receipt(meta, summary, presentation)}
  end

  def finish_async_operation(meta, {:stale, code, reason}) do
    code_str = Atom.to_string(code)
    audit(:warning, meta.operation, "stale", meta.target_summary, code_str)

    {:ok,
     %{
       "status" => "stale",
       "ok" => false,
       "applied" => false,
       "presented" => false,
       "operation" => meta.operation,
       "core_instance_id" => meta.core_instance_id,
       "reason_code" => code_str,
       "reason" => bounded(reason),
       "rediscover" => true,
       "presentation" => meta.presentation
     }}
  end

  def finish_async_operation(meta, {:failed, code, reason}) do
    code_str = Atom.to_string(code)
    audit(:warning, meta.operation, "failed", meta.target_summary, code_str)

    {:ok,
     %{
       "status" => "failed",
       "ok" => false,
       "applied" => false,
       "presented" => false,
       "operation" => meta.operation,
       "core_instance_id" => meta.core_instance_id,
       "reason_code" => code_str,
       "reason" => bounded(reason),
       "presentation" => meta.presentation
     }}
  end

  @spec build_async_applied_receipt(map(), map(), map()) :: map()
  defp build_async_applied_receipt(meta, summary, presentation) do
    affected =
      meta.affected
      |> maybe_put_map("quickfix_id", Map.get(summary, :quickfix_id))
      |> maybe_put_map("finding_count", Map.get(summary, :finding_count))
      |> maybe_put_map("focus_surface", Map.get(summary, :focus_surface))

    audit(:info, meta.operation, "applied", meta.target_summary, nil)

    %{
      "status" => "applied",
      "ok" => true,
      "applied" => true,
      "presented" => false,
      "operation" => meta.operation,
      "core_instance_id" => meta.core_instance_id,
      "affected" => affected,
      "state" => %{
        "findings_published" => Map.get(summary, :findings_published, false),
        "finding_count" => Map.get(summary, :finding_count, 0),
        "quickfix_id" => Map.get(summary, :quickfix_id),
        "focus_surface" => Map.get(summary, :focus_surface)
      },
      "read_back" => meta.read_back,
      "presentation" => presentation
    }
  end

  @doc "Builds an honest timeout receipt when an asynchronous operation did not settle before `timeout_ms`."
  @spec finish_async_timeout(map()) :: {:ok, map()}
  def finish_async_timeout(meta) when is_map(meta) do
    audit(:warning, meta.operation, "timeout", meta.target_summary, "operation_timeout")

    {:ok,
     %{
       "status" => "timeout",
       "ok" => false,
       "applied" => false,
       "queued" => true,
       "presented" => false,
       "operation" => meta.operation,
       "core_instance_id" => meta.core_instance_id,
       "reason_code" => "operation_timeout",
       "reason" => "operation was queued but did not complete before timeout",
       "read_back" => meta.read_back,
       "presentation" => meta.presentation
     }}
  end

  # ── Offer Invocation Pipeline ────────────────────────────────────────────────

  @spec invoke_verified_offer(
          EditorState.t(),
          pid(),
          String.t(),
          snapshot(),
          offer_payload(),
          invoke_args(),
          discover_deps()
        ) :: {invoke_reply(), EditorState.t()}
  defp invoke_verified_offer(
         state,
         _caller_pid,
         scope_id,
         _snap,
         %{op: op},
         %{operation: req_op},
         _deps
       )
       when op != req_op do
    {refused_receipt(
       state,
       scope_id,
       req_op,
       "operation_mismatch",
       "offer belongs to a different operation",
       nil
     ), state}
  end

  defp invoke_verified_offer(state, caller_pid, scope_id, snap, offer, args, deps) do
    ctx = %{
      caller_pid: caller_pid,
      scope_id: scope_id,
      snap: snap,
      offer: offer,
      args: args,
      deps: deps
    }

    case resolve_operation(state, snap, offer, args.require_presented) do
      {:ok, resolved} ->
        revalidate_and_execute(state, ctx, resolved)

      {:stale, code, reason} ->
        {stale_receipt(state, scope_id, args.operation, code, reason), state}
    end
  end

  @spec revalidate_and_execute(EditorState.t(), invoke_ctx(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp revalidate_and_execute(state, ctx, resolved) do
    with :ok <- revalidate_target(state, ctx.snap, ctx.offer, resolved),
         :ok <- revalidate_availability(resolved.verdict),
         :ok <- check_presented_requirement(state, ctx.args, resolved.supports_wait_for_presented),
         {:ok, validated_args} <- validate_typed_inputs(resolved.inputs, ctx.args.arguments),
         :ok <- verify_offer_argument_match(ctx.offer, validated_args) do
      execute_resolved(state, ctx, resolved, validated_args)
    else
      {:stale, code, reason} ->
        {stale_receipt(state, ctx.scope_id, ctx.args.operation, code, reason), state}

      {:refused, code, reason, grant_hint} ->
        {refused_receipt(state, ctx.scope_id, ctx.args.operation, code, reason, grant_hint),
         state}
    end
  end

  @spec verify_offer_argument_match(offer_payload(), map()) ::
          :ok | {:refused, String.t(), String.t(), nil}
  defp verify_offer_argument_match(%{tk: "tab", tab: tab_id, tt: token}, args)
       when is_integer(tab_id) do
    if matching_optional?(args, "tab_id", tab_id) and
         matching_optional?(args, "target_token", token) do
      :ok
    else
      {:refused, "target_mismatch", "arguments do not match the discovered tab target", nil}
    end
  end

  defp verify_offer_argument_match(%{tk: "pane", tab: tab_id, pane: pane_id, tt: token}, args)
       when is_integer(tab_id) and is_integer(pane_id) do
    if matching_optional?(args, "tab_id", tab_id) and
         matching_optional?(args, "pane_id", pane_id) and
         matching_optional?(args, "target_token", token) do
      :ok
    else
      {:refused, "target_mismatch", "arguments do not match the discovered pane target", nil}
    end
  end

  defp verify_offer_argument_match(%{tk: "session", tid: "session:" <> session_id}, args) do
    if matching_optional?(args, "session_id", session_id) do
      :ok
    else
      {:refused, "target_mismatch", "arguments do not match the discovered session target", nil}
    end
  end

  defp verify_offer_argument_match(_offer, _args), do: :ok

  @spec matching_optional?(map(), String.t(), term()) :: boolean()
  defp matching_optional?(args, key, expected) do
    case Map.fetch(args, key) do
      {:ok, value} -> value == expected
      :error -> true
    end
  end

  @spec revalidate_availability(availability_verdict()) ::
          :ok | {:refused, String.t(), String.t(), String.t() | nil}
  defp revalidate_availability(%{status: :available}), do: :ok

  defp revalidate_availability(%{
         status: _other,
         reason_code: code,
         reason: reason,
         grant_hint: hint
       }) do
    {:refused, code || "not_available", reason || "operation is not available", hint}
  end

  @spec check_presented_requirement(EditorState.t(), invoke_args(), boolean()) ::
          :ok | {:refused, String.t(), String.t(), nil}
  defp check_presented_requirement(state, %{require_presented: true}, supports_op?) do
    cond do
      not supports_op? ->
        {:refused, "unsupported_capability", "operation does not support presented confirmation",
         nil}

      not Capabilities.supports_presented_wait?(state.frontend.capabilities) ->
        {:refused, "unsupported_capability", "frontend does not support presented confirmation",
         nil}

      true ->
        :ok
    end
  end

  defp check_presented_requirement(_state, _args, _supports_op?), do: :ok

  # ── Operation Resolution for Invocation ──────────────────────────────────────

  @spec resolve_operation(EditorState.t(), snapshot(), offer_payload(), boolean()) ::
          {:ok, map()}
          | {:stale, String.t(), String.t()}
  defp resolve_operation(state, snap, %{op: "builtin:" <> name} = offer, require_presented?) do
    case find_builtin_spec(name) do
      {:ok, spec} ->
        target_map = %{"target_id" => offer.tid, "target_token" => offer.tt}
        verdict = evaluate_builtin(state, snap, spec, target_map, require_presented?)

        {:ok,
         %{
           kind: :builtin,
           id: spec.id,
           name: name,
           spec: spec,
           inputs: spec.inputs,
           verdict: verdict,
           supports_wait_for_presented: spec.supports_wait_for_presented
         }}

      :error ->
        {:stale, "operation_removed", "built-in operation is no longer available"}
    end
  end

  defp resolve_operation(state, snap, %{op: "command:" <> name = id}, require_presented?) do
    if name in MCPCommands.verified_names() do
      verdict = evaluate_mcp_command(state, snap, name, require_presented?)

      {:ok,
       %{
         kind: :mcp_command,
         id: id,
         name: name,
         inputs: MCPCommands.input_schema(name),
         verdict: verdict,
         supports_wait_for_presented: true
       }}
    else
      {:stale, "operation_removed", "command is no longer registered"}
    end
  end

  defp resolve_operation(state, snap, %{op: "session:" <> name = id} = offer, require_presented?) do
    case find_session_spec(name) do
      {:ok, spec} ->
        session_id = extract_session_target_id(offer.tid)
        verdict = evaluate_session_op(state, snap, spec, session_id, require_presented?)

        {:ok,
         %{
           kind: :session,
           id: id,
           name: name,
           spec: spec,
           inputs: spec.inputs,
           verdict: verdict,
           supports_wait_for_presented: false
         }}

      :error ->
        {:stale, "operation_removed", "session operation is no longer available"}
    end
  end

  defp resolve_operation(state, snap, %{op: id, reg: offered_reg}, require_presented?) do
    case MCPControl.parse_authored_operation_id(id) do
      {:ok, source, cmd_name} ->
        resolve_authored_operation(
          state,
          snap,
          id,
          source,
          cmd_name,
          offered_reg,
          require_presented?
        )

      {:error, :unknown_operation} ->
        {:stale, "operation_removed", "authored operation is no longer registered"}
    end
  end

  @spec resolve_authored_operation(
          EditorState.t(),
          snapshot(),
          String.t(),
          CommandRegistry.contribution_source(),
          atom(),
          String.t() | nil,
          boolean()
        ) ::
          {:ok, map()}
          | {:stale, String.t(), String.t()}
  defp resolve_authored_operation(
         state,
         snap,
         id,
         source,
         cmd_name,
         offered_reg,
         require_presented?
       ) do
    case CommandRegistry.lookup_external(
           state.interaction.command_registry,
           snap.project_root,
           source,
           cmd_name
         ) do
      {:ok, detail, command} ->
        live_reg_token = registration_token(snap.scope_id, source, cmd_name, detail.registration)

        if live_reg_token == offered_reg do
          verdict = evaluate_authored(state, snap, detail, require_presented?)

          {:ok,
           %{
             kind: :authored,
             id: id,
             detail: detail,
             command: command,
             inputs: authored_input_schema(detail.input_schema),
             verdict: verdict,
             supports_wait_for_presented: true
           }}
        else
          {:stale, "registration_replaced",
           "operation registration was replaced; rediscover and reauthorize before invoking"}
        end

      :error ->
        {:stale, "operation_removed",
         "operation was removed or is no longer visible in this workspace"}
    end
  end

  # ── Target Freshness Revalidation ────────────────────────────────────────────

  @spec revalidate_target(EditorState.t(), snapshot(), offer_payload(), map()) ::
          :ok | {:stale, String.t(), String.t()}
  defp revalidate_target(_state, snap, %{ws: ws}, _resolved)
       when is_binary(ws) and ws != snap.workspace_token do
    {:stale, "target_changed", "workspace target changed since discovery"}
  end

  defp revalidate_target(state, snap, %{tk: "tab", tab: tab_id, tt: token}, _resolved)
       when is_integer(tab_id) and is_binary(token) do
    case find_tab(Control.tab_bar(state), tab_id) do
      {:ok, _tab} ->
        if encode_token(Control.tab_token(snap.scope_id, tab_id)) == token,
          do: :ok,
          else: {:stale, "target_changed", "tab target changed since discovery"}

      :error ->
        {:stale, "target_removed", "target tab no longer exists"}
    end
  end

  defp revalidate_target(_state, _snap, %{tk: "tab"}, _resolved) do
    {:stale, "target_changed", "tab target was not present at discovery; rediscover first"}
  end

  defp revalidate_target(
         state,
         snap,
         %{tk: "pane", tab: tab_id, pane: pane_id, tt: token, doc: doc_id},
         resolved
       )
       when is_integer(tab_id) and is_integer(pane_id) and is_binary(token) do
    with {:ok, window} <- find_pane(state, tab_id, pane_id),
         :ok <- verify_pane_fresh(snap, tab_id, window, token),
         :ok <- verify_document_fresh(snap, window, doc_id) do
      verify_active_focus_when_required(snap, tab_id, pane_id, resolved)
    end
  end

  defp revalidate_target(
         state,
         snap,
         %{tk: "document", tab: tab_id, pane: pane_id, tt: token, doc: doc_id},
         resolved
       )
       when is_integer(tab_id) and is_integer(pane_id) and is_binary(token) and is_binary(doc_id) do
    with {:ok, window} <- find_pane(state, tab_id, pane_id),
         :ok <- verify_pane_fresh(snap, tab_id, window, token),
         :ok <- verify_document_fresh(snap, window, doc_id) do
      verify_active_focus_when_required(snap, tab_id, pane_id, resolved)
    end
  end

  defp revalidate_target(_state, _snap, %{tk: tk}, _resolved) when tk in ["pane", "document"] do
    {:stale, "target_changed", "target was not present at discovery; rediscover first"}
  end

  defp revalidate_target(state, snap, %{tk: "picker", gen: gen, tt: token}, _resolved)
       when is_integer(gen) and is_binary(token) do
    case Control.current_picker(state) do
      {:ok, %Picker{activation_offer: offer}} ->
        live_token =
          encode_token(
            Control.picker_token(snap.scope_id, offer.generation, Control.picker_surface(state))
          )

        if offer.generation == gen and live_token == token,
          do: :ok,
          else: {:stale, "target_changed", "picker changed since discovery"}

      {:error, :picker_not_open} ->
        {:stale, "target_removed", "target picker is no longer open"}
    end
  end

  defp revalidate_target(_state, _snap, %{tk: "picker"}, _resolved) do
    {:stale, "target_changed", "picker was not open at discovery; rediscover first"}
  end

  defp revalidate_target(
         state,
         _snap,
         %{tk: "sidebar", tid: "sidebar:" <> sidebar_name},
         _resolved
       ) do
    case Sidebar.active_in_editor(state) do
      %{visible?: true, focused?: true, id: id} ->
        if id == sidebar_name,
          do: :ok,
          else: {:stale, "target_changed", "focused sidebar changed since discovery"}

      _other ->
        {:stale, "target_removed", "target sidebar is no longer open or focused"}
    end
  end

  defp revalidate_target(_state, _snap, %{tk: "sidebar"}, _resolved) do
    {:stale, "target_changed", "sidebar target was not bound at discovery; rediscover first"}
  end

  defp revalidate_target(_state, snap, %{tk: tk} = offer, _resolved)
       when tk in ["agent", "queue"] do
    verify_conversation_and_pane_fresh(snap, offer)
  end

  defp revalidate_target(_state, snap, %{tk: "editor"} = offer, resolved) do
    revalidate_editor_target(snap, offer, resolved)
  end

  defp revalidate_target(_state, _snap, %{tk: "workspace", ws: ws}, _resolved)
       when is_binary(ws) do
    :ok
  end

  defp revalidate_target(state, _snap, %{tk: "session", tid: "session:" <> session_id}, _resolved) do
    if MCPSessions.owned?(state.agent_connection.mcp_sessions, session_id) do
      :ok
    else
      {:stale, "target_removed", "target MCP session no longer exists"}
    end
  end

  defp revalidate_target(_state, _snap, %{tk: "session", tid: "sessions"}, %{kind: :session}) do
    :ok
  end

  defp revalidate_target(_state, _snap, _offer, _resolved) do
    {:stale, "target_changed", "offer target is no longer valid; rediscover first"}
  end

  @spec revalidate_editor_target(snapshot(), offer_payload(), map()) ::
          :ok | {:stale, String.t(), String.t()}
  defp revalidate_editor_target(snap, %{tt: tt}, %{kind: :builtin}) do
    if tt == snap.workspace_token,
      do: :ok,
      else: {:stale, "target_changed", "workspace target changed since discovery"}
  end

  defp revalidate_editor_target(snap, offer, %{kind: :mcp_command}) do
    verify_conversation_and_pane_fresh(snap, offer)
  end

  defp revalidate_editor_target(snap, %{tt: tt}, %{kind: :authored}) do
    if is_nil(snap.focused_pane) and tt == snap.workspace_token,
      do: :ok,
      else: {:stale, "target_changed", "editor focus changed since discovery; rediscover first"}
  end

  defp revalidate_editor_target(_snap, _offer, _resolved) do
    {:stale, "target_changed", "editor target changed since discovery"}
  end

  @spec verify_conversation_and_pane_fresh(snapshot(), offer_payload()) ::
          :ok | {:stale, String.t(), String.t()}
  defp verify_conversation_and_pane_fresh(snap, offer) do
    cond do
      offer.conv != snap.active_conversation_id ->
        {:stale, "target_changed", "active conversation changed since discovery"}

      offer.pane != snap.active_pane_id or offer.tt != snap.focused_pane_token ->
        {:stale, "target_changed", "focused pane changed since discovery"}

      true ->
        :ok
    end
  end

  @spec verify_pane_fresh(snapshot(), Tab.id(), Window.t(), String.t()) ::
          :ok | {:stale, String.t(), String.t()}
  defp verify_pane_fresh(snap, tab_id, window, token) do
    if encode_token(Control.pane_token(snap.scope_id, tab_id, window)) == token do
      :ok
    else
      {:stale, "target_changed", "pane content changed since discovery"}
    end
  end

  @spec verify_document_fresh(snapshot(), Window.t(), String.t() | nil) ::
          :ok | {:stale, String.t(), String.t()}
  defp verify_document_fresh(_snap, _window, nil), do: :ok

  defp verify_document_fresh(snap, %Window{content: {:buffer, buf}}, doc_id) when is_pid(buf) do
    if encode_token(Control.buffer_id(snap.scope_id, buf)) == doc_id do
      :ok
    else
      {:stale, "target_changed", "document in target pane was replaced since discovery"}
    end
  end

  defp verify_document_fresh(_snap, _window, _doc_id),
    do: {:stale, "target_changed", "target pane no longer holds the discovered document"}

  @spec verify_active_focus_when_required(snapshot(), Tab.id(), Window.id(), map()) ::
          :ok | {:stale, String.t(), String.t()}
  defp verify_active_focus_when_required(_snap, _tab_id, _pane_id, %{
         kind: :builtin,
         name: "focus_pane"
       }),
       do: :ok

  defp verify_active_focus_when_required(snap, tab_id, pane_id, %{kind: :authored}) do
    effective_tab = snap.active_tab_id || 1

    if effective_tab == tab_id and snap.active_pane_id == pane_id do
      :ok
    else
      {:stale, "target_changed", "focused pane changed since discovery; refusing to redirect"}
    end
  end

  defp verify_active_focus_when_required(_snap, _tab_id, _pane_id, _resolved), do: :ok

  # ── Execution by Operation Kind ──────────────────────────────────────────────

  @spec execute_resolved(EditorState.t(), invoke_ctx(), map(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp execute_resolved(state, ctx, %{kind: :builtin, name: "open_location"}, validated) do
    execute_open_location(state, ctx, validated)
  end

  defp execute_resolved(state, ctx, %{kind: :builtin, name: "select_tab"}, validated) do
    execute_select_tab(state, ctx, validated)
  end

  defp execute_resolved(state, ctx, %{kind: :builtin, name: "focus_pane"}, validated) do
    execute_focus_pane(state, ctx, validated)
  end

  defp execute_resolved(state, ctx, %{kind: :builtin, name: "get_context"}, validated) do
    continuation = Map.get(validated, "continuation")
    choice_limit = Map.get(validated, "choice_limit", 25)

    case Tools.build_context(state, ctx.scope_id, continuation, choice_limit) do
      {:ok, context} ->
        audit(:info, "builtin:get_context", "applied", "editor", nil)

        {{:ok,
          %{
            "status" => "applied",
            "ok" => true,
            "applied" => true,
            "presented" => false,
            "operation" => "builtin:get_context",
            "core_instance_id" => ctx.scope_id,
            "affected" => %{"kind" => "editor", "core_instance_id" => ctx.scope_id},
            "state" => context,
            "read_back" => %{"tool" => "get_context", "arguments" => %{}},
            "presentation" => presentation_meta(state, ctx.scope_id, "not_requested", nil)
          }}, state}

      {:error, _reason} ->
        {stale_receipt(
           state,
           ctx.scope_id,
           "builtin:get_context",
           "stale_cursor",
           "inspection continuation is stale or invalid"
         ), state}
    end
  end

  defp execute_resolved(state, ctx, %{kind: :builtin, name: "read_screen"}, validated) do
    limit = Map.get(validated, "transcript_limit", 0)
    screen = Screen.read(state, transcript_limit: limit, bodies: MCPControl.active?(state))
    audit(:info, "builtin:read_screen", "applied", "editor", nil)

    {{:ok,
      %{
        "status" => "applied",
        "ok" => true,
        "applied" => true,
        "presented" => false,
        "operation" => "builtin:read_screen",
        "core_instance_id" => ctx.scope_id,
        "affected" => %{"kind" => "editor", "focus_surface" => screen["focus"]},
        "state" => screen,
        "read_back" => %{"tool" => "read_screen", "arguments" => %{}},
        "presentation" => presentation_meta(state, ctx.scope_id, "not_requested", nil)
      }}, state}
  end

  defp execute_resolved(state, ctx, %{kind: :builtin, name: name}, validated)
       when name in ["read_buffer", "list_diagnostics", "get_messages", "minga_help"] do
    meta = %{
      operation: "builtin:" <> name,
      core_instance_id: ctx.scope_id,
      target_summary: ctx.offer.tid || ctx.offer.tk,
      affected: %{"kind" => ctx.offer.tk, "target_id" => ctx.offer.tid},
      read_back: %{"tool" => name, "arguments" => validated},
      presentation: presentation_meta(state, ctx.scope_id, "not_requested", nil)
    }

    {{:dispatch_off_mailbox, name, validated, meta}, state}
  end

  defp execute_resolved(state, ctx, %{kind: :mcp_command, id: id, name: name}, validated) do
    execute_mcp_command(state, ctx, id, name, validated)
  end

  defp execute_resolved(state, ctx, %{kind: :authored} = resolved, validated) do
    execute_authored_command(state, ctx, resolved, validated)
  end

  defp execute_resolved(state, ctx, %{kind: :session, id: id, name: name}, validated) do
    meta = %{
      operation: id,
      core_instance_id: ctx.scope_id,
      target_summary: ctx.offer.tid || "session",
      affected: %{"kind" => "session"},
      read_back: %{"tool" => "list_sessions", "arguments" => %{"owner" => "mcp"}},
      presentation: presentation_meta(state, ctx.scope_id, "not_requested", nil)
    }

    {{:dispatch_session_tool, name, validated, meta}, state}
  end

  # ── Built-in Navigation Executors ────────────────────────────────────────────

  @spec execute_open_location(EditorState.t(), invoke_ctx(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp execute_open_location(state, ctx, validated) do
    raw_path = Map.fetch!(validated, "path")
    line = Map.fetch!(validated, "line")
    column = Map.get(validated, "column", 0)

    with {:ok, canonical_path, canonical_root} <-
           Tools.resolve_pinned_path(raw_path, ctx.snap.workspace_root),
         :ok <- Tools.reject_sensitive_filename(raw_path, canonical_path),
         :ok <- Tools.ensure_openable_target(canonical_path),
         {:ok, opened_state, buffer_pid, _status} <-
           BufferRegistry.open_or_activate_path(state, canonical_path, existing_target: :tab),
         {:ok, command} <-
           ControlNavigate.build_goto_command(
             opened_state,
             ctx.scope_id,
             buffer_pid,
             line,
             column
           ),
         {:ok, navigated_state, _apply_result} <-
           ControlNavigate.apply(opened_state, ctx.scope_id, command) do
      next_state = observe_focus(navigated_state, ctx.deps)
      {new_line, byte_col} = Buffer.cursor(buffer_pid)
      {version, sequence} = Buffer.sync_revision(buffer_pid)
      tab_id = Control.active_tab_id(Control.tab_bar(next_state))
      {pane_id, pane_token} = active_pane_identity(next_state, ctx.scope_id, tab_id)
      doc_id = encode_token(Control.buffer_id(ctx.scope_id, buffer_pid))

      affected = %{
        "kind" => "document",
        "path" => canonical_path,
        "relative_path" => Path.relative_to(canonical_path, canonical_root),
        "tab_id" => tab_id,
        "pane_id" => pane_id,
        "pane_token" => pane_token,
        "document_id" => doc_id,
        "buffer_version" => version,
        "buffer_sequence" => sequence,
        "line" => new_line + 1,
        "column" => column,
        "byte_column" => byte_col
      }

      audit(:info, "builtin:open_location", "applied", "document:#{doc_id}", nil)

      finish_stateful_operation(next_state, ctx, "builtin:open_location", %{
        affected: affected,
        state: %{
          "path" => canonical_path,
          "line" => new_line + 1,
          "column" => column,
          "byte_column" => byte_col,
          "buffer_version" => version,
          "focus_surface" => Atom.to_string(FocusOwner.derive(next_state).surface)
        },
        read_back: %{"tool" => "get_context", "arguments" => %{}}
      })
    else
      {:error, code}
      when code in [:workspace_required, :path_outside_workspace, :sensitive_path_denied] ->
        {refused_receipt(
           state,
           ctx.scope_id,
           "builtin:open_location",
           Tools.error_code(code),
           Tools.error_message(code),
           nil
         ), state}

      {:error, code} ->
        {failed_receipt(
           state,
           ctx.scope_id,
           "builtin:open_location",
           normalize_nav_error_code(code),
           normalize_nav_error_message(code)
         ), state}
    end
  catch
    :exit, _reason ->
      {failed_receipt(
         state,
         ctx.scope_id,
         "builtin:open_location",
         "buffer_unavailable",
         "buffer unavailable"
       ), state}
  end

  @spec execute_select_tab(EditorState.t(), invoke_ctx(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp execute_select_tab(state, ctx, validated) do
    tab_id = Map.get(validated, "tab_id", ctx.offer.tab)
    token_str = Map.get(validated, "target_token", ctx.offer.tt)

    with {:ok, parsed_token} <- parse_non_neg_int(token_str),
         true_tab when is_integer(true_tab) and true_tab > 0 <- tab_id,
         cmd = %ControlCommand{kind: :select_tab, tab_id: true_tab, target_token: parsed_token},
         {:ok, next_state, _result} <- ControlNavigate.apply(state, ctx.scope_id, cmd) do
      next_state = observe_focus(next_state, ctx.deps)
      new_tab_token = encode_token(Control.tab_token(ctx.scope_id, true_tab))
      pane_id = next_state.workspace.windows.active
      audit(:info, "builtin:select_tab", "applied", "tab:#{true_tab}", nil)

      finish_stateful_operation(next_state, ctx, "builtin:select_tab", %{
        affected: %{
          "kind" => "tab",
          "tab_id" => true_tab,
          "target_token" => new_tab_token,
          "active_pane_id" => pane_id
        },
        state: %{
          "active_tab_id" => true_tab,
          "active_pane_id" => pane_id,
          "focus_surface" => Atom.to_string(FocusOwner.derive(next_state).surface)
        },
        read_back: %{"tool" => "get_context", "arguments" => %{}}
      })
    else
      {:error, reason} when reason in [:tab_not_found, :target_replaced] ->
        {stale_receipt(
           state,
           ctx.scope_id,
           "builtin:select_tab",
           Atom.to_string(reason),
           "tab target is no longer current"
         ), state}

      _other ->
        {refused_receipt(
           state,
           ctx.scope_id,
           "builtin:select_tab",
           "invalid_arguments",
           "tab_id and target_token are required",
           nil
         ), state}
    end
  end

  @spec execute_focus_pane(EditorState.t(), invoke_ctx(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp execute_focus_pane(state, ctx, validated) do
    tab_id = Map.get(validated, "tab_id", ctx.offer.tab)
    pane_id = Map.get(validated, "pane_id", ctx.offer.pane)
    token_str = Map.get(validated, "target_token", ctx.offer.tt)

    with {:ok, parsed_token} <- parse_non_neg_int(token_str),
         t when is_integer(t) and t > 0 <- tab_id,
         p when is_integer(p) and p > 0 <- pane_id,
         cmd = %ControlCommand{
           kind: :focus_pane,
           tab_id: t,
           pane_id: p,
           target_token: parsed_token
         },
         {:ok, next_state, _result} <- ControlNavigate.apply(state, ctx.scope_id, cmd) do
      next_state = observe_focus(next_state, ctx.deps)
      {_active_pane, pane_token} = active_pane_identity(next_state, ctx.scope_id, t)
      audit(:info, "builtin:focus_pane", "applied", "pane:#{t}:#{p}", nil)

      finish_stateful_operation(next_state, ctx, "builtin:focus_pane", %{
        affected: %{
          "kind" => "pane",
          "tab_id" => t,
          "pane_id" => p,
          "target_token" => pane_token
        },
        state: %{
          "active_tab_id" => t,
          "active_pane_id" => p,
          "focus_surface" => Atom.to_string(FocusOwner.derive(next_state).surface)
        },
        read_back: %{"tool" => "get_context", "arguments" => %{}}
      })
    else
      {:error, reason} when reason in [:tab_not_found, :pane_not_found, :target_replaced] ->
        {stale_receipt(
           state,
           ctx.scope_id,
           "builtin:focus_pane",
           Atom.to_string(reason),
           "pane target is no longer current"
         ), state}

      _other ->
        {refused_receipt(
           state,
           ctx.scope_id,
           "builtin:focus_pane",
           "invalid_arguments",
           "tab_id, pane_id, and target_token are required",
           nil
         ), state}
    end
  end

  # ── Allowlisted MCP Command Executor ─────────────────────────────────────────

  @spec execute_mcp_command(EditorState.t(), invoke_ctx(), String.t(), String.t(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp execute_mcp_command(state, ctx, id, name, validated) do
    case MCPCommands.validate(name, validated) do
      {:ok, validated_cmd} ->
        snapshot_before = Router.capture_snapshot(state)

        case MCPCommands.run(state, validated_cmd) do
          {:ok, next} ->
            next =
              next
              |> Router.post_action_housekeeping(snapshot_before)
              |> observe_focus(ctx.deps)

            audit(:info, id, "applied", MCPCommands.describe(validated_cmd), nil)
            affected = describe_state_effect(state, next, ctx.scope_id, id, nil)

            finish_stateful_operation(next, ctx, id, %{
              affected: affected,
              state: safe_resulting_state(next),
              read_back: %{"tool" => "read_screen", "arguments" => %{}}
            })

          {:error, refusal_code} ->
            {refused_receipt(
               state,
               ctx.scope_id,
               id,
               Tools.error_code(refusal_code),
               Tools.error_message(refusal_code),
               nil
             ), state}
        end

      {:error, code} ->
        {refused_receipt(
           state,
           ctx.scope_id,
           id,
           Tools.error_code(code),
           Tools.error_message(code),
           nil
         ), state}
    end
  end

  # ── Authored Extension / Config Command Executor ─────────────────────────────

  @spec execute_authored_command(EditorState.t(), invoke_ctx(), map(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp execute_authored_command(
         state,
         ctx,
         %{id: id, detail: detail, command: command} = resolved,
         validated
       ) do
    snapshot_before = Router.capture_snapshot(state)
    reg_token = registration_token(ctx.scope_id, detail.source, detail.name, detail.registration)

    raw_result =
      try do
        {:ok, invoke_command_fun(command, state, validated)}
      rescue
        _exception -> {:raised, "operation raised an exception"}
      catch
        :exit, _reason -> {:raised, "operation exited unexpectedly"}
      end

    case raw_result do
      {:raised, reason} ->
        {failed_receipt(state, ctx.scope_id, id, "operation_failed", reason), state}

      {:ok, value} ->
        handle_authored_result(state, ctx, resolved, reg_token, snapshot_before, value)
    end
  end

  @spec handle_authored_result(EditorState.t(), invoke_ctx(), map(), String.t(), term(), term()) ::
          {invoke_reply(), EditorState.t()}
  defp handle_authored_result(
         _state,
         ctx,
         %{id: id, detail: detail},
         reg_token,
         _snapshot_before,
         {:config_input_command, next_state, callback}
       ) do
    wait_ref = make_ref()

    wait_presented? =
      ctx.args.wait_for == :presented and
        Capabilities.supports_presented_wait?(next_state.frontend.capabilities)

    started_state =
      CommandFindingsWorkflow.start(
        next_state,
        detail.name,
        detail.registration,
        callback,
        waiter: {wait_ref, ctx.caller_pid, wait_presented?}
      )

    pres_status =
      cond do
        wait_presented? -> "pending"
        ctx.args.wait_for == :presented -> "unsupported"
        true -> "not_requested"
      end

    meta = %{
      operation: id,
      core_instance_id: ctx.scope_id,
      target_summary: ctx.offer.tid || ctx.offer.tk,
      affected: %{
        "kind" => "authored_operation",
        "operation_id" => id,
        "registration_id" => reg_token,
        "pane_id" => started_state.workspace.windows.active
      },
      read_back: %{"tool" => "read_screen", "arguments" => %{}},
      presentation: presentation_meta(started_state, ctx.scope_id, pres_status, nil)
    }

    {{:wait_operation, wait_ref, meta}, started_state}
  end

  defp handle_authored_result(
         state,
         ctx,
         resolved,
         reg_token,
         snapshot_before,
         {:extension_callback, source, _mod, _fun, callback_result}
       ) do
    handle_extension_callback_result(
      state,
      ctx,
      resolved,
      reg_token,
      snapshot_before,
      {source, callback_result}
    )
  end

  defp handle_authored_result(
         state,
         ctx,
         %{id: id},
         reg_token,
         snapshot_before,
         %EditorState{} = next
       ) do
    commit_authored_success(state, next, ctx, %{
      snapshot_before: snapshot_before,
      id: id,
      reg_token: reg_token,
      extra_meta: %{}
    })
  end

  defp handle_authored_result(
         state,
         ctx,
         %{id: id},
         reg_token,
         snapshot_before,
         {:ok, %EditorState{} = next}
       ) do
    commit_authored_success(state, next, ctx, %{
      snapshot_before: snapshot_before,
      id: id,
      reg_token: reg_token,
      extra_meta: %{}
    })
  end

  defp handle_authored_result(
         state,
         ctx,
         %{id: id},
         reg_token,
         snapshot_before,
         {:ok, %EditorState{} = next, meta}
       )
       when is_map(meta) do
    commit_authored_success(state, next, ctx, %{
      snapshot_before: snapshot_before,
      id: id,
      reg_token: reg_token,
      extra_meta: sanitize_result_meta(meta)
    })
  end

  defp handle_authored_result(
         state,
         ctx,
         %{id: id},
         _reg_token,
         _snapshot_before,
         {:error, reason}
       ) do
    {failed_receipt(state, ctx.scope_id, id, "operation_failed", safe_authored_error(reason)),
     state}
  end

  defp handle_authored_result(state, ctx, %{id: id}, _reg_token, _snapshot_before, _unexpected) do
    {failed_receipt(
       state,
       ctx.scope_id,
       id,
       "invalid_operation_result",
       "operation returned an invalid result"
     ), state}
  end

  @spec handle_extension_callback_result(
          EditorState.t(),
          invoke_ctx(),
          map(),
          String.t(),
          term(),
          {term(), term()}
        ) :: {invoke_reply(), EditorState.t()}
  defp handle_extension_callback_result(
         state,
         ctx,
         %{id: id},
         _reg_token,
         _snapshot_before,
         {source, {:ok, {:schedule, next_state, proposal}}}
       ) do
    with {:ok, job} <- AsyncJob.cast(proposal),
         {:ok, submitted} <- AsyncJob.submit_result(next_state, source, job) do
      rendered = Renderer.render_or_async(submitted)
      audit(:warning, id, "timeout", ctx.offer.tid || ctx.offer.tk, "async_queued")

      {{:ok,
        %{
          "status" => "timeout",
          "ok" => false,
          "applied" => false,
          "queued" => true,
          "presented" => false,
          "operation" => id,
          "core_instance_id" => ctx.scope_id,
          "reason_code" => "async_queued",
          "reason" => "operation scheduled asynchronous work; queue admission is not completion",
          "read_back" => %{"tool" => "read_screen", "arguments" => %{}},
          "presentation" => presentation_meta(rendered, ctx.scope_id, "not_requested", nil)
        }}, rendered}
    else
      {:error, _reason, noticed_state} ->
        rendered = Renderer.render_or_async(noticed_state)

        {failed_receipt(
           rendered,
           ctx.scope_id,
           id,
           "operation_failed",
           "extension async job could not be scheduled"
         ), rendered}

      :error ->
        {failed_receipt(
           state,
           ctx.scope_id,
           id,
           "operation_failed",
           "extension scheduled an invalid job"
         ), state}
    end
  end

  defp handle_extension_callback_result(
         state,
         ctx,
         %{id: id},
         reg_token,
         snapshot_before,
         {_source, {:ok, %EditorState{} = next}}
       ) do
    commit_authored_success(state, next, ctx, %{
      snapshot_before: snapshot_before,
      id: id,
      reg_token: reg_token,
      extra_meta: %{}
    })
  end

  defp handle_extension_callback_result(
         state,
         ctx,
         %{id: id},
         reg_token,
         snapshot_before,
         {_source, {:ok, {:ok, %EditorState{} = next}}}
       ) do
    commit_authored_success(state, next, ctx, %{
      snapshot_before: snapshot_before,
      id: id,
      reg_token: reg_token,
      extra_meta: %{}
    })
  end

  defp handle_extension_callback_result(
         state,
         ctx,
         %{id: id},
         reg_token,
         snapshot_before,
         {_source, {:ok, {:ok, %EditorState{} = next, meta}}}
       )
       when is_map(meta) do
    commit_authored_success(state, next, ctx, %{
      snapshot_before: snapshot_before,
      id: id,
      reg_token: reg_token,
      extra_meta: sanitize_result_meta(meta)
    })
  end

  defp handle_extension_callback_result(
         state,
         ctx,
         %{id: id},
         _reg_token,
         _snapshot_before,
         {_source, {:ok, {:error, reason}}}
       ) do
    {failed_receipt(state, ctx.scope_id, id, "operation_failed", safe_authored_error(reason)),
     state}
  end

  defp handle_extension_callback_result(
         state,
         ctx,
         %{id: id},
         _reg_token,
         _snapshot_before,
         {_source, {:error, _failure}}
       ) do
    {failed_receipt(
       state,
       ctx.scope_id,
       id,
       "operation_failed",
       "extension operation failed during execution"
     ), state}
  end

  defp handle_extension_callback_result(
         state,
         ctx,
         %{id: id},
         _reg_token,
         _snapshot_before,
         {_source, {:ok, _invalid}}
       ) do
    {failed_receipt(
       state,
       ctx.scope_id,
       id,
       "invalid_operation_result",
       "extension operation returned an invalid result"
     ), state}
  end

  @spec invoke_command_fun(Command.t(), EditorState.t(), map()) :: term()
  defp invoke_command_fun(%Command{execute: fun}, state, args) when is_function(fun, 2) do
    Sidebar.with_editor_selection(state, fn -> fun.(state, args) end)
  end

  defp invoke_command_fun(%Command{execute: fun}, state, _args) when is_function(fun, 1) do
    Sidebar.with_editor_selection(state, fn -> fun.(state) end)
  end

  @spec commit_authored_success(EditorState.t(), EditorState.t(), invoke_ctx(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp commit_authored_success(
         before_state,
         next_state,
         ctx,
         %{
           snapshot_before: snapshot_before,
           id: id,
           reg_token: reg_token,
           extra_meta: extra_meta
         }
       ) do
    settled =
      next_state
      |> Sidebar.clear_file_tree_focus_if_superseded()
      |> Router.post_action_housekeeping(snapshot_before)
      |> observe_focus(ctx.deps)

    affected =
      describe_state_effect(before_state, settled, ctx.scope_id, id, reg_token)
      |> Map.merge(extra_meta)

    audit(:info, id, "applied", "registration:#{reg_token}", nil)

    finish_stateful_operation(settled, ctx, id, %{
      affected: affected,
      state: safe_resulting_state(settled),
      read_back: %{"tool" => "read_screen", "arguments" => %{}}
    })
  end

  # ── Presentation Correlation & Receipt Finalization ──────────────────────────

  @doc """
  Submits the current editor state for rendering and registers a presentation waiter bound to the exact submitted intent revision.
  """
  @spec submit_and_register_presentation_wait(
          EditorState.t(),
          pid(),
          non_neg_integer() | :any,
          non_neg_integer()
        ) :: {reference(), pos_integer(), EditorState.t()}
  def submit_and_register_presentation_wait(
        %EditorState{} = state,
        caller_pid,
        target_token,
        window_id
      )
      when is_pid(caller_pid) do
    before_rev = RenderCorrelation.latest_intent_revision(state.render.render_correlation)
    rendered_state = Renderer.render_or_async(state)
    after_rev = RenderCorrelation.latest_intent_revision(rendered_state.render.render_correlation)

    {tracked_state, submitted_revision} =
      cond do
        after_rev > before_rev ->
          {rendered_state, after_rev}

        rendered_state.frontend.rendering == :disabled or is_nil(rendered_state.render.renderer) ->
          EditorState.submit_render_intent(rendered_state)

        true ->
          {rendered_state, before_rev + 1}
      end

    ref = make_ref()

    {retired, registered_state} =
      EditorState.register_presentation_waiter(
        tracked_state,
        ref,
        caller_pid,
        target_token,
        window_id,
        submitted_revision
      )

    for {old_ref, old_pid} <- retired do
      send(old_pid, {:mcp_presentation_timeout, old_ref})
    end

    {ref, submitted_revision, registered_state}
  end

  @spec finish_stateful_operation(EditorState.t(), invoke_ctx(), String.t(), map()) ::
          {invoke_reply(), EditorState.t()}
  defp finish_stateful_operation(
         next_state,
         %{caller_pid: caller_pid, scope_id: scope_id, args: %{wait_for: :presented}},
         operation_id,
         %{affected: affected, state: result_state, read_back: read_back}
       ) do
    if Capabilities.supports_presented_wait?(next_state.frontend.capabilities) do
      {target_token, window_id} = presentation_wait_target(next_state)

      {ref, expected_revision, rendered_state} =
        submit_and_register_presentation_wait(next_state, caller_pid, target_token, window_id)

      base_receipt = %{
        "status" => "applied",
        "ok" => true,
        "applied" => true,
        "presented" => false,
        "operation" => operation_id,
        "core_instance_id" => scope_id,
        "affected" => affected,
        "state" => result_state,
        "read_back" => read_back,
        "presentation" =>
          presentation_meta(rendered_state, scope_id, "pending", expected_revision)
      }

      {{:wait_presented, ref, base_receipt}, rendered_state}
    else
      rendered_state = Renderer.render_or_async(next_state)

      receipt = %{
        "status" => "applied",
        "ok" => true,
        "applied" => true,
        "presented" => false,
        "operation" => operation_id,
        "core_instance_id" => scope_id,
        "affected" => affected,
        "state" => result_state,
        "read_back" => read_back,
        "presentation" => presentation_meta(rendered_state, scope_id, "unsupported", nil)
      }

      {{:ok, receipt}, rendered_state}
    end
  end

  defp finish_stateful_operation(
         next_state,
         %{scope_id: scope_id},
         operation_id,
         %{affected: affected, state: result_state, read_back: read_back}
       ) do
    before_rev = RenderCorrelation.latest_intent_revision(next_state.render.render_correlation)
    rendered_state = Renderer.render_or_async(next_state)
    after_rev = RenderCorrelation.latest_intent_revision(rendered_state.render.render_correlation)
    expected_revision = if after_rev > before_rev, do: after_rev, else: before_rev + 1

    receipt = %{
      "status" => "applied",
      "ok" => true,
      "applied" => true,
      "presented" => false,
      "operation" => operation_id,
      "core_instance_id" => scope_id,
      "affected" => affected,
      "state" => result_state,
      "read_back" => read_back,
      "presentation" =>
        presentation_meta(rendered_state, scope_id, "not_requested", expected_revision)
    }

    {{:ok, receipt}, rendered_state}
  end

  @spec presentation_wait_target(EditorState.t()) :: {non_neg_integer() | :any, non_neg_integer()}
  defp presentation_wait_target(state) do
    case PresentationTarget.from_editor_state(state) do
      %PresentationTarget{token: token, window_id: window_id} -> {token, window_id}
      nil -> {:any, state.workspace.windows.active}
    end
  end

  @spec presentation_meta(EditorState.t(), String.t(), String.t(), non_neg_integer() | nil) ::
          map()
  defp presentation_meta(state, scope_id, status, expected_revision) do
    correlation = state.render.render_correlation
    target = PresentationTarget.from_editor_state(state)

    observation =
      case state.frontend.native_presentation do
        %NativePresentationObservation{} = obs -> NativePresentationObservation.to_map(obs)
        nil -> nil
      end

    %{
      "status" => status,
      "core_instance_id" => scope_id,
      "expected_intent_revision" => expected_revision,
      "latest_intent_revision" => RenderCorrelation.latest_intent_revision(correlation),
      "last_receipt_revision" => RenderCorrelation.last_receipt_revision(correlation),
      "last_receipt_frame_sequence" => RenderCorrelation.last_receipt_sequence(correlation),
      "target_token" => if(target, do: Integer.to_string(target.token), else: nil),
      "window_id" => if(target, do: target.window_id, else: state.workspace.windows.active),
      "observation" => observation
    }
  end

  # ── Receipt Builders (Refused / Stale / Failed) ──────────────────────────────

  @spec refused_receipt(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil
        ) :: {:ok, map()}
  defp refused_receipt(state, scope_id, operation_id, code, reason, grant_hint) do
    audit(:warning, operation_id, "refused", "editor", code)

    {:ok,
     %{
       "status" => "refused",
       "ok" => false,
       "applied" => false,
       "presented" => false,
       "operation" => operation_id,
       "core_instance_id" => scope_id,
       "reason_code" => code,
       "reason" => bounded(reason),
       "grant_hint" => grant_hint,
       "presentation" => presentation_meta(state, scope_id, "not_requested", nil)
     }}
  end

  @spec stale_receipt(EditorState.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()}
  defp stale_receipt(state, scope_id, operation_id, code, reason) do
    audit(:warning, operation_id, "stale", "editor", code)

    {:ok,
     %{
       "status" => "stale",
       "ok" => false,
       "applied" => false,
       "presented" => false,
       "operation" => operation_id,
       "core_instance_id" => scope_id,
       "reason_code" => code,
       "reason" => bounded(reason),
       "rediscover" => true,
       "presentation" => presentation_meta(state, scope_id, "not_requested", nil)
     }}
  end

  @spec failed_receipt(EditorState.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()}
  defp failed_receipt(state, scope_id, operation_id, code, reason) do
    audit(:warning, operation_id, "failed", "editor", code)

    {:ok,
     %{
       "status" => "failed",
       "ok" => false,
       "applied" => false,
       "presented" => false,
       "operation" => operation_id,
       "core_instance_id" => scope_id,
       "reason_code" => code,
       "reason" => bounded(reason),
       "presentation" => presentation_meta(state, scope_id, "not_requested", nil)
     }}
  end

  # ── Snapshot & Live Context Discovery ────────────────────────────────────────

  @spec build_snapshot(EditorState.t(), String.t(), discover_deps()) :: snapshot()
  defp build_snapshot(state, scope_id, deps) do
    mode = SessionState.mcp_mode(state.session) || :read_only
    workspace_root = Tools.resolve_workspace_root(state)
    project_root = Workspace.project_root(state.workspace)
    workspace_token = encode_token(Control.token(scope_id, :workspace, [workspace_root]))
    focus_owner = FocusOwner.derive(state)
    exclusive_modal = FocusOwner.exclusive_modal(state)
    waiting = waiting_for_person_state(state, exclusive_modal)
    tab_bar = Control.tab_bar(state)
    active_tab_id = Control.active_tab_id(tab_bar)
    active_pane_id = state.workspace.windows.active
    active_conversation_id = Conversations.focused_id(state) || state.last_conversation

    {focused_pane, focused_pane_token, focused_document_id} =
      inspect_focused_pane(state, scope_id, active_tab_id, workspace_root)

    surfaces = discover_surfaces(state, scope_id, active_tab_id, focus_owner)

    targets =
      discover_targets(
        state,
        scope_id,
        mode,
        tab_bar,
        workspace_root,
        workspace_token,
        focused_pane
      )

    commands_enabled? = MCPControl.active?(state)
    active_grants = MCPControl.active_grant_ids(state)

    authored_details =
      state.interaction.command_registry
      |> CommandRegistry.external_details(project_root)
      |> Enum.sort_by(& &1.id)

    base_snap = %{
      scope_id: scope_id,
      mode: mode,
      workspace_root: workspace_root,
      project_root: project_root,
      workspace_token: workspace_token,
      focus_owner: focus_owner,
      exclusive_modal: exclusive_modal,
      waiting_for_person: waiting,
      active_tab_id: active_tab_id,
      active_pane_id: active_pane_id,
      active_conversation_id: active_conversation_id,
      focused_pane: focused_pane,
      focused_pane_token: focused_pane_token,
      focused_document_id: focused_document_id,
      surfaces: surfaces,
      targets: targets,
      messages_available?: Map.get(deps, :messages_available?, true),
      supports_presented?: Capabilities.supports_presented_wait?(state.frontend.capabilities),
      commands_enabled?: commands_enabled?,
      active_grants: active_grants,
      authored_details: authored_details,
      presentation:
        presentation_meta(
          state,
          scope_id,
          if(state.frontend.native_presentation != nil,
            do: "presented",
            else: "committed_not_native_observed"
          ),
          nil
        )
    }

    Map.put(base_snap, :discovery_revision, compute_discovery_revision(state, base_snap))
  end

  @spec waiting_for_person_state(EditorState.t(), FocusOwner.exclusive_modal()) ::
          {boolean(), String.t() | nil}
  defp waiting_for_person_state(state, modal) do
    cond do
      modal == :conflict ->
        {true, "file conflict requires a person's decision"}

      modal == :quit_prompt ->
        {true, "quit confirmation requires a person's decision"}

      modal == :new_project ->
        {true, "new project dialog requires a person's input"}

      modal == :onboarding ->
        {true, "onboarding dialog requires a person's input"}

      modal == :mode_prompt and MapSet.member?(@human_waiting_modes, state.workspace.editing.mode) ->
        {true, "#{state.workspace.editing.mode} requires a person's confirmation"}

      MapSet.member?(@human_waiting_modals, modal) and modal != :mode_prompt ->
        {true, "modal prompt requires a person's decision"}

      true ->
        {false, nil}
    end
  end

  @spec agent_waiting_for_person(EditorState.t()) :: {boolean(), String.t() | nil}
  defp agent_waiting_for_person(%EditorState{shell_runtime: runtime}) do
    case Runtime.state(runtime) do
      %TraditionalState{} = shell_state ->
        agent = TraditionalState.agent(shell_state)

        cond do
          agent.pending_approval != nil ->
            {true, "agent tool call is waiting for a person's approval"}

          agent.pending_question != nil ->
            {true, "agent question is waiting for a person's answer"}

          true ->
            {false, nil}
        end

      _other ->
        {false, nil}
    end
  end

  @spec inspect_focused_pane(EditorState.t(), String.t(), Tab.id() | nil, String.t() | nil) ::
          {map() | nil, String.t() | nil, String.t() | nil}
  defp inspect_focused_pane(state, scope_id, active_tab_id, workspace_root) do
    case Workspace.active_window_struct(state.workspace) do
      %Window{} = window ->
        tab_id = active_tab_id || 1
        pane_token = encode_token(Control.pane_token(scope_id, tab_id, window))
        {content_kind, document, doc_id} = inspect_pane_content(scope_id, window, workspace_root)

        pane_map = %{
          "tab_id" => tab_id,
          "pane_id" => window.id,
          "target_id" => "pane:#{tab_id}:#{window.id}",
          "target_token" => pane_token,
          "content_kind" => content_kind,
          "document" => document
        }

        {pane_map, pane_token, doc_id}

      nil ->
        {nil, nil, nil}
    end
  end

  @spec inspect_pane_content(String.t(), Window.t(), String.t() | nil) ::
          {String.t(), map() | nil, String.t() | nil}
  defp inspect_pane_content(scope_id, %Window{content: {:buffer, buf}}, workspace_root)
       when is_pid(buf) do
    info = Buffer.listing_info(buf)
    buf_type = Buffer.buffer_type(buf)
    doc_id = encode_token(Control.buffer_id(scope_id, buf))

    if buf_type == :file and not Tools.denied_buffer_name?(info.name) do
      {line, byte_col} = Buffer.cursor(buf)
      {version, sequence} = Buffer.sync_revision(buf)
      line_count = Buffer.line_count(buf)

      relative_path =
        if is_binary(info.file_path) and is_binary(workspace_root) do
          Path.relative_to(info.file_path, workspace_root)
        else
          nil
        end

      doc_map = %{
        "id" => doc_id,
        "name" => bounded(info.name),
        "path" => info.file_path,
        "relative_path" => relative_path,
        "filetype" => Atom.to_string(info.filetype),
        "buffer_type" => Atom.to_string(buf_type),
        "dirty" => info.dirty,
        "read_only" => info.read_only,
        "revision" => version,
        "sequence" => sequence,
        "line_count" => line_count,
        "cursor" => %{
          "line" => line + 1,
          "column" => Tools.utf16_column_for_line(buf, line, byte_col)
        }
      }

      {"buffer", doc_map, doc_id}
    else
      {"buffer", %{"id" => doc_id, "buffer_type" => Atom.to_string(buf_type)}, doc_id}
    end
  catch
    :exit, _reason -> {"buffer", nil, nil}
  end

  defp inspect_pane_content(_scope_id, %Window{content: {kind, _value}}, _workspace_root),
    do: {Atom.to_string(kind), nil, nil}

  @spec discover_surfaces(
          EditorState.t(),
          String.t(),
          Tab.id() | nil,
          Minga.RenderModel.UI.FocusOwner.t()
        ) :: [map()]
  defp discover_surfaces(state, scope_id, active_tab_id, focus_owner) do
    pane_surfaces =
      state.workspace.windows.map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(@max_panes)
      |> Enum.map(fn {id, win} ->
        tab_id = active_tab_id || 1

        %{
          "kind" => "pane",
          "id" => "pane:#{tab_id}:#{id}",
          "tab_id" => tab_id,
          "pane_id" => id,
          "target_token" => encode_token(Control.pane_token(scope_id, tab_id, win)),
          "content_kind" => window_content_kind(win),
          "visible" => true,
          "focused" =>
            id == state.workspace.windows.active and focus_owner.surface in [:editor, :agent]
        }
      end)

    sidebar_surface =
      case Sidebar.active_in_editor(state) do
        %{visible?: true, id: sidebar_id, focused?: focused?, source: source} ->
          [
            %{
              "kind" => "sidebar",
              "id" => "sidebar:#{sidebar_id}",
              "source" => format_source_label(source),
              "visible" => true,
              "focused" => focused? == true
            }
          ]

        _none ->
          []
      end

    drawer_surfaces = discover_drawer_surfaces(state, focus_owner)
    picker_surface = discover_picker_surface(state, scope_id, focus_owner)

    agent_surface =
      if state.workspace.agent_ui.panel.visible do
        [
          %{
            "kind" => "agent",
            "id" => "agent:panel",
            "visible" => true,
            "focused" => focus_owner.surface in [:agent, :queue],
            "composer_focused" => state.workspace.agent_ui.panel.input_focused == true
          }
        ]
      else
        []
      end

    pane_surfaces ++ sidebar_surface ++ drawer_surfaces ++ picker_surface ++ agent_surface
  end

  @spec discover_drawer_surfaces(EditorState.t(), Minga.RenderModel.UI.FocusOwner.t()) :: [map()]
  defp discover_drawer_surfaces(state, _focus_owner) do
    case Runtime.state(state.shell_runtime) do
      %TraditionalState{} = shell ->
        drawers = TraditionalState.drawers(shell)

        case Drawers.top(drawers) do
          nil ->
            []

          top_kind ->
            [
              %{
                "kind" => "drawer",
                "id" => "drawer:#{top_kind}",
                "drawer" => Atom.to_string(top_kind),
                "visible" => true,
                "focused" => Drawers.focused?(drawers, top_kind)
              }
            ]
        end

      _other ->
        []
    end
  end

  @spec discover_picker_surface(
          EditorState.t(),
          String.t(),
          Minga.RenderModel.UI.FocusOwner.t()
        ) :: [map()]
  defp discover_picker_surface(state, scope_id, focus_owner) do
    case Control.current_picker(state) do
      {:ok, %Picker{source: source, activation_offer: offer}} ->
        surface = Control.picker_surface(state)

        [
          %{
            "kind" => "picker",
            "id" => "picker:#{offer.generation}",
            "generation" => offer.generation,
            "target_token" =>
              encode_token(Control.picker_token(scope_id, offer.generation, surface)),
            "accepts_mcp_picker_accept" => source in MCPCommands.accept_pickers(),
            "visible" => true,
            "focused" => focus_owner.surface == :picker
          }
        ]

      {:error, :picker_not_open} ->
        []
    end
  end

  @spec discover_targets(
          EditorState.t(),
          String.t(),
          SessionState.mcp_mode(),
          TabBar.t() | nil,
          String.t() | nil,
          String.t(),
          map() | nil
        ) :: [map()]
  defp discover_targets(
         state,
         scope_id,
         mode,
         tab_bar,
         workspace_root,
         workspace_token,
         focused_pane
       ) do
    workspace_target = [
      %{
        "kind" => "workspace",
        "target_id" => "workspace",
        "target_token" => workspace_token,
        "root" => workspace_root
      }
    ]

    {tab_targets, pane_targets} = discover_tab_and_pane_targets(state, scope_id, tab_bar)

    doc_targets =
      case focused_pane do
        %{"document" => %{"id" => doc_id} = doc, "tab_id" => tab_id, "pane_id" => pane_id} ->
          [
            %{
              "kind" => "document",
              "target_id" => "document:#{doc_id}",
              "document_id" => doc_id,
              "tab_id" => tab_id,
              "pane_id" => pane_id,
              "target_token" => focused_pane["target_token"],
              "name" => doc["name"],
              "path" => doc["path"],
              "relative_path" => doc["relative_path"]
            }
          ]

        _none ->
          []
      end

    picker_targets =
      case Control.current_picker(state) do
        {:ok, %Picker{source: source, activation_offer: offer}} ->
          surface = Control.picker_surface(state)

          [
            %{
              "kind" => "picker",
              "target_id" => "picker:#{offer.generation}",
              "generation" => offer.generation,
              "target_token" =>
                encode_token(Control.picker_token(scope_id, offer.generation, surface)),
              "accepts_mcp_picker_accept" => source in MCPCommands.accept_pickers()
            }
          ]

        {:error, :picker_not_open} ->
          []
      end

    session_targets = discover_session_targets(state, mode)

    workspace_target ++
      tab_targets ++ pane_targets ++ doc_targets ++ picker_targets ++ session_targets
  end

  @spec discover_tab_and_pane_targets(EditorState.t(), String.t(), TabBar.t() | nil) ::
          {[map()], [map()]}
  defp discover_tab_and_pane_targets(state, scope_id, nil) do
    panes =
      state.workspace.windows.map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(@max_panes)
      |> Enum.map(fn {id, win} ->
        %{
          "kind" => "pane",
          "target_id" => "pane:1:#{id}",
          "tab_id" => 1,
          "pane_id" => id,
          "target_token" => encode_token(Control.pane_token(scope_id, 1, win)),
          "content_kind" => window_content_kind(win),
          "active" => id == state.workspace.windows.active
        }
      end)

    {[], panes}
  end

  defp discover_tab_and_pane_targets(state, scope_id, %TabBar{} = tab_bar) do
    active_id = Control.active_tab_id(tab_bar)

    {tabs_rev, panes_rev, _count} =
      tab_bar.tabs
      |> Enum.take(@max_tabs)
      |> Enum.reduce({[], [], 0}, fn tab, {tabs_acc, panes_acc, pane_count} ->
        windows = Control.windows_for_tab(state, tab, active_id)

        tab_map = %{
          "kind" => "tab",
          "target_id" => "tab:#{tab.id}",
          "tab_id" => tab.id,
          "target_token" => encode_token(Control.tab_token(scope_id, tab.id)),
          "tab_kind" => Atom.to_string(tab.kind),
          "active" => tab.id == active_id
        }

        remaining = max(@max_panes - pane_count, 0)
        new_panes = project_tab_panes(scope_id, tab.id, windows, remaining, tab.id == active_id)

        {[tab_map | tabs_acc], Enum.reverse(new_panes) ++ panes_acc,
         pane_count + length(new_panes)}
      end)

    {Enum.reverse(tabs_rev), Enum.reverse(panes_rev)}
  end

  @spec project_tab_panes(
          String.t(),
          Tab.id(),
          Windows.t() | nil,
          non_neg_integer(),
          boolean()
        ) :: [map()]
  defp project_tab_panes(_scope_id, _tab_id, nil, _limit, _tab_active?), do: []
  defp project_tab_panes(_scope_id, _tab_id, _windows, 0, _tab_active?), do: []

  defp project_tab_panes(scope_id, tab_id, %Windows{} = windows, limit, tab_active?) do
    windows.map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(limit)
    |> Enum.map(fn {id, win} ->
      %{
        "kind" => "pane",
        "target_id" => "pane:#{tab_id}:#{id}",
        "tab_id" => tab_id,
        "pane_id" => id,
        "target_token" => encode_token(Control.pane_token(scope_id, tab_id, win)),
        "content_kind" => window_content_kind(win),
        "active" => tab_active? and id == windows.active
      }
    end)
  end

  @spec discover_session_targets(EditorState.t(), SessionState.mcp_mode()) :: [map()]
  defp discover_session_targets(_state, :read_only), do: []

  defp discover_session_targets(state, :sessions) do
    mcp = state.agent_connection.mcp_sessions
    tasks = state.agent_connection.tasks

    mcp.sessions
    |> Map.values()
    |> Enum.sort_by(& &1.created_at_ms)
    |> Enum.take(@max_sessions)
    |> Enum.map(fn entry ->
      %{
        "kind" => "session",
        "target_id" => "session:#{entry.session_id}",
        "session_id" => entry.session_id,
        "owner" => "mcp",
        "state" => mcp_session_state_label(entry, tasks),
        "active_turn_handle" => entry.active_turn
      }
    end)
  end

  @spec mcp_session_state_label(MCPSessions.session_entry(), Tasks.t()) :: String.t()
  defp mcp_session_state_label(%{status: :starting}, _tasks), do: "starting"

  defp mcp_session_state_label(%{pid: pid, active_turn: active_turn}, tasks) when is_pid(pid) do
    case Tasks.fetch(tasks, pid) do
      {:ok, entry} ->
        case Tasks.Entry.state(entry) do
          :needs_you -> "waiting_for_person"
          :working -> "running"
          :waiting -> "waiting"
          :failed -> "failed"
          :stopped -> "stopped"
          :done when is_binary(active_turn) -> "running"
          _other -> "idle"
        end

      :error ->
        if is_binary(active_turn), do: "running", else: "idle"
    end
  end

  defp mcp_session_state_label(_entry, _tasks), do: "idle"

  # ── Building Discovered Operation Entries ────────────────────────────────────

  @spec build_operations(EditorState.t(), snapshot(), discover_args()) :: [{map(), map()}]
  defp build_operations(state, snap, args) do
    builtins = Enum.map(builtin_specs(), &project_builtin(state, snap, &1, args))
    authored = Enum.map(snap.authored_details, &project_authored(state, snap, &1, args))

    commands =
      Enum.map(MCPCommands.verified_definitions(), &project_mcp_command(state, snap, &1, args))

    sessions = Enum.map(session_specs(), &project_session_op(state, snap, &1, args))

    (builtins ++ authored ++ commands ++ sessions)
    |> Enum.sort_by(&elem(&1, 0)["id"])
  end

  @spec project_builtin(EditorState.t(), snapshot(), map(), discover_args()) :: {map(), map()}
  defp project_builtin(state, snap, spec, args) do
    {target_map, offer_fields} = builtin_target_binding(state, snap, spec, args.target)
    verdict = evaluate_builtin(state, snap, spec, target_map, args.require_presented)

    {%{
       "id" => spec.id,
       "name" => spec.name,
       "title" => spec.title,
       "description" => spec.description,
       "purpose" => spec.purpose,
       "origin" => %{
         "kind" => "builtin",
         "source" => "minga",
         "label" => "Built-in",
         "registration_id" => nil
       },
       "target" => target_map,
       "inputs" => spec.inputs,
       "prerequisites" => builtin_prerequisites(state, snap, spec, args.require_presented),
       "availability" => format_verdict(verdict),
       "supports_wait_for_presented" => spec.supports_wait_for_presented
     }, Map.merge(offer_fields, %{op: spec.id, reg: nil})}
  end

  @spec project_authored(
          EditorState.t(),
          snapshot(),
          CommandRegistry.external_detail(),
          discover_args()
        ) :: {map(), map()}
  defp project_authored(state, snap, detail, args) do
    verdict = evaluate_authored(state, snap, detail, args.require_presented)
    reg_token = registration_token(snap.scope_id, detail.source, detail.name, detail.registration)
    {target_map, offer_fields} = authored_target_binding(snap, detail)

    {%{
       "id" => detail.id,
       "name" => Atom.to_string(detail.name),
       "title" => bounded(detail.description),
       "description" => bounded(detail.description),
       "purpose" => authored_purpose(detail.source),
       "origin" => %{
         "kind" => authored_origin_kind(detail.source),
         "source" => authored_origin_source(detail.source, detail.visibility),
         "label" => detail.origin,
         "registration_id" => reg_token
       },
       "target" => target_map,
       "inputs" => authored_input_schema(detail.input_schema),
       "prerequisites" => authored_prerequisites(state, snap, detail, args.require_presented),
       "availability" => format_verdict(verdict),
       "supports_wait_for_presented" => true
     }, Map.merge(offer_fields, %{op: detail.id, reg: reg_token})}
  end

  @spec project_mcp_command(EditorState.t(), snapshot(), map(), discover_args()) :: {map(), map()}
  defp project_mcp_command(state, snap, defn, args) do
    name = defn["name"]
    id = "command:" <> name
    meta = MCPCommands.operation_meta(name)
    verdict = evaluate_mcp_command(state, snap, name, args.require_presented)
    {target_map, offer_fields} = mcp_command_target_binding(state, snap, meta)

    {%{
       "id" => id,
       "name" => name,
       "title" => name,
       "description" => bounded(defn["description"]),
       "purpose" => meta.purpose,
       "origin" => %{
         "kind" => "builtin",
         "source" => "minga_commands",
         "label" => "Built-in command",
         "registration_id" => nil
       },
       "target" => target_map,
       "inputs" => MCPCommands.input_schema(name),
       "prerequisites" =>
         mcp_command_prerequisites(state, snap, name, meta, args.require_presented),
       "availability" => format_verdict(verdict),
       "supports_wait_for_presented" => true
     }, Map.merge(offer_fields, %{op: id, reg: nil})}
  end

  @spec project_session_op(EditorState.t(), snapshot(), map(), discover_args()) :: {map(), map()}
  defp project_session_op(state, snap, spec, args) do
    session_id =
      if spec.name in @per_session_ops,
        do: extract_session_target_id(args.target),
        else: nil

    verdict = evaluate_session_op(state, snap, spec, session_id, args.require_presented)
    target_id = if is_binary(session_id), do: "session:#{session_id}", else: "sessions"

    target_map = %{"kind" => "session", "target_id" => target_id, "target_token" => nil}

    offer_fields = %{
      op: spec.id,
      reg: nil,
      tk: "session",
      tid: target_id,
      tt: nil,
      tab: nil,
      pane: nil,
      doc: nil,
      gen: nil,
      ws: nil,
      conv: nil
    }

    {%{
       "id" => spec.id,
       "name" => spec.name,
       "title" => spec.title,
       "description" => spec.description,
       "purpose" => "session",
       "origin" => %{
         "kind" => "builtin",
         "source" => "minga_sessions",
         "label" => "Built-in session",
         "registration_id" => nil
       },
       "target" => target_map,
       "inputs" => spec.inputs,
       "prerequisites" => session_prerequisites(state, snap, spec, args.require_presented),
       "availability" => format_verdict(verdict),
       "supports_wait_for_presented" => false
     }, offer_fields}
  end

  # ── Live Eligibility Evaluators (Shared by Discovery and Execution) ──────────

  @spec evaluate_builtin(EditorState.t(), snapshot(), map(), map(), boolean()) ::
          availability_verdict()
  defp evaluate_builtin(_state, snap, spec, target_map, require_presented?) do
    {waiting?, waiting_reason} = snap.waiting_for_person

    cond do
      require_presented? and
          (not spec.supports_wait_for_presented or not snap.supports_presented?) ->
        reason =
          if spec.supports_wait_for_presented,
            do: "frontend does not support presented confirmation",
            else: "operation does not support presented confirmation"

        verdict(:unsupported, "unsupported_capability", reason, nil)

      spec.blocked_by_human_modal? and waiting? ->
        verdict(:waiting_for_person, "waiting_for_person", waiting_reason, nil)

      true ->
        builtin_target_verdict(snap, spec, target_map)
    end
  end

  @spec builtin_target_verdict(snapshot(), map(), map()) :: availability_verdict()
  defp builtin_target_verdict(snap, %{name: "select_tab"}, target_map) do
    if is_integer(snap.active_tab_id) and is_binary(target_map["target_token"]) do
      verdict(:available, nil, nil, nil)
    else
      verdict(:unavailable_here, "tab_not_found", "target tab is not available", nil)
    end
  end

  defp builtin_target_verdict(snap, %{name: "focus_pane"}, target_map) do
    if is_integer(snap.active_tab_id) and is_map(snap.focused_pane) and
         is_binary(target_map["target_token"]) do
      verdict(:available, nil, nil, nil)
    else
      verdict(:unavailable_here, "pane_not_found", "target pane is not available", nil)
    end
  end

  defp builtin_target_verdict(snap, spec, _target_map) do
    cond do
      spec.requires_workspace? and is_nil(snap.workspace_root) ->
        verdict(:unavailable_here, "workspace_required", "workspace root is required", nil)

      spec.name == "get_messages" and not snap.messages_available? ->
        verdict(:unavailable_here, "messages_unavailable", "messages buffer is unavailable", nil)

      true ->
        verdict(:available, nil, nil, nil)
    end
  end

  @spec evaluate_authored(
          EditorState.t(),
          snapshot(),
          CommandRegistry.external_detail(),
          boolean()
        ) :: availability_verdict()
  defp evaluate_authored(state, snap, detail, require_presented?) do
    {waiting?, waiting_reason} = snap.waiting_for_person
    buffer? = not is_nil(state.workspace.buffers.active)

    eligibility =
      EditorCommands.eligibility(
        detail.scope,
        detail.requires_buffer,
        state.workspace.keymap_scope,
        buffer?
      )

    cond do
      require_presented? and not snap.supports_presented? ->
        verdict(
          :unsupported,
          "unsupported_capability",
          "frontend does not support presented confirmation",
          nil
        )

      not valid_authored_input_schema?(detail.input_schema) ->
        verdict(
          :unsupported,
          "invalid_input_schema",
          "operation declares an invalid or unsupported input schema",
          nil
        )

      waiting? ->
        verdict(:waiting_for_person, "waiting_for_person", waiting_reason, nil)

      eligibility == {:unavailable, :wrong_scope} ->
        verdict(
          :unavailable_here,
          "wrong_scope",
          "operation requires #{detail.scope} scope (currently #{state.workspace.keymap_scope})",
          nil
        )

      eligibility == {:unavailable, :no_buffer} ->
        verdict(:unavailable_here, "no_buffer", "operation requires an active buffer", nil)

      not MCPControl.authorized_operation?(state, detail.id, detail.source, detail.registration) ->
        verdict(
          :permission_required,
          "permission_required",
          "operation requires explicit user authorization for its current registration",
          "Authorize #{detail.id} in Minga"
        )

      true ->
        verdict(:available, nil, nil, nil)
    end
  end

  @spec evaluate_mcp_command(EditorState.t(), snapshot(), String.t(), boolean()) ::
          availability_verdict()
  defp evaluate_mcp_command(state, snap, name, require_presented?) do
    {modal_waiting?, modal_reason} = snap.waiting_for_person
    {agent_waiting?, agent_reason} = agent_waiting_for_person(state)
    agent_send? = name in ["agent_send", "agent_steer", "agent_queue"]

    cond do
      require_presented? and not snap.supports_presented? ->
        verdict(
          :unsupported,
          "unsupported_capability",
          "frontend does not support presented confirmation",
          nil
        )

      modal_waiting? ->
        verdict(:waiting_for_person, "waiting_for_person", modal_reason, nil)

      agent_send? and agent_waiting? ->
        verdict(:waiting_for_person, "waiting_for_person", agent_reason, nil)

      true ->
        mcp_command_availability_verdict(state, name)
    end
  end

  @spec mcp_command_availability_verdict(EditorState.t(), String.t()) :: availability_verdict()
  defp mcp_command_availability_verdict(state, name) do
    case MCPCommands.availability(state, name) do
      {:unavailable, reason} ->
        verdict(:unavailable_here, Tools.error_code(reason), Tools.error_message(reason), nil)

      :eligible ->
        mcp_command_grant_verdict(state, name)
    end
  end

  @spec mcp_command_grant_verdict(EditorState.t(), String.t()) :: availability_verdict()
  defp mcp_command_grant_verdict(state, name) do
    if MCPControl.authorized_operation?(state, "command:" <> name, :mcp_command, nil) do
      verdict(:available, nil, nil, nil)
    else
      verdict(
        :permission_required,
        "commands_disabled",
        "command requires user authorization or :mcp_commands",
        "Authorize command:#{name} or set :mcp_commands to true in Minga"
      )
    end
  end

  @spec evaluate_session_op(EditorState.t(), snapshot(), map(), String.t() | nil, boolean()) ::
          availability_verdict()
  defp evaluate_session_op(_state, _snap, _spec, _session_id, true) do
    verdict(
      :unsupported,
      "unsupported_capability",
      "session operations do not support presented confirmation",
      nil
    )
  end

  defp evaluate_session_op(_state, %{mode: :read_only}, _spec, _session_id, false) do
    verdict(
      :permission_required,
      "capability_disabled",
      "session operations require :mcp_server mode :sessions",
      "Set :mcp_server to :sessions in Minga"
    )
  end

  defp evaluate_session_op(
         state,
         %{mode: :sessions},
         %{name: "start_session"},
         _session_id,
         false
       ) do
    case MCPSessions.check_session_capacity(state.agent_connection.mcp_sessions) do
      :ok ->
        verdict(:available, nil, nil, nil)

      {:error, :session_capacity} ->
        verdict(:unavailable_here, "session_capacity", "maximum MCP sessions reached", nil)
    end
  end

  defp evaluate_session_op(_state, %{mode: :sessions}, %{name: name}, _session_id, false)
       when name in ["list_sessions", "read_turn"] do
    verdict(:available, nil, nil, nil)
  end

  defp evaluate_session_op(state, %{mode: :sessions}, %{name: name}, session_id, false)
       when is_binary(session_id) do
    mcp = state.agent_connection.mcp_sessions
    tasks = state.agent_connection.tasks

    case Map.fetch(mcp.sessions, session_id) do
      :error ->
        verdict(:unavailable_here, "not_found", "named MCP session is not active", nil)

      {:ok, entry} ->
        evaluate_session_entry_op(entry, tasks, name)
    end
  end

  defp evaluate_session_op(state, %{mode: :sessions}, %{name: name}, nil, false) do
    mcp = state.agent_connection.mcp_sessions

    if MCPSessions.session_count(mcp) == 0 do
      verdict(:unavailable_here, "no_session", "start an MCP session first", nil)
    else
      tasks = state.agent_connection.tasks
      entries = Map.values(mcp.sessions)

      cond do
        Enum.any?(entries, &(evaluate_session_entry_op(&1, tasks, name).status == :available)) ->
          verdict(:available, nil, nil, nil)

        Enum.any?(
          entries,
          &(evaluate_session_entry_op(&1, tasks, name).status == :waiting_for_person)
        ) ->
          verdict(
            :waiting_for_person,
            "waiting_for_person",
            "session is waiting for a person's decision",
            nil
          )

        true ->
          verdict(
            :unavailable_here,
            "session_busy",
            "no MCP session is currently eligible for #{name}",
            nil
          )
      end
    end
  end

  @spec evaluate_session_entry_op(MCPSessions.session_entry(), Tasks.t(), String.t()) ::
          availability_verdict()
  defp evaluate_session_entry_op(entry, tasks, name) do
    state_label = mcp_session_state_label(entry, tasks)

    case {name, state_label} do
      {"close_session", _} ->
        verdict(:available, nil, nil, nil)

      {_, "waiting_for_person"} ->
        verdict(
          :waiting_for_person,
          "waiting_for_person",
          "session is waiting for a person's decision",
          nil
        )

      {"cancel_turn", "running"} ->
        verdict(:available, nil, nil, nil)

      {"cancel_turn", _other} ->
        verdict(:unavailable_here, "no_active_turn", "session has no active running turn", nil)

      {op, "idle"} when op in ["send_prompt", "clear_session"] ->
        verdict(:available, nil, nil, nil)

      {op, _busy} when op in ["send_prompt", "clear_session"] ->
        verdict(:unavailable_here, "session_busy", "session is not idle (#{state_label})", nil)

      _other ->
        verdict(:available, nil, nil, nil)
    end
  end

  @spec verdict(availability_status(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          availability_verdict()
  defp verdict(status, reason_code, reason, grant_hint) do
    %{status: status, reason_code: reason_code, reason: reason, grant_hint: grant_hint}
  end

  @spec format_verdict(availability_verdict()) :: map()
  defp format_verdict(%{status: status, reason_code: code, reason: reason, grant_hint: hint}) do
    %{
      "status" => Atom.to_string(status),
      "available" => status == :available,
      "reason_code" => code,
      "reason" => reason,
      "grant_hint" => hint
    }
  end

  # ── Target Bindings for Offers ───────────────────────────────────────────────

  @spec builtin_target_binding(EditorState.t(), snapshot(), map(), String.t() | nil) ::
          {map(), map()}
  defp builtin_target_binding(state, snap, %{name: "select_tab"}, target_filter) do
    requested_tab = parse_tab_target_id(target_filter)
    tab_id = requested_tab || snap.active_tab_id

    case tab_id && find_tab(Control.tab_bar(state), tab_id) do
      {:ok, tab} ->
        token = encode_token(Control.tab_token(snap.scope_id, tab.id))

        {%{"kind" => "tab", "target_id" => "tab:#{tab.id}", "target_token" => token},
         %{
           tk: "tab",
           tid: "tab:#{tab.id}",
           tt: token,
           tab: tab.id,
           pane: nil,
           doc: nil,
           gen: nil,
           ws: nil,
           conv: nil
         }}

      _none ->
        missing_id = if is_integer(requested_tab), do: "tab:#{requested_tab}", else: nil

        {%{"kind" => "tab", "target_id" => missing_id, "target_token" => nil},
         %{
           tk: "tab",
           tid: missing_id,
           tt: nil,
           tab: nil,
           pane: nil,
           doc: nil,
           gen: nil,
           ws: nil,
           conv: nil
         }}
    end
  end

  defp builtin_target_binding(state, snap, %{name: "focus_pane"}, target_filter) do
    requested_pane = parse_pane_target_id(target_filter)
    {tab_id, pane_id} = requested_pane || {snap.active_tab_id || 1, snap.active_pane_id}

    case find_pane(state, tab_id, pane_id) do
      {:ok, window} when is_integer(snap.active_tab_id) ->
        token = encode_token(Control.pane_token(snap.scope_id, tab_id, window))

        {%{"kind" => "pane", "target_id" => "pane:#{tab_id}:#{pane_id}", "target_token" => token},
         %{
           tk: "pane",
           tid: "pane:#{tab_id}:#{pane_id}",
           tt: token,
           tab: tab_id,
           pane: pane_id,
           doc: nil,
           gen: nil,
           ws: nil,
           conv: nil
         }}

      _none ->
        missing_id =
          case requested_pane do
            {t, p} -> "pane:#{t}:#{p}"
            nil -> nil
          end

        {%{"kind" => "pane", "target_id" => missing_id, "target_token" => nil},
         %{
           tk: "pane",
           tid: missing_id,
           tt: nil,
           tab: nil,
           pane: nil,
           doc: nil,
           gen: nil,
           ws: nil,
           conv: nil
         }}
    end
  end

  defp builtin_target_binding(_state, snap, %{target_kind: "workspace"}, _target_filter) do
    {%{"kind" => "workspace", "target_id" => "workspace", "target_token" => snap.workspace_token},
     %{
       tk: "workspace",
       tid: "workspace",
       tt: snap.workspace_token,
       tab: nil,
       pane: nil,
       doc: nil,
       gen: nil,
       ws: snap.workspace_token,
       conv: nil
     }}
  end

  defp builtin_target_binding(_state, snap, %{target_kind: kind}, _target_filter) do
    {%{"kind" => kind, "target_id" => kind, "target_token" => snap.workspace_token},
     %{
       tk: kind,
       tid: kind,
       tt: snap.workspace_token,
       tab: nil,
       pane: nil,
       doc: nil,
       gen: nil,
       ws: nil,
       conv: nil
     }}
  end

  @spec authored_target_binding(snapshot(), CommandRegistry.external_detail()) :: {map(), map()}
  defp authored_target_binding(snap, %{requires_buffer: true}) do
    case snap.focused_pane do
      %{
        "tab_id" => tab_id,
        "pane_id" => pane_id,
        "target_token" => pane_token,
        "document" => %{"id" => doc_id}
      } ->
        target_id = "document:#{doc_id}"

        {%{"kind" => "document", "target_id" => target_id, "target_token" => pane_token},
         %{
           tk: "document",
           tid: target_id,
           tt: pane_token,
           tab: tab_id,
           pane: pane_id,
           doc: doc_id,
           gen: nil,
           ws: snap.workspace_token,
           conv: nil
         }}

      _no_doc ->
        {%{"kind" => "document", "target_id" => nil, "target_token" => nil},
         %{
           tk: "document",
           tid: nil,
           tt: nil,
           tab: snap.active_tab_id,
           pane: snap.active_pane_id,
           doc: nil,
           gen: nil,
           ws: snap.workspace_token,
           conv: nil
         }}
    end
  end

  defp authored_target_binding(snap, _detail) do
    case snap.focused_pane do
      %{"tab_id" => tab_id, "pane_id" => pane_id, "target_token" => pane_token} ->
        target_id = "pane:#{tab_id}:#{pane_id}"

        {%{"kind" => "pane", "target_id" => target_id, "target_token" => pane_token},
         %{
           tk: "pane",
           tid: target_id,
           tt: pane_token,
           tab: tab_id,
           pane: pane_id,
           doc: snap.focused_document_id,
           gen: nil,
           ws: snap.workspace_token,
           conv: nil
         }}

      nil ->
        {%{"kind" => "editor", "target_id" => "editor", "target_token" => snap.workspace_token},
         %{
           tk: "editor",
           tid: "editor",
           tt: snap.workspace_token,
           tab: nil,
           pane: nil,
           doc: nil,
           gen: nil,
           ws: snap.workspace_token,
           conv: nil
         }}
    end
  end

  @spec mcp_command_target_binding(EditorState.t(), snapshot(), map()) :: {map(), map()}
  defp mcp_command_target_binding(state, snap, %{target_kind: "picker"}) do
    case Control.current_picker(state) do
      {:ok, %Picker{activation_offer: offer}} ->
        token =
          encode_token(
            Control.picker_token(snap.scope_id, offer.generation, Control.picker_surface(state))
          )

        {%{
           "kind" => "picker",
           "target_id" => "picker:#{offer.generation}",
           "target_token" => token
         },
         %{
           tk: "picker",
           tid: "picker:#{offer.generation}",
           tt: token,
           tab: nil,
           pane: nil,
           doc: nil,
           gen: offer.generation,
           ws: nil,
           conv: nil
         }}

      {:error, :picker_not_open} ->
        mcp_sidebar_or_empty_picker_binding(state)
    end
  end

  defp mcp_command_target_binding(_state, snap, %{target_kind: kind}) do
    tid =
      if kind in ["agent", "queue"] and is_binary(snap.active_conversation_id),
        do: "#{kind}:#{snap.active_conversation_id}",
        else: kind

    {%{"kind" => kind, "target_id" => tid, "target_token" => snap.focused_pane_token},
     %{
       tk: kind,
       tid: tid,
       tt: snap.focused_pane_token,
       tab: snap.active_tab_id,
       pane: snap.active_pane_id,
       doc: nil,
       gen: nil,
       ws: snap.workspace_token,
       conv: snap.active_conversation_id
     }}
  end

  @spec mcp_sidebar_or_empty_picker_binding(EditorState.t()) :: {map(), map()}
  defp mcp_sidebar_or_empty_picker_binding(state) do
    case Sidebar.active_in_editor(state) do
      %{visible?: true, focused?: true, id: sidebar_id} ->
        tid = "sidebar:#{sidebar_id}"

        {%{"kind" => "sidebar", "target_id" => tid, "target_token" => nil},
         %{
           tk: "sidebar",
           tid: tid,
           tt: nil,
           tab: nil,
           pane: nil,
           doc: nil,
           gen: nil,
           ws: nil,
           conv: nil
         }}

      _other ->
        {%{"kind" => "picker", "target_id" => nil, "target_token" => nil},
         %{
           tk: "picker",
           tid: nil,
           tt: nil,
           tab: nil,
           pane: nil,
           doc: nil,
           gen: nil,
           ws: nil,
           conv: nil
         }}
    end
  end

  # ── Prerequisites ────────────────────────────────────────────────────────────

  @spec builtin_prerequisites(EditorState.t(), snapshot(), map(), boolean()) :: [map()]
  defp builtin_prerequisites(_state, snap, spec, require_presented?) do
    [
      if(spec.requires_workspace?,
        do: %{
          "kind" => "workspace",
          "requirement" => "workspace_root",
          "met" => not is_nil(snap.workspace_root)
        }
      ),
      if(require_presented?,
        do: %{
          "kind" => "capability",
          "requirement" => "supports_presented_wait",
          "met" => spec.supports_wait_for_presented and snap.supports_presented?
        }
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  @spec authored_prerequisites(
          EditorState.t(),
          snapshot(),
          CommandRegistry.external_detail(),
          boolean()
        ) :: [map()]
  defp authored_prerequisites(state, snap, detail, require_presented?) do
    buffer? = not is_nil(state.workspace.buffers.active)

    granted? =
      MCPControl.authorized_operation?(state, detail.id, detail.source, detail.registration)

    [
      if(detail.requires_buffer,
        do: %{"kind" => "target", "requirement" => "active_buffer", "met" => buffer?}
      ),
      if(detail.scope != nil,
        do: %{
          "kind" => "scope",
          "requirement" => "scope:#{detail.scope}",
          "met" => state.workspace.keymap_scope == detail.scope
        }
      ),
      %{"kind" => "permission", "requirement" => "grant:#{detail.id}", "met" => granted?},
      if(require_presented?,
        do: %{
          "kind" => "capability",
          "requirement" => "supports_presented_wait",
          "met" => snap.supports_presented?
        }
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  @spec mcp_command_prerequisites(EditorState.t(), snapshot(), String.t(), map(), boolean()) ::
          [map()]
  defp mcp_command_prerequisites(state, snap, name, meta, require_presented?) do
    granted? = MCPControl.authorized_operation?(state, "command:" <> name, :mcp_command, nil)
    eligible? = MCPCommands.availability(state, name) == :eligible

    [
      if(meta.scope != nil,
        do: %{
          "kind" => "scope",
          "requirement" => "scope:#{meta.scope}",
          "met" => state.workspace.keymap_scope == meta.scope
        }
      ),
      %{"kind" => "surface", "requirement" => "eligible_here", "met" => eligible?},
      %{"kind" => "permission", "requirement" => "grant:command:#{name}", "met" => granted?},
      if(require_presented?,
        do: %{
          "kind" => "capability",
          "requirement" => "supports_presented_wait",
          "met" => snap.supports_presented?
        }
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  @spec session_prerequisites(EditorState.t(), snapshot(), map(), boolean()) :: [map()]
  defp session_prerequisites(_state, snap, _spec, require_presented?) do
    [
      %{
        "kind" => "permission",
        "requirement" => "mode:sessions",
        "met" => snap.mode == :sessions
      },
      if(require_presented?,
        do: %{
          "kind" => "capability",
          "requirement" => "supports_presented_wait",
          "met" => false
        }
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  # ── Filtering & Pagination ───────────────────────────────────────────────────

  @spec filter_operations([{map(), map()}], discover_args()) :: [{map(), map()}]
  defp filter_operations(ops, args) do
    ops
    |> filter_by_purpose(args.purpose)
    |> filter_by_target(args.target)
    |> filter_by_availability(args.availability)
    |> filter_by_query(args.query)
  end

  @spec filter_by_purpose([{map(), map()}], String.t() | nil) :: [{map(), map()}]
  defp filter_by_purpose(ops, nil), do: ops

  defp filter_by_purpose(ops, purpose),
    do: Enum.filter(ops, fn {op, _offer} -> op["purpose"] == purpose end)

  @spec filter_by_target([{map(), map()}], String.t() | nil) :: [{map(), map()}]
  defp filter_by_target(ops, nil), do: ops

  defp filter_by_target(ops, target) do
    exact_id? = String.contains?(target, ":")

    Enum.filter(ops, fn {op, _offer} ->
      t = op["target"]

      if exact_id? do
        t["target_id"] == target or t["target_token"] == target
      else
        t["kind"] == target or t["target_id"] == target or t["target_token"] == target
      end
    end)
  end

  @spec filter_by_availability([{map(), map()}], :all | :available | :unavailable) ::
          [{map(), map()}]
  defp filter_by_availability(ops, :all), do: ops

  defp filter_by_availability(ops, :available),
    do: Enum.filter(ops, fn {op, _offer} -> op["availability"]["available"] end)

  defp filter_by_availability(ops, :unavailable),
    do: Enum.reject(ops, fn {op, _offer} -> op["availability"]["available"] end)

  @spec filter_by_query([{map(), map()}], String.t() | nil) :: [{map(), map()}]
  defp filter_by_query(ops, nil), do: ops
  defp filter_by_query(ops, ""), do: ops

  defp filter_by_query(ops, query) do
    terms = query |> String.downcase() |> String.split(~r/\s+/u, trim: true)

    Enum.filter(ops, fn {op, _offer} ->
      haystack =
        [
          op["id"],
          op["name"],
          op["title"],
          op["description"],
          op["purpose"],
          get_in(op, ["origin", "source"]),
          get_in(op, ["origin", "label"])
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> String.downcase()

      Enum.all?(terms, &String.contains?(haystack, &1))
    end)
  end

  @spec filter_fingerprint(discover_args()) :: String.t()
  defp filter_fingerprint(args) do
    raw =
      :erlang.term_to_binary({
        args.query,
        args.purpose,
        args.target,
        args.availability,
        args.require_presented
      })

    <<fp::unsigned-64, _rest::bitstring>> = :crypto.hash(:sha256, raw)
    Integer.to_string(fp, 36)
  end

  @spec encode_cursor(String.t(), String.t(), non_neg_integer()) :: String.t()
  defp encode_cursor(revision, filter_fp, offset) do
    Base.url_encode64("#{revision}:#{filter_fp}:#{offset}", padding: false)
  end

  @spec decode_cursor(String.t() | nil, String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, :stale_cursor | :invalid_arguments}
  defp decode_cursor(nil, _revision, _filter_fp), do: {:ok, 0}

  defp decode_cursor(cursor, revision, filter_fp) when is_binary(cursor) do
    with {:ok, decoded} <- Base.url_decode64(cursor, padding: false),
         [rev, fp, offset_str] <- String.split(decoded, ":", parts: 3),
         {offset, ""} when offset >= 0 <- Integer.parse(offset_str) do
      if rev == revision and fp == filter_fp do
        {:ok, offset}
      else
        {:error, :stale_cursor}
      end
    else
      _other -> {:error, :invalid_arguments}
    end
  end

  # ── Signed Offer Minting & Verification ──────────────────────────────────────

  @spec encode_offer(EditorState.t(), String.t(), map()) :: String.t()
  defp encode_offer(state, scope_id, fields) do
    payload = %{
      "v" => @offer_version,
      "i" => scope_id,
      "op" => fields.op,
      "reg" => fields.reg,
      "tk" => fields.tk,
      "tid" => fields.tid,
      "tt" => fields.tt,
      "tab" => fields.tab,
      "pane" => fields.pane,
      "doc" => fields.doc,
      "gen" => fields.gen,
      "ws" => fields.ws,
      "conv" => Map.get(fields, :conv)
    }

    encoded = JSON.encode!(payload)
    sig = offer_signature(state, scope_id, encoded)
    Base.url_encode64(encoded, padding: false) <> "." <> sig
  end

  @spec decode_and_verify_offer(EditorState.t(), String.t(), String.t()) ::
          {:ok, offer_payload()} | {:stale, String.t(), String.t()}
  defp decode_and_verify_offer(state, scope_id, token) when is_binary(token) do
    with [encoded_payload, sig] <- String.split(token, ".", parts: 2),
         {:ok, json_payload} <- Base.url_decode64(encoded_payload, padding: false),
         {:ok, %{"v" => @offer_version, "i" => offered_instance} = map} <-
           JSON.decode(json_payload) do
      expected_sig = offer_signature(state, scope_id, json_payload)

      cond do
        offered_instance != scope_id ->
          {:stale, "instance_mismatch", "offer belongs to a different Minga instance"}

        not constant_time_equal?(expected_sig, sig) ->
          {:stale, "stale_offer", "offer is invalid or from an earlier server generation"}

        true ->
          {:ok,
           %{
             v: @offer_version,
             i: offered_instance,
             op: map["op"],
             reg: map["reg"],
             tk: map["tk"],
             tid: map["tid"],
             tt: map["tt"],
             tab: map["tab"],
             pane: map["pane"],
             doc: map["doc"],
             gen: map["gen"],
             ws: map["ws"],
             conv: map["conv"]
           }}
      end
    else
      _other ->
        {:stale, "stale_offer", "offer token is malformed or expired"}
    end
  end

  @spec offer_signature(EditorState.t(), String.t(), binary()) :: String.t()
  defp offer_signature(state, scope_id, payload) do
    server_epoch =
      case SessionState.mcp_server(state.session) do
        %{pid: pid, monitor: mon} -> {pid, mon}
        nil -> :no_server
      end

    key = :crypto.hash(:sha256, :erlang.term_to_binary({scope_id, server_epoch, :mcp_offer_v1}))
    :crypto.mac(:hmac, :sha256, key, payload) |> Base.url_encode64(padding: false)
  end

  @spec constant_time_equal?(String.t(), String.t()) :: boolean()
  defp constant_time_equal?(a, b) when byte_size(a) == byte_size(b) and byte_size(a) > 0 do
    :crypto.hash_equals(:crypto.hash(:sha256, a), :crypto.hash(:sha256, b))
  end

  defp constant_time_equal?(_a, _b), do: false

  # ── Typed Input Validation (JSON Schema via JSV) ─────────────────────────────

  @doc "Validates a JSON-decoded argument map against an operation's JSON Schema using JSV."
  @spec validate_typed_inputs(map() | nil, term()) ::
          {:ok, map()} | {:refused, String.t(), String.t(), nil}
  def validate_typed_inputs(schema, args) when is_map(schema) and is_map(args) do
    with :ok <- ensure_json_object(args),
         {:ok, validator} <- compile_input_schema(schema),
         {:ok, validated} <- validate_against_jsv(args, validator) do
      {:ok, validated}
    else
      {:error, reason} -> {:refused, "invalid_arguments", reason, nil}
    end
  end

  def validate_typed_inputs(_schema, _args),
    do: {:refused, "invalid_arguments", "arguments must be a JSON object", nil}

  @spec ensure_json_object(term()) :: :ok | {:error, String.t()}
  defp ensure_json_object(%_{}), do: {:error, "arguments must be a JSON object"}

  defp ensure_json_object(args) when is_map(args) do
    if valid_json_value?(args),
      do: :ok,
      else: {:error, "arguments must contain valid UTF-8 JSON values"}
  end

  @spec valid_json_value?(term()) :: boolean()
  defp valid_json_value?(%_{}), do: false

  defp valid_json_value?(map) when is_map(map) do
    Enum.all?(map, fn {k, v} ->
      is_binary(k) and String.valid?(k) and valid_json_value?(v)
    end)
  end

  defp valid_json_value?(list) when is_list(list), do: Enum.all?(list, &valid_json_value?/1)
  defp valid_json_value?(bin) when is_binary(bin), do: String.valid?(bin)
  defp valid_json_value?(val) when is_number(val) or is_boolean(val) or is_nil(val), do: true
  defp valid_json_value?(_other), do: false

  @spec compile_input_schema(term()) :: {:ok, JSV.Root.t()} | {:error, String.t()}
  defp compile_input_schema(%{"type" => "object"} = schema) do
    dialect = Map.get(schema, "$schema", @draft_2020_12)

    with :ok <- ensure_json_object(schema),
         {:ok, meta} <- schema_dialect_validator(dialect),
         {:ok, _validated} <- JSV.validate(schema, meta, cast: false),
         {:ok, validator} <- JSV.build(schema, @schema_build_opts) do
      {:ok, validator}
    else
      _error -> {:error, "operation input schema is invalid or unsupported"}
    end
  end

  defp compile_input_schema(_schema),
    do: {:error, "operation input schema must be a JSON Schema object"}

  @spec schema_dialect_validator(term()) :: {:ok, JSV.Root.t()} | {:error, :unsupported_dialect}
  defp schema_dialect_validator(dialect)
       when dialect in [@draft_2020_12, @draft_2020_12 <> "#"],
       do: {:ok, @meta_2020_12}

  defp schema_dialect_validator(dialect)
       when dialect in [@draft_07, @draft_07 <> "#"],
       do: {:ok, @meta_07}

  defp schema_dialect_validator(_dialect), do: {:error, :unsupported_dialect}

  @spec validate_against_jsv(map(), JSV.Root.t()) :: {:ok, map()} | {:error, String.t()}
  defp validate_against_jsv(args, validator) do
    case JSV.validate(args, validator, cast: false) do
      {:ok, validated} when is_map(validated) -> {:ok, validated}
      _error -> {:error, "arguments do not match operation input schema"}
    end
  end

  @spec valid_authored_input_schema?(Command.input_schema()) :: boolean()
  defp valid_authored_input_schema?(nil), do: true

  defp valid_authored_input_schema?(schema) do
    match?({:ok, _validator}, compile_input_schema(authored_input_schema(schema)))
  end

  # ── Built-in & Session Specs ─────────────────────────────────────────────────

  @spec builtin_specs() :: [map()]
  defp builtin_specs do
    [
      %{
        id: "builtin:open_location",
        name: "open_location",
        title: "Open Location",
        description:
          "Open a workspace file and jump to a 1-based line and 0-based UTF-16 column.",
        purpose: "navigation",
        target_kind: "workspace",
        requires_workspace?: true,
        blocked_by_human_modal?: true,
        supports_wait_for_presented: true,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["path", "line"],
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1, "maxLength" => 1_024},
            "line" => %{"type" => "integer", "minimum" => 1},
            "column" => %{"type" => "integer", "minimum" => 0}
          }
        }
      },
      %{
        id: "builtin:select_tab",
        name: "select_tab",
        title: "Select Tab",
        description: "Switch to a specific tab by exact tab_id and target_token.",
        purpose: "navigation",
        target_kind: "tab",
        requires_workspace?: false,
        blocked_by_human_modal?: true,
        supports_wait_for_presented: true,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "tab_id" => %{"type" => "integer", "minimum" => 1},
            "target_token" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        id: "builtin:focus_pane",
        name: "focus_pane",
        title: "Focus Pane",
        description: "Focus a specific pane by exact tab_id, pane_id, and target_token.",
        purpose: "navigation",
        target_kind: "pane",
        requires_workspace?: false,
        blocked_by_human_modal?: true,
        supports_wait_for_presented: true,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "tab_id" => %{"type" => "integer", "minimum" => 1},
            "pane_id" => %{"type" => "integer", "minimum" => 1},
            "target_token" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        id: "builtin:get_context",
        name: "get_context",
        title: "Get Context",
        description:
          "Inspect live Minga editor context including active file, cursor, tabs, panes, and presentation state.",
        purpose: "inspection",
        target_kind: "editor",
        requires_workspace?: false,
        blocked_by_human_modal?: false,
        supports_wait_for_presented: false,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "continuation" => %{"type" => "string", "minLength" => 1},
            "choice_limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 25}
          }
        }
      },
      %{
        id: "builtin:read_screen",
        name: "read_screen",
        title: "Read Screen",
        description:
          "Read the semantic UI state Minga displays now without private bodies unless control is active.",
        purpose: "inspection",
        target_kind: "editor",
        requires_workspace?: false,
        blocked_by_human_modal?: false,
        supports_wait_for_presented: false,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "transcript_limit" => %{
              "type" => "integer",
              "minimum" => 0,
              "maximum" => Screen.max_transcript()
            }
          }
        }
      },
      %{
        id: "builtin:read_buffer",
        name: "read_buffer",
        title: "Read Buffer",
        description:
          "Read bounded lines from an open buffer or file pinned inside workspace_root.",
        purpose: "inspection",
        target_kind: "workspace",
        requires_workspace?: true,
        blocked_by_human_modal?: false,
        supports_wait_for_presented: false,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["path"],
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1, "maxLength" => 1_024},
            "start_line" => %{"type" => "integer", "minimum" => 1},
            "line_count" => %{"type" => "integer", "minimum" => 1, "maximum" => 200}
          }
        }
      },
      %{
        id: "builtin:list_diagnostics",
        name: "list_diagnostics",
        title: "List Diagnostics",
        description: "List warm LSP diagnostics from ETS for the workspace or one file.",
        purpose: "inspection",
        target_kind: "workspace",
        requires_workspace?: true,
        blocked_by_human_modal?: false,
        supports_wait_for_presented: false,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1, "maxLength" => 1_024},
            "severity" => %{"type" => "string", "enum" => ["error", "warning", "info", "hint"]},
            "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 200}
          }
        }
      },
      %{
        id: "builtin:get_messages",
        name: "get_messages",
        title: "Get Messages",
        description: "Read bounded recent lines from the *Messages* log buffer.",
        purpose: "inspection",
        target_kind: "editor",
        requires_workspace?: false,
        blocked_by_human_modal?: false,
        supports_wait_for_presented: false,
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "since_line" => %{"type" => "integer", "minimum" => 0},
            "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 200},
            "filter" => %{"type" => "string"}
          }
        }
      },
      %{
        id: "builtin:minga_help",
        name: Lookup.name(),
        title: "Minga Help",
        description: Lookup.descriptor()["description"],
        purpose: "inspection",
        target_kind: "editor",
        requires_workspace?: false,
        blocked_by_human_modal?: false,
        supports_wait_for_presented: false,
        inputs: Lookup.descriptor()["inputSchema"]
      }
    ]
  end

  @spec find_builtin_spec(String.t()) :: {:ok, map()} | :error
  defp find_builtin_spec(name) do
    case Enum.find(builtin_specs(), &(&1.name == name)) do
      %{} = spec -> {:ok, spec}
      nil -> :error
    end
  end

  @spec session_specs() :: [map()]
  defp session_specs do
    [
      %{
        id: "session:start_session",
        name: "start_session",
        title: "Start Session",
        description: "Start a warm background MingaAgent.Session owned by the MCP server.",
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "model" => %{"type" => "string", "minLength" => 1},
            "thinking" => %{"type" => "string", "minLength" => 1},
            "label" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        id: "session:list_sessions",
        name: "list_sessions",
        title: "List Sessions",
        description: "List active agent sessions known to Minga.",
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "owner" => %{"type" => "string", "enum" => ["mcp", "all"]}
          }
        }
      },
      %{
        id: "session:send_prompt",
        name: "send_prompt",
        title: "Send Prompt",
        description: "Send a prompt to an idle MCP-owned session with UUID submission_id.",
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id", "prompt", "submission_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1},
            "prompt" => %{"type" => "string", "minLength" => 1},
            "submission_id" => %{"type" => "string", "minLength" => 36, "maxLength" => 36},
            "wait_ms" => %{"type" => "integer", "minimum" => 0, "maximum" => 30_000}
          }
        }
      },
      %{
        id: "session:read_turn",
        name: "read_turn",
        title: "Read Turn",
        description: "Read or await the structured receipt for a turn handle.",
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["turn_handle"],
          "properties" => %{
            "turn_handle" => %{"type" => "string", "minLength" => 1},
            "wait_ms" => %{"type" => "integer", "minimum" => 0, "maximum" => 30_000}
          }
        }
      },
      %{
        id: "session:cancel_turn",
        name: "cancel_turn",
        title: "Cancel Turn",
        description: "Cancel the active turn on an MCP-owned session.",
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        id: "session:clear_session",
        name: "clear_session",
        title: "Clear Session",
        description: "Clear conversation history on an idle MCP-owned session.",
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      %{
        id: "session:close_session",
        name: "close_session",
        title: "Close Session",
        description: "Close and stop an MCP-owned session.",
        inputs: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["session_id"],
          "properties" => %{
            "session_id" => %{"type" => "string", "minLength" => 1}
          }
        }
      }
    ]
  end

  @spec find_session_spec(String.t()) :: {:ok, map()} | :error
  defp find_session_spec(name) do
    case Enum.find(session_specs(), &(&1.name == name)) do
      %{} = spec -> {:ok, spec}
      nil -> :error
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────────

  @spec page_eligibility_revision(String.t(), String.t(), [{map(), map()}]) :: String.t()
  defp page_eligibility_revision(scope_id, base_revision, filtered) do
    eligibility =
      Enum.map(filtered, fn {op, _offer} ->
        {
          op["id"],
          op["origin"]["registration_id"],
          op["target"]["target_id"],
          op["target"]["target_token"],
          op["availability"]["status"],
          op["availability"]["reason_code"]
        }
      end)

    Control.token(scope_id, :mcp_discovery_page, [base_revision, eligibility])
    |> Integer.to_string(36)
  end

  @spec compute_discovery_revision(EditorState.t(), map()) :: String.t()
  defp compute_discovery_revision(state, base) do
    regs = Enum.map(base.authored_details, &{&1.id, &1.registration})
    tasks = state.agent_connection.tasks

    sessions =
      state.agent_connection.mcp_sessions.sessions
      |> Map.values()
      |> Enum.map(fn entry ->
        {entry.session_id, mcp_session_state_label(entry, tasks), entry.active_turn}
      end)
      |> Enum.sort()

    Control.token(base.scope_id, :mcp_discovery, [
      base.mode,
      base.workspace_root,
      state.workspace.keymap_scope,
      state.workspace.editing.mode,
      base.focus_owner.surface,
      base.exclusive_modal,
      base.waiting_for_person,
      agent_waiting_for_person(state),
      base.active_tab_id,
      base.active_pane_id,
      base.active_conversation_id,
      base.focused_pane_token,
      base.focused_document_id,
      base.commands_enabled?,
      base.active_grants,
      regs,
      base.surfaces,
      sessions
    ])
    |> Integer.to_string(36)
  end

  @spec describe_state_effect(
          EditorState.t(),
          EditorState.t(),
          String.t(),
          String.t(),
          String.t() | nil
        ) :: map()
  defp describe_state_effect(before_state, after_state, scope_id, operation_id, reg_token) do
    tab_id = Control.active_tab_id(Control.tab_bar(after_state))
    {pane_id, pane_token} = active_pane_identity(after_state, scope_id, tab_id)

    base = %{
      "kind" => "editor",
      "operation_id" => operation_id,
      "tab_id" => tab_id,
      "pane_id" => pane_id,
      "pane_token" => pane_token,
      "focus_surface" => Atom.to_string(FocusOwner.derive(after_state).surface)
    }

    base =
      if is_binary(reg_token),
        do: Map.put(base, "registration_id", reg_token),
        else: base

    base =
      if after_state.interaction.quickfix.id != before_state.interaction.quickfix.id do
        Map.put(base, "quickfix", %{
          "id" => after_state.interaction.quickfix.id,
          "entry_count" => Quickfix.size(after_state.interaction.quickfix)
        })
      else
        base
      end

    case Sidebar.active_in_editor(after_state) do
      %{visible?: true, id: sidebar_id, focused?: focused?} ->
        Map.put(base, "sidebar", %{
          "id" => bounded(sidebar_id),
          "visible" => true,
          "focused" => focused? == true
        })

      _none ->
        base
    end
  end

  @spec safe_resulting_state(EditorState.t()) :: map()
  defp safe_resulting_state(state) do
    %{
      "focus_surface" => Atom.to_string(FocusOwner.derive(state).surface),
      "keymap_scope" => Atom.to_string(state.workspace.keymap_scope),
      "editor_mode" => Atom.to_string(state.workspace.editing.mode),
      "active_pane_id" => state.workspace.windows.active,
      "picker_open" => match?({:ok, _}, Control.current_picker(state)),
      "agent_panel_visible" => state.workspace.agent_ui.panel.visible == true,
      "quickfix_id" => state.interaction.quickfix.id,
      "quickfix_count" => Quickfix.size(state.interaction.quickfix)
    }
  end

  @spec active_pane_identity(EditorState.t(), String.t(), Tab.id() | nil) ::
          {Window.id() | nil, String.t() | nil}
  defp active_pane_identity(state, scope_id, tab_id) do
    case Workspace.active_window_struct(state.workspace) do
      %Window{} = win ->
        {win.id, encode_token(Control.pane_token(scope_id, tab_id || 1, win))}

      nil ->
        {nil, nil}
    end
  end

  @spec registration_token(
          String.t(),
          CommandRegistry.contribution_source(),
          atom(),
          CommandRegistry.registration_id()
        ) :: String.t()
  defp registration_token(scope_id, source, name, reg_ref) do
    Control.token(scope_id, :command_registration, [source, name, reg_ref])
    |> Integer.to_string(36)
  end

  @spec authored_input_schema(Command.input_schema()) :: map() | nil
  defp authored_input_schema(nil) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{}
    }
  end

  defp authored_input_schema(%{"type" => "object"} = schema) do
    schema
    |> Map.put_new("additionalProperties", false)
    |> Map.put_new("properties", %{})
  end

  defp authored_input_schema(schema) when is_map(schema) do
    if valid_json_value?(schema), do: schema, else: nil
  end

  defp authored_input_schema(_other), do: nil

  @spec authored_purpose(CommandRegistry.contribution_source()) :: String.t()
  defp authored_purpose({:extension, _}), do: "extension"
  defp authored_purpose(:config), do: "config"

  @spec authored_origin_kind(CommandRegistry.contribution_source()) :: String.t()
  defp authored_origin_kind({:extension, _}), do: "extension"
  defp authored_origin_kind(:config), do: "config"

  @spec authored_origin_source(
          CommandRegistry.contribution_source(),
          CommandRegistry.visibility()
        ) :: String.t()
  defp authored_origin_source({:extension, ext_name}, _vis), do: "extension:#{ext_name}"
  defp authored_origin_source(:config, :user), do: "user_config"
  defp authored_origin_source(:config, {:project, _root}), do: "project_config"
  defp authored_origin_source(:config, _other), do: "config"

  @spec find_tab(TabBar.t() | nil, Tab.id()) :: {:ok, Tab.t()} | :error
  defp find_tab(nil, _tab_id), do: :error

  defp find_tab(%TabBar{} = tab_bar, tab_id) do
    case TabBar.get(tab_bar, tab_id) do
      %Tab{} = tab -> {:ok, tab}
      nil -> :error
    end
  end

  @spec find_pane(EditorState.t(), Tab.id(), Window.id()) ::
          {:ok, Window.t()} | {:stale, String.t(), String.t()}
  defp find_pane(state, tab_id, pane_id) do
    tab_bar = Control.tab_bar(state)

    windows =
      case tab_bar do
        %TabBar{tabs: [_ | _]} ->
          case TabBar.get(tab_bar, tab_id) do
            %Tab{} = tab -> Control.windows_for_tab(state, tab, Control.active_tab_id(tab_bar))
            nil -> nil
          end

        _empty_or_nil ->
          if tab_id == 1, do: state.workspace.windows, else: nil
      end

    case windows && Windows.fetch(windows, pane_id) do
      {:ok, %Window{} = win} -> {:ok, win}
      _missing -> {:stale, "target_removed", "target pane no longer exists"}
    end
  end

  @spec normalize_nav_error_code(atom()) :: String.t()
  defp normalize_nav_error_code(code)
       when code in [
              :line_out_of_range,
              :column_out_of_range,
              :column_not_boundary,
              :buffer_unavailable,
              :not_found
            ],
       do: Tools.error_code(code)

  defp normalize_nav_error_code(_other), do: "navigation_failed"

  @spec normalize_nav_error_message(atom()) :: String.t()
  defp normalize_nav_error_message(code)
       when code in [
              :line_out_of_range,
              :column_out_of_range,
              :column_not_boundary,
              :buffer_unavailable,
              :not_found
            ],
       do: Tools.error_message(code)

  defp normalize_nav_error_message(_other), do: "navigation failed"

  @spec sanitize_result_meta(map()) :: map()
  defp sanitize_result_meta(meta) do
    allowed_keys = ["surface_id", "target_id", "item_count", "heading_count", "status_note"]

    for {k, v} <- meta,
        key = to_string(k),
        key in allowed_keys,
        safe_scalar?(v),
        into: %{} do
      {key, sanitize_scalar(v)}
    end
  end

  @spec sanitize_scalar(term()) :: String.t() | integer() | boolean()
  defp sanitize_scalar(v) when is_binary(v), do: bounded(v)
  defp sanitize_scalar(v), do: v

  @spec safe_scalar?(term()) :: boolean()
  defp safe_scalar?(v), do: is_binary(v) or is_integer(v) or is_boolean(v)

  @spec safe_authored_error(term()) :: String.t()
  defp safe_authored_error(reason) when is_atom(reason), do: "operation failed (#{reason})"
  defp safe_authored_error(_reason), do: "operation failed during execution"

  @spec window_content_kind(Window.t()) :: String.t()
  defp window_content_kind(%Window{content: {kind, _}}), do: Atom.to_string(kind)

  @spec format_source_label(term()) :: String.t()
  defp format_source_label(:builtin), do: "builtin"
  defp format_source_label({:extension, name}), do: "extension:#{name}"
  defp format_source_label(other), do: bounded(to_string(other))

  @spec parse_tab_target_id(String.t() | nil) :: pos_integer() | nil
  defp parse_tab_target_id("tab:" <> rest) do
    case Integer.parse(rest) do
      {id, ""} when id > 0 -> id
      _other -> nil
    end
  end

  defp parse_tab_target_id(_other), do: nil

  @spec parse_pane_target_id(String.t() | nil) :: {pos_integer(), pos_integer()} | nil
  defp parse_pane_target_id("pane:" <> rest) do
    case String.split(rest, ":", parts: 2) do
      [tab_str, pane_str] ->
        with {tab_id, ""} when tab_id > 0 <- Integer.parse(tab_str),
             {pane_id, ""} when pane_id > 0 <- Integer.parse(pane_str) do
          {tab_id, pane_id}
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp parse_pane_target_id(_other), do: nil

  @spec extract_session_target_id(String.t() | nil) :: String.t() | nil
  defp extract_session_target_id("session:" <> id) when id != "", do: id
  defp extract_session_target_id(_other), do: nil

  @spec parse_non_neg_int(term()) :: {:ok, non_neg_integer()} | :error
  defp parse_non_neg_int(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp parse_non_neg_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed >= 0 -> {:ok, parsed}
      _other -> :error
    end
  end

  defp parse_non_neg_int(_other), do: :error

  @spec encode_token(non_neg_integer()) :: String.t()
  defp encode_token(value), do: Integer.to_string(value)

  @spec bounded(String.t() | nil) :: String.t()
  defp bounded(nil), do: ""

  defp bounded(text) when is_binary(text) and byte_size(text) <= @max_label_bytes,
    do: text

  defp bounded(text) when is_binary(text),
    do: Minga.Frontend.Protocol.Encoding.utf8_prefix_bytes(text, @max_label_bytes)

  @spec observe_focus(EditorState.t(), discover_deps()) :: EditorState.t()
  defp observe_focus(state, %{observe_focus: fun}) when is_function(fun, 1), do: fun.(state)
  defp observe_focus(state, _deps), do: state

  @spec maybe_put_map(map(), String.t(), term()) :: map()
  defp maybe_put_map(map, _key, nil), do: map
  defp maybe_put_map(map, key, val), do: Map.put(map, key, val)

  @spec audit(:info | :warning, String.t(), String.t(), String.t(), String.t() | nil) :: :ok
  defp audit(level, operation_id, status, target_summary, nil) do
    Minga.Log.message(
      level,
      :editor,
      "MCP operation #{status}: #{bounded(operation_id)} [#{bounded(target_summary)}]"
    )

    :ok
  end

  defp audit(level, operation_id, status, target_summary, code) do
    Minga.Log.message(
      level,
      :editor,
      "MCP operation #{status}: #{bounded(operation_id)} [#{bounded(target_summary)}] (#{bounded(code)})"
    )

    :ok
  end
end
