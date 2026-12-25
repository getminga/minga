defmodule MingaAgent.SessionStore do
  @moduledoc """
  Persists agent conversations to disk as JSON files.

  Each session is saved as `{session_id}.json` in the sessions directory
  (`~/.config/minga/agent/sessions/` by default). Files are written
  atomically via a temp file + rename to avoid corruption on crash.
  Manager-owned remote identity is stored separately under `.remote_tokens/`.

  The store is stateless: all functions operate directly on the filesystem.
  The `Session` GenServer calls `save/2` on a debounced timer, and the
  picker calls `list/0` to scan the directory for past sessions.
  """

  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStores
  alias MingaAgent.Checklist
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.ModelSelection
  alias MingaAgent.ArtifactStorage.FaultInjector
  alias MingaAgent.Session.ChecklistArchive
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.ContinuationCodec
  alias MingaAgent.Session.FileChange
  alias MingaAgent.Session.JobLedger
  alias MingaAgent.Session.Transcript
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Codec, as: OutputCodec
  alias MingaAgent.Tool.Output.Reference

  @version 6
  @legacy_version 2
  @envelope_version 7
  @max_u32 0xFFFFFFFF

  @type draft_revision :: non_neg_integer()
  @typep presentation :: {draft_revision(), DraftSnapshot.t() | nil}
  @typep artifact_facts :: {String.t() | nil, [Reference.t()]}
  @typep record_facts :: %{
           presentation: presentation(),
           conversation: session_data() | :no_conversation,
           artifacts: artifact_facts()
         }
  @typep writable_record_facts ::
           record_facts() | %{presentation: {0, nil}, artifacts: {nil, []}}
  @typep draft_encoding :: {nil, nil} | {map(), DraftSnapshot.t()}

  @empty_writable_facts %{presentation: {0, nil}, artifacts: {nil, []}}

  @typep snapshot_schema :: 2 | 4 | 5 | 6 | :model_v3 | :retention_v3

  @typedoc "Session metadata for the picker (without full message content)."
  @type session_meta :: %{
          id: String.t(),
          timestamp: String.t(),
          last_message_at: String.t(),
          title: String.t(),
          model_name: String.t(),
          provider_name: String.t(),
          preview: String.t(),
          recent_messages: String.t(),
          message_count: non_neg_integer(),
          turn_count: non_neg_integer(),
          cost: float(),
          archived?: boolean(),
          continuation_kind: :lossless | :legacy_reconstructed | :legacy_import_required
        }

  @typedoc "A saved conversation or a draft-only record, without any unsent text."
  @type recovery_entry :: {:conversation, session_meta()} | {:draft_only, String.t(), String.t()}

  @typedoc "Full session data for save/load."
  @type session_data :: %{
          required(:id) => String.t(),
          required(:timestamp) => String.t(),
          required(:model_name) => String.t(),
          required(:messages) => [MingaAgent.Message.t()],
          required(:usage) => MingaAgent.TurnUsage.t(),
          required(:continuation) => Continuation.t(),
          optional(:model_selection) => ModelSelection.t() | ModelSelection.Stored.t() | nil,
          optional(:selection_intent) => map(),
          optional(:last_message_at) => String.t(),
          optional(:created_at) => DateTime.t() | nil,
          optional(:title) => String.t(),
          optional(:custom_title) => String.t() | nil,
          optional(:archived?) => boolean(),
          optional(:provider_name) => String.t(),
          optional(:provider_id) => String.t() | nil,
          optional(:provider_thinking_level) => String.t() | nil,
          optional(:branches) => [MingaAgent.Branch.t()],
          optional(:message_ids) => [pos_integer()],
          optional(:entry_facts) => MingaAgent.TranscriptEntry.facts_by_id(),
          optional(:pinned_ids) => MapSet.t(pos_integer()),
          optional(:memory) => String.t() | nil,
          optional(:checklist) => Checklist.t(),
          optional(:checklist_archive) => ChecklistArchive.t(),
          optional(:file_changes) => [FileChange.t()],
          optional(:job_ledger) => JobLedger.t(),
          optional(:pending_inputs) => TurnExecution.pending_inputs(),
          # Written from the folder the conversation works in. Read back as the record holds it, unchecked:
          # the session decides the folder from it with `MingaAgent.WorkingFolder.restored/1`.
          optional(:working_folder) => MingaAgent.WorkingFolder.t(),
          optional(:stored_working_folder) => MingaAgent.WorkingFolder.stored() | term(),
          optional(:settled_move_token) => String.t() | nil,
          optional(:tool_worktree) => MingaAgent.WorktreeScope.selection()
        }

  @typep deserialized_transcript_session :: %{
           required(:id) => String.t(),
           required(:timestamp) => String.t(),
           required(:last_message_at) => String.t(),
           required(:created_at) => DateTime.t() | nil,
           required(:title) => String.t(),
           optional(:custom_title) => String.t() | nil,
           required(:archived?) => boolean(),
           required(:model_name) => String.t(),
           required(:provider_name) => String.t(),
           optional(:provider_id) => String.t() | nil,
           optional(:provider_thinking_level) => String.t() | nil,
           optional(:model_selection) => ModelSelection.Stored.t() | nil,
           optional(:selection_intent) => map(),
           required(:messages) => [MingaAgent.Message.t()],
           required(:message_ids) => [pos_integer()],
           required(:entry_facts) => MingaAgent.TranscriptEntry.facts_by_id(),
           required(:pinned_ids) => MapSet.t(pos_integer()),
           required(:usage) => MingaAgent.TurnUsage.t(),
           required(:branches) => [MingaAgent.Branch.t()],
           optional(:memory) => String.t() | nil
         }

  @typep remote_token_result :: {:ok, String.t()} | :missing | {:error, term()}

  @doc "Returns the sessions directory path."
  @spec sessions_dir(String.t() | nil) :: String.t()
  def sessions_dir(config_dir \\ nil) do
    config_dir =
      config_dir ||
        System.get_env("XDG_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".config")

    Path.join([config_dir, "minga", "agent", "sessions"])
  end

  @doc """
  Saves a session to disk.

  Candidate artifact references are pinned before the private temporary file is
  written. The prior snapshot pin is released only after rename and parent
  directory synchronization make the candidate durable.
  """
  @spec save(session_data(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def save(%{id: id} = data, config_dir \\ nil, opts \\ [])
      when is_binary(id) and is_list(opts) do
    path = session_record_path(id, config_dir)

    result =
      with :ok <-
             validate_artifact_opts(opts, [
               :confirm_queue_commit,
               :keep_folder_rollback,
               :folder_commit_pending,
               :supersede_folder_rollback,
               :rolled_back_move_token,
               :folder_rollback_write_token
             ]) do
        with_record_workflow(path, fn -> commit_conversation(path, id, data, opts) end)
      end

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(:agent, "[SessionStore] failed to save #{id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc "Renames an existing saved conversation without changing its draft or transcript."
  @spec rename_conversation(String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def rename_conversation(id, title, config_dir, opts) when is_binary(id) and is_binary(title) do
    with :ok <- validate_presentation_id(id),
         {:ok, title} <- normalize_title(title),
         :ok <- validate_artifact_opts(opts),
         path = session_record_path(id, config_dir),
         :ok <-
           with_record_workflow(path, fn ->
             update_conversation_metadata(path, id, {:rename, title}, opts)
           end) do
      {:ok, title}
    end
  end

  @doc "Archives or restores an existing saved conversation without modifying its work."
  @spec set_archived(String.t(), boolean(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def set_archived(id, archived?, config_dir, opts)
      when is_binary(id) and is_boolean(archived?) do
    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      path = session_record_path(id, config_dir)

      with_record_workflow(path, fn ->
        update_conversation_metadata(path, id, {:archive, archived?}, opts)
      end)
    end
  end

  @typep metadata_change :: {:rename, String.t()} | {:archive, boolean()}

  @doc "Normalizes the optional name a caller gave a new conversation."
  @spec initial_title(String.t() | nil) :: String.t() | nil
  def initial_title(nil), do: nil

  def initial_title(goal) when is_binary(goal) do
    [line | _] = String.split(goal, "\n", parts: 2)

    case normalize_title(line) do
      {:ok, title} -> title
      {:error, :invalid_session_title} -> nil
    end
  end

  @spec normalize_title(String.t()) :: {:ok, String.t()} | {:error, :invalid_session_title}
  defp normalize_title(title) do
    if byte_size(title) <= 256 and String.valid?(title) and
         not String.match?(title, ~r/[\p{Cc}\p{Zl}\p{Zp}]/u) do
      case String.trim(title) do
        "" -> {:error, :invalid_session_title}
        title -> {:ok, title}
      end
    else
      {:error, :invalid_session_title}
    end
  end

  @spec update_conversation_metadata(String.t(), String.t(), metadata_change(), keyword()) ::
          :ok | {:error, term()}
  defp update_conversation_metadata(path, id, change, opts) do
    with {:ok, previous, _facts} <- read_record_for_write(path, id, opts),
         %{"version" => version} = conversation when version in [2, 3, 4, 5, @version] <-
           record_conversation(previous) do
      candidate =
        replace_record_conversation(previous, apply_metadata_change(conversation, change))

      commit_metadata_change(path, previous, candidate, change, opts)
    else
      {:error, _reason} = error -> error
      _unsupported -> {:error, :no_saved_conversation}
    end
  end

  @spec apply_metadata_change(map(), metadata_change()) :: map()
  defp apply_metadata_change(conversation, {:rename, title}),
    do: Map.put(conversation, "custom_title", title)

  defp apply_metadata_change(conversation, {:archive, true}),
    do: Map.put(conversation, "archived", true)

  defp apply_metadata_change(conversation, {:archive, false}),
    do: Map.delete(conversation, "archived")

  @spec commit_metadata_change(String.t(), map(), map(), metadata_change(), keyword()) ::
          :ok | {:error, term()}
  defp commit_metadata_change(_path, record, record, _change, _opts), do: :ok

  defp commit_metadata_change(path, _previous, candidate, {action, _value}, opts),
    do: write_metadata_record(path, candidate, action, opts)

  @spec replace_record_conversation(map(), map()) :: map()
  defp replace_record_conversation(%{"version" => @envelope_version} = record, conversation),
    do: Map.put(record, "conversation", conversation)

  defp replace_record_conversation(_record, conversation), do: conversation

  # Metadata-only changes leave the artifact generation and pins unchanged.
  @spec write_metadata_record(String.t(), map(), :rename | :archive, keyword()) ::
          :ok | {:error, term()}
  defp write_metadata_record(path, record, action, opts) do
    synchronous = synchronous_mode(opts)

    case atomic_write_private_result(
           path,
           JSON.encode!(record),
           fault_injector(opts),
           synchronous
         ) do
      {:ok, :durable} ->
        :ok

      {:error, reason, :before_rename} ->
        {:error, reason}

      {:error, reason, :after_rename} ->
        confirm_metadata_commit(Path.dirname(path), action, reason, synchronous)
    end
  end

  @spec confirm_metadata_commit(String.t(), :rename | :archive, term(), :full | :off) ::
          :ok | {:error, term()}
  defp confirm_metadata_commit(directory, action, reason, synchronous) do
    case sync_directory(directory, synchronous) do
      :ok -> :ok
      {:error, sync_reason} -> {:error, {uncertain_metadata_change(action), reason, sync_reason}}
    end
  end

  @spec uncertain_metadata_change(:rename | :archive) ::
          :session_rename_uncertain | :session_archive_uncertain
  defp uncertain_metadata_change(:rename), do: :session_rename_uncertain
  defp uncertain_metadata_change(:archive), do: :session_archive_uncertain

  @type draft_admission ::
          draft_revision() | {draft_revision(), String.t()} | {:first_task, draft_revision()}

  @doc "Reconciles an exact composer submission. A refusal advances the draft revision to fence late delivery."
  @spec composer_admission(String.t(), draft_revision(), String.t(), String.t() | nil, keyword()) ::
          {:admitted, draft_revision()} | {:not_admitted, draft_revision()} | {:error, term()}
  def composer_admission(id, expected, submission_id, config_dir, opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id) do
      with_record_workflow(path, fn ->
        reconcile_composer_admission(path, id, expected, submission_id, opts)
      end)
    end
  end

  @spec reconcile_composer_admission(
          String.t(),
          String.t(),
          draft_revision(),
          String.t(),
          keyword()
        ) ::
          {:admitted, draft_revision()} | {:not_admitted, draft_revision()} | {:error, term()}
  defp reconcile_composer_admission(path, id, expected, submission_id, opts) do
    with {:ok, record, %{artifacts: artifacts} = facts} <- read_record_for_write(path, id, opts),
         :ok <- reconcile_presentation_record(id, artifacts, opts) do
      settle_composer_admission(path, id, record, facts, expected, submission_id, opts)
    end
  end

  @spec settle_composer_admission(
          String.t(),
          String.t(),
          map(),
          writable_record_facts(),
          draft_revision(),
          String.t(),
          keyword()
        ) ::
          {:admitted, draft_revision()} | {:not_admitted, draft_revision()} | {:error, term()}
  defp settle_composer_admission(
         path,
         session_id,
         record,
         %{presentation: {revision, draft}, artifacts: {generation, _refs}},
         expected,
         submission_id,
         opts
       ) do
    presentation = Map.get(record, "presentation") || %{}

    case Map.get(presentation, "admission") do
      %{"id" => ^submission_id, "revision" => committed, "outcome" => "admitted"}
      when committed == expected + 1 ->
        {:admitted, committed}

      %{"id" => ^submission_id, "revision" => committed, "outcome" => "not_admitted"}
      when committed == expected + 1 ->
        {:not_admitted, committed}

      _other when revision == expected ->
        next = revision + 1

        data = %{
          "revision" => next,
          "draft" => Map.get(presentation, "draft"),
          "admission" => %{"id" => submission_id, "revision" => next, "outcome" => "not_admitted"}
        }

        with {:ok, editable} <- editable_presentation_record(record, session_id),
             candidate = Map.put(editable, "presentation", data),
             refs = conversation_references(record_conversation(candidate)),
             {:ok, encoded} <- encode_record(candidate, session_id, {next, draft}, refs),
             :ok <- save_record(path, session_id, encoded, generation, opts, :admit_draft) do
          {:not_admitted, next}
        end

      _other ->
        {:error, :admission_unconfirmed}
    end
  end

  @doc "Commits the admitted request and consumes the exact draft revision in the same record."
  @spec save_submitted_draft(session_data(), draft_admission(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def save_submitted_draft(data, {:first_task, expected}, config_dir, opts),
    do: save_changed_draft(data, expected, config_dir, opts, :admit_first_task)

  def save_submitted_draft(data, {expected, submission_id}, config_dir, opts),
    do: save_changed_draft(data, expected, config_dir, opts, {:admit_draft, submission_id})

  def save_submitted_draft(data, expected, config_dir, opts),
    do: save_changed_draft(data, expected, config_dir, opts, :admit_draft)

  @doc "Commits exact queue input and its receipt while consuming the same saved draft."
  @spec save_queued_draft(session_data(), draft_revision(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def save_queued_draft(data, expected, config_dir, opts),
    do: save_changed_draft(data, expected, config_dir, opts, :queue_transition)

  @doc "Saves recalled input as the new draft in the same record that removes it from the queue."
  @spec save_recalled_draft(
          session_data(),
          draft_revision(),
          DraftSnapshot.t(),
          String.t() | nil,
          keyword()
        ) :: :ok | {:error, term()}
  def save_recalled_draft(data, expected, draft, config_dir, opts) do
    with {:ok, encoded} <- encode_draft(draft) do
      save_changed_draft(data, expected, config_dir, opts, {:recall, encoded})
    end
  end

  @typep draft_change ::
           :admit_draft
           | :admit_first_task
           | {:admit_draft, String.t()}
           | :queue_transition
           | {:recall, draft_encoding()}

  @spec save_changed_draft(
          session_data(),
          draft_revision(),
          String.t() | nil,
          keyword(),
          draft_change()
        ) :: :ok | {:error, term()}
  defp save_changed_draft(%{id: id} = data, expected, config_dir, opts, change) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn ->
        commit_changed_draft(path, id, data, expected, opts, change)
      end)
    end
  end

  @spec commit_changed_draft(
          String.t(),
          String.t(),
          session_data(),
          draft_revision(),
          keyword(),
          draft_change()
        ) ::
          :ok | {:error, term()}
  defp commit_changed_draft(path, id, data, expected, opts, change) do
    with {:ok, previous, %{presentation: current, artifacts: {previous_generation, _refs}}} <-
           read_record_for_write(path, id, opts),
         {^expected, draft} <- current,
         {:ok, {encoded_draft, next_draft}, mode} <- changed_draft(draft, change),
         revision = expected + 1,
         encoded_presentation = changed_presentation(previous, revision, encoded_draft, change),
         presentation = {encoded_presentation, {revision, next_draft}},
         {:ok, encoded} <- encode_snapshot(data, presentation, previous) do
      save_record(path, id, encoded, previous_generation, opts, mode)
    else
      {:error, _reason} = error -> error
      {revision, _draft} -> {:error, {:stale_draft_revision, revision}}
    end
  end

  @spec changed_presentation(map(), draft_revision(), map() | nil, draft_change()) :: map()
  defp changed_presentation(previous, revision, draft, {:admit_draft, submission_id}) do
    previous
    |> presentation_revision(revision, draft)
    |> Map.put("admission", %{
      "id" => submission_id,
      "revision" => revision,
      "outcome" => "admitted"
    })
  end

  defp changed_presentation(previous, revision, draft, _change),
    do: presentation_revision(previous, revision, draft)

  @spec presentation_revision(map(), draft_revision(), map() | nil) :: map()
  defp presentation_revision(previous, revision, draft) do
    case previous do
      %{"presentation" => %{"admission" => admission}} ->
        %{"revision" => revision, "draft" => draft, "admission" => admission}

      _previous ->
        %{"revision" => revision, "draft" => draft}
    end
  end

  @spec changed_draft(DraftSnapshot.t() | nil, draft_change()) ::
          {:ok, draft_encoding(), :admit_draft | :queue_transition} | {:error, term()}
  defp changed_draft(_draft, {:recall, encoded}), do: {:ok, encoded, :queue_transition}
  defp changed_draft(_draft, :queue_transition), do: {:ok, {nil, nil}, :queue_transition}
  defp changed_draft(_draft, {:admit_draft, _submission_id}), do: {:ok, {nil, nil}, :admit_draft}

  defp changed_draft(%DraftSnapshot{}, :admit_first_task), do: {:ok, {nil, nil}, :admit_draft}

  defp changed_draft(%DraftSnapshot{attachments: [_ | _]}, :admit_draft),
    do: {:ok, {nil, nil}, :admit_draft}

  defp changed_draft(_draft, _change), do: {:error, :draft_unavailable}

  @spec commit_conversation(String.t(), String.t(), session_data(), keyword()) ::
          :ok | {:error, term()}
  defp commit_conversation(path, id, data, opts) do
    with {:ok, previous, %{presentation: current, artifacts: {previous_generation, _refs}}} <-
           read_record_for_write(path, id, opts),
         presentation = {Map.get(previous, "presentation"), current},
         {:ok, encoded} <- encode_snapshot(data, presentation, previous, opts) do
      mode =
        if Keyword.get(opts, :confirm_queue_commit, false), do: :queue_transition, else: :ordinary

      save_record(path, id, encoded, previous_generation, opts, mode)
    end
  end

  @doc "Reads the committed draft revision and snapshot. An absent draft has revision zero."
  @spec read_presentation(String.t(), String.t() | nil, keyword()) ::
          {:ok, draft_revision(), DraftSnapshot.t() | nil} | {:error, term()}
  def read_presentation(id, config_dir \\ nil, opts \\ []) when is_binary(id) and is_list(opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> read_committed_presentation(path, id, opts) end)
    end
  end

  @spec read_committed_presentation(String.t(), String.t(), keyword()) ::
          {:ok, draft_revision(), DraftSnapshot.t() | nil} | {:error, term()}
  defp read_committed_presentation(path, id, opts) do
    with {:ok, _record, %{presentation: {revision, draft}, artifacts: artifacts}} <-
           read_record_for_write(path, id, opts),
         :ok <- reconcile_presentation_record(id, artifacts, opts) do
      {:ok, revision, draft}
    end
  end

  @doc "Reads an exact attachment only while its identity belongs to the unsent draft."
  @spec read_draft_attachment(String.t(), DraftAttachment.identity(), String.t() | nil, keyword()) ::
          {:ok, DraftSnapshot.attachment(), String.t()} | {:error, term()}
  def read_draft_attachment(id, identity, config_dir, opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> fetch_draft_attachment(path, id, identity, opts) end)
    end
  end

  @spec fetch_draft_attachment(String.t(), String.t(), DraftAttachment.identity(), keyword()) ::
          {:ok, DraftSnapshot.attachment(), String.t()} | {:error, term()}
  defp fetch_draft_attachment(path, id, identity, opts) do
    with {:ok, _revision, %DraftSnapshot{attachments: attachments}} <-
           read_committed_presentation(path, id, opts),
         {_, _, _, _, _} = attachment <-
           Enum.find(attachments, &(DraftAttachment.identity(&1) == identity)),
         {:ok, store} <- ensure_artifact_store(id, opts),
         {:ok, text} <- DraftAttachment.read_text(store, attachment) do
      {:ok, attachment, text}
    else
      {:error, _reason} = error -> error
      _missing -> {:error, :attachment_not_in_draft}
    end
  end

  @doc "Loads the entire ordered set shown by the composer, or rejects without returning partial context."
  @spec resolve_draft_attachments(
          String.t(),
          [DraftAttachment.identity()],
          String.t() | nil,
          keyword()
        ) ::
          {:ok, draft_revision(), [{DraftSnapshot.attachment(), String.t()}]} | {:error, term()}
  def resolve_draft_attachments(id, shown, config_dir, opts) when is_list(shown) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> resolve_shown_attachments(path, id, shown, opts) end)
    end
  end

  @spec resolve_shown_attachments(String.t(), String.t(), [DraftAttachment.identity()], keyword()) ::
          {:ok, draft_revision(), [{DraftSnapshot.attachment(), String.t()}]} | {:error, term()}
  defp resolve_shown_attachments(path, id, shown, opts) do
    with {:ok, revision, draft} <- read_committed_presentation(path, id, opts),
         attachments = presentation_attachments(draft),
         ^shown <- Enum.map(attachments, &DraftAttachment.identity/1),
         {:ok, resolved} <- resolve_retained_attachments(id, attachments, opts) do
      {:ok, revision, resolved}
    else
      {:error, _reason} = error -> error
      _changed -> {:error, :draft_attachments_changed}
    end
  end

  @spec presentation_attachments(DraftSnapshot.t() | nil) :: [DraftSnapshot.attachment()]
  defp presentation_attachments(%DraftSnapshot{attachments: attachments}), do: attachments
  defp presentation_attachments(nil), do: []

  @spec resolve_retained_attachments(String.t(), [DraftSnapshot.attachment()], keyword()) ::
          {:ok, [{DraftSnapshot.attachment(), String.t()}]} | {:error, term()}
  defp resolve_retained_attachments(_id, [], _opts), do: {:ok, []}

  defp resolve_retained_attachments(id, [_ | _] = attachments, opts) do
    with {:ok, store} <- ensure_artifact_store(id, opts) do
      resolve_attachment_text(store, attachments, [], 0)
    end
  end

  @spec resolve_attachment_text(
          GenServer.server(),
          [DraftSnapshot.attachment()],
          [{DraftSnapshot.attachment(), String.t()}],
          non_neg_integer()
        ) :: {:ok, [{DraftSnapshot.attachment(), String.t()}]} | {:error, term()}
  defp resolve_attachment_text(_store, [], results, _bytes), do: {:ok, Enum.reverse(results)}

  defp resolve_attachment_text(store, [attachment | rest], results, bytes) do
    with {:ok, text} <- DraftAttachment.read_text(store, attachment) do
      total = bytes + byte_size(text)

      if total <= DraftAttachment.max_batch_bytes(),
        do: resolve_attachment_text(store, rest, [{attachment, text} | results], total),
        else: {:error, :draft_attachments_too_large}
    end
  end

  @doc """
  Saves the next draft revision without changing the conversation. Exact retries are idempotent.

  Pass `nil` to clear the draft at a new revision. A stale revision returns the current revision without writing.
  """
  @spec save_presentation(
          String.t(),
          draft_revision(),
          DraftSnapshot.t() | nil,
          String.t() | nil,
          keyword()
        ) ::
          {:ok, draft_revision()} | {:error, term()}
  def save_presentation(id, expected, draft, config_dir \\ nil, opts \\ [])
      when is_binary(id) and is_integer(expected) and expected >= 0 and is_list(opts) do
    write_presentation(id, config_dir, expected, draft, opts, :ordinary)
  end

  @doc "Commits an explicit attachment removal, confirming an interrupted rename before reporting success."
  @spec save_attachment_removal(
          String.t(),
          draft_revision(),
          DraftSnapshot.t() | nil,
          String.t() | nil,
          keyword()
        ) ::
          {:ok, draft_revision()} | {:error, term()}
  def save_attachment_removal(id, expected, draft, config_dir, opts) do
    write_presentation(id, config_dir, expected, draft, opts, :attach_draft)
  end

  @spec write_presentation(
          String.t(),
          String.t() | nil,
          draft_revision(),
          DraftSnapshot.t() | nil,
          keyword(),
          :ordinary | :attach_draft
        ) ::
          {:ok, draft_revision()} | {:error, term()}
  defp write_presentation(id, config_dir, expected, draft, opts, mode) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts),
         {:ok, encoded_draft} <- encode_draft(draft) do
      with_record_workflow(path, fn ->
        commit_presentation(path, id, expected, encoded_draft, opts, mode)
      end)
    end
  end

  @doc "Captures an explicit text snapshot and commits it with the exact composer revision."
  @spec attach_text(
          String.t(),
          draft_revision(),
          DraftSnapshot.t(),
          DraftAttachment.text_snapshot(),
          String.t() | nil,
          keyword()
        ) :: {:ok, draft_revision(), DraftSnapshot.attachment()} | {:error, term()}
  def attach_text(id, expected, %DraftSnapshot{} = draft, snapshot, config_dir, opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn ->
        attach_text_at_revision(path, id, expected, draft, snapshot, opts)
      end)
    end
  end

  @typedoc "An image read for a composer draft and waiting to be stored: its object id, display number, name and bytes."
  @type image_capture :: %{
          required(:object_id) => DraftImages.object_id(),
          required(:number) => pos_integer(),
          required(:name) => String.t(),
          required(:media_type) => String.t(),
          required(:bytes) => binary()
        }

  @doc """
  Copies attached images into the record's artifact store and commits them with the exact composer revision.

  Either every image is stored and saved with the draft, or none is: a failure releases what was already copied.
  """
  @spec attach_images(
          String.t(),
          draft_revision(),
          DraftSnapshot.t(),
          [image_capture(), ...],
          String.t() | nil,
          keyword()
        ) ::
          {:ok, draft_revision(), {:images, [{DraftImages.object_id(), DraftImages.Image.t()}]}}
          | {:error, term()}
  def attach_images(id, expected, %DraftSnapshot{} = draft, [_ | _] = images, config_dir, opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn ->
        attach_images_at_revision(path, id, expected, draft, images, opts)
      end)
    end
  end

  @spec attach_images_at_revision(
          String.t(),
          String.t(),
          draft_revision(),
          DraftSnapshot.t(),
          [image_capture()],
          keyword()
        ) ::
          {:ok, draft_revision(), {:images, [{DraftImages.object_id(), DraftImages.Image.t()}]}}
          | {:error, term()}
  defp attach_images_at_revision(path, id, expected, draft, images, opts) do
    with {:ok, record, %{presentation: current} = facts} <- read_record_for_write(path, id, opts),
         {^expected, _draft} <- current,
         {:ok, store} <- ensure_artifact_store(id, opts) do
      {result, pins} =
        case capture_images(store, images, [], []) do
          {:ok, added, pins} ->
            {save_images(path, id, {record, facts}, expected, draft, added, opts), pins}

          {:error, reason, pins} ->
            {{:error, reason}, pins}
        end

      # As for text snapshots, only the delivery pins are released here.
      Enum.each(pins, &ArtifactStore.release(store, &1))
      result
    else
      {:error, _reason} = error -> error
      {revision, _draft} -> {:error, {:stale_draft_revision, revision}}
    end
  end

  @spec save_images(
          String.t(),
          String.t(),
          {map(), writable_record_facts()},
          draft_revision(),
          DraftSnapshot.t(),
          [{DraftImages.object_id(), DraftImages.Image.t()}],
          keyword()
        ) ::
          {:ok, draft_revision(), {:images, [{DraftImages.object_id(), DraftImages.Image.t()}]}}
          | {:error, term()}
  defp save_images(path, id, read, expected, draft, added, opts) do
    table =
      Enum.reduce(added, draft.images, fn {object_id, image}, table ->
        DraftImages.put(table, object_id, image)
      end)

    with {:ok, encoded} <- encode_draft(%{draft | images: table}),
         {:ok, revision} <-
           save_presentation_revision(path, id, read, expected, encoded, opts, :attach_draft) do
      {:ok, revision, {:images, added}}
    end
  end

  @spec capture_images(
          GenServer.server(),
          [image_capture()],
          [{DraftImages.object_id(), DraftImages.Image.t()}],
          [tuple()]
        ) ::
          {:ok, [{DraftImages.object_id(), DraftImages.Image.t()}], [tuple()]}
          | {:error, term(), [tuple()]}
  defp capture_images(_store, [], added, pins), do: {:ok, Enum.reverse(added), pins}

  defp capture_images(store, [image | rest], added, pins) do
    case DraftAttachment.capture_bytes(store, image.bytes, image.media_type) do
      {:ok, reference, pin} ->
        entry = {image.object_id, DraftImages.Image.new(image.number, reference, image.name)}
        capture_images(store, rest, [entry | added], [pin | pins])

      {:error, reason} ->
        {:error, reason, pins}
    end
  end

  @doc """
  Reads the stored bytes of the draft images whose markers are in `text`, from the saved composer draft.

  Answers the table of those images and their bytes. A marker with no saved image is left out, as the composer shows it as plain text.
  """
  @spec resolve_draft_images(String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, DraftImages.t(), %{DraftImages.object_id() => binary()}} | {:error, term()}
  def resolve_draft_images(id, text, config_dir, opts) when is_binary(text) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> resolve_saved_images(path, id, text, opts) end)
    end
  end

  @spec resolve_saved_images(Path.t(), String.t(), String.t(), keyword()) ::
          {:ok, DraftImages.t(), %{DraftImages.object_id() => binary()}} | {:error, term()}
  defp resolve_saved_images(path, id, text, opts) do
    with {:ok, _revision, draft} <- read_committed_presentation(path, id, opts) do
      images = DraftImages.live(presentation_images(draft), text)
      read_image_bytes(id, images, opts)
    end
  end

  @spec presentation_images(DraftSnapshot.t() | nil) :: DraftImages.t()
  defp presentation_images(%DraftSnapshot{images: images}), do: images
  defp presentation_images(nil), do: DraftImages.new()

  @spec read_image_bytes(String.t(), DraftImages.t(), keyword()) ::
          {:ok, DraftImages.t(), %{DraftImages.object_id() => binary()}} | {:error, term()}
  defp read_image_bytes(id, images, opts) do
    if DraftImages.empty?(images) do
      {:ok, images, %{}}
    else
      with {:ok, store} <- ensure_artifact_store(id, opts),
           {:ok, bytes} <- read_each_image(store, Map.to_list(images.images), %{}) do
        {:ok, images, bytes}
      end
    end
  end

  @spec read_each_image(
          GenServer.server(),
          [{DraftImages.object_id(), DraftImages.Image.t()}],
          %{DraftImages.object_id() => binary()}
        ) :: {:ok, %{DraftImages.object_id() => binary()}} | {:error, term()}
  defp read_each_image(_store, [], bytes), do: {:ok, bytes}

  defp read_each_image(store, [{object_id, image} | rest], bytes) do
    case DraftAttachment.read_bytes(store, image.reference) do
      {:ok, data} -> read_each_image(store, rest, Map.put(bytes, object_id, data))
      {:error, _reason} = error -> error
    end
  end

  @doc "Adopts the complete ordered context of a newly started task as its first draft revision."
  @spec adopt_task_draft(
          String.t(),
          String.t(),
          [DraftAttachment.text_snapshot()],
          String.t() | nil,
          keyword()
        ) ::
          {:ok, draft_revision(), [DraftAttachment.identity()]} | {:error, term()}
  def adopt_task_draft(id, goal, [_ | _] = snapshots, config_dir, opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts),
         :ok <- DraftAttachment.validate_text_batch(snapshots),
         {:ok, _encoded} <-
           encode_draft(%DraftSnapshot{
             text: goal,
             cursor: {0, 0},
             paste_blocks: [],
             attachments: []
           }) do
      with_record_workflow(path, fn ->
        adopt_empty_task_draft(path, id, goal, snapshots, opts)
      end)
    end
  end

  @spec adopt_empty_task_draft(
          String.t(),
          String.t(),
          String.t(),
          [DraftAttachment.text_snapshot()],
          keyword()
        ) ::
          {:ok, draft_revision(), [DraftAttachment.identity()]} | {:error, term()}
  defp adopt_empty_task_draft(path, id, goal, snapshots, opts) do
    with {:ok, record, %{presentation: {0, nil}} = facts} <- read_record_for_write(path, id, opts),
         {:ok, store} <- ensure_artifact_store(id, opts) do
      capture_task_draft(path, id, {record, facts}, store, goal, snapshots, opts)
    else
      {:ok, _, %{presentation: {revision, _}}} -> {:error, {:stale_draft_revision, revision}}
      {:error, _} = error -> error
    end
  end

  @spec capture_task_draft(
          String.t(),
          String.t(),
          {map(), writable_record_facts()},
          GenServer.server(),
          String.t(),
          [DraftAttachment.text_snapshot()],
          keyword()
        ) ::
          {:ok, draft_revision(), [DraftAttachment.identity()]} | {:error, term()}
  defp capture_task_draft(path, id, record, store, goal, snapshots, opts) do
    case capture_task_snapshots(store, snapshots, [], []) do
      {:ok, attachments, pins} ->
        draft = %DraftSnapshot{
          text: goal,
          cursor: {0, 0},
          paste_blocks: [],
          attachments: attachments
        }

        result =
          with {:ok, encoded} <- encode_draft(draft),
               {:ok, revision} <-
                 save_presentation_revision(path, id, record, 0, encoded, opts, :attach_draft) do
            {:ok, revision, Enum.map(attachments, &DraftAttachment.identity/1)}
          end

        Enum.each(pins, &ArtifactStore.release(store, &1))
        result

      {:error, reason, pins} ->
        Enum.each(pins, &ArtifactStore.release(store, &1))
        {:error, reason}
    end
  end

  @spec capture_task_snapshots(
          GenServer.server(),
          [DraftAttachment.text_snapshot()],
          [DraftSnapshot.attachment()],
          [tuple()]
        ) ::
          {:ok, [DraftSnapshot.attachment()], [tuple()]} | {:error, term(), [tuple()]}
  defp capture_task_snapshots(_store, [], attachments, pins),
    do: {:ok, Enum.reverse(attachments), pins}

  defp capture_task_snapshots(store, [snapshot | rest], attachments, pins) do
    case DraftAttachment.capture_text(store, snapshot) do
      {:ok, attachment, pin} ->
        capture_task_snapshots(store, rest, [attachment | attachments], [pin | pins])

      {:error, reason} ->
        {:error, reason, pins}
    end
  end

  @spec attach_text_at_revision(
          String.t(),
          String.t(),
          draft_revision(),
          DraftSnapshot.t(),
          DraftAttachment.text_snapshot(),
          keyword()
        ) :: {:ok, draft_revision(), DraftSnapshot.attachment()} | {:error, term()}
  defp attach_text_at_revision(path, id, expected, draft, snapshot, opts) do
    with {:ok, record, %{presentation: current} = facts} <- read_record_for_write(path, id, opts),
         {^expected, _draft} <- current,
         {:ok, store} <- ensure_artifact_store(id, opts),
         {:ok, attachment, pin} <- DraftAttachment.capture_text(store, snapshot) do
      updated = %{draft | attachments: [attachment | draft.attachments]}

      result =
        with {:ok, encoded} <- encode_draft(updated),
             {:ok, revision} <-
               save_presentation_revision(
                 path,
                 id,
                 {record, facts},
                 expected,
                 encoded,
                 opts,
                 :attach_draft
               ) do
          {:ok, revision, attachment}
        end

      # An ambiguous rename leaves the candidate snapshot pin intact. Only the delivery pin is released here.
      _ = ArtifactStore.release(store, pin)
      result
    else
      {:error, _reason} = error -> error
      {revision, _draft} -> {:error, {:stale_draft_revision, revision}}
    end
  end

  @spec commit_presentation(
          String.t(),
          String.t(),
          draft_revision(),
          draft_encoding(),
          keyword(),
          :ordinary | :attach_draft
        ) ::
          {:ok, draft_revision()} | {:error, term()}
  defp commit_presentation(path, id, expected, draft, opts, mode) do
    with {:ok, previous, facts} <- read_record_for_write(path, id, opts) do
      save_presentation_revision(path, id, {previous, facts}, expected, draft, opts, mode)
    end
  end

  @spec save_presentation_revision(
          String.t(),
          String.t(),
          {map(), writable_record_facts()},
          draft_revision(),
          draft_encoding(),
          keyword(),
          :ordinary | :attach_draft
        ) :: {:ok, draft_revision()} | {:error, term()}
  defp save_presentation_revision(
         path,
         id,
         {record, %{presentation: {expected, _old_draft}, artifacts: {generation, _refs}}},
         expected,
         {encoded_draft, draft},
         opts,
         mode
       ) do
    revision = expected + 1

    with {:ok, record} <- editable_presentation_record(record, id),
         encoded_presentation = presentation_revision(record, revision, encoded_draft),
         record = Map.put(record, "presentation", encoded_presentation),
         refs = conversation_references(record_conversation(record)),
         {:ok, encoded} <- encode_record(record, id, {revision, draft}, refs),
         :ok <- save_record(path, id, encoded, generation, opts, mode) do
      {:ok, revision}
    end
  end

  defp save_presentation_revision(
         _path,
         id,
         {%{"presentation" => %{"draft" => encoded_draft}},
          %{presentation: {revision, _old_draft}, artifacts: artifacts}},
         expected,
         {encoded_draft, _draft},
         opts,
         _mode
       )
       when revision == expected + 1 do
    with :ok <- reconcile_presentation_record(id, artifacts, opts), do: {:ok, revision}
  end

  defp save_presentation_revision(
         _path,
         _id,
         {_record, %{presentation: {revision, _old_draft}}},
         _expected,
         _draft,
         _opts,
         _mode
       ),
       do: {:error, {:stale_draft_revision, revision}}

  @spec editable_presentation_record(map(), String.t()) ::
          {:ok, map()} | {:error, :legacy_import_required}
  defp editable_presentation_record(record, id) when map_size(record) == 0,
    do: {:ok, new_envelope(id, nil, nil)}

  defp editable_presentation_record(%{"version" => @envelope_version} = record, _id),
    do: {:ok, record}

  defp editable_presentation_record(%{"version" => version} = record, id)
       when version in [2, 3, 4, 5, @version],
       do: {:ok, new_envelope(id, record, nil)}

  defp editable_presentation_record(_record, _id), do: {:error, :legacy_import_required}

  @spec encode_draft(DraftSnapshot.t() | nil) :: {:ok, draft_encoding()} | {:error, term()}
  defp encode_draft(nil), do: {:ok, {nil, nil}}

  defp encode_draft(%DraftSnapshot{} = draft) do
    with {:ok, encoded} <- DraftSnapshot.encode(draft), do: {:ok, {encoded, draft}}
  end

  @spec validate_presentation_id(String.t()) :: :ok | {:error, :invalid_session_id}
  defp validate_presentation_id(id) do
    if id not in ["", ".", ".."] and not String.contains?(id, ["/", "\\", <<0>>]) do
      :ok
    else
      {:error, :invalid_session_id}
    end
  end

  @spec decode_presentation(map()) :: {:ok, presentation()} | {:error, term()}
  defp decode_presentation(%{
         "version" => @envelope_version,
         "presentation" => %{"revision" => revision, "draft" => draft}
       })
       when is_integer(revision) and revision > 0 do
    case draft do
      nil -> {:ok, {revision, nil}}
      encoded -> with {:ok, draft} <- DraftSnapshot.decode(encoded), do: {:ok, {revision, draft}}
    end
  end

  defp decode_presentation(%{"presentation" => _invalid}), do: {:error, :invalid_draft_snapshot}

  defp decode_presentation(%{"version" => @envelope_version}),
    do: {:error, :invalid_draft_snapshot}

  defp decode_presentation(_record), do: {:ok, {0, nil}}

  @spec reconcile_presentation_record(String.t(), artifact_facts(), keyword()) ::
          :ok | {:error, term()}
  defp reconcile_presentation_record(_id, {nil, _references}, _opts), do: :ok

  defp reconcile_presentation_record(id, {generation, references}, opts) do
    with {:ok, store} <- artifact_store_for_reconciliation(id, references, opts) do
      repair_snapshot_ownership(store, generation, references)
    end
  catch
    :exit, reason -> {:error, {:artifact_store_unavailable, reason}}
  end

  @spec session_record_path(String.t(), String.t() | nil) :: String.t()
  defp session_record_path(id, config_dir),
    do: config_dir |> sessions_dir() |> Path.join("#{id}.json") |> Path.expand()

  @spec with_record_workflow(String.t(), (-> result)) :: result | {:error, term()}
        when result: var
  defp with_record_workflow(path, operation) do
    case :global.trans({{__MODULE__, path}, self()}, operation, [node()], :infinity) do
      :aborted -> {:error, :session_record_lock_aborted}
      result -> result
    end
  end

  @spec save_record(
          String.t(),
          String.t(),
          {String.t(), [Reference.t()], String.t()},
          String.t() | nil,
          keyword(),
          :ordinary | :attach_draft | :admit_draft | :queue_transition
        ) ::
          :ok | {:error, term()}
  defp save_record(
         path,
         id,
         {json, references, generation},
         previous_generation,
         opts,
         mode
       ) do
    synchronous = synchronous_mode(opts)

    with :ok <- ensure_private_dir(Path.dirname(path), synchronous),
         {:ok, store} <- pin_candidate(id, generation, references, opts) do
      case atomic_write_private_result(path, json, fault_injector(opts), synchronous) do
        {:ok, :durable} ->
          finish_committed_record(id, path, store, generation, references, opts, synchronous)

        {:error, reason, :before_rename} ->
          release_failed_candidate(id, store, previous_generation, generation)
          {:error, reason}

        {:error, reason, :after_rename} when mode != :ordinary ->
          confirm_record_commit(
            path,
            {id, store, generation, references},
            mode,
            reason,
            opts,
            synchronous
          )

        {:error, reason, :after_rename} ->
          {:error, {:snapshot_commit_uncertain, reason}}
      end
    end
  end

  @spec finish_committed_record(
          String.t(),
          String.t(),
          GenServer.server() | nil,
          String.t(),
          [Reference.t()],
          keyword(),
          :full | :off
        ) :: :ok
  defp finish_committed_record(id, path, store, generation, references, opts, synchronous) do
    result = finish_committed_snapshot(id, store, generation, references)

    unless Keyword.get(opts, :keep_folder_rollback, false) do
      case remove_folder_rollback_file(path, opts, synchronous) do
        :ok ->
          :ok

        {:error, reason} ->
          Minga.Log.warning(
            :agent,
            "[SessionStore] failed to remove superseded folder rollback checkpoint #{id}: #{inspect(reason)}"
          )
      end
    end

    result
  end

  @spec confirm_record_commit(
          String.t(),
          {String.t(), GenServer.server() | nil, String.t(), [Reference.t()]},
          :attach_draft | :admit_draft | :queue_transition,
          term(),
          keyword(),
          :full | :off
        ) :: :ok | {:error, term()}
  defp confirm_record_commit(
         path,
         {id, store, generation, references},
         mode,
         reason,
         opts,
         synchronous
       ) do
    case sync_directory(Path.dirname(path), synchronous) do
      :ok ->
        finish_committed_record(id, path, store, generation, references, opts, synchronous)

      {:error, sync_reason} when mode == :queue_transition ->
        {:error, {:queue_commit_uncertain, reason, sync_reason}}

      {:error, sync_reason} ->
        {:error, {:draft_commit_uncertain, mode, reason, sync_reason}}
    end
  end

  @spec encode_snapshot(session_data(), {map() | nil, presentation()}, map(), keyword()) ::
          {:ok, {String.t(), [Reference.t()], String.t()}} | {:error, term()}
  defp encode_snapshot(data, {encoded_presentation, presentation}, previous, opts \\ []) do
    prev_conv = record_conversation(previous)

    conversation =
      data
      |> serialize()
      |> carry_user_metadata(prev_conv)
      |> put_folder_commit_pending(Keyword.get(opts, :folder_commit_pending))
      |> put_move_tokens(data, prev_conv, opts)

    references = conversation_references(conversation)

    record =
      case encoded_presentation do
        nil ->
          conversation

        encoded_presentation ->
          generation = snapshot_generation(references)
          conversation = Map.put(conversation, "artifact_generation", generation)
          new_envelope(data.id, conversation, encoded_presentation)
      end

    encode_record(record, data.id, presentation, references)
  rescue
    error -> {:error, {:snapshot_encode_failed, Exception.message(error)}}
  end

  @spec carry_user_metadata(map(), map() | nil) :: map()
  defp carry_user_metadata(conversation, previous) do
    conversation
    |> carry_custom_title(previous)
    |> carry_archive_flag(previous)
  end

  @spec carry_archive_flag(map(), map() | nil) :: map()
  defp carry_archive_flag(conversation, %{"archived" => true}),
    do: Map.put(conversation, "archived", true)

  defp carry_archive_flag(conversation, _previous), do: conversation

  @spec carry_custom_title(map(), map() | nil) :: map()
  defp carry_custom_title(conversation, %{"custom_title" => title}) when is_binary(title),
    do: Map.put(conversation, "custom_title", title)

  defp carry_custom_title(conversation, _previous), do: conversation

  @spec stored_custom_title(map()) :: String.t() | nil
  defp stored_custom_title(%{"custom_title" => title}) when is_binary(title) do
    case normalize_title(title) do
      {:ok, normalized} -> normalized
      {:error, :invalid_session_title} -> nil
    end
  end

  defp stored_custom_title(_record), do: nil

  @spec encode_record(map(), String.t(), presentation(), [Reference.t()]) ::
          {:ok, {String.t(), [Reference.t()], String.t()}} | {:error, term()}
  defp encode_record(candidate, id, {_revision, draft} = presentation, conversation_references) do
    draft_references = draft_references(draft)
    references = snapshot_references(candidate, conversation_references, draft_references)
    generation = snapshot_generation(references)
    candidate = Map.put(candidate, "artifact_generation", generation)
    json = JSON.encode!(candidate)

    with {:ok, encoded_record} <- decode_json(json),
         {:ok, _facts} <-
           validate_record_facts(encoded_record, id, presentation, draft_references) do
      {:ok, {json, references, generation}}
    end
  rescue
    error -> {:error, {:snapshot_encode_failed, Exception.message(error)}}
  end

  @spec new_envelope(String.t(), map() | nil, map() | nil) :: map()
  defp new_envelope(id, conversation, presentation) do
    %{
      "version" => @envelope_version,
      "id" => id,
      "conversation" => conversation,
      "presentation" => presentation
    }
  end

  @spec snapshot_generation([Reference.t()]) :: String.t()
  defp snapshot_generation(references) do
    tokens =
      references
      |> Enum.map(& &1.token)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.join("\n")

    :crypto.hash(:sha256, tokens) |> Base.encode16(case: :lower)
  end

  @spec snapshot_references(map(), [Reference.t()], [Reference.t()]) :: [Reference.t()]
  defp snapshot_references(%{"version" => @envelope_version}, conversation_refs, draft_refs) do
    (conversation_refs ++ draft_refs)
    |> Enum.uniq()
    |> Enum.sort_by(& &1.token)
  end

  defp snapshot_references(_conversation, references, _draft_references),
    do: canonical_references(references)

  @spec draft_references(DraftSnapshot.t() | nil) :: [Reference.t()]
  defp draft_references(nil), do: []
  defp draft_references(draft), do: DraftSnapshot.references(draft)

  @spec conversation_references(map() | nil) :: [Reference.t()]
  defp conversation_references(nil), do: []

  defp conversation_references(candidate) do
    transcript_messages =
      Map.get(candidate, "messages", []) ++
        Enum.flat_map(Map.get(candidate, "branches", []), fn branch -> branch["messages"] end)

    transcript_references =
      Enum.flat_map(transcript_messages, fn
        %{"type" => "tool_call", "output" => encoded} when is_map(encoded) ->
          case OutputCodec.decode(encoded) do
            {:ok, output} -> Output.references(output)
            {:error, _reason} -> []
          end

        _message ->
          []
      end)

    transcript_references ++
      ContinuationCodec.references(candidate["continuation"]) ++
      ContinuationCodec.pending_input_references(candidate["pending_inputs"]) ++
      checklist_references(candidate["checklist"]) ++
      checklist_archive_references(candidate["checklist_archive"]) ++
      file_change_references(candidate["file_changes"]) ++
      job_references(candidate["jobs"])
  end

  # Retained job output stays pinned by every snapshot that names its job.
  @spec job_references(term()) :: [Reference.t()]
  defp job_references(nil), do: []

  defp job_references(encoded) do
    case JobLedger.decode(encoded) do
      {:ok, ledger} -> JobLedger.references(ledger)
      {:error, :invalid_job_ledger} -> []
    end
  end

  @spec file_change_references(term()) :: [Reference.t()]
  defp file_change_references(encoded) do
    case decode_file_changes(encoded) do
      {:ok, changes} -> Enum.flat_map(changes, &FileChange.references/1)
      {:error, :invalid_file_change} -> []
    end
  end

  @spec checklist_references(term()) :: [Reference.t()]
  defp checklist_references(nil), do: []

  defp checklist_references(encoded) do
    case Checklist.decode(encoded) do
      {:ok, checklist} -> Checklist.references(checklist)
      {:error, :invalid_checklist} -> []
    end
  end

  @spec checklist_archive_references(term()) :: [Reference.t()]
  defp checklist_archive_references(nil), do: []

  defp checklist_archive_references(encoded) do
    case ChecklistArchive.decode(encoded) do
      {:ok, archive} -> ChecklistArchive.references(archive)
      {:error, :invalid_checklist_archive} -> []
    end
  end

  @spec canonical_references([Reference.t()]) :: [Reference.t()]
  defp canonical_references(references) do
    references |> Enum.uniq_by(& &1.token) |> Enum.sort_by(& &1.token)
  end

  @spec pin_candidate(String.t(), String.t(), [Reference.t()], keyword()) ::
          {:ok, GenServer.server() | nil} | {:error, term()}
  defp pin_candidate(id, generation, references, opts) do
    with {:ok, store} <- artifact_store_for_reconciliation(id, references, opts),
         :ok <- pin_snapshot(store, generation, references) do
      {:ok, store}
    end
  catch
    :exit, reason -> {:error, {:artifact_store_unavailable, reason}}
  end

  @spec pin_snapshot(GenServer.server() | nil, String.t(), [Reference.t()]) ::
          :ok | {:error, term()}
  defp pin_snapshot(_store, _generation, []), do: :ok

  defp pin_snapshot(store, generation, references),
    do: ArtifactStore.pin(store, {:snapshot, generation}, references)

  @spec finish_committed_snapshot(String.t(), GenServer.server() | nil, String.t(), [
          Reference.t()
        ]) :: :ok
  defp finish_committed_snapshot(id, store, generation, references) do
    result = repair_snapshot_ownership(store, generation, references)
    log_release_failure(id, generation, result)
  catch
    :exit, reason ->
      log_release_failure(id, generation, {:error, {:artifact_store_unavailable, reason}})
  end

  @spec repair_snapshot_ownership(GenServer.server() | nil, String.t() | nil, [Reference.t()]) ::
          :ok | {:error, term()}
  defp repair_snapshot_ownership(nil, _generation, []), do: :ok

  defp repair_snapshot_ownership(store, generation, []) do
    ArtifactStore.reconcile_snapshot_pins(store, generation)
  end

  defp repair_snapshot_ownership(store, generation, references) do
    with :ok <-
           ArtifactStore.pin(store, {:snapshot, generation}, references, transfer_delivery: true) do
      ArtifactStore.reconcile_snapshot_pins(store, generation)
    end
  end

  @spec log_release_failure(String.t(), String.t(), :ok | {:error, term()}) :: :ok
  defp log_release_failure(_id, _generation, :ok), do: :ok

  defp log_release_failure(id, generation, {:error, reason}) do
    Minga.Log.warning(
      :agent,
      "[SessionStore] retained ownership leak for #{id} generation #{generation}: #{inspect(reason)}"
    )

    :ok
  end

  @spec release_failed_candidate(
          String.t(),
          GenServer.server() | nil,
          String.t() | nil,
          String.t()
        ) :: :ok
  defp release_failed_candidate(_id, nil, _previous, _candidate), do: :ok
  defp release_failed_candidate(_id, _store, generation, generation), do: :ok

  defp release_failed_candidate(id, store, _previous, candidate) do
    result = ArtifactStore.release(store, {:snapshot, candidate})
    log_release_failure(id, candidate, result)
  catch
    :exit, reason ->
      log_release_failure(id, candidate, {:error, {:artifact_store_unavailable, reason}})
  end

  @spec ensure_artifact_store(String.t(), keyword()) ::
          {:ok, GenServer.server()} | {:error, term()}
  defp ensure_artifact_store(id, opts) do
    case Keyword.fetch(opts, :artifact_runtime) do
      {:ok, runtime} -> ArtifactStores.ensure_record(id, runtime)
      :error -> ArtifactStores.ensure_record(id)
    end
  end

  @spec put_folder_commit_pending(map(), String.t() | nil) :: map()
  defp put_folder_commit_pending(conversation, token) when is_binary(token) and token != "",
    do: Map.put(conversation, "folder_commit_pending", token)

  defp put_folder_commit_pending(conversation, _token), do: conversation

  @spec put_move_tokens(map(), session_data(), map() | nil, keyword()) :: map()
  defp put_move_tokens(conversation, data, prev_conv, opts) do
    pending? = is_binary(Keyword.get(opts, :folder_commit_pending))
    write_only? = is_binary(Keyword.get(opts, :folder_rollback_write_token))

    interrupted? =
      match?({:unavailable, {:interrupted_move, _, _}}, Map.get(data, :working_folder))

    rolled_back = Keyword.get(opts, :rolled_back_move_token)
    settled = Keyword.get(opts, :supersede_folder_rollback)

    cond do
      pending? or interrupted? or write_only? ->
        clear_move_tokens(conversation)

      is_binary(rolled_back) and rolled_back != "" ->
        conversation
        |> Map.delete("settled_move_token")
        |> Map.put("rolled_back_move_token", rolled_back)

      is_binary(settled) and settled != "" ->
        conversation
        |> Map.delete("rolled_back_move_token")
        |> Map.put("settled_move_token", settled)

      true ->
        carry_previous_move_tokens(conversation, prev_conv)
    end
  end

  @spec clear_move_tokens(map()) :: map()
  defp clear_move_tokens(conversation) do
    conversation
    |> Map.delete("settled_move_token")
    |> Map.delete("rolled_back_move_token")
  end

  @spec carry_previous_move_tokens(map(), map() | nil) :: map()
  defp carry_previous_move_tokens(conversation, %{} = prev_conv) do
    if same_move_folder_root?(
         Map.get(prev_conv, "working_folder"),
         Map.get(conversation, "working_folder")
       ) do
      conversation
      |> maybe_carry_move_token(prev_conv, "settled_move_token")
      |> maybe_carry_move_token(prev_conv, "rolled_back_move_token")
    else
      clear_move_tokens(conversation)
    end
  end

  defp carry_previous_move_tokens(conversation, _prev_conv), do: clear_move_tokens(conversation)

  @spec same_move_folder_root?(term(), term()) :: boolean()
  defp same_move_folder_root?(folder, folder), do: true

  defp same_move_folder_root?(
         %{"kind" => prev_kind, "root" => root},
         %{"kind" => next_kind, "root" => root}
       )
       when prev_kind in ["folder", "project"] and next_kind in ["folder", "project"] and
              is_binary(root) and root != "",
       do: true

  defp same_move_folder_root?(_prev, _next), do: false

  @spec maybe_carry_move_token(map(), map(), String.t()) :: map()
  defp maybe_carry_move_token(conversation, prev_conv, key) do
    case Map.get(prev_conv, key) do
      token when is_binary(token) and token != "" -> Map.put(conversation, key, token)
      _other -> Map.delete(conversation, key)
    end
  end

  @move_token_opt_keys [
    :folder_commit_pending,
    :supersede_folder_rollback,
    :rolled_back_move_token,
    :folder_rollback_write_token,
    :expected_rollback_token
  ]

  @spec validate_artifact_opts(term(), [atom()]) :: :ok | {:error, :invalid_artifact_options}
  defp validate_artifact_opts(opts, extra_keys \\ []) do
    allowed = [:artifact_runtime, :fault_injector | extra_keys]

    if Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == [] and
         boolean_opt?(opts, :confirm_queue_commit) and
         boolean_opt?(opts, :keep_folder_rollback) and
         boolean_opt?(opts, :ignore_folder_rollback) and
         Enum.all?(@move_token_opt_keys, &valid_pending_token?(Keyword.get(opts, &1))) and
         valid_transfer_manifest?(Keyword.get(opts, :transfer_manifest)) and
         valid_destination_binding?(Keyword.get(opts, :destination_binding)) do
      :ok
    else
      {:error, :invalid_artifact_options}
    end
  end

  @spec boolean_opt?(keyword(), atom()) :: boolean()
  defp boolean_opt?(opts, key), do: is_boolean(Keyword.get(opts, key, false))

  @spec valid_pending_token?(term()) :: boolean()
  defp valid_pending_token?(nil), do: true
  defp valid_pending_token?(token) when is_binary(token), do: token != ""
  defp valid_pending_token?(_other), do: false

  @spec valid_transfer_manifest?(term()) :: boolean()
  defp valid_transfer_manifest?(nil), do: true

  defp valid_transfer_manifest?(%{source_dir: src, target_dir: dst, entries: entries} = manifest)
       when is_binary(src) and src != "" and is_binary(dst) and dst != "" and is_list(entries) do
    Enum.all?(entries, &is_binary/1) and
      valid_optional_target_identity?(Map.get(manifest, :target_identity))
  end

  defp valid_transfer_manifest?(_other), do: false

  @spec valid_destination_binding?(term()) :: boolean()
  defp valid_destination_binding?(nil), do: true

  defp valid_destination_binding?(%{target_dir: dst} = binding)
       when is_binary(dst) and dst != "" do
    src = Map.get(binding, :source_dir)

    (is_nil(src) or (is_binary(src) and src != "")) and
      valid_optional_target_identity?(Map.get(binding, :target_identity))
  end

  defp valid_destination_binding?(_other), do: false

  @spec valid_optional_target_identity?(term()) :: boolean()
  defp valid_optional_target_identity?(nil), do: true

  defp valid_optional_target_identity?({dev, rdev, ino, type})
       when is_integer(dev) and is_integer(rdev) and is_integer(ino) and
              type in [:directory, :regular, :symlink, :other],
       do: true

  defp valid_optional_target_identity?(_other), do: false

  @spec fault_injector(keyword()) :: FaultInjector.t()
  defp fault_injector(opts), do: Keyword.get(opts, :fault_injector)

  @spec read_record_for_write(String.t(), String.t(), keyword()) ::
          {:ok, map(), writable_record_facts()} | {:error, term()}
  defp read_record_for_write(path, id, opts) do
    case read_durable_record(path, opts, :write) do
      {:ok, data} ->
        with {:ok, facts} <- previous_record_authority(data, id), do: {:ok, data, facts}

      {:error, :enoent} ->
        {:ok, %{}, @empty_writable_facts}

      {:error, _reason} = error ->
        error
    end
  end

  # A display-only legacy record may authorize a write without being recoverable.
  @spec previous_record_authority(map(), String.t()) ::
          {:ok, writable_record_facts()} | {:error, term()}
  defp previous_record_authority(data, id) do
    case Map.get(data, "version") do
      version when version in [nil, 1] ->
        with {:ok, {0, nil}} <- decode_presentation(data),
             true <- valid_legacy_authority?(data, id),
             %{} <- deserialize_legacy(data) do
          {:ok, @empty_writable_facts}
        else
          {:error, _reason} = error -> error
          _invalid -> {:error, :invalid_session_record}
        end

      _version ->
        decode_record_facts(data, id)
    end
  rescue
    _error -> {:error, :invalid_session_record}
  end

  @spec valid_legacy_authority?(map(), String.t()) :: boolean()
  defp valid_legacy_authority?(
         %{"id" => id, "timestamp" => timestamp, "messages" => messages} = data,
         id
       ) do
    non_empty_string?(id) and not Map.has_key?(data, "artifact_generation") and
      valid_timestamp?(timestamp) and valid_legacy_messages?(messages) and
      valid_legacy_branches?(Map.get(data, "branches", []))
  end

  defp valid_legacy_authority?(_data, _id), do: false

  @spec valid_legacy_messages?(term()) :: boolean()
  defp valid_legacy_messages?(messages) when is_list(messages),
    do: Enum.all?(messages, &valid_snapshot_message?(&1, @legacy_version))

  defp valid_legacy_messages?(_messages), do: false

  @spec valid_legacy_branches?(term()) :: boolean()
  defp valid_legacy_branches?(nil), do: true

  defp valid_legacy_branches?(branches) when is_list(branches) do
    Enum.all?(branches, fn
      %{"name" => name, "created_at" => created_at, "messages" => messages} ->
        non_empty_string?(name) and valid_timestamp?(created_at) and
          valid_legacy_messages?(messages)

      _invalid ->
        false
    end)
  end

  defp valid_legacy_branches?(_branches), do: false

  @spec read_durable_record(String.t(), keyword(), :read | :write) ::
          {:ok, map()} | {:error, term()}
  defp read_durable_record(path, opts, mode \\ :read) do
    with :ok <- FaultInjector.run(fault_injector(opts), :before_session_snapshot_recovery_sync),
         :ok <- sync_existing_directory(Path.dirname(path), synchronous_mode(opts)) do
      decode_effective_record(path, opts, mode)
    end
  end

  @spec decode_effective_record(String.t(), keyword(), :read | :write) ::
          {:ok, map()} | {:error, term()}
  defp decode_effective_record(path, opts, mode \\ :read) do
    if Keyword.get(opts, :ignore_folder_rollback, false) do
      read_and_decode_primary(path)
    else
      active_move_token =
        Keyword.get(opts, :folder_commit_pending) ||
          Keyword.get(opts, :supersede_folder_rollback) ||
          Keyword.get(opts, :rolled_back_move_token) ||
          Keyword.get(opts, :folder_rollback_write_token)

      resolve_effective_record(path, active_move_token, mode)
    end
  end

  @spec resolve_effective_record(String.t(), String.t() | nil, :read | :write) ::
          {:ok, map()} | {:error, term()}
  defp resolve_effective_record(path, active_move_token, mode) do
    rollback_path = folder_rollback_path_for_record(path)
    ctx = %{session_id: Path.basename(path, ".json"), rollback_path: rollback_path}

    case read_and_decode_primary(path) do
      {:ok, primary} ->
        resolve_against_rollback(primary, ctx, active_move_token, mode)

      {:error, :enoent} ->
        case read_rollback_record(ctx, :any, active_move_token, mode, nil) do
          {:ok, record} -> {:ok, record}
          :no_rollback -> {:error, :enoent}
          {:error, _reason} = err -> err
        end

      {:error, _reason} = primary_err ->
        primary_err
    end
  end

  @spec resolve_against_rollback(map(), map(), String.t() | nil, :read | :write) ::
          {:ok, map()} | {:error, term()}
  defp resolve_against_rollback(primary, ctx, active_move_token, mode) do
    case folder_commit_pending_token(primary) do
      nil ->
        resolve_non_pending_primary(primary, ctx, active_move_token, mode)

      token ->
        case read_rollback_record(ctx, token, active_move_token, mode, primary) do
          {:ok, record} -> {:ok, record}
          :no_rollback -> recover_missing_pending_rollback(primary, ctx, mode)
          {:error, _reason} = err -> err
        end
    end
  end

  @spec recover_missing_pending_rollback(map(), map(), :read | :write) ::
          {:ok, map()} | {:error, term()}
  defp recover_missing_pending_rollback(primary, ctx, mode) do
    info = pending_primary_interrupted_info(primary)

    case mode do
      :write -> {:error, {:interrupted_folder_transfer, info}}
      :read -> {:ok, put_interrupted_move_folder(primary, info, ctx)}
    end
  end

  @spec pending_primary_interrupted_info(map()) :: %{
          source_dir: String.t() | nil,
          target_dir: String.t(),
          entries: [String.t()]
        }
  defp pending_primary_interrupted_info(primary) do
    %{source_dir: nil, target_dir: primary_working_folder_root(primary) || "", entries: []}
  end

  @spec resolve_non_pending_primary(map(), map(), String.t() | nil, :read | :write) ::
          {:ok, map()} | {:error, term()}
  defp resolve_non_pending_primary(primary, ctx, active_move_token, mode) do
    case read_transfer_pending_for_primary(ctx.rollback_path, primary, active_move_token) do
      :none ->
        {:ok, primary}

      {:interrupted, info} when mode == :write ->
        {:error, {:interrupted_folder_transfer, info}}

      {:interrupted, info} when mode == :read ->
        {:ok, put_interrupted_move_folder(primary, info, ctx)}

      {:error, _reason} = err ->
        err
    end
  end

  @spec read_transfer_pending_for_primary(String.t(), map(), String.t() | nil) ::
          :none | {:interrupted, map()} | {:error, term()}
  defp read_transfer_pending_for_primary(rollback_path, primary, active_move_token) do
    case File.read(rollback_path) do
      {:ok, json} -> check_transfer_pending_envelope(json, primary, active_move_token)
      {:error, :enoent} -> :none
      {:error, _reason} = error -> error
    end
  end

  @spec check_transfer_pending_envelope(String.t(), map(), String.t() | nil) ::
          :none | {:interrupted, map()} | {:error, term()}
  defp check_transfer_pending_envelope(json, primary, active_move_token) do
    case decode_json(json) do
      {:ok, %{"rollback_token" => token} = envelope} ->
        evaluate_rollback_envelope_for_primary(envelope, token, primary, active_move_token)

      {:ok, _envelope} ->
        :none

      {:error, _reason} = error ->
        error
    end
  end

  @spec evaluate_rollback_envelope_for_primary(map(), String.t(), map(), String.t() | nil) ::
          :none | {:interrupted, map()}
  defp evaluate_rollback_envelope_for_primary(_envelope, token, _primary, token), do: :none

  defp evaluate_rollback_envelope_for_primary(envelope, token, primary, active_move_token) do
    if primary_rolled_back_move_token(primary) == token do
      :none
    else
      evaluate_unrolled_rollback_envelope(envelope, token, primary, active_move_token)
    end
  end

  @spec evaluate_unrolled_rollback_envelope(map(), String.t(), map(), String.t() | nil) ::
          :none | {:interrupted, map()}
  defp evaluate_unrolled_rollback_envelope(
         %{"rollback_in_progress" => true} = envelope,
         _token,
         primary,
         _active_move_token
       ) do
    {:interrupted, checkpoint_interrupted_info(envelope, primary)}
  end

  defp evaluate_unrolled_rollback_envelope(
         %{"transfer_pending" => %{"source_dir" => src, "target_dir" => dst} = info} = envelope,
         token,
         primary,
         _active_move_token
       )
       when is_binary(src) and is_binary(dst) do
    expected_identity =
      Map.get(info, "target_identity") ||
        get_in(envelope, ["destination_binding", "target_identity"])

    if primary_settled_move_token(primary) == token and
         primary_working_folder_complete?(primary, dst) and
         matching_destination_identity?(dst, expected_identity) do
      :none
    else
      {:interrupted, normalize_transfer_pending(info)}
    end
  end

  defp evaluate_unrolled_rollback_envelope(
         %{"destination_binding" => %{"target_dir" => dst} = binding} = envelope,
         token,
         primary,
         _active_move_token
       )
       when is_binary(dst) do
    if primary_working_folder_complete?(primary, dst) do
      if primary_settled_move_token(primary) == token and
           matching_destination_identity?(dst, Map.get(binding, "target_identity")) do
        :none
      else
        {:interrupted, checkpoint_interrupted_info(envelope, primary)}
      end
    else
      :none
    end
  end

  defp evaluate_unrolled_rollback_envelope(_envelope, _token, _primary, _active_move_token),
    do: :none

  @spec checkpoint_interrupted_info(map(), map() | nil) :: %{
          source_dir: String.t() | nil,
          target_dir: String.t(),
          entries: [String.t()]
        }
  defp checkpoint_interrupted_info(
         %{"transfer_pending" => %{"source_dir" => src, "target_dir" => dst} = info},
         _primary
       )
       when is_binary(src) and is_binary(dst),
       do: normalize_transfer_pending(info)

  defp checkpoint_interrupted_info(
         %{"destination_binding" => %{"target_dir" => dst} = binding},
         _primary
       )
       when is_binary(dst) do
    %{
      source_dir: Map.get(binding, "source_dir"),
      target_dir: dst,
      entries: []
    }
  end

  defp checkpoint_interrupted_info(envelope, primary) do
    fallback_dir =
      primary_working_folder_root(primary) ||
        primary_working_folder_root(decode_previous_json(envelope)) || ""

    %{source_dir: fallback_dir, target_dir: fallback_dir, entries: []}
  end

  @spec primary_working_folder_root(map() | nil) :: String.t() | nil
  defp primary_working_folder_root(nil), do: nil

  defp primary_working_folder_root(data) do
    case record_conversation(data) do
      %{"working_folder" => %{"root" => root}} when is_binary(root) -> root
      _other -> nil
    end
  end

  @spec decode_previous_json(map()) :: map() | nil
  defp decode_previous_json(%{"previous_json" => prev_json}) when is_binary(prev_json) do
    case decode_primary_json(prev_json) do
      {:ok, record} -> record
      {:error, _reason} -> nil
    end
  end

  defp decode_previous_json(_envelope), do: nil

  @spec primary_settled_move_token(map()) :: String.t() | nil
  defp primary_settled_move_token(data) do
    case record_conversation(data) do
      %{"settled_move_token" => token} when is_binary(token) and token != "" -> token
      _other -> nil
    end
  end

  @spec primary_rolled_back_move_token(map()) :: String.t() | nil
  defp primary_rolled_back_move_token(data) do
    case record_conversation(data) do
      %{"rolled_back_move_token" => token} when is_binary(token) and token != "" -> token
      _other -> nil
    end
  end

  @spec primary_working_folder_complete?(map(), String.t()) :: boolean()
  defp primary_working_folder_complete?(data, target_dir) do
    case record_conversation(data) do
      %{"working_folder" => %{"kind" => kind, "root" => ^target_dir}}
      when kind != "interrupted_move" ->
        true

      _other ->
        false
    end
  end

  @spec matching_destination_identity?(String.t(), term()) :: boolean()
  defp matching_destination_identity?(dst, nil) do
    match?({:ok, ^dst}, Minga.Project.Root.canonical_path(dst)) and
      match?({:ok, %File.Stat{type: :directory}}, File.lstat(dst))
  end

  defp matching_destination_identity?(dst, encoded_id) do
    with {:ok, expected_id} <- decode_identity(encoded_id),
         {:ok, ^dst} <- Minga.Project.Root.canonical_path(dst),
         {:ok, %File.Stat{type: :directory} = stat} <- File.lstat(dst) do
      Minga.Core.FileIdentity.from_stat(stat) == expected_id
    else
      _changed -> false
    end
  end

  @spec decode_identity(term()) :: {:ok, Minga.Core.FileIdentity.t()} | :error
  defp decode_identity([dev, rdev, ino, type])
       when is_integer(dev) and is_integer(rdev) and is_integer(ino) and
              type in ["directory", "regular", "symlink", "other"] do
    {:ok, {dev, rdev, ino, String.to_existing_atom(type)}}
  end

  defp decode_identity(_other), do: :error

  @spec read_and_decode_primary(String.t()) :: {:ok, map()} | {:error, term()}
  defp read_and_decode_primary(path) do
    with {:ok, json} <- File.read(path) do
      decode_primary_json(json)
    end
  end

  @spec decode_primary_json(String.t()) :: {:ok, map()} | {:error, term()}
  defp decode_primary_json(json) do
    case decode_json(json) do
      {:ok, data} when is_map(data) -> {:ok, data}
      {:ok, _other} -> {:error, :invalid_session_record}
      {:error, _reason} = error -> error
    end
  end

  @spec read_rollback_record(
          map(),
          String.t() | :any,
          String.t() | nil,
          :read | :write,
          map() | nil
        ) ::
          {:ok, map()} | :no_rollback | {:error, term()}
  defp read_rollback_record(ctx, expected_token, active_move_token, mode, primary) do
    case File.read(ctx.rollback_path) do
      {:ok, json} ->
        decode_rollback_envelope(json, expected_token, active_move_token, mode, primary, ctx)

      {:error, :enoent} ->
        :no_rollback

      {:error, _reason} = error ->
        error
    end
  end

  @spec decode_rollback_envelope(
          String.t(),
          String.t() | :any,
          String.t() | nil,
          :read | :write,
          map() | nil,
          map()
        ) :: {:ok, map()} | :no_rollback | {:error, term()}
  defp decode_rollback_envelope(json, expected_token, active_move_token, mode, primary, ctx) do
    case decode_json(json) do
      {:ok, %{"rollback_token" => token} = envelope} ->
        if expected_token == :any or expected_token == token do
          extract_rollback_payload(envelope, active_move_token == token, mode, primary, ctx)
        else
          :no_rollback
        end

      {:ok, _other} ->
        {:error, :invalid_session_record}

      {:error, _reason} = error ->
        error
    end
  end

  @spec extract_rollback_payload(map(), boolean(), :read | :write, map() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  defp extract_rollback_payload(
         %{"rollback_in_progress" => true} = envelope,
         false,
         mode,
         primary,
         ctx
       ) do
    info = checkpoint_interrupted_info(envelope, primary)

    case mode do
      :write -> {:error, {:interrupted_folder_transfer, info}}
      :read -> recover_interrupted_transfer_record(envelope, info, primary, ctx)
    end
  end

  defp extract_rollback_payload(
         %{"transfer_pending" => %{"source_dir" => src, "target_dir" => dst} = info} = envelope,
         false,
         mode,
         primary,
         ctx
       )
       when is_binary(src) and is_binary(dst) do
    normalized = normalize_transfer_pending(info)

    case mode do
      :write ->
        {:error, {:interrupted_folder_transfer, normalized}}

      :read ->
        recover_interrupted_transfer_record(envelope, normalized, primary, ctx)
    end
  end

  defp extract_rollback_payload(
         %{"no_previous_record" => true},
         _ignore_transfer_pending,
         _mode,
         _primary,
         _ctx
       ),
       do: {:error, :enoent}

  defp extract_rollback_payload(
         %{"previous_json" => prev_json},
         _ignore_transfer_pending,
         _mode,
         _primary,
         _ctx
       )
       when is_binary(prev_json),
       do: decode_primary_json(prev_json)

  defp extract_rollback_payload(_other, _ignore_transfer_pending, _mode, _primary, _ctx),
    do: {:error, :invalid_session_record}

  @spec recover_interrupted_transfer_record(map(), map(), map() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  defp recover_interrupted_transfer_record(%{"previous_json" => prev_json}, info, _primary, ctx)
       when is_binary(prev_json) do
    with {:ok, prev_record} <- decode_primary_json(prev_json) do
      {:ok, put_interrupted_move_folder(prev_record, info, ctx)}
    end
  end

  defp recover_interrupted_transfer_record(
         %{"no_previous_record" => true},
         info,
         %{} = primary,
         ctx
       ),
       do: {:ok, put_interrupted_move_folder(primary, info, ctx)}

  defp recover_interrupted_transfer_record(%{"no_previous_record" => true}, info, nil, ctx),
    do: {:ok, synthetic_interrupted_record(ctx.session_id, ctx.rollback_path, info)}

  defp recover_interrupted_transfer_record(_envelope, info, _primary, _ctx),
    do: {:error, {:interrupted_folder_transfer, info}}

  @spec put_interrupted_move_folder(
          map(),
          %{source_dir: String.t() | nil, target_dir: String.t()},
          map()
        ) :: map()
  defp put_interrupted_move_folder(record, info, ctx) do
    folder_entry = recovery_folder_entry(info)

    case record do
      %{"version" => @envelope_version, "conversation" => nil} ->
        synthetic = synthetic_interrupted_record(ctx.session_id, ctx.rollback_path, info)
        Map.put(record, "conversation", synthetic)

      %{"version" => @envelope_version, "conversation" => %{} = conversation} ->
        updated_conv =
          conversation
          |> Map.delete("folder_commit_pending")
          |> Map.delete("settled_move_token")
          |> Map.delete("rolled_back_move_token")
          |> Map.put("working_folder", folder_entry)

        Map.put(record, "conversation", updated_conv)

      %{} ->
        record
        |> Map.delete("folder_commit_pending")
        |> Map.delete("settled_move_token")
        |> Map.delete("rolled_back_move_token")
        |> Map.put("working_folder", folder_entry)
    end
  end

  @spec recovery_folder_entry(%{source_dir: String.t() | nil, target_dir: String.t()}) :: map()
  defp recovery_folder_entry(%{source_dir: src, target_dir: dst})
       when is_binary(src) and src != "",
       do: %{"kind" => "interrupted_move", "root" => src, "target" => dst}

  defp recovery_folder_entry(%{target_dir: dst}),
    do: %{"kind" => "uncertain_move", "root" => dst}

  @spec synthetic_interrupted_record(String.t(), String.t(), %{
          source_dir: String.t() | nil,
          target_dir: String.t()
        }) :: map()
  defp synthetic_interrupted_record(session_id, rollback_path, info) do
    timestamp = rollback_iso_timestamp(rollback_path)

    %{
      "version" => @version,
      "id" => session_id,
      "timestamp" => timestamp,
      "last_message_at" => timestamp,
      "title" => "Interrupted folder move",
      "model_name" => "unknown",
      "provider_name" => "unknown",
      "selection_intent" => %{"model" => "unknown", "provider" => "unknown"},
      "messages" => [],
      "message_ids" => [],
      "branches" => [],
      "pinned_ids" => [],
      "usage" => %{
        "input" => 0,
        "output" => 0,
        "cache_read" => 0,
        "cache_write" => 0,
        "cost" => 0
      },
      "continuation" => ContinuationCodec.encode(Continuation.new()),
      "artifact_generation" => snapshot_generation([]),
      "working_folder" => recovery_folder_entry(info)
    }
  end

  @spec rollback_iso_timestamp(String.t()) :: String.t()
  defp rollback_iso_timestamp(rollback_path) do
    with {:ok, %{mtime: mtime}} <- File.stat(rollback_path, time: :posix),
         {:ok, dt} <- DateTime.from_unix(mtime) do
      DateTime.to_iso8601(dt)
    else
      _fallback -> DateTime.to_iso8601(DateTime.utc_now())
    end
  end

  @spec normalize_transfer_pending(map()) :: %{
          source_dir: String.t(),
          target_dir: String.t(),
          entries: [String.t()]
        }
  defp normalize_transfer_pending(%{"source_dir" => src, "target_dir" => dst} = info) do
    %{
      source_dir: src,
      target_dir: dst,
      entries: Map.get(info, "entries", [])
    }
  end

  @spec folder_commit_pending_token(map()) :: String.t() | nil
  defp folder_commit_pending_token(data) do
    case record_conversation(data) do
      %{"folder_commit_pending" => token} when is_binary(token) and token != "" -> token
      _other -> nil
    end
  end

  @spec folder_rollback_path_for_record(String.t()) :: String.t()
  defp folder_rollback_path_for_record(path) do
    path
    |> Path.dirname()
    |> Path.join(".folder_rollback")
    |> Path.join(Path.basename(path))
  end

  @spec decode_record_facts(map(), String.t()) :: {:ok, record_facts()} | {:error, term()}
  defp decode_record_facts(data, id) do
    with {:ok, {_revision, draft} = presentation} <- decode_presentation(data) do
      validate_record_facts(data, id, presentation, draft_references(draft))
    end
  rescue
    _error -> {:error, :invalid_session_record}
  end

  # Encoding supplies the presentation already validated by the reader or draft codec.
  @spec validate_record_facts(map(), String.t(), presentation(), [Reference.t()]) ::
          {:ok, record_facts()} | {:error, term()}
  defp validate_record_facts(data, id, presentation, draft_references) do
    with {:ok, session, conversation_references} <- decode_record_conversation(data, id),
         references = snapshot_references(data, conversation_references, draft_references),
         {:ok, generation} <- artifact_authority(data, references) do
      {:ok,
       %{presentation: presentation, conversation: session, artifacts: {generation, references}}}
    end
  rescue
    _error -> {:error, :invalid_session_record}
  end

  @spec decode_record_conversation(map(), String.t()) ::
          {:ok, session_data() | :no_conversation, [Reference.t()]} | {:error, term()}
  defp decode_record_conversation(
         %{"version" => @envelope_version, "id" => id, "conversation" => conversation} = record,
         id
       )
       when map_size(record) == 5 do
    if non_empty_string?(id) and valid_generation?(record["artifact_generation"]) do
      decode_envelope_conversation(conversation, id)
    else
      {:error, :invalid_session_record}
    end
  end

  defp decode_record_conversation(%{"version" => @envelope_version}, _id),
    do: {:error, :invalid_session_record}

  defp decode_record_conversation(record, id) do
    with {:ok, session} <- load_versioned_record(record, id) do
      {:ok, session, conversation_references(record)}
    end
  end

  @spec decode_envelope_conversation(term(), String.t()) ::
          {:ok, session_data() | :no_conversation, [Reference.t()]} | {:error, term()}
  defp decode_envelope_conversation(nil, _id), do: {:ok, :no_conversation, []}

  defp decode_envelope_conversation(%{"presentation" => _draft}, _id),
    do: {:error, :invalid_draft_snapshot}

  defp decode_envelope_conversation(conversation, id) when is_map(conversation) do
    with {:ok, session} <- load_versioned_record(conversation, id),
         references = conversation_references(conversation),
         {:ok, _generation} <- artifact_authority(conversation, references) do
      {:ok, session, references}
    end
  end

  defp decode_envelope_conversation(_invalid, _id), do: {:error, :invalid_session_record}

  @spec artifact_authority(map(), [Reference.t()]) ::
          {:ok, String.t() | nil} | {:error, :invalid_session_record}
  defp artifact_authority(
         %{"version" => version, "artifact_generation" => generation},
         references
       )
       when version in [3, 5, @version, @envelope_version] do
    if generation == snapshot_generation(references),
      do: {:ok, generation},
      else: {:error, :invalid_session_record}
  end

  defp artifact_authority(%{"version" => version} = data, references) when version in [2, 3, 4] do
    case {Map.has_key?(data, "artifact_generation"), references} do
      {false, []} -> {:ok, nil}
      _other -> {:error, :invalid_session_record}
    end
  end

  @spec valid_generation?(term()) :: boolean()
  defp valid_generation?(generation) when is_binary(generation),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, generation)

  defp valid_generation?(_generation), do: false

  @doc """
  Establishes manager-owned remote session identity.

  Existing canonical identity wins over legacy transcript identity and the candidate. A new identity is persisted before it is returned.
  """
  @spec establish_remote_token(String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  def establish_remote_token(session_id, candidate, config_dir \\ nil)
      when is_binary(session_id) and is_binary(candidate) do
    path = Path.join(remote_tokens_dir(config_dir), "#{session_id}.json")

    case read_remote_token(path, {:error, :invalid_remote_token_record}) do
      {:ok, token} -> {:ok, token}
      :missing -> establish_missing_remote_token(path, session_id, candidate, config_dir)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec establish_missing_remote_token(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  defp establish_missing_remote_token(path, session_id, candidate, config_dir) do
    with {:ok, token} <- new_remote_token(session_id, candidate, config_dir),
         :ok <- atomic_write_private(path, encode_remote_token(token)) do
      {:ok, token}
    end
  end

  @spec new_remote_token(String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  defp new_remote_token(session_id, candidate, config_dir) do
    case load_legacy_remote_token(session_id, config_dir) do
      {:ok, token} -> {:ok, token}
      :missing -> {:ok, candidate}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec remote_tokens_dir(String.t() | nil) :: String.t()
  defp remote_tokens_dir(config_dir) do
    Path.join(sessions_dir(config_dir), ".remote_tokens")
  end

  @spec load_legacy_remote_token(String.t(), String.t() | nil) :: remote_token_result()
  defp load_legacy_remote_token(session_id, config_dir) do
    path = Path.join(sessions_dir(config_dir), "#{session_id}.json")
    read_remote_token(path, :missing)
  end

  @spec read_remote_token(String.t(), :missing | {:error, term()}) :: remote_token_result()
  defp read_remote_token(path, missing_record) do
    with {:ok, json} <- File.read(path),
         {:ok, data} when is_map(data) <- decode_json(json) do
      case record_conversation(data) do
        %{"remote_token" => token} when is_binary(token) -> {:ok, token}
        _ -> missing_record
      end
    else
      {:ok, _other} -> missing_record
      {:error, :enoent} -> :missing
      {:error, reason} -> {:error, reason}
    end
  end

  @spec encode_remote_token(String.t()) :: String.t()
  defp encode_remote_token(token), do: JSON.encode!(%{"remote_token" => token})

  @doc """
  Loads a versioned, lossless session snapshot.

  Legacy display-only records are rejected until the caller explicitly uses
  `load_legacy/2`; unknown future versions are never guessed.
  """
  @spec load(String.t(), String.t() | nil) :: {:ok, session_data()} | {:error, term()}
  def load(session_id, config_dir \\ nil) when is_binary(session_id),
    do: load(session_id, config_dir, [])

  @doc "Loads a session and reconciles retained snapshot pin generations."
  @spec load(String.t(), String.t() | nil, keyword()) ::
          {:ok, session_data()} | {:error, term()}
  def load(session_id, config_dir, opts) when is_binary(session_id) and is_list(opts) do
    case load_recoverable(session_id, config_dir, opts) do
      {:ok, :draft_only} -> {:error, :enoent}
      result -> result
    end
  end

  @doc "Stages a durable rollback checkpoint before replacing the conversation's folder on disk."
  @spec stage_folder_rollback(String.t(), String.t() | nil, keyword()) ::
          {:ok, {:staged | :already_staged, String.t()}} | {:error, term()}
  def stage_folder_rollback(session_id, config_dir \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_presentation_id(session_id),
         :ok <- validate_artifact_opts(opts, [:transfer_manifest, :destination_binding]) do
      with_record_workflow(path, fn ->
        write_folder_rollback_checkpoint(
          path,
          Keyword.get(opts, :transfer_manifest),
          Keyword.get(opts, :destination_binding),
          synchronous_mode(opts)
        )
      end)
    end
  end

  @doc "Persists rollback-in-progress state on the checkpoint before reversing transferred files or restoring the prior folder."
  @spec mark_folder_rollback_in_progress(String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def mark_folder_rollback_in_progress(session_id, config_dir \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_presentation_id(session_id),
         :ok <- validate_artifact_opts(opts, [:expected_rollback_token]) do
      expected_token = Keyword.get(opts, :expected_rollback_token)

      with_record_workflow(path, fn ->
        persist_rollback_in_progress(
          path,
          expected_token,
          fault_injector(opts),
          synchronous_mode(opts)
        )
      end)
    end
  end

  @doc "Clears the pending file-transfer flag from a staged rollback checkpoint after all files return cleanly to scratch."
  @spec clear_folder_transfer_pending(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def clear_folder_transfer_pending(session_id, config_dir \\ nil) when is_binary(session_id) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_presentation_id(session_id) do
      with_record_workflow(path, fn ->
        drop_transfer_pending_from_checkpoint(path, synchronous_mode([]))
      end)
    end
  end

  @doc "Removes any staged folder rollback checkpoint once the folder transition is settled."
  @spec clear_folder_rollback(String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def clear_folder_rollback(session_id, config_dir \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_presentation_id(session_id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn ->
        remove_folder_rollback_file(path, opts, synchronous_mode(opts))
      end)
    end
  end

  @spec persist_rollback_in_progress(
          String.t(),
          String.t() | nil,
          FaultInjector.t(),
          :full | :off
        ) ::
          :ok | {:error, term()}
  defp persist_rollback_in_progress(path, expected_token, fault_injector, synchronous) do
    rollback_path = folder_rollback_path_for_record(path)

    with {:ok, json} <- File.read(rollback_path),
         {:ok, %{"rollback_token" => token} = envelope} when is_map(envelope) <-
           decode_json(json),
         :ok <- verify_expected_rollback_token(token, expected_token),
         :ok <- FaultInjector.run(fault_injector, :before_folder_rollback_mark) do
      updated = Map.put(envelope, "rollback_in_progress", true)

      case atomic_write_private_result(
             rollback_path,
             JSON.encode!(updated),
             nil,
             synchronous
           ) do
        {:ok, :durable} -> :ok
        {:error, reason, _phase} -> {:error, reason}
      end
    else
      {:ok, _other} -> {:error, :invalid_session_record}
      {:error, _reason} = error -> error
    end
  end

  @spec verify_expected_rollback_token(term(), String.t() | nil) ::
          :ok | {:error, :rollback_token_mismatch}
  defp verify_expected_rollback_token(token, nil) when is_binary(token) and token != "", do: :ok
  defp verify_expected_rollback_token(token, token) when is_binary(token) and token != "", do: :ok
  defp verify_expected_rollback_token(_token, _expected), do: {:error, :rollback_token_mismatch}

  @spec write_folder_rollback_checkpoint(String.t(), map() | nil, map() | nil, :full | :off) ::
          {:ok, {:staged | :already_staged, String.t()}} | {:error, term()}
  defp write_folder_rollback_checkpoint(
         path,
         transfer_manifest,
         destination_binding,
         synchronous
       ) do
    rollback_path = folder_rollback_path_for_record(path)

    case existing_pending_rollback_token(path, rollback_path) do
      {:ok, existing_token} ->
        maybe_attach_checkpoint_metadata(
          rollback_path,
          transfer_manifest,
          destination_binding,
          existing_token,
          synchronous
        )

      :create_new ->
        create_folder_rollback_checkpoint(
          path,
          rollback_path,
          transfer_manifest,
          destination_binding,
          synchronous
        )

      {:error, _reason} = error ->
        error
    end
  end

  @spec maybe_attach_checkpoint_metadata(
          String.t(),
          map() | nil,
          map() | nil,
          String.t(),
          :full | :off
        ) ::
          {:ok, {:already_staged, String.t()}} | {:error, term()}
  defp maybe_attach_checkpoint_metadata(_rollback_path, nil, nil, existing_token, _synchronous),
    do: {:ok, {:already_staged, existing_token}}

  defp maybe_attach_checkpoint_metadata(
         rollback_path,
         transfer_manifest,
         destination_binding,
         existing_token,
         synchronous
       ) do
    with {:ok, json} <- File.read(rollback_path),
         {:ok, envelope} when is_map(envelope) <- decode_json(json) do
      updated =
        envelope
        |> put_transfer_pending(transfer_manifest)
        |> put_destination_binding(destination_binding)

      case atomic_write_private_result(rollback_path, JSON.encode!(updated), nil, synchronous) do
        {:ok, :durable} -> {:ok, {:already_staged, existing_token}}
        {:error, reason, _phase} -> {:error, reason}
      end
    end
  end

  @spec create_folder_rollback_checkpoint(
          String.t(),
          String.t(),
          map() | nil,
          map() | nil,
          :full | :off
        ) ::
          {:ok, {:staged, String.t()}} | {:error, term()}
  defp create_folder_rollback_checkpoint(
         path,
         rollback_path,
         transfer_manifest,
         destination_binding,
         synchronous
       ) do
    token = new_folder_rollback_token()

    with {:ok, contents} <-
           previous_envelope_for_rollback(path, token, transfer_manifest, destination_binding),
         :ok <- ensure_private_dir(Path.dirname(rollback_path), synchronous),
         {:ok, :durable} <-
           atomic_write_private_result(rollback_path, contents, nil, synchronous) do
      {:ok, {:staged, token}}
    else
      {:error, reason, _phase} -> {:error, reason}
      {:error, _reason} = error -> error
    end
  end

  @spec existing_pending_rollback_token(String.t(), String.t()) ::
          {:ok, String.t()} | :create_new | {:error, term()}
  defp existing_pending_rollback_token(path, rollback_path) do
    case primary_rollback_status(path) do
      {:ok, {:pending, pending_token, primary}} ->
        read_pending_rollback_token(rollback_path, pending_token, primary)

      {:ok, :missing} ->
        read_existing_rollback_token(rollback_path)

      {:ok, :superseded} ->
        check_superseded_rollback(path, rollback_path)

      {:error, _reason} = error ->
        error
    end
  end

  @spec read_pending_rollback_token(String.t(), String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  defp read_pending_rollback_token(rollback_path, pending_token, primary) do
    case read_existing_rollback_token(rollback_path) do
      {:ok, ^pending_token} ->
        {:ok, pending_token}

      {:ok, _mismatched_token} ->
        {:error, {:interrupted_folder_transfer, pending_primary_interrupted_info(primary)}}

      :create_new ->
        {:error, {:interrupted_folder_transfer, pending_primary_interrupted_info(primary)}}

      {:error, _reason} = error ->
        error
    end
  end

  @spec check_superseded_rollback(String.t(), String.t()) :: :create_new | {:error, term()}
  defp check_superseded_rollback(path, rollback_path) do
    with {:ok, primary} <- read_and_decode_primary(path),
         :none <- read_transfer_pending_for_primary(rollback_path, primary, nil) do
      :create_new
    else
      {:interrupted, info} -> {:error, {:interrupted_folder_transfer, info}}
      {:error, _reason} = error -> error
    end
  end

  @spec read_existing_rollback_token(String.t()) ::
          {:ok, String.t()} | :create_new | {:error, term()}
  defp read_existing_rollback_token(rollback_path) do
    with {:ok, json} <- File.read(rollback_path),
         {:ok, %{"rollback_token" => token} = envelope}
         when is_binary(token) and token != "" <- decode_json(json) do
      cond do
        Map.get(envelope, "rollback_in_progress") == true ->
          {:error, {:interrupted_folder_transfer, checkpoint_interrupted_info(envelope, nil)}}

        match?(
          %{"transfer_pending" => %{"source_dir" => src, "target_dir" => dst}}
          when is_binary(src) and is_binary(dst),
          envelope
        ) ->
          {:error,
           {:interrupted_folder_transfer,
            normalize_transfer_pending(envelope["transfer_pending"])}}

        true ->
          {:ok, token}
      end
    else
      {:error, :enoent} -> :create_new
      {:ok, _other} -> :create_new
      {:error, _reason} = error -> error
    end
  end

  @spec primary_rollback_status(String.t()) ::
          {:ok, {:pending, String.t(), map()} | :missing | :superseded} | {:error, term()}
  defp primary_rollback_status(path) do
    case read_and_decode_primary(path) do
      {:ok, primary} ->
        case folder_commit_pending_token(primary) do
          nil -> {:ok, :superseded}
          token -> {:ok, {:pending, token, primary}}
        end

      {:error, :enoent} ->
        {:ok, :missing}

      {:error, _reason} = error ->
        error
    end
  end

  @spec new_folder_rollback_token() :: String.t()
  defp new_folder_rollback_token,
    do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @spec previous_envelope_for_rollback(String.t(), String.t(), map() | nil, map() | nil) ::
          {:ok, String.t()} | {:error, term()}
  defp previous_envelope_for_rollback(path, token, transfer_manifest, destination_binding) do
    base =
      case File.read(path) do
        {:ok, json} -> {:ok, %{"rollback_token" => token, "previous_json" => json}}
        {:error, :enoent} -> {:ok, %{"rollback_token" => token, "no_previous_record" => true}}
        {:error, _reason} = error -> error
      end

    case base do
      {:ok, envelope} ->
        encoded =
          envelope
          |> put_transfer_pending(transfer_manifest)
          |> put_destination_binding(destination_binding)
          |> JSON.encode!()

        {:ok, encoded}

      {:error, _reason} = error ->
        error
    end
  end

  @spec put_destination_binding(map(), map() | nil) :: map()
  defp put_destination_binding(envelope, nil), do: envelope

  defp put_destination_binding(envelope, %{target_dir: dst} = binding) do
    encoded =
      %{"target_dir" => dst}
      |> maybe_put_source_dir(Map.get(binding, :source_dir))
      |> maybe_put_encoded_identity(Map.get(binding, :target_identity))

    Map.put(envelope, "destination_binding", encoded)
  end

  @spec maybe_put_source_dir(map(), String.t() | nil) :: map()
  defp maybe_put_source_dir(map, src) when is_binary(src) and src != "",
    do: Map.put(map, "source_dir", src)

  defp maybe_put_source_dir(map, _src), do: map

  @spec put_transfer_pending(map(), map() | nil) :: map()
  defp put_transfer_pending(envelope, nil), do: envelope

  defp put_transfer_pending(
         envelope,
         %{source_dir: src, target_dir: dst, entries: entries} = manifest
       ) do
    pending =
      %{
        "source_dir" => src,
        "target_dir" => dst,
        "entries" => entries
      }
      |> maybe_put_encoded_identity(Map.get(manifest, :target_identity))

    Map.put(envelope, "transfer_pending", pending)
  end

  @spec maybe_put_encoded_identity(map(), Minga.Core.FileIdentity.t() | nil) :: map()
  defp maybe_put_encoded_identity(pending, nil), do: pending

  defp maybe_put_encoded_identity(pending, {dev, rdev, ino, type}) do
    Map.put(pending, "target_identity", [dev, rdev, ino, Atom.to_string(type)])
  end

  @spec drop_transfer_pending_from_checkpoint(String.t(), :full | :off) :: :ok | {:error, term()}
  defp drop_transfer_pending_from_checkpoint(path, synchronous) do
    rollback_path = folder_rollback_path_for_record(path)

    with {:ok, json} <- File.read(rollback_path),
         {:ok, envelope} when is_map(envelope) <- decode_json(json) do
      write_cleaned_checkpoint(rollback_path, envelope, synchronous)
    else
      {:error, :enoent} -> :ok
      {:ok, _other} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @spec write_cleaned_checkpoint(String.t(), map(), :full | :off) :: :ok | {:error, term()}
  defp write_cleaned_checkpoint(rollback_path, %{"transfer_pending" => _} = envelope, synchronous) do
    cleaned = Map.delete(envelope, "transfer_pending")

    case atomic_write_private_result(rollback_path, JSON.encode!(cleaned), nil, synchronous) do
      {:ok, :durable} -> :ok
      {:error, reason, _phase} -> {:error, reason}
    end
  end

  defp write_cleaned_checkpoint(_rollback_path, _envelope, _synchronous), do: :ok

  @spec remove_folder_rollback_file(String.t(), keyword(), :full | :off) :: :ok | {:error, term()}
  defp remove_folder_rollback_file(path, opts, synchronous) do
    rollback_path = folder_rollback_path_for_record(path)

    with :ok <- FaultInjector.run(fault_injector(opts), :before_folder_rollback_remove) do
      case File.rm(rollback_path) do
        :ok -> sync_existing_directory(Path.dirname(rollback_path), synchronous)
        {:error, :enoent} -> :ok
        {:error, _reason} = error -> error
      end
    end
  end

  @doc "Opens a saved record, distinguishing a draft-only record from a missing conversation."
  @spec load_recoverable(String.t(), String.t() | nil, keyword()) ::
          {:ok, session_data() | :draft_only} | {:error, term()}
  def load_recoverable(session_id, config_dir \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_presentation_id(session_id),
         :ok <- validate_artifact_opts(opts, [:ignore_folder_rollback]) do
      with_record_workflow(path, fn -> load_record(path, session_id, opts) end)
    end
  end

  @spec load_record(String.t(), String.t(), keyword()) ::
          {:ok, session_data() | :draft_only} | {:error, term()}
  defp load_record(path, id, opts) do
    with {:ok, data} <- read_durable_record(path, opts),
         {:ok, %{artifacts: {generation, references}} = facts} <- decode_record_facts(data, id),
         {:ok, store} <- artifact_store_for_reconciliation(id, references, opts),
         :ok <- repair_snapshot_ownership(store, generation, references) do
      recoverable_record(facts)
    end
  catch
    :exit, reason -> {:error, {:artifact_store_unavailable, reason}}
  end

  @spec recoverable_record(record_facts()) ::
          {:ok, session_data() | :draft_only} | {:error, :enoent}
  defp recoverable_record(%{conversation: :no_conversation, presentation: {_, %DraftSnapshot{}}}),
    do: {:ok, :draft_only}

  defp recoverable_record(%{conversation: :no_conversation}), do: {:error, :enoent}
  defp recoverable_record(%{conversation: session}), do: {:ok, session}

  @spec artifact_store_for_reconciliation(String.t(), [Reference.t()], keyword()) ::
          {:ok, GenServer.server() | nil} | {:error, term()}
  defp artifact_store_for_reconciliation(session_id, [_reference | _rest], opts),
    do: ensure_artifact_store(session_id, opts)

  defp artifact_store_for_reconciliation(session_id, [], opts) do
    runtime = Keyword.get(opts, :artifact_runtime, ArtifactStores.default_runtime())

    case Registry.lookup(runtime.registry, session_id) do
      [{store, _value}] ->
        {:ok, store}

      [] ->
        namespace = Reference.namespace(session_id)

        case ArtifactQuota.namespace_registered?(runtime.quota, runtime.root, namespace) do
          {:ok, true} -> ensure_artifact_store(session_id, opts)
          {:ok, false} -> {:ok, nil}
          {:error, _reason} = error -> error
        end
    end
  rescue
    ArgumentError -> {:error, :artifact_runtime_unavailable}
  catch
    :exit, reason -> {:error, {:artifact_runtime_unavailable, reason}}
  end

  @spec load_versioned_record(map(), String.t()) :: {:ok, session_data()} | {:error, term()}
  defp load_versioned_record(%{"version" => version} = data, session_id)
       when version in [2, 3, 4, 5, @version] do
    with :ok <- validate_versioned_record(data, session_id),
         {:ok, session} <- deserialize(data) do
      restore_selection_data(version, data, session)
    end
  end

  defp load_versioned_record(%{"version" => version}, _session_id)
       when version not in [nil, 1, 2, 3, 4, 5, @version],
       do: {:error, {:unknown_session_version, version}}

  defp load_versioned_record(_data, _session_id), do: {:error, :legacy_import_required}

  @doc "Reads a legacy record for one-way import, optionally appending a display-only notice."
  @spec load_legacy(String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, session_data()} | {:error, term()}
  def load_legacy(session_id, config_dir \\ nil, notice \\ nil)
      when is_binary(session_id) and (is_nil(notice) or is_binary(notice)) do
    with {:ok, data} <- read_record(session_id, config_dir) do
      case data["version"] do
        version when version in [nil, 1] ->
          legacy = deserialize_legacy(data, notice)
          {:ok, Map.put(legacy, :continuation, Continuation.import_legacy(legacy.messages))}

        _version ->
          {:error, :not_legacy_session}
      end
    end
  rescue
    _error -> {:error, :invalid_session_record}
  end

  @spec read_record(String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  defp read_record(session_id, config_dir) do
    path = Path.join(sessions_dir(config_dir), "#{session_id}.json")
    decode_effective_record(path, [])
  end

  @spec validate_versioned_record(map(), String.t()) :: :ok | {:error, atom()}
  defp validate_versioned_record(
         %{
           "version" => version,
           "id" => id,
           "timestamp" => timestamp,
           "last_message_at" => last_message_at,
           "title" => title,
           "model_name" => model_name,
           "provider_name" => provider_name,
           "messages" => messages,
           "message_ids" => message_ids,
           "branches" => branches,
           "pinned_ids" => pinned_ids,
           "usage" => usage,
           "continuation" => %{}
         } = data,
         id
       )
       when is_list(messages) do
    schema = snapshot_schema(data)
    memory = data["memory"]

    if non_empty_string?(id) and valid_timestamp?(timestamp) and
         valid_timestamp?(last_message_at) and non_empty_string?(title) and
         non_empty_string?(model_name) and non_empty_string?(provider_name) and
         valid_model_selection_field?(data) and
         valid_snapshot_transcript?(messages, message_ids, branches, pinned_ids, usage, schema) and
         (is_nil(memory) or is_binary(memory)) and valid_record_generation?(data, version) do
      :ok
    else
      {:error, :invalid_session_record}
    end
  end

  defp validate_versioned_record(_data, _requested_id), do: {:error, :invalid_session_record}

  @spec snapshot_schema(map()) :: snapshot_schema()
  defp snapshot_schema(%{"version" => 3, "artifact_generation" => _generation}), do: :retention_v3
  defp snapshot_schema(%{"version" => 3}), do: :model_v3
  defp snapshot_schema(%{"version" => version}) when version in [2, 4, 5, @version], do: version

  @spec valid_snapshot_transcript?([term()], term(), term(), term(), term(), snapshot_schema()) ::
          boolean()
  defp valid_snapshot_transcript?(messages, ids, branches, pins, usage, schema) do
    Enum.all?(messages, &valid_snapshot_message?(&1, schema)) and
      valid_v2_message_ids?(ids, messages) and valid_snapshot_branches?(branches, schema) and
      valid_v2_pins?(pins, ids, branches) and valid_v2_usage?(usage)
  end

  @spec non_empty_string?(term()) :: boolean()
  defp non_empty_string?(value), do: is_binary(value) and value != ""

  @spec valid_model_selection_field?(map()) :: boolean()
  defp valid_model_selection_field?(%{"version" => 2}), do: true

  defp valid_model_selection_field?(
         %{"version" => 3, "artifact_generation" => _generation} = data
       ),
       do:
         not Map.has_key?(data, "model_selection") and not Map.has_key?(data, "selection_intent")

  defp valid_model_selection_field?(%{"version" => version} = data)
       when version in [3, 4, 5, @version] do
    is_map(data["model_selection"]) or is_map(data["selection_intent"])
  end

  defp valid_model_selection_field?(_data), do: false

  @spec valid_timestamp?(term()) :: boolean()
  defp valid_timestamp?(value) when is_binary(value) do
    match?({:ok, _, _}, DateTime.from_iso8601(value))
  end

  defp valid_timestamp?(_value), do: false

  @spec valid_snapshot_message?(term(), snapshot_schema()) :: boolean()
  defp valid_snapshot_message?(%{"type" => "user", "text" => text} = message, _version)
       when is_binary(text) do
    case Map.get(message, "attachments", []) do
      attachments when is_list(attachments) -> Enum.all?(attachments, &valid_attachment?/1)
      _invalid -> false
    end
  end

  defp valid_snapshot_message?(
         %{"type" => "thinking", "text" => text, "collapsed" => collapsed} = message,
         _version
       ) do
    duration_ms = Map.get(message, "duration_ms")

    is_binary(text) and is_boolean(collapsed) and
      (is_nil(duration_ms) or
         (is_integer(duration_ms) and duration_ms >= 0 and duration_ms <= @max_u32))
  end

  defp valid_snapshot_message?(%{"type" => "assistant", "text" => text}, _version)
       when is_binary(text),
       do: true

  defp valid_snapshot_message?(%{"type" => "tool_call"} = message, version) do
    non_empty_string?(message["id"]) and non_empty_string?(message["name"]) and
      is_map(message["args"]) and valid_tool_terminal?(message, version) and
      valid_recovery_text?(message) and
      valid_tool_invocation?(message, version) and
      (is_nil(message["result"]) or is_binary(message["result"])) and
      is_boolean(message["is_error"]) and is_boolean(message["collapsed"]) and
      valid_persisted_output?(message, version)
  end

  defp valid_snapshot_message?(
         %{"type" => "system", "text" => text, "level" => level},
         _version
       ),
       do: is_binary(text) and level in ["info", "error"]

  defp valid_snapshot_message?(%{"type" => "usage", "data" => usage}, _version),
    do: valid_v2_usage?(usage)

  defp valid_snapshot_message?(_message, _version), do: false

  @spec valid_tool_terminal?(map(), snapshot_schema()) :: boolean()
  defp valid_tool_terminal?(message, @version) do
    valid_tool_reason?(message["status"], Map.fetch(message, "terminal_reason")) and
      valid_tool_error_flag?(message["status"], message["is_error"]) and
      valid_tool_duration?(message["status"], message["terminal_reason"], message["duration_ms"])
  end

  defp valid_tool_terminal?(message, _legacy),
    do:
      message["status"] in ["running", "complete", "error"] and is_nil(message["terminal_reason"])

  defp valid_recovery_text?(
         %{"status" => "denied", "terminal_reason" => "no_working_folder"} =
           message
       ),
       do: is_nil(message["recovery_text"]) or is_binary(message["recovery_text"])

  defp valid_recovery_text?(message), do: is_nil(message["recovery_text"])

  defp valid_tool_invocation?(message, @version) do
    case message["invocation_key"] do
      nil ->
        true

      [request, checkpoint, call] ->
        non_empty_string?(request) and non_empty_string?(checkpoint) and call == message["id"]

      _invalid ->
        false
    end
  end

  defp valid_tool_invocation?(_message, _legacy), do: true

  defp valid_tool_reason?("error", {:ok, "approval_timeout"}), do: true
  defp valid_tool_reason?("denied", {:ok, "no_working_folder"}), do: true
  defp valid_tool_reason?("cancelled", {:ok, "before_execution"}), do: true

  defp valid_tool_reason?(status, {:ok, nil})
       when status in ["running", "complete", "denied", "cancelled", "error"], do: true

  defp valid_tool_reason?(_status, _reason), do: false

  defp valid_tool_error_flag?(status, false) when status in ["running", "complete"], do: true

  defp valid_tool_error_flag?(status, true) when status in ["denied", "cancelled", "error"],
    do: true

  defp valid_tool_error_flag?(_status, _flag), do: false

  defp valid_tool_duration?("denied", _reason, duration), do: is_nil(duration)
  defp valid_tool_duration?("error", "approval_timeout", nil), do: true
  defp valid_tool_duration?("error", "approval_timeout", _duration), do: false
  defp valid_tool_duration?("cancelled", "before_execution", duration), do: is_nil(duration)
  defp valid_tool_duration?(_status, _reason, nil), do: true

  defp valid_tool_duration?(_status, _reason, duration),
    do: is_integer(duration) and duration >= 0

  @spec valid_persisted_output?(map(), snapshot_schema()) :: boolean()
  defp valid_persisted_output?(message, schema) when schema in [@legacy_version, 4, :model_v3],
    do: not Map.has_key?(message, "output")

  defp valid_persisted_output?(%{"output" => nil}, schema)
       when schema in [:retention_v3, 5, @version],
       do: true

  defp valid_persisted_output?(%{"output" => encoded}, schema)
       when schema in [:retention_v3, 5, @version] and is_map(encoded),
       do: match?({:ok, %Output{}}, OutputCodec.decode(encoded))

  defp valid_persisted_output?(_message, _version), do: false

  @spec valid_attachment?(term()) :: boolean()
  defp valid_attachment?(%{"filename" => filename, "size_kb" => size_kb}),
    do: is_binary(filename) and is_integer(size_kb) and size_kb >= 0

  defp valid_attachment?(_attachment), do: false

  @spec valid_v2_message_ids?(term(), [term()]) :: boolean()
  defp valid_v2_message_ids?(ids, messages) when is_list(ids) do
    length(ids) == length(messages) and Enum.all?(ids, &(is_integer(&1) and &1 > 0)) and
      Enum.uniq(ids) == ids
  end

  defp valid_v2_message_ids?(_ids, _messages), do: false

  @spec valid_v2_pins?(term(), term(), term()) :: boolean()
  defp valid_v2_pins?(pins, ids, branches)
       when is_list(pins) and is_list(ids) and is_list(branches) do
    branch_ids =
      Enum.flat_map(branches, fn
        %{"message_ids" => branch_message_ids} when is_list(branch_message_ids) ->
          branch_message_ids

        _branch ->
          []
      end)

    valid_ids = MapSet.new(ids ++ branch_ids)
    Enum.all?(pins, &(is_integer(&1) and &1 > 0 and MapSet.member?(valid_ids, &1)))
  end

  defp valid_v2_pins?(_pins, _ids, _branches), do: false

  @spec valid_snapshot_branches?(term(), snapshot_schema()) :: boolean()
  defp valid_snapshot_branches?(branches, version) when is_list(branches) do
    Enum.all?(branches, fn
      %{"name" => name, "messages" => messages, "message_ids" => ids, "created_at" => created_at} ->
        non_empty_string?(name) and is_list(messages) and
          Enum.all?(messages, &valid_snapshot_message?(&1, version)) and is_list(ids) and
          length(ids) == length(messages) and Enum.all?(ids, &(is_integer(&1) and &1 > 0)) and
          length(Enum.uniq(ids)) == length(ids) and valid_timestamp?(created_at)

      _branch ->
        false
    end)
  end

  defp valid_snapshot_branches?(_branches, _version), do: false

  @spec valid_record_generation?(map(), pos_integer()) :: boolean()
  defp valid_record_generation?(data, version) when version in [@legacy_version, 4],
    do: not Map.has_key?(data, "artifact_generation")

  defp valid_record_generation?(data, 3) do
    case Map.fetch(data, "artifact_generation") do
      {:ok, generation} -> valid_generation?(generation)
      :error -> true
    end
  end

  defp valid_record_generation?(data, version) when version in [5, @version],
    do: valid_generation?(data["artifact_generation"])

  @spec valid_v2_usage?(term()) :: boolean()
  defp valid_v2_usage?(usage) when is_map(usage) do
    Enum.all?(["input", "output", "cache_read", "cache_write"], fn key ->
      is_integer(usage[key]) and usage[key] >= 0
    end) and is_number(usage["cost"]) and usage["cost"] >= 0
  end

  defp valid_v2_usage?(_usage), do: false

  @doc """
  Lists all saved sessions as metadata (without full messages).

  Returns sessions sorted by last message timestamp, most recent first.
  """
  @spec list(String.t() | nil) :: [session_meta()]
  def list(config_dir \\ nil) do
    config_dir
    |> list_records(fn record, _path -> conversation_meta(record_conversation(record)) end)
    |> Enum.sort_by(& &1.last_message_at, :desc)
  end

  @doc "Reads the title of one saved conversation without restoring its transcript or reconciling artifacts."
  @spec stored_title(String.t(), String.t() | nil) :: String.t() | nil
  def stored_title(id, config_dir \\ nil) when is_binary(id) do
    with :ok <- validate_presentation_id(id),
         {:ok, record} <- read_record(id, config_dir),
         %{"id" => ^id} = conversation <- record_conversation(record),
         %{title: title} <- conversation_meta(conversation) do
      title
    else
      _ -> nil
    end
  end

  @doc """
  Checks whether any resumable saved record in `config_dir` references `scratch_dir`.

  Returns `{:ok, :resumable}` when at least one resumable conversation record points to `scratch_dir`, `{:ok, :unused}` when the store is absent or every record was read and none claim `scratch_dir`, or `{:error, reason}` when the store or any record could not be inspected reliably.
  """
  @spec scratch_cleanup_status(String.t(), String.t() | nil) ::
          {:ok, :resumable | :unused} | {:error, term()}
  def scratch_cleanup_status(scratch_dir, config_dir \\ nil) when is_binary(scratch_dir) do
    dir = sessions_dir(config_dir)

    case list_effective_record_names(dir) do
      {:ok, files} -> scan_scratch_records(files, dir, scratch_dir, :ok)
      {:error, :enoent} -> {:ok, :unused}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Lists conversations and non-empty draft-only records without exposing unsent input.

  A conversation that was never prompted and holds no draft is not listed: there is nothing in it to go back to. Such a record, for example the session a resume started before it restored the chosen conversation, stays on disk untouched; it is only left out of the list.
  """
  @spec list_recoverable(String.t() | nil) :: [recovery_entry()]
  def list_recoverable(config_dir \\ nil) do
    config_dir
    |> list_records(&recovery_entry/2)
    |> Enum.sort_by(&recovery_timestamp/1, :desc)
  end

  @spec list_records(String.t() | nil, (map(), String.t() -> item | nil)) :: [item]
        when item: term()
  defp list_records(config_dir, project) do
    dir = sessions_dir(config_dir)

    case list_effective_record_names(dir) do
      {:ok, files} ->
        files
        |> Enum.map(&project_listed_record(Path.join(dir, &1), project))
        |> Enum.reject(&is_nil/1)

      {:error, _} ->
        []
    end
  end

  @spec list_effective_record_names(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  defp list_effective_record_names(dir) do
    rollback_dir = Path.join(dir, ".folder_rollback")

    case File.ls(dir) do
      {:ok, primary_files} ->
        rollback_files =
          case File.ls(rollback_dir) do
            {:ok, files} -> files
            {:error, _reason} -> []
          end

        names =
          (primary_files ++ rollback_files)
          |> Enum.filter(&(String.ends_with?(&1, ".json") and not String.ends_with?(&1, ".tmp")))
          |> Enum.uniq()

        {:ok, names}

      {:error, _reason} = error ->
        error
    end
  end

  @spec project_listed_record(String.t(), (map(), String.t() -> item | nil)) :: item | nil
        when item: term()
  defp project_listed_record(path, project) do
    case decode_effective_record(path, []) do
      {:ok, record} -> project.(record, path)
      {:error, _reason} -> nil
    end
  end

  # Every boundary save lands here, and the directory is almost always already private. A raw stat answers that
  # with one system call in this process. File.mkdir_p and File.chmod go through the VM's single file server,
  # twice for every component of the path, so a busy VM made each save queue behind every other file operation.
  @spec ensure_private_dir(String.t(), :full | :off) :: :ok | {:error, term()}
  defp ensure_private_dir(dir, synchronous) do
    case :file.read_file_info(dir, [:raw]) do
      {:ok, info} -> ensure_private_dir(dir, File.Stat.from_record(info), synchronous)
      {:error, _reason} -> create_private_dir(dir, synchronous)
    end
  end

  @spec ensure_private_dir(String.t(), File.Stat.t(), :full | :off) :: :ok | {:error, term()}
  defp ensure_private_dir(_dir, %File.Stat{type: :directory, mode: mode}, _synchronous)
       when Bitwise.band(mode, 0o7777) == 0o700,
       do: :ok

  defp ensure_private_dir(dir, %File.Stat{}, synchronous),
    do: create_private_dir(dir, synchronous)

  @spec create_private_dir(String.t(), :full | :off) :: :ok | {:error, term()}
  defp create_private_dir(dir, synchronous) do
    {missing_dirs, existing_ancestor} = missing_dirs_with_ancestor(dir, [])

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700) do
      sync_created_directory_chain(existing_ancestor, missing_dirs, synchronous)
    end
  end

  @spec missing_dirs_with_ancestor(String.t(), [String.t()]) :: {[String.t()], String.t() | nil}
  defp missing_dirs_with_ancestor(dir, missing) do
    case :file.read_file_info(dir, [:raw]) do
      {:ok, _info} ->
        {missing, dir}

      {:error, :enoent} ->
        parent = Path.dirname(dir)

        if parent == dir,
          do: {[dir | missing], nil},
          else: missing_dirs_with_ancestor(parent, [dir | missing])

      {:error, _reason} ->
        {missing, nil}
    end
  end

  @spec sync_created_directory_chain(String.t() | nil, [String.t()], :full | :off) ::
          :ok | {:error, term()}
  defp sync_created_directory_chain(_ancestor, _missing, :off), do: :ok

  defp sync_created_directory_chain(ancestor, missing, :full) do
    dirs =
      if is_binary(ancestor),
        do: [ancestor | missing],
        else: missing

    Enum.reduce_while(dirs, :ok, fn path, :ok ->
      case sync_directory(path, :full) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @default_synchronous Application.compile_env(:minga, :storage_default_synchronous, :full)

  @spec synchronous_mode(keyword()) :: :full | :off
  defp synchronous_mode(opts) do
    case Keyword.fetch(opts, :synchronous) do
      {:ok, :off} ->
        :off

      {:ok, :full} ->
        :full

      _other ->
        case Keyword.get(opts, :artifact_runtime) do
          %MingaAgent.ArtifactStores.Runtime{synchronous: :off} -> :off
          %MingaAgent.ArtifactStores.Runtime{synchronous: :full} -> :full
          _other -> @default_synchronous
        end
    end
  end

  @spec sync_file(:file.io_device(), :full | :off) :: :ok | {:error, term()}
  defp sync_file(_io, :off), do: :ok
  defp sync_file(io, :full), do: :file.sync(io)

  @spec write_private_file(String.t(), String.t(), :full | :off) :: :ok | {:error, term()}
  defp write_private_file(path, contents, synchronous) do
    case :file.open(String.to_charlist(path), [:write, :binary, :raw]) do
      {:ok, io} ->
        result =
          with :ok <- :file.write(io, contents),
               :ok <- File.chmod(path, 0o600) do
            sync_file(io, synchronous)
          end

        _closed = :file.close(io)

        case result do
          :ok ->
            :ok

          {:error, _reason} = error ->
            File.rm(path)
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec atomic_write_private(String.t(), String.t()) :: :ok | {:error, term()}
  defp atomic_write_private(path, contents) do
    case atomic_write_private_result(path, contents, nil, :full) do
      {:ok, :durable} -> :ok
      {:error, reason, _phase} -> {:error, reason}
    end
  end

  @spec atomic_write_private_result(String.t(), String.t(), FaultInjector.t(), :full | :off) ::
          {:ok, :durable} | {:error, term(), :before_rename | :after_rename}
  defp atomic_write_private_result(path, contents, fault_injector, synchronous) do
    tmp_path = path <> ".tmp"
    directory = Path.dirname(path)

    before_rename =
      with :ok <- ensure_private_dir(directory, synchronous),
           :ok <- write_private_file(tmp_path, contents, synchronous),
           :ok <- FaultInjector.run(fault_injector, :before_session_snapshot_rename),
           :ok <- File.rename(tmp_path, path) do
        :renamed
      end

    case before_rename do
      :renamed ->
        with :ok <- FaultInjector.run(fault_injector, :after_session_snapshot_rename),
             :ok <- sync_directory(directory, synchronous) do
          {:ok, :durable}
        else
          {:error, reason} -> {:error, reason, :after_rename}
        end

      {:error, reason} ->
        File.rm(tmp_path)
        {:error, reason, :before_rename}
    end
  end

  @spec sync_directory(String.t(), :full | :off) :: :ok | {:error, term()}
  defp sync_directory(_path, :off), do: :ok

  defp sync_directory(path, :full) do
    case :file.open(String.to_charlist(path), [:read, :raw, :directory]) do
      {:ok, io} ->
        result = :file.sync(io)
        _closed = :file.close(io)
        result

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Durably deletes a transcript before explicitly dropping its retained artifact record."
  @spec delete(String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def delete(session_id, config_dir \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> delete_record(path, session_id, opts) end)
    end
  end

  @spec delete_record(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  defp delete_record(path, id, opts) do
    with :ok <- remove_session_record(path, synchronous_mode(opts)) do
      delete_artifact_record(id, opts)
    end
  end

  @spec remove_session_record(String.t(), :full | :off) :: :ok | {:error, term()}
  defp remove_session_record(path, synchronous) do
    with :ok <- remove_folder_rollback_file(path, [], synchronous) do
      case File.rm(path) do
        :ok -> sync_directory(Path.dirname(path), synchronous)
        {:error, :enoent} -> sync_existing_directory(Path.dirname(path), synchronous)
        {:error, _reason} = error -> error
      end
    end
  end

  @spec sync_existing_directory(String.t(), :full | :off) :: :ok | {:error, term()}
  defp sync_existing_directory(path, synchronous) do
    case sync_directory(path, synchronous) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  @spec delete_artifact_record(String.t(), keyword()) :: :ok | {:error, term()}
  defp delete_artifact_record(id, opts) do
    case Keyword.fetch(opts, :artifact_runtime) do
      {:ok, runtime} -> ArtifactStores.delete_record(id, runtime)
      :error -> ArtifactStores.delete_record(id)
    end
  end

  @doc "Deletes saved conversations and their artifacts, leaving draft-only records intact."
  @spec clear_all(String.t() | nil, keyword()) :: :ok
  def clear_all(config_dir \\ nil, opts \\ []) when is_list(opts) do
    dir = sessions_dir(config_dir)

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.each(&clear_history_entry(&1, dir, opts))

      {:error, _reason} ->
        :ok
    end
  end

  @spec clear_history_entry(String.t(), String.t(), keyword()) :: :ok
  defp clear_history_entry(file, dir, opts) do
    path = Path.join(dir, file) |> Path.expand()
    id = String.trim_trailing(file, ".json")

    result =
      with :ok <- validate_artifact_opts(opts) do
        with_record_workflow(path, fn -> clear_history_record(path, id, opts) end)
      end

    log_delete_failure(id, result)
  end

  @spec clear_history_record(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  defp clear_history_record(path, id, opts) do
    case read_durable_record(path, opts) do
      {:ok, %{"version" => @envelope_version, "conversation" => nil}} -> :ok
      {:ok, _conversation_record} -> delete_record(path, id, opts)
      {:error, :enoent} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Prunes session transcripts older than `days` days.

  Returns the number durably removed before their artifact records were
  explicitly dropped. Durable remote identities and records with an unsent draft are retained.
  """
  @spec prune(non_neg_integer(), String.t() | nil, keyword()) :: non_neg_integer()
  def prune(days, config_dir \\ nil, opts \\ [])
      when is_integer(days) and days > 0 and is_list(opts) do
    {skip_ids, artifact_opts} = Keyword.pop(opts, :skip_ids, [])
    skip_set = MapSet.new(skip_ids)
    cutoff = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    cutoff_str = DateTime.to_iso8601(cutoff)

    list(config_dir)
    |> Enum.filter(fn meta ->
      meta.timestamp < cutoff_str and not MapSet.member?(skip_set, meta.id)
    end)
    |> Enum.count(fn meta ->
      result = prune_one(meta.id, config_dir, cutoff_str, artifact_opts)
      if result != :keep, do: log_delete_failure(meta.id, result)
      result == :ok
    end)
  end

  @spec prune_one(String.t(), String.t() | nil, String.t(), keyword()) ::
          :ok | :keep | {:error, term()}
  defp prune_one(id, config_dir, cutoff, opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> prune_record(path, id, cutoff, opts) end)
    end
  end

  @spec prune_record(String.t(), String.t(), String.t(), keyword()) ::
          :ok | :keep | {:error, term()}
  defp prune_record(path, id, cutoff, opts) do
    with {:ok, record, %{presentation: {_revision, nil}}} <-
           read_record_for_write(path, id, opts),
         %{"timestamp" => timestamp} when timestamp < cutoff <- record_conversation(record) do
      delete_record(path, id, opts)
    else
      {:error, _reason} = error -> error
      _ -> :keep
    end
  end

  @spec log_delete_failure(String.t(), :ok | {:error, term()}) :: :ok
  defp log_delete_failure(_id, :ok), do: :ok

  defp log_delete_failure(id, {:error, reason}) do
    Minga.Log.warning(
      :agent,
      "[SessionStore] explicit transcript/artifact deletion for #{id} failed: #{inspect(reason)}"
    )

    :ok
  end

  # ── Private: serialization ─────────────────────────────────────────────────

  @spec serialize(session_data()) :: map()
  defp serialize(data) do
    messages = Map.get(data, :messages, [])
    message_ids = Map.get(data, :message_ids) || default_message_ids(messages)
    entry_facts = Map.get(data, :entry_facts, %{})
    timestamp = Map.get(data, :timestamp) || DateTime.to_iso8601(DateTime.utc_now())

    %{
      "version" => @version,
      "id" => data.id,
      "timestamp" => timestamp,
      "last_message_at" => Map.get(data, :last_message_at, timestamp),
      "title" => Map.get(data, :title) || title_from_messages(messages),
      "model_name" => data.model_name,
      "provider_name" => Map.get(data, :provider_name, "unknown"),
      "model_selection" => serialize_model_selection(Map.get(data, :model_selection)),
      "selection_intent" =>
        Map.get(data, :selection_intent, %{
          "model" => data.model_name,
          "provider" => Map.get(data, :provider_name, "unknown")
        }),
      "messages" => serialize_messages(messages, message_ids, entry_facts),
      "message_ids" => message_ids,
      "pinned_ids" => serialize_pinned_ids(Map.get(data, :pinned_ids)),
      "usage" => serialize_usage(data.usage),
      "branches" => Enum.map(Map.get(data, :branches, []), &serialize_branch/1),
      "continuation" => ContinuationCodec.encode(data.continuation),
      "tool_worktree" => MingaAgent.WorktreeScope.stored(Map.get(data, :tool_worktree))
    }
    |> put_timestamp("created_at", Map.get(data, :created_at))
    |> carry_custom_title(%{"custom_title" => Map.get(data, :custom_title)})
    |> put_memory_snapshot(Map.fetch(data, :memory))
    |> put_checklist(Map.get(data, :checklist))
    |> put_checklist_archive(Map.get(data, :checklist_archive))
    |> put_file_changes(Map.get(data, :file_changes, []))
    |> put_jobs(Map.get(data, :job_ledger))
    |> put_pending_inputs(Map.get(data, :pending_inputs))
    |> put_working_folder(Map.get(data, :working_folder), Map.get(data, :stored_working_folder))
    |> put_provider_id(Map.get(data, :provider_id))
    |> put_provider_thinking_level(Map.get(data, :provider_thinking_level))
  end

  # Don't write null for an omitted legacy field: older readers treat null as a request to clear memory.
  @spec put_memory_snapshot(map(), {:ok, String.t() | nil} | :error) :: map()
  defp put_memory_snapshot(data, {:ok, memory}), do: Map.put(data, "memory", memory)
  defp put_memory_snapshot(data, :error), do: data

  @spec put_provider_id(map(), String.t() | nil) :: map()
  defp put_provider_id(data, provider_id) when is_binary(provider_id) and provider_id != "",
    do: Map.put(data, "provider_id", provider_id)

  defp put_provider_id(data, _provider_id), do: data

  # The thinking level an extension provider's model runs on, for providers that report levels.
  @spec put_provider_thinking_level(map(), String.t() | nil) :: map()
  defp put_provider_thinking_level(data, level) when is_binary(level) and level != "",
    do: Map.put(data, "provider_thinking_level", level)

  defp put_provider_thinking_level(data, _level), do: data

  # A session writes the folder it works in.
  # Data that was loaded and is saved again without a session, such as an import, keeps the entry its record had.
  # With neither, the record reads like one saved before folders were recorded.
  @spec put_working_folder(map(), MingaAgent.WorkingFolder.t() | nil, term()) :: map()
  defp put_working_folder(data, nil, stored) when is_map(stored),
    do: Map.put(data, "working_folder", stored)

  defp put_working_folder(data, nil, _no_entry), do: data

  defp put_working_folder(data, working_folder, _stored),
    do: Map.put(data, "working_folder", MingaAgent.WorkingFolder.stored(working_folder))

  @spec put_jobs(map(), JobLedger.t() | nil) :: map()
  defp put_jobs(data, nil), do: data

  defp put_jobs(data, ledger) do
    if JobLedger.empty?(ledger), do: data, else: Map.put(data, "jobs", JobLedger.encode(ledger))
  end

  @spec put_file_changes(map(), [FileChange.t()]) :: map()
  defp put_file_changes(data, []), do: data

  defp put_file_changes(data, changes),
    do: Map.put(data, "file_changes", Enum.map(changes, &FileChange.encode/1))

  @spec put_pending_inputs(map(), TurnExecution.pending_inputs() | nil) :: map()
  defp put_pending_inputs(data, nil), do: data
  defp put_pending_inputs(data, {1, [], [], []}), do: data

  defp put_pending_inputs(data, pending),
    do: Map.put(data, "pending_inputs", ContinuationCodec.encode_pending_inputs(pending))

  @spec put_checklist(map(), Checklist.t() | nil) :: map()
  defp put_checklist(data, nil), do: data
  defp put_checklist(data, checklist), do: Map.put(data, "checklist", Checklist.encode(checklist))

  @spec put_checklist_archive(map(), ChecklistArchive.t() | nil) :: map()
  defp put_checklist_archive(data, nil), do: data

  defp put_checklist_archive(data, archive) do
    case ChecklistArchive.encode(archive) do
      nil -> data
      encoded -> Map.put(data, "checklist_archive", encoded)
    end
  end

  @spec serialize_model_selection(ModelSelection.t() | ModelSelection.Stored.t() | nil) ::
          map() | nil
  defp serialize_model_selection(%struct{} = selection)
       when struct in [ModelSelection, ModelSelection.Stored],
       do: ModelSelection.encode(selection)

  defp serialize_model_selection(nil), do: nil

  @spec default_message_ids([term()]) :: [pos_integer()]
  defp default_message_ids(messages) when messages == [], do: []
  defp default_message_ids(messages), do: Enum.to_list(1..length(messages))

  @spec serialize_messages(
          [MingaAgent.Message.t()],
          [pos_integer()],
          MingaAgent.TranscriptEntry.facts_by_id()
        ) :: [map()]
  defp serialize_messages(messages, _ids, facts) when map_size(facts) == 0,
    do: Enum.map(messages, &serialize_message/1)

  defp serialize_messages(messages, ids, facts) do
    Enum.zip_with(messages, ids, fn message, id ->
      put_entry_facts(serialize_message(message), Map.get(facts, id))
    end)
  end

  @spec put_entry_facts(map(), MingaAgent.TranscriptEntry.facts() | nil) :: map()
  defp put_entry_facts(raw, nil), do: raw

  defp put_entry_facts(raw, %{occurred_at: occurred_at, reply_summary: summary}) do
    raw = put_timestamp(raw, "occurred_at", occurred_at)
    if summary, do: Map.put(raw, "reply_summary", summary), else: raw
  end

  @spec put_timestamp(map(), String.t(), DateTime.t() | nil) :: map()
  defp put_timestamp(raw, _key, nil), do: raw

  defp put_timestamp(raw, key, %DateTime{} = timestamp),
    do: Map.put(raw, key, DateTime.to_iso8601(timestamp))

  @spec serialize_message(MingaAgent.Message.t()) :: map()
  defp serialize_message({:user, text, attachments}) do
    %{"type" => "user", "text" => text, "attachments" => attachments}
  end

  defp serialize_message({:user, text, attachments, :sent_now}) do
    %{"type" => "user", "text" => text, "attachments" => attachments, "sent_now" => true}
  end

  defp serialize_message({:user, text}), do: %{"type" => "user", "text" => text}
  defp serialize_message({:assistant, text}), do: %{"type" => "assistant", "text" => text}

  defp serialize_message({:thinking, text, collapsed, nil}) do
    %{"type" => "thinking", "text" => text, "collapsed" => collapsed}
  end

  defp serialize_message({:thinking, text, collapsed, duration_ms})
       when is_integer(duration_ms) and duration_ms >= 0 do
    %{
      "type" => "thinking",
      "text" => text,
      "collapsed" => collapsed,
      "duration_ms" => duration_ms
    }
  end

  defp serialize_message({:tool_call, tc}) do
    %{
      "type" => "tool_call",
      "id" => tc.id,
      "name" => tc.name,
      "args" => tc.args,
      "status" => Atom.to_string(tc.status),
      "terminal_reason" => serialize_terminal_reason(tc.terminal_reason),
      "result" => tc.result,
      "output" => serialize_output(tc.output),
      "is_error" => tc.is_error,
      "collapsed" => tc.collapsed,
      "auto_approved_scope" => serialize_auto_approved_scope(tc.auto_approved_scope),
      "duration_ms" => tc.duration_ms,
      "preview" => serialize_tool_preview(tc.preview),
      "diff_counts" => serialize_diff_counts(tc.diff_counts),
      "failure_summary" => tc.failure_summary
    }
    |> put_recovery_text(MingaAgent.ToolCall.recovery_text(tc))
    |> put_tool_source(tc)
  end

  defp serialize_message({:system, text, level}) do
    %{"type" => "system", "text" => text, "level" => Atom.to_string(level)}
  end

  defp serialize_message({:usage, %MingaAgent.TurnUsage{} = usage}),
    do: %{"type" => "usage", "data" => serialize_usage(usage)}

  defp put_recovery_text(message, nil), do: message
  defp put_recovery_text(message, text), do: Map.put(message, "recovery_text", text)

  defp put_tool_source(message, %{invocation_key: nil}), do: message

  defp put_tool_source(message, %{invocation_key: identity, source: nil}),
    do: Map.put(message, "invocation_key", Tuple.to_list(identity))

  defp put_tool_source(message, %{invocation_key: identity, source: source}) do
    message
    |> Map.put("invocation_key", Tuple.to_list(identity))
    |> Map.put("source", %{"identity" => Tuple.to_list(source.identity), "path" => source.path})
  end

  defp serialize_terminal_reason(nil), do: nil
  defp serialize_terminal_reason(:approval_timeout), do: "approval_timeout"
  defp serialize_terminal_reason(:no_working_folder), do: "no_working_folder"
  defp serialize_terminal_reason(:before_execution), do: "before_execution"

  @spec serialize_output(Output.t() | nil) :: map() | nil
  defp serialize_output(nil), do: nil
  defp serialize_output(%Output{} = output), do: OutputCodec.encode(output)
  @spec serialize_pinned_ids(MapSet.t() | list() | nil) :: [pos_integer()]
  defp serialize_pinned_ids(%MapSet{} = set), do: set |> MapSet.to_list() |> Enum.sort()
  defp serialize_pinned_ids(list) when is_list(list), do: Enum.sort(list)
  defp serialize_pinned_ids(_), do: []

  @spec serialize_usage(MingaAgent.TurnUsage.t()) :: map()
  defp serialize_usage(%MingaAgent.TurnUsage{} = usage) do
    %{
      "input" => usage.input,
      "output" => usage.output,
      "cache_read" => usage.cache_read,
      "cache_write" => usage.cache_write,
      "cost" => usage.cost
    }
  end

  @spec deserialize(map()) :: {:ok, session_data()} | {:error, term()}
  defp deserialize(data) do
    timestamp = string_or_default(data["timestamp"], "")

    with {:ok, changes} <- decode_file_changes(data["file_changes"]),
         source_paths = receipt_source_paths(data["version"], changes),
         transcript = deserialize_transcript(data, timestamp, source_paths, &Transcript.restore/7),
         {:ok, continuation} <- ContinuationCodec.decode(data["continuation"]),
         {:ok, continuation} <-
           Continuation.restore_tool_outcomes(continuation, data["version"], transcript),
         session =
           data
           |> deserialize_session(timestamp, transcript)
           |> Map.put(:continuation, continuation),
         {:ok, session} <- restore_checklist(session, data),
         {:ok, session} <- restore_checklist_archive(session, data),
         {:ok, ledger} <- decode_jobs(data["jobs"]) do
      session
      |> Map.put(:file_changes, changes)
      |> Map.put(:job_ledger, ledger)
      |> Map.put(:stored_working_folder, data["working_folder"])
      |> Map.put(:settled_move_token, data["settled_move_token"])
      |> Map.put(:tool_worktree, MingaAgent.WorktreeScope.restored(data["tool_worktree"]))
      |> restore_pending_inputs(data)
    end
  end

  # A record written before jobs were persisted has no jobs section and loads an empty ledger.
  @spec decode_jobs(term()) :: {:ok, JobLedger.t()} | {:error, :invalid_job_ledger}
  defp decode_jobs(nil), do: {:ok, JobLedger.new()}
  defp decode_jobs(encoded), do: JobLedger.decode(encoded)

  @spec decode_file_changes(term()) :: {:ok, [FileChange.t()]} | {:error, :invalid_file_change}
  defp decode_file_changes(nil), do: {:ok, []}

  defp decode_file_changes(encoded) when is_list(encoded) do
    result =
      Enum.reduce_while(encoded, {:ok, []}, fn entry, {:ok, changes} ->
        case FileChange.decode(entry) do
          {:ok, change} -> {:cont, {:ok, [change | changes]}}
          {:error, :invalid_file_change} = error -> {:halt, error}
        end
      end)

    case result do
      {:ok, changes} -> {:ok, Enum.reverse(changes)}
      error -> error
    end
  end

  defp decode_file_changes(_invalid), do: {:error, :invalid_file_change}

  # A duplicate identity is ambiguous even if both receipts name the same path.
  # Compare the historical canonical path verbatim, without consulting today's filesystem.
  @spec receipt_source_paths(pos_integer(), [FileChange.t()]) ::
          %{FileChange.identity() => String.t() | nil} | nil
  defp receipt_source_paths(@version, changes) do
    Enum.reduce(changes, %{}, fn change, paths ->
      Map.update(paths, change.identity, linkable_receipt_path(change), fn _previous -> nil end)
    end)
  end

  defp receipt_source_paths(_legacy, _changes), do: nil

  defp linkable_receipt_path(%FileChange{path: path, after: after_side, source_verified?: true})
       when after_side != :absent do
    if Path.type(path) == :absolute and Path.expand(path) == path, do: path
  end

  defp linkable_receipt_path(%FileChange{}), do: nil

  @spec restore_pending_inputs(session_data(), map()) :: {:ok, session_data()} | {:error, term()}
  defp restore_pending_inputs(session, %{"pending_inputs" => encoded}) do
    with {:ok, pending} <- ContinuationCodec.decode_pending_inputs(encoded) do
      {:ok, Map.put(session, :pending_inputs, pending)}
    end
  end

  defp restore_pending_inputs(session, _older_record), do: {:ok, session}

  @spec restore_checklist(session_data(), map()) ::
          {:ok, session_data()} | {:error, :invalid_checklist}
  defp restore_checklist(session, %{"checklist" => encoded}) do
    with {:ok, checklist} <- Checklist.decode(encoded),
         do: {:ok, Map.put(session, :checklist, checklist)}
  end

  defp restore_checklist(session, _older_record), do: {:ok, session}

  @spec restore_checklist_archive(session_data(), map()) ::
          {:ok, session_data()} | {:error, :invalid_checklist_archive}
  defp restore_checklist_archive(session, %{"checklist_archive" => encoded}) do
    with {:ok, archive} <- ChecklistArchive.decode(encoded),
         do: {:ok, Map.put(session, :checklist_archive, archive)}
  end

  defp restore_checklist_archive(session, _older_record), do: {:ok, session}

  @spec restore_selection_data(2 | 3 | 4 | 5 | 6, map(), session_data()) ::
          {:ok, session_data()} | {:error, term()}
  defp restore_selection_data(2, data, session) do
    {:ok,
     session
     |> Map.put(:model_selection, nil)
     |> Map.put(:selection_intent, %{
       "model" => data["model_name"],
       "provider" => data["provider_name"]
     })}
  end

  defp restore_selection_data(3, data, session)
       when not is_map_key(data, "model_selection") and not is_map_key(data, "selection_intent"),
       do: restore_selection_data(2, data, session)

  defp restore_selection_data(version, data, session) when version in [3, 4, 5, @version] do
    case data["model_selection"] do
      selection when is_map(selection) ->
        case ModelSelection.decode(selection) do
          {:ok, selection} ->
            {:ok,
             session
             |> Map.put(:model_selection, selection)
             |> Map.put(:selection_intent, data["selection_intent"])}

          {:error, reason} ->
            {:error, {:invalid_saved_model_selection, reason}}
        end

      nil ->
        {:ok,
         session
         |> Map.put(:model_selection, nil)
         |> Map.put(:selection_intent, data["selection_intent"])}
    end
  end

  @spec deserialize_legacy(map(), String.t() | nil) :: deserialized_transcript_session()
  defp deserialize_legacy(data, notice \\ nil) do
    timestamp = string_or_default(data["timestamp"], "")
    transcript = deserialize_transcript(data, timestamp, nil, &Transcript.restore_legacy/7)

    transcript =
      case notice do
        nil -> transcript
        text -> Transcript.append(transcript, MingaAgent.Message.system(text))
      end

    deserialize_session(data, timestamp, transcript)
  end

  @spec deserialize_transcript(map(), String.t(), map() | nil, function()) :: Transcript.t()
  defp deserialize_transcript(data, timestamp, source_paths, restore) do
    messages = Enum.map(data["messages"] || [], &deserialize_entry_payload(&1, source_paths))
    message_ids = data["message_ids"]
    branches = Enum.map(data["branches"] || [], &deserialize_branch(&1, source_paths))

    changed_at = parse_datetime(timestamp)

    restore.(
      Transcript.new([], changed_at, make_ref()),
      messages,
      message_ids,
      branches,
      deserialize_turn_usage(data["usage"] || %{}),
      deserialize_pinned_ids(data["pinned_ids"]),
      changed_at
    )
  end

  @spec deserialize_session(map(), String.t(), Transcript.t()) ::
          deserialized_transcript_session()
  defp deserialize_session(data, timestamp, transcript) do
    {messages, message_ids, entry_facts} = Transcript.persistence_rows(transcript)
    custom_title = stored_custom_title(data)

    session = %{
      id: string_or_default(data["id"], "unknown"),
      timestamp: timestamp,
      last_message_at: string_or_default(data["last_message_at"], timestamp),
      created_at: optional_datetime(data["created_at"]),
      title: string_or_default(custom_title || data["title"], title_from_messages(messages)),
      custom_title: custom_title,
      archived?: data["archived"] == true,
      model_name: string_or_default(data["model_name"], "unknown"),
      provider_name: string_or_default(data["provider_name"], "unknown"),
      provider_id: optional_non_empty_string(data["provider_id"]),
      provider_thinking_level: optional_non_empty_string(data["provider_thinking_level"]),
      messages: messages,
      message_ids: message_ids,
      entry_facts: entry_facts,
      pinned_ids: Transcript.pinned_ids(transcript),
      usage: Transcript.usage(transcript),
      branches: Transcript.branches(transcript)
    }

    case Map.fetch(data, "memory") do
      {:ok, memory} when is_binary(memory) or is_nil(memory) -> Map.put(session, :memory, memory)
      _missing_or_invalid_memory -> session
    end
  end

  @spec string_or_default(term(), String.t()) :: String.t()
  defp string_or_default(value, _default) when is_binary(value), do: value
  defp string_or_default(_value, default), do: default

  @spec optional_non_empty_string(term()) :: String.t() | nil
  defp optional_non_empty_string(value) when is_binary(value) and value != "", do: value
  defp optional_non_empty_string(_value), do: nil

  @spec deserialize_pinned_ids(term()) :: MapSet.t()
  defp deserialize_pinned_ids(ids) when is_list(ids), do: MapSet.new(ids)
  defp deserialize_pinned_ids(_), do: MapSet.new()

  @spec deserialize_entry_payload(map(), map() | nil) :: MingaAgent.TranscriptEntry.payload()
  defp deserialize_entry_payload(raw, source_paths) do
    message = deserialize_message(raw, source_paths)
    occurred_at = optional_datetime(raw["occurred_at"]) || optional_datetime(raw["timestamp"])
    summary = deserialize_reply_summary(raw["reply_summary"])

    case {occurred_at, summary} do
      {nil, nil} -> message
      _facts -> {message, %{occurred_at: occurred_at, reply_summary: summary}}
    end
  end

  @spec deserialize_reply_summary(term()) :: MingaAgent.TranscriptEntry.reply_summary() | nil
  defp deserialize_reply_summary(%{"files_changed" => files, "duration_ms" => duration})
       when is_integer(files) and files > 0 and is_integer(duration) and duration >= 0,
       do: %{files_changed: files, duration_ms: duration}

  defp deserialize_reply_summary(_summary), do: nil

  @spec deserialize_message(map(), map() | nil) :: MingaAgent.Message.t()
  defp deserialize_message(
         %{"type" => "user", "text" => text, "attachments" => attachments, "sent_now" => true},
         _paths
       )
       when is_list(attachments) do
    {:user, text, Enum.map(attachments, &deserialize_attachment/1), :sent_now}
  end

  defp deserialize_message(
         %{"type" => "user", "text" => text, "attachments" => attachments},
         _paths
       )
       when is_list(attachments) do
    {:user, text, Enum.map(attachments, &deserialize_attachment/1)}
  end

  defp deserialize_message(%{"type" => "user", "text" => text}, _paths), do: {:user, text}

  defp deserialize_message(%{"type" => "assistant", "text" => text}, _paths),
    do: {:assistant, text}

  defp deserialize_message(
         %{"type" => "thinking", "text" => text, "collapsed" => collapsed} = raw,
         _paths
       ) do
    duration_ms =
      case raw["duration_ms"] do
        ms when is_integer(ms) and ms >= 0 -> ms
        _ -> nil
      end

    {:thinking, text, collapsed, duration_ms}
  end

  defp deserialize_message(%{"type" => "tool_call"} = raw, source_paths) do
    tool_call =
      MingaAgent.ToolCall.restore(
        id: raw["id"],
        name: raw["name"],
        args: raw["args"] || %{},
        invocation_key: deserialize_invocation_key(raw["invocation_key"], source_paths),
        source: deserialize_tool_source(raw, source_paths),
        status: deserialize_tool_status(raw["status"]),
        terminal_reason: deserialize_terminal_reason(raw["terminal_reason"]),
        recovery_text: raw["recovery_text"],
        result: raw["result"] || "",
        output: deserialize_output(raw["output"]),
        is_error: Map.get(raw, "is_error", false),
        collapsed: Map.get(raw, "collapsed", true),
        auto_approved_scope: deserialize_auto_approved_scope(raw["auto_approved_scope"]),
        preview: deserialize_tool_preview(raw["preview"]),
        diff_counts: deserialize_diff_counts(raw["diff_counts"]),
        started_at: nil,
        duration_ms: raw["duration_ms"],
        failure_summary: optional_non_empty_string(raw["failure_summary"])
      )

    {:tool_call, tool_call}
  end

  defp deserialize_message(%{"type" => "system", "text" => text, "level" => level}, _paths) do
    {:system, text, deserialize_system_level(level)}
  end

  defp deserialize_message(%{"type" => "usage", "data" => data}, _paths) do
    {:usage, deserialize_turn_usage(data)}
  end

  defp deserialize_message(%{"type" => type}, _paths) do
    raise ArgumentError, "unsupported persisted message type: #{inspect(type)}"
  end

  defp deserialize_invocation_key([request, checkpoint, call], paths) when is_map(paths),
    do: {request, checkpoint, call}

  defp deserialize_invocation_key(_raw, _paths), do: nil

  defp deserialize_tool_source(
         %{
           "status" => "complete",
           "is_error" => false,
           "invocation_key" => [request, checkpoint, call] = identity,
           "source" => %{"identity" => identity, "path" => path}
         },
         paths
       )
       when is_map(paths) and is_binary(path) do
    key = {request, checkpoint, call}

    if Map.get(paths, key) == path, do: %{identity: key, path: path}
  end

  defp deserialize_tool_source(_raw, _paths), do: nil

  @spec deserialize_output(map() | nil) :: Output.t() | nil
  defp deserialize_output(nil), do: nil

  defp deserialize_output(encoded) when is_map(encoded) do
    case OutputCodec.decode(encoded) do
      {:ok, output} -> output
      {:error, reason} -> raise ArgumentError, "invalid persisted output: #{inspect(reason)}"
    end
  end

  @spec deserialize_attachment(map()) :: MingaAgent.Message.image_attachment()
  defp deserialize_attachment(attachment) do
    attachment = Map.new(attachment, fn {key, value} -> {to_string(key), value} end)

    %{
      filename: Map.get(attachment, "filename", "image"),
      size_kb: Map.get(attachment, "size_kb", 0)
    }
  end

  @spec serialize_diff_counts(MingaAgent.ToolCall.diff_counts() | nil) ::
          [non_neg_integer()] | nil
  defp serialize_diff_counts({added, removed}), do: [added, removed]
  defp serialize_diff_counts(nil), do: nil

  @spec deserialize_diff_counts(term()) :: MingaAgent.ToolCall.diff_counts() | nil
  defp deserialize_diff_counts([added, removed])
       when is_integer(added) and added >= 0 and is_integer(removed) and removed >= 0,
       do: {added, removed}

  defp deserialize_diff_counts(_counts), do: nil

  @spec serialize_tool_preview(MingaAgent.ToolApproval.Preview.t() | nil) :: map() | nil
  defp serialize_tool_preview(nil), do: nil

  defp serialize_tool_preview(%MingaAgent.ToolApproval.Preview{} = preview) do
    %{
      "kind" => Atom.to_string(preview.kind),
      "summary" => preview.summary,
      "lines" => preview.lines
    }
  end

  @spec deserialize_tool_preview(map() | nil) :: Preview.t() | nil
  defp deserialize_tool_preview(%{"kind" => kind, "summary" => summary, "lines" => lines})
       when is_binary(summary) and is_list(lines) do
    with {:ok, preview_kind} <- deserialize_preview_kind(kind),
         true <- Enum.all?(lines, &is_binary/1) do
      Preview.new(preview_kind, summary, lines)
    else
      _ -> nil
    end
  end

  defp deserialize_tool_preview(_preview), do: nil

  @spec deserialize_preview_kind(term()) :: {:ok, Preview.kind()} | :error
  defp deserialize_preview_kind("diff"), do: {:ok, :diff}
  defp deserialize_preview_kind(:diff), do: {:ok, :diff}
  defp deserialize_preview_kind("command"), do: {:ok, :command}
  defp deserialize_preview_kind(:command), do: {:ok, :command}
  defp deserialize_preview_kind("target"), do: {:ok, :target}
  defp deserialize_preview_kind(:target), do: {:ok, :target}
  defp deserialize_preview_kind("args"), do: {:ok, :args}
  defp deserialize_preview_kind(:args), do: {:ok, :args}
  defp deserialize_preview_kind(_kind), do: :error

  @spec serialize_auto_approved_scope(MingaAgent.ToolCall.auto_approved_scope() | nil) ::
          String.t() | nil
  defp serialize_auto_approved_scope(nil), do: nil
  defp serialize_auto_approved_scope(scope), do: Atom.to_string(scope)

  @spec deserialize_auto_approved_scope(String.t() | nil) ::
          MingaAgent.ToolCall.auto_approved_scope() | nil
  defp deserialize_auto_approved_scope("session"), do: :session
  defp deserialize_auto_approved_scope("turn"), do: :turn
  defp deserialize_auto_approved_scope(_scope), do: nil

  @spec deserialize_tool_status(String.t() | nil) :: MingaAgent.ToolCall.status()
  defp deserialize_tool_status("running"), do: :running
  defp deserialize_tool_status("complete"), do: :complete
  defp deserialize_tool_status("error"), do: :error
  defp deserialize_tool_status("denied"), do: :denied
  defp deserialize_tool_status("cancelled"), do: :cancelled

  defp deserialize_tool_status(status) do
    raise ArgumentError, "unsupported persisted tool status: #{inspect(status)}"
  end

  defp deserialize_terminal_reason(nil), do: nil
  defp deserialize_terminal_reason("approval_timeout"), do: :approval_timeout
  defp deserialize_terminal_reason("no_working_folder"), do: :no_working_folder
  defp deserialize_terminal_reason("before_execution"), do: :before_execution

  @spec deserialize_system_level(String.t() | nil) :: MingaAgent.Message.system_level()
  defp deserialize_system_level("error"), do: :error
  defp deserialize_system_level(_level), do: :info

  @spec serialize_branch(MingaAgent.Branch.t()) :: map()
  defp serialize_branch(%MingaAgent.Branch{} = branch) do
    %{
      "name" => branch.name,
      "messages" =>
        Enum.map(branch.entries, fn entry ->
          put_entry_facts(serialize_message(entry.message), %{
            occurred_at: entry.occurred_at,
            reply_summary: entry.reply_summary
          })
        end),
      "message_ids" => MingaAgent.Branch.entry_ids(branch),
      "created_at" => DateTime.to_iso8601(branch.created_at)
    }
  end

  @spec deserialize_branch(map(), map() | nil) :: Transcript.restore_branch()
  defp deserialize_branch(data, source_paths) do
    messages = Enum.map(data["messages"] || [], &deserialize_entry_payload(&1, source_paths))
    ids = if is_list(data["message_ids"]), do: data["message_ids"], else: []

    {data["name"] || "branch", messages, ids, parse_datetime(data["created_at"])}
  end

  @spec deserialize_turn_usage(map()) :: MingaAgent.TurnUsage.t()
  defp deserialize_turn_usage(data) do
    %MingaAgent.TurnUsage{
      input: data["input"] || 0,
      output: data["output"] || 0,
      cache_read: data["cache_read"] || 0,
      cache_write: data["cache_write"] || 0,
      cost: data["cost"] || 0.0
    }
  end

  @spec parse_datetime(String.t() | nil) :: DateTime.t()
  defp parse_datetime(value), do: optional_datetime(value) || DateTime.utc_now()

  @spec optional_datetime(term()) :: DateTime.t() | nil
  defp optional_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _invalid -> nil
    end
  end

  defp optional_datetime(_missing), do: nil

  # ── Private: metadata extraction ───────────────────────────────────────────

  @spec recovery_entry(map(), String.t()) :: recovery_entry() | nil
  defp recovery_entry(record, path) do
    case conversation_meta(record_conversation(record)) do
      nil ->
        draft_recovery_entry(record, path)

      %{turn_count: 0} = meta ->
        if draft?(record) or interrupted_move_record?(record), do: {:conversation, meta}

      meta ->
        {:conversation, meta}
    end
  end

  @spec interrupted_move_record?(map()) :: boolean()
  defp interrupted_move_record?(record) do
    match?(
      %{"working_folder" => %{"kind" => "interrupted_move"}},
      record_conversation(record)
    )
  end

  @spec draft?(map()) :: boolean()
  defp draft?(record),
    do: match?({:ok, {_revision, %DraftSnapshot{}}}, decode_presentation(record))

  @spec scan_scratch_records([String.t()], String.t(), String.t(), :ok | {:error, term()}) ::
          {:ok, :resumable | :unused} | {:error, term()}
  defp scan_scratch_records([], _dir, _scratch_dir, :ok), do: {:ok, :unused}
  defp scan_scratch_records([], _dir, _scratch_dir, {:error, _reason} = error), do: error

  defp scan_scratch_records([file | rest], dir, scratch_dir, status) do
    case inspect_scratch_record_file(Path.join(dir, file), scratch_dir) do
      {:ok, :resumable} ->
        {:ok, :resumable}

      {:ok, :unused} ->
        scan_scratch_records(rest, dir, scratch_dir, status)

      {:error, _reason} = error ->
        next_status = if status == :ok, do: error, else: status
        scan_scratch_records(rest, dir, scratch_dir, next_status)
    end
  end

  @spec inspect_scratch_record_file(String.t(), String.t()) ::
          {:ok, :resumable | :unused} | {:error, term()}
  defp inspect_scratch_record_file(path, scratch_dir) do
    case decode_effective_record(path, []) do
      {:ok, record} -> record_scratch_claim(record, scratch_dir)
      {:error, :enoent} -> {:ok, :unused}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec record_scratch_claim(map(), String.t()) :: {:ok, :resumable | :unused} | {:error, term()}
  defp record_scratch_claim(record, scratch_dir) do
    case decode_presentation(record) do
      {:ok, {_revision, draft}} ->
        has_draft? = not is_nil(draft)
        classify_record_scratch_claim(record, has_draft?, scratch_dir)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec classify_record_scratch_claim(map(), boolean(), String.t()) ::
          {:ok, :resumable | :unused} | {:error, term()}
  defp classify_record_scratch_claim(
         %{"version" => @envelope_version, "conversation" => nil},
         _has_draft?,
         _scratch_dir
       ),
       do: {:ok, :unused}

  defp classify_record_scratch_claim(
         %{"version" => @envelope_version, "conversation" => conversation},
         has_draft?,
         scratch_dir
       )
       when is_map(conversation),
       do: conversation_scratch_claim(conversation, has_draft?, scratch_dir)

  defp classify_record_scratch_claim(
         %{"version" => @envelope_version},
         _has_draft?,
         _scratch_dir
       ),
       do: {:error, :invalid_session_record}

  defp classify_record_scratch_claim(record, has_draft?, scratch_dir),
    do: conversation_scratch_claim(record, has_draft?, scratch_dir)

  @spec conversation_scratch_claim(map(), boolean(), String.t()) ::
          {:ok, :resumable | :unused} | {:error, term()}
  defp conversation_scratch_claim(conversation, has_draft?, scratch_dir) do
    if valid_scratch_conversation_shape?(conversation) do
      messages = Map.get(conversation, "messages") || []

      resumable? =
        Enum.any?(messages, &(Map.get(&1, "type") == "user")) or has_draft? or
          non_empty_continuation?(conversation) or interrupted_move_entry?(conversation)

      matching_scratch_claim(conversation, resumable?, scratch_dir)
    else
      {:error, :invalid_session_record}
    end
  end

  @spec valid_scratch_conversation_shape?(map()) :: boolean()
  defp valid_scratch_conversation_shape?(%{"id" => id} = conversation)
       when is_binary(id) and id != "" do
    conversation["version"] in [nil, 1, 2, 3, 4, 5, @version] and
      valid_messages_shape?(Map.get(conversation, "messages")) and
      valid_continuation_shape?(Map.get(conversation, "continuation")) and
      valid_working_folder_shape?(Map.get(conversation, "working_folder"))
  end

  defp valid_scratch_conversation_shape?(_conversation), do: false

  @spec valid_messages_shape?(term()) :: boolean()
  defp valid_messages_shape?(nil), do: true
  defp valid_messages_shape?(messages) when is_list(messages), do: Enum.all?(messages, &is_map/1)
  defp valid_messages_shape?(_other), do: false

  @spec valid_continuation_shape?(term()) :: boolean()
  defp valid_continuation_shape?(nil), do: true

  defp valid_continuation_shape?(%{} = continuation) do
    valid_optional_list?(Map.get(continuation, "messages")) and
      valid_optional_list?(Map.get(continuation, "boundaries"))
  end

  defp valid_continuation_shape?(_other), do: false

  @spec valid_optional_list?(term()) :: boolean()
  defp valid_optional_list?(nil), do: true
  defp valid_optional_list?(list) when is_list(list), do: true
  defp valid_optional_list?(_other), do: false

  @spec valid_working_folder_shape?(term()) :: boolean()
  defp valid_working_folder_shape?(nil), do: true

  defp valid_working_folder_shape?(%{"kind" => "scratch", "root" => root}),
    do: is_binary(root) and root != ""

  defp valid_working_folder_shape?(%{
         "kind" => "interrupted_move",
         "root" => root,
         "target" => target
       }),
       do: is_binary(root) and root != "" and is_binary(target) and target != ""

  defp valid_working_folder_shape?(%{"kind" => kind}) when is_binary(kind) and kind != "scratch",
    do: true

  defp valid_working_folder_shape?(_other), do: false

  @spec matching_scratch_claim(map(), boolean(), String.t()) ::
          {:ok, :resumable | :unused} | {:error, term()}
  defp matching_scratch_claim(
         %{"working_folder" => %{"kind" => "interrupted_move", "root" => root}},
         resumable?,
         scratch_dir
       )
       when is_binary(root) do
    if same_directory?(root, scratch_dir) and resumable?,
      do: {:ok, :resumable},
      else: {:ok, :unused}
  end

  defp matching_scratch_claim(
         %{"working_folder" => %{"kind" => "scratch", "root" => root} = entry},
         resumable?,
         scratch_dir
       )
       when is_binary(root) do
    case MingaAgent.WorkingFolder.restored(entry) do
      {:scratch, dir} ->
        if same_directory?(dir, scratch_dir) and resumable?,
          do: {:ok, :resumable},
          else: {:ok, :unused}

      {:unavailable, {:gone, :scratch, _root}} ->
        if same_directory?(root, scratch_dir) and resumable? and
             match?({:ok, _stat}, File.lstat(scratch_dir)),
           do: {:error, :scratch_unresolvable},
           else: {:ok, :unused}

      _other ->
        {:ok, :unused}
    end
  end

  defp matching_scratch_claim(_conversation, _resumable?, _scratch_dir), do: {:ok, :unused}

  @spec non_empty_continuation?(map()) :: boolean()
  defp non_empty_continuation?(%{"continuation" => %{"messages" => [_ | _]}}), do: true
  defp non_empty_continuation?(%{"continuation" => %{"boundaries" => [_ | _]}}), do: true
  defp non_empty_continuation?(_conversation), do: false

  @spec interrupted_move_entry?(map()) :: boolean()
  defp interrupted_move_entry?(%{"working_folder" => %{"kind" => "interrupted_move"}}), do: true
  defp interrupted_move_entry?(_conversation), do: false

  @spec same_directory?(String.t(), String.t()) :: boolean()
  defp same_directory?(dir, dir), do: true

  defp same_directory?(a, b), do: canonical_or_expand(a) == canonical_or_expand(b)

  @spec canonical_or_expand(String.t()) :: String.t()
  defp canonical_or_expand(path) do
    case Minga.Project.Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(path)
    end
  end

  @spec draft_recovery_entry(map(), String.t()) :: recovery_entry() | nil
  defp draft_recovery_entry(
         %{"version" => @envelope_version, "id" => id, "conversation" => nil} = record,
         path
       )
       when is_binary(id) do
    with :ok <- validate_presentation_id(id),
         ^id <- Path.basename(path, ".json"),
         {:ok, {_revision, %DraftSnapshot{}}} <- decode_presentation(record),
         {:ok, %{mtime: mtime}} <- File.stat(path, time: :posix),
         {:ok, time} <- DateTime.from_unix(mtime) do
      {:draft_only, id, DateTime.to_iso8601(time)}
    else
      _ -> nil
    end
  end

  defp draft_recovery_entry(_record, _path), do: nil

  @spec recovery_timestamp(recovery_entry()) :: String.t()
  defp recovery_timestamp({:conversation, meta}), do: meta.last_message_at
  defp recovery_timestamp({:draft_only, _id, timestamp}), do: timestamp

  @spec conversation_meta(term()) :: session_meta() | nil
  defp conversation_meta(%{"id" => id} = data) when is_binary(id) do
    if data["version"] in [nil, 1, 2, 3, 4, 5, @version] do
      messages = data["messages"] || []
      preview = first_user_preview(messages)
      timestamp = data["timestamp"] || ""
      last_message_at = data["last_message_at"] || timestamp

      %{
        id: id,
        timestamp: timestamp,
        last_message_at: last_message_at,
        title: stored_custom_title(data) || data["title"] || preview,
        archived?: data["archived"] == true,
        model_name: data["model_name"] || "unknown",
        provider_name: data["provider_name"] || "unknown",
        preview: preview,
        recent_messages: recent_messages(messages),
        message_count: Enum.count(messages),
        turn_count: count_user_messages(messages),
        cost: total_cost(data, messages),
        continuation_kind: continuation_kind(data)
      }
    end
  end

  defp conversation_meta(_conversation), do: nil

  @spec record_conversation(map()) :: map() | nil
  defp record_conversation(%{"version" => @envelope_version} = record), do: record["conversation"]
  defp record_conversation(record), do: record

  @spec continuation_kind(map()) ::
          :lossless | :legacy_reconstructed | :legacy_import_required
  defp continuation_kind(%{
         "version" => version,
         "continuation" => %{"provenance" => "legacy_reconstructed"}
       })
       when version in [2, 3, 4, 5, @version],
       do: :legacy_reconstructed

  defp continuation_kind(%{"version" => version})
       when version in [2, 3, 4, 5, @version],
       do: :lossless

  defp continuation_kind(_data), do: :legacy_import_required

  @spec title_from_messages([MingaAgent.Message.t()]) :: String.t()
  defp title_from_messages(messages) do
    messages
    |> Enum.find_value(fn
      {:user, text} when is_binary(text) -> text
      {:user, text, _attachments} when is_binary(text) -> text
      _ -> nil
    end)
    |> readable_title()
  end

  @spec first_user_preview([map()]) :: String.t()
  defp first_user_preview(messages) do
    messages
    |> Enum.find_value(fn
      %{"type" => "user", "text" => text} when is_binary(text) -> text
      _ -> nil
    end)
    |> readable_title()
  end

  @spec readable_title(String.t() | nil) :: String.t()
  defp readable_title(nil), do: "(empty)"

  defp readable_title(text) do
    text
    |> String.split("\n")
    |> hd()
    |> String.trim()
    |> truncate(80)
    |> case do
      "" -> "(empty)"
      title -> title
    end
  end

  @spec recent_messages([map()]) :: String.t()
  defp recent_messages(messages) do
    messages
    |> Enum.reverse()
    |> Enum.filter(fn m -> m["type"] in ["user", "assistant"] end)
    |> Enum.take(6)
    |> Enum.reverse()
    |> Enum.map_join(" ", fn m -> m["text"] || "" end)
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate(240)
  end

  @spec count_user_messages([map()]) :: non_neg_integer()
  defp count_user_messages(messages) do
    Enum.count(messages, fn m -> m["type"] == "user" end)
  end

  @spec total_cost(map(), [map()]) :: float()
  defp total_cost(data, messages) do
    case data["usage"] do
      %{"cost" => cost} when is_number(cost) -> cost
      _ -> Enum.reduce(messages, 0.0, fn m, acc -> acc + (get_in(m, ["data", "cost"]) || 0.0) end)
    end
  end

  @spec truncate(String.t(), pos_integer()) :: String.t()
  defp truncate(text, max_length) do
    if String.length(text) > max_length do
      String.slice(text, 0, max_length - 3) <> "..."
    else
      text
    end
  end

  @spec decode_json(String.t()) :: {:ok, term()} | {:error, term()}
  defp decode_json(json) do
    {:ok, JSON.decode!(json)}
  rescue
    e -> {:error, e}
  end
end
