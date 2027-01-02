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
  alias MingaAgent.SessionCatalog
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
  @typep catalog_update ::
           :refresh_stamp
           | {:changed, SessionCatalog.catalog_entry()}
           | {:changed_draft_only, String.t()}

  @empty_writable_facts %{presentation: {0, nil}, artifacts: {nil, []}}

  @typep snapshot_schema :: 2 | 4 | 5 | 6 | :model_v3 | :retention_v3

  @typedoc "Outcome derived from persisted session state without inferring completion from idle turns."
  @type saved_outcome :: :interrupted | :blocked | :unknown

  @typedoc "Session metadata for the picker (without full message content)."
  @type session_meta :: %{
          required(:id) => String.t(),
          required(:timestamp) => String.t(),
          required(:last_message_at) => String.t(),
          required(:title) => String.t(),
          required(:custom_title) => String.t() | nil,
          required(:model_name) => String.t(),
          required(:provider_name) => String.t(),
          required(:preview) => String.t(),
          required(:recent_messages) => String.t(),
          required(:message_count) => non_neg_integer(),
          required(:turn_count) => non_neg_integer(),
          required(:cost) => float(),
          required(:archived?) => boolean(),
          required(:project_path) => String.t() | nil,
          required(:continuation_kind) =>
            :lossless | :legacy_reconstructed | :legacy_import_required,
          optional(:saved_outcome) => saved_outcome() | nil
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
          optional(:completed_turns) => non_neg_integer() | nil,
          optional(:interrupted?) => boolean(),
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
           optional(:completed_turns) => non_neg_integer() | nil,
           optional(:interrupted?) => boolean(),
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
      with :ok <- validate_artifact_opts(opts, [:confirm_queue_commit, :before_rename]) do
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
        notify_metadata_changed(path, record)

      {:error, reason, :before_rename} ->
        {:error, reason}

      {:error, reason, :after_rename} ->
        confirm_metadata_commit(path, record, action, reason, synchronous)
    end
  end

  @spec confirm_metadata_commit(String.t(), map(), :rename | :archive, term(), :full | :off) ::
          :ok | {:error, term()}
  defp confirm_metadata_commit(path, record, action, reason, synchronous) do
    case sync_directory(Path.dirname(path), synchronous) do
      :ok -> notify_metadata_changed(path, record)
      {:error, sync_reason} -> {:error, {uncertain_metadata_change(action), reason, sync_reason}}
    end
  end

  @spec notify_metadata_changed(String.t(), map()) :: :ok
  defp notify_metadata_changed(path, record) do
    meta = conversation_meta(record_conversation(record))
    recovery = recovery_entry(record, path, nil)
    SessionCatalog.notify_file_changed(path, {meta, recovery})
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
    with {:ok, record, facts} <- read_record_for_write(path, id, opts),
         :ok <- reconcile_presentation_record(id, facts, opts) do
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
         %{presentation: {revision, draft}, artifacts: {generation, _refs}} = facts,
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
             {:ok, editable} <-
               normalize_missing_conversation_images(session_id, editable, facts, opts),
             candidate = Map.put(editable, "presentation", data),
             refs = conversation_references(record_conversation(candidate)),
             {:ok, encoded} <- encode_record(candidate, session_id, {next, draft}, refs),
             :ok <-
               save_record(
                 path,
                 session_id,
                 encoded,
                 generation,
                 opts,
                 :admit_draft,
                 :refresh_stamp
               ) do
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
         {:ok, encoded, catalog_update} <- encode_snapshot(data, presentation, previous) do
      save_record(path, id, encoded, previous_generation, opts, mode, catalog_update)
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
         {:ok, encoded, catalog_update} <- encode_snapshot(data, presentation, previous) do
      mode =
        if Keyword.get(opts, :confirm_queue_commit, false), do: :queue_transition, else: :ordinary

      save_record(path, id, encoded, previous_generation, opts, mode, catalog_update)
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
    with {:ok, _record, %{presentation: {revision, draft}} = facts} <-
           read_record_for_write(path, id, opts),
         :ok <- reconcile_presentation_record(id, facts, opts) do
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

  @doc "Captures an ordered batch of explicit text snapshots and commits them atomically at the exact composer revision."
  @spec attach_texts(
          String.t(),
          draft_revision(),
          DraftSnapshot.t(),
          [DraftAttachment.text_snapshot(), ...],
          String.t() | nil,
          keyword()
        ) ::
          {:ok, draft_revision(), {:texts, [DraftSnapshot.attachment(), ...]}} | {:error, term()}
  def attach_texts(id, expected, %DraftSnapshot{} = draft, [_ | _] = snapshots, config_dir, opts) do
    path = session_record_path(id, config_dir)

    with :ok <- validate_presentation_id(id),
         :ok <- validate_artifact_opts(opts),
         :ok <- DraftAttachment.validate_text_batch(snapshots) do
      with_record_workflow(path, fn ->
        attach_texts_at_revision(path, id, expected, draft, snapshots, opts)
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

  @spec attach_texts_at_revision(
          String.t(),
          String.t(),
          draft_revision(),
          DraftSnapshot.t(),
          [DraftAttachment.text_snapshot(), ...],
          keyword()
        ) ::
          {:ok, draft_revision(), {:texts, [DraftSnapshot.attachment(), ...]}} | {:error, term()}
  defp attach_texts_at_revision(path, id, expected, draft, snapshots, opts) do
    with {:ok, record, %{presentation: current} = facts} <- read_record_for_write(path, id, opts),
         {^expected, _draft} <- current,
         {:ok, store} <- ensure_artifact_store(id, opts) do
      commit_captured_texts(path, id, expected, draft, snapshots, {record, facts}, store, opts)
    else
      {:error, _reason} = error -> error
      {revision, _draft} -> {:error, {:stale_draft_revision, revision}}
    end
  end

  @spec commit_captured_texts(
          String.t(),
          String.t(),
          draft_revision(),
          DraftSnapshot.t(),
          [DraftAttachment.text_snapshot(), ...],
          {map(), writable_record_facts()},
          GenServer.server(),
          keyword()
        ) ::
          {:ok, draft_revision(), {:texts, [DraftSnapshot.attachment(), ...]}} | {:error, term()}
  defp commit_captured_texts(path, id, expected, draft, snapshots, record_facts, store, opts) do
    case capture_text_batch(store, snapshots, [], []) do
      {:ok, attachments, pins} ->
        updated = %{draft | attachments: Enum.reverse(attachments) ++ draft.attachments}

        result =
          with {:ok, encoded} <- encode_draft(updated),
               {:ok, revision} <-
                 save_presentation_revision(
                   path,
                   id,
                   record_facts,
                   expected,
                   encoded,
                   opts,
                   :attach_draft
                 ) do
            {:ok, revision, {:texts, attachments}}
          end

        Enum.each(pins, &ArtifactStore.release(store, &1))
        result

      {:error, reason, pins} ->
        Enum.each(pins, &ArtifactStore.release(store, &1))
        {:error, reason}
    end
  end

  @spec capture_text_batch(
          GenServer.server(),
          [DraftAttachment.text_snapshot()],
          [DraftSnapshot.attachment()],
          [tuple()]
        ) ::
          {:ok, [DraftSnapshot.attachment()], [tuple()]}
          | {:error, term(), [tuple()]}
  defp capture_text_batch(_store, [], attachments, pins),
    do: {:ok, Enum.reverse(attachments), pins}

  defp capture_text_batch(store, [snapshot | rest], attachments, pins) do
    case DraftAttachment.capture_text(store, snapshot) do
      {:ok, attachment, pin} ->
        capture_text_batch(store, rest, [attachment | attachments], [pin | pins])

      {:error, reason} ->
        {:error, reason, pins}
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
         {record, %{presentation: {expected, old_draft}, artifacts: {generation, _refs}} = facts},
         expected,
         {encoded_draft, draft},
         opts,
         mode
       ) do
    revision = expected + 1

    with {:ok, record} <- editable_presentation_record(record, id),
         {:ok, record} <- normalize_missing_conversation_images(id, record, facts, opts),
         encoded_presentation = presentation_revision(record, revision, encoded_draft),
         record = Map.put(record, "presentation", encoded_presentation),
         refs = conversation_references(record_conversation(record)),
         {:ok, encoded} <- encode_record(record, id, {revision, draft}, refs),
         catalog_update = presentation_catalog_update(record, id, old_draft, draft),
         :ok <- save_record(path, id, encoded, generation, opts, mode, catalog_update) do
      {:ok, revision}
    end
  end

  defp save_presentation_revision(
         _path,
         id,
         {%{"presentation" => %{"draft" => encoded_draft}},
          %{presentation: {revision, _old_draft}} = facts},
         expected,
         {encoded_draft, _draft},
         opts,
         _mode
       )
       when revision == expected + 1 do
    with :ok <- reconcile_presentation_record(id, facts, opts), do: {:ok, revision}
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

  @spec normalize_missing_conversation_images(
          String.t(),
          map(),
          writable_record_facts(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  defp normalize_missing_conversation_images(
         id,
         %{"conversation" => conv} = record,
         %{conversation: session},
         opts
       )
       when is_map(conv) and is_map(session) do
    image_refs = session_user_image_references(session)

    if image_refs == [] do
      {:ok, record}
    else
      with {:ok, store} <- artifact_store_for_reconciliation(id, image_refs, opts),
           {:ok, missing_tokens} <-
             collect_missing_image_tokens(store, Enum.uniq_by(image_refs, & &1.token)) do
        {:ok, put_normalized_conversation(record, conv, session, missing_tokens)}
      end
    end
  catch
    :exit, reason -> {:error, {:artifact_store_unavailable, reason}}
  end

  defp normalize_missing_conversation_images(_id, record, _facts, _opts), do: {:ok, record}

  @spec put_normalized_conversation(map(), map(), session_data(), MapSet.t(String.t())) :: map()
  defp put_normalized_conversation(record, conv, session, missing_tokens) do
    if MapSet.size(missing_tokens) == 0 do
      record
    else
      updated_conv =
        conv
        |> normalize_conv_messages(missing_tokens)
        |> normalize_conv_pending_inputs(session, missing_tokens)
        |> refresh_conv_artifact_generation()

      Map.put(record, "conversation", updated_conv)
    end
  end

  @spec normalize_conv_messages(map(), MapSet.t(String.t())) :: map()
  defp normalize_conv_messages(conv, missing_tokens) do
    messages = Enum.map(Map.get(conv, "messages", []), &normalize_raw_message(&1, missing_tokens))

    branches =
      Enum.map(Map.get(conv, "branches", []), fn
        %{"messages" => branch_msgs} = branch when is_list(branch_msgs) ->
          Map.put(
            branch,
            "messages",
            Enum.map(branch_msgs, &normalize_raw_message(&1, missing_tokens))
          )

        branch ->
          branch
      end)

    conv
    |> Map.put("messages", messages)
    |> Map.put("branches", branches)
  end

  @spec normalize_raw_message(term(), MapSet.t(String.t())) :: term()
  defp normalize_raw_message(
         %{"type" => "user", "attachments" => atts} = message,
         missing_tokens
       )
       when is_list(atts) do
    Map.put(message, "attachments", Enum.map(atts, &normalize_raw_attachment(&1, missing_tokens)))
  end

  defp normalize_raw_message(message, _missing_tokens), do: message

  @spec normalize_raw_attachment(term(), MapSet.t(String.t())) :: term()
  defp normalize_raw_attachment(
         %{"reference" => %{"token" => token}} = attachment,
         missing_tokens
       ) do
    if MapSet.member?(missing_tokens, token) do
      attachment |> Map.delete("reference") |> Map.put("available", false)
    else
      attachment
    end
  end

  defp normalize_raw_attachment(attachment, _missing_tokens), do: attachment

  @spec normalize_conv_pending_inputs(map(), session_data(), MapSet.t(String.t())) :: map()
  defp normalize_conv_pending_inputs(conv, %{pending_inputs: _} = session, missing_tokens) do
    if Map.has_key?(conv, "pending_inputs") do
      %{pending_inputs: updated} = maybe_mark_pending_inputs_missing(session, missing_tokens)
      Map.put(conv, "pending_inputs", ContinuationCodec.encode_pending_inputs(updated))
    else
      conv
    end
  end

  defp normalize_conv_pending_inputs(conv, _session, _missing_tokens), do: conv

  @spec refresh_conv_artifact_generation(map()) :: map()
  defp refresh_conv_artifact_generation(conv) do
    if Map.has_key?(conv, "artifact_generation") do
      Map.put(conv, "artifact_generation", snapshot_generation(conversation_references(conv)))
    else
      conv
    end
  end

  @spec reconcile_presentation_record(String.t(), writable_record_facts(), keyword()) ::
          :ok | {:error, term()}
  defp reconcile_presentation_record(_id, %{artifacts: {nil, _references}}, _opts), do: :ok

  defp reconcile_presentation_record(id, %{artifacts: {generation, references}} = facts, opts) do
    with {:ok, store} <- artifact_store_for_reconciliation(id, references, opts),
         {:ok, {pin_refs, _facts}} <- reconcile_user_image_availability(store, references, facts) do
      repair_snapshot_ownership(store, generation, pin_refs)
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
          :ordinary | :attach_draft | :admit_draft | :queue_transition,
          catalog_update()
        ) ::
          :ok | {:error, term()}
  defp save_record(
         path,
         id,
         {json, references, generation},
         previous_generation,
         opts,
         mode,
         catalog_update
       ) do
    synchronous = synchronous_mode(opts)

    with :ok <- ensure_private_dir(Path.dirname(path)),
         {:ok, store} <- pin_candidate(id, generation, references, opts) do
      case atomic_write_private_result(path, json, fault_injector(opts), synchronous, opts) do
        {:ok, :durable} ->
          finish_committed_snapshot(id, store, generation, references)
          apply_catalog_update(path, catalog_update)

        {:error, reason, :before_rename} ->
          release_failed_candidate(id, store, previous_generation, generation)
          {:error, reason}

        {:error, reason, :after_rename} when mode != :ordinary ->
          confirm_record_commit(
            path,
            {id, store, generation, references},
            mode,
            reason,
            synchronous,
            catalog_update
          )

        {:error, reason, :after_rename} ->
          {:error, {:snapshot_commit_uncertain, reason}}
      end
    end
  end

  @spec confirm_record_commit(
          String.t(),
          {String.t(), GenServer.server() | nil, String.t(), [Reference.t()]},
          :attach_draft | :admit_draft | :queue_transition,
          term(),
          :full | :off,
          catalog_update()
        ) :: :ok | {:error, term()}
  defp confirm_record_commit(
         path,
         {id, store, generation, references},
         mode,
         reason,
         synchronous,
         catalog_update
       ) do
    case sync_directory(Path.dirname(path), synchronous) do
      :ok ->
        finish_committed_snapshot(id, store, generation, references)
        apply_catalog_update(path, catalog_update)

      {:error, sync_reason} when mode == :queue_transition ->
        {:error, {:queue_commit_uncertain, reason, sync_reason}}

      {:error, sync_reason} ->
        {:error, {:draft_commit_uncertain, mode, reason, sync_reason}}
    end
  end

  @spec presentation_catalog_update(
          map(),
          String.t(),
          DraftSnapshot.t() | nil,
          DraftSnapshot.t() | nil
        ) :: catalog_update()
  defp presentation_catalog_update(record, id, old_draft, new_draft) do
    if is_nil(old_draft) == is_nil(new_draft) do
      :refresh_stamp
    else
      record
      |> record_conversation()
      |> draft_transition_catalog_update(id, not is_nil(new_draft))
    end
  end

  @spec draft_transition_catalog_update(map() | nil, String.t(), boolean()) :: catalog_update()
  defp draft_transition_catalog_update(nil, _id, false), do: {:changed, {nil, nil}}
  defp draft_transition_catalog_update(nil, id, true), do: {:changed_draft_only, id}

  defp draft_transition_catalog_update(conversation, _id, has_draft?) do
    case conversation_meta(conversation) do
      %{turn_count: 0} = meta ->
        {:changed, {meta, if(has_draft?, do: {:conversation, meta})}}

      _other ->
        :refresh_stamp
    end
  end

  @spec apply_catalog_update(String.t(), catalog_update()) :: :ok
  defp apply_catalog_update(path, :refresh_stamp), do: SessionCatalog.refresh_stamp(path)

  defp apply_catalog_update(path, {:changed, entry}),
    do: SessionCatalog.notify_file_changed(path, entry)

  defp apply_catalog_update(path, {:changed_draft_only, id}) do
    with {:ok, unix_mtime} <- resolve_mtime(path, nil),
         {:ok, time} <- DateTime.from_unix(unix_mtime) do
      SessionCatalog.notify_file_changed(
        path,
        {nil, {:draft_only, id, DateTime.to_iso8601(time)}}
      )
    else
      _other -> :ok
    end
  end

  @spec encode_snapshot(session_data(), {map() | nil, presentation()}, map()) ::
          {:ok, {String.t(), [Reference.t()], String.t()}, catalog_update()} | {:error, term()}
  defp encode_snapshot(data, {encoded_presentation, {_rev, draft} = presentation}, previous) do
    conversation = carry_user_metadata(serialize(data), record_conversation(previous))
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

    with {:ok, encoded} <- encode_record(record, data.id, presentation, references) do
      meta = conversation_meta(conversation)
      recovery = recovery_entry_for_meta(meta, not is_nil(draft))
      {:ok, encoded, {:changed, {meta, recovery}}}
    end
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

        %{"type" => "user", "attachments" => attachments} when is_list(attachments) ->
          user_attachment_references(attachments)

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

  @spec validate_artifact_opts(term(), [atom()]) :: :ok | {:error, :invalid_artifact_options}
  defp validate_artifact_opts(opts, extra_keys \\ []) do
    allowed = [:artifact_runtime, :fault_injector | extra_keys]
    before_rename = Keyword.get(opts, :before_rename)

    if Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == [] and
         is_boolean(Keyword.get(opts, :confirm_queue_commit, false)) and
         (is_nil(before_rename) or is_function(before_rename, 0)) do
      :ok
    else
      {:error, :invalid_artifact_options}
    end
  end

  @spec fault_injector(keyword()) :: FaultInjector.t()
  defp fault_injector(opts), do: Keyword.get(opts, :fault_injector)

  @spec read_record_for_write(String.t(), String.t(), keyword()) ::
          {:ok, map(), writable_record_facts()} | {:error, term()}
  defp read_record_for_write(path, id, opts) do
    case read_durable_record(path, opts) do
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

  @spec read_durable_record(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defp read_durable_record(path, opts) do
    with :ok <- FaultInjector.run(fault_injector(opts), :before_session_snapshot_recovery_sync),
         :ok <- sync_existing_directory(Path.dirname(path), synchronous_mode(opts)),
         {:ok, json} <- File.read(path),
         {:ok, data} when is_map(data) <- decode_json(json) do
      {:ok, data}
    else
      {:ok, _other} -> {:error, :invalid_session_record}
      {:error, _reason} = error -> error
    end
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

  @doc "Opens a saved record, distinguishing a draft-only record from a missing conversation."
  @spec load_recoverable(String.t(), String.t() | nil, keyword()) ::
          {:ok, session_data() | :draft_only} | {:error, term()}
  def load_recoverable(session_id, config_dir \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_presentation_id(session_id),
         :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> load_record(path, session_id, opts) end)
    end
  end

  @doc "Reads a saved record for read-only preview without syncing directories or touching artifact stores."
  @spec load_preview(String.t(), String.t() | nil) ::
          {:ok, session_data() | :draft_only} | {:error, term()}
  def load_preview(session_id, config_dir \\ nil) when is_binary(session_id) do
    with :ok <- validate_presentation_id(session_id),
         {:ok, data} <- read_record(session_id, config_dir),
         {:ok, facts} <- decode_record_facts(data, session_id) do
      recoverable_record(facts)
    end
  end

  @spec load_record(String.t(), String.t(), keyword()) ::
          {:ok, session_data() | :draft_only} | {:error, term()}
  defp load_record(path, id, opts) do
    with {:ok, data} <- read_durable_record(path, opts),
         {:ok, %{artifacts: {generation, references}} = facts} <- decode_record_facts(data, id),
         {:ok, store} <- artifact_store_for_reconciliation(id, references, opts),
         {:ok, {pin_refs, facts}} <- reconcile_user_image_availability(store, references, facts),
         :ok <- repair_snapshot_ownership(store, generation, pin_refs) do
      recoverable_record(facts)
    end
  catch
    :exit, reason -> {:error, {:artifact_store_unavailable, reason}}
  end

  # User-message image copies are optional on restore: a definitively missing stored copy
  # marks the attachment unavailable instead of failing session load via `ArtifactStore.pin/4`.
  # Transient store errors abort the load so healthy images are never unpinned.
  @spec reconcile_user_image_availability(
          GenServer.server() | nil,
          [Reference.t()],
          record_facts()
        ) ::
          {:ok, {[Reference.t()], record_facts()}}
          | {:error, {:artifact_store_unavailable, term()}}
  defp reconcile_user_image_availability(nil, references, facts),
    do: {:ok, {references, facts}}

  defp reconcile_user_image_availability(
         _store,
         references,
         %{conversation: :no_conversation} = facts
       ),
       do: {:ok, {references, facts}}

  defp reconcile_user_image_availability(_store, references, facts)
       when not is_map_key(facts, :conversation),
       do: {:ok, {references, facts}}

  defp reconcile_user_image_availability(store, references, %{conversation: session} = facts) do
    image_refs = session_user_image_references(session)

    if image_refs == [] do
      {:ok, {references, facts}}
    else
      case collect_missing_image_tokens(store, Enum.uniq_by(image_refs, & &1.token)) do
        {:ok, missing_tokens} ->
          {:ok, apply_missing_image_tokens(session, references, facts, missing_tokens)}

        {:error, reason} ->
          {:error, {:artifact_store_unavailable, reason}}
      end
    end
  end

  @spec apply_missing_image_tokens(
          session_data(),
          [Reference.t()],
          record_facts(),
          MapSet.t(String.t())
        ) :: {[Reference.t()], record_facts()}
  defp apply_missing_image_tokens(session, references, facts, missing_tokens) do
    if MapSet.size(missing_tokens) == 0 do
      {references, facts}
    else
      pin_refs = Enum.reject(references, &MapSet.member?(missing_tokens, &1.token))
      updated_session = mark_missing_user_images(session, missing_tokens)
      {pin_refs, %{facts | conversation: updated_session}}
    end
  end

  @spec collect_missing_image_tokens(GenServer.server(), [Reference.t()]) ::
          {:ok, MapSet.t(String.t())} | {:error, term()}
  defp collect_missing_image_tokens(store, refs) do
    Enum.reduce_while(refs, {:ok, MapSet.new()}, fn ref, {:ok, missing} ->
      case DraftAttachment.availability(store, ref) do
        :available -> {:cont, {:ok, missing}}
        :missing -> {:cont, {:ok, MapSet.put(missing, ref.token)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @spec user_attachment_references([term()]) :: [Reference.t()]
  defp user_attachment_references(attachments) do
    Enum.flat_map(attachments, fn
      %{"available" => false} ->
        []

      %{"reference" => encoded} when is_map(encoded) ->
        case decode_attachment_reference(encoded) do
          {:ok, %Reference{} = ref} -> [ref]
          _invalid -> []
        end

      _other ->
        []
    end)
  end

  @spec session_user_image_references(session_data()) :: [Reference.t()]
  defp session_user_image_references(session) do
    main = Map.get(session, :messages, [])

    branch_msgs =
      Enum.flat_map(Map.get(session, :branches, []), fn
        %MingaAgent.Branch{entries: entries} -> Enum.map(entries, & &1.message)
        {_name, msgs, _ids, _at} -> msgs
      end)

    transcript_refs =
      Enum.flat_map(main ++ branch_msgs, fn
        %MingaAgent.TranscriptEntry{message: message} -> message_image_references(message)
        {message, _facts} -> message_image_references(message)
        message -> message_image_references(message)
      end)

    transcript_refs ++ pending_input_image_references(Map.get(session, :pending_inputs))
  end

  @spec pending_input_image_references(term()) :: [Reference.t()]
  defp pending_input_image_references({_next, steering, follow_up, _receipts})
       when is_list(steering) and is_list(follow_up) do
    for queue <- [steering, follow_up],
        {_id, _revision, parts, _attachments, _source} <- queue,
        is_list(parts),
        %ReqLLM.Message.ContentPart{type: type, metadata: metadata} <- parts,
        type in [:image, :image_url],
        is_map(metadata),
        %Reference{} = ref <- [metadata[:reference]],
        Map.get(metadata, :available?, true) == true,
        do: ref
  end

  defp pending_input_image_references(_pending), do: []

  @spec message_image_references(MingaAgent.Message.t()) :: [Reference.t()]
  defp message_image_references({:user, _text, attachments}) when is_list(attachments),
    do: attachment_struct_references(attachments)

  defp message_image_references({:user, _text, attachments, :sent_now})
       when is_list(attachments),
       do: attachment_struct_references(attachments)

  defp message_image_references(_message), do: []

  @spec attachment_struct_references([MingaAgent.Message.image_attachment()]) :: [Reference.t()]
  defp attachment_struct_references(attachments) do
    for %{reference: %Reference{} = ref} = att <- attachments,
        Map.get(att, :available?, true) == true,
        do: ref
  end

  @spec mark_missing_user_images(session_data(), MapSet.t(String.t())) :: session_data()
  defp mark_missing_user_images(session, missing_tokens) do
    messages =
      Enum.map(Map.get(session, :messages, []), &mark_entry_missing_images(&1, missing_tokens))

    branches =
      Enum.map(Map.get(session, :branches, []), fn
        %MingaAgent.Branch{entries: entries} = branch ->
          updated_entries =
            Enum.map(entries, fn %MingaAgent.TranscriptEntry{message: msg} = entry ->
              %{entry | message: mark_message_missing_images(msg, missing_tokens)}
            end)

          %{branch | entries: updated_entries}

        {name, branch_msgs, ids, created_at} ->
          {name, Enum.map(branch_msgs, &mark_entry_missing_images(&1, missing_tokens)), ids,
           created_at}
      end)

    session
    |> Map.put(:messages, messages)
    |> Map.put(:branches, branches)
    |> maybe_mark_pending_inputs_missing(missing_tokens)
  end

  @spec maybe_mark_pending_inputs_missing(session_data(), MapSet.t(String.t())) :: session_data()
  defp maybe_mark_pending_inputs_missing(
         %{pending_inputs: {next, steering, follow_up, receipts}} = session,
         missing_tokens
       ) do
    updated_steering = Enum.map(steering, &mark_queued_input_missing(&1, missing_tokens))
    updated_follow_up = Enum.map(follow_up, &mark_queued_input_missing(&1, missing_tokens))
    Map.put(session, :pending_inputs, {next, updated_steering, updated_follow_up, receipts})
  end

  defp maybe_mark_pending_inputs_missing(session, _missing_tokens), do: session

  @spec mark_queued_input_missing(TurnExecution.queued_input(), MapSet.t(String.t())) ::
          TurnExecution.queued_input()
  defp mark_queued_input_missing({id, revision, parts, attachments, source}, missing_tokens)
       when is_list(parts) do
    updated_parts =
      Enum.map(parts, &mark_content_part_missing(&1, missing_tokens))

    {id, revision, updated_parts, attachments, source}
  end

  defp mark_queued_input_missing(input, _missing_tokens), do: input

  @spec mark_content_part_missing(term(), MapSet.t(String.t())) :: term()
  defp mark_content_part_missing(
         %ReqLLM.Message.ContentPart{
           type: type,
           metadata: %{reference: %Reference{token: token}} = metadata
         } = part,
         missing_tokens
       )
       when type in [:image, :image_url] do
    if MapSet.member?(missing_tokens, token) do
      updated_metadata = metadata |> Map.put(:available?, false) |> Map.put(:reference, nil)
      %{part | metadata: updated_metadata}
    else
      part
    end
  end

  defp mark_content_part_missing(part, _missing_tokens), do: part

  @spec mark_entry_missing_images(term(), MapSet.t(String.t())) :: term()
  defp mark_entry_missing_images(%MingaAgent.TranscriptEntry{message: message} = entry, missing),
    do: %{entry | message: mark_message_missing_images(message, missing)}

  defp mark_entry_missing_images({message, facts}, missing_tokens),
    do: {mark_message_missing_images(message, missing_tokens), facts}

  defp mark_entry_missing_images(message, missing_tokens),
    do: mark_message_missing_images(message, missing_tokens)

  @spec mark_message_missing_images(MingaAgent.Message.t(), MapSet.t(String.t())) ::
          MingaAgent.Message.t()
  defp mark_message_missing_images({:user, text, attachments}, missing_tokens)
       when is_list(attachments),
       do: {:user, text, mark_attachments_missing(attachments, missing_tokens)}

  defp mark_message_missing_images({:user, text, attachments, :sent_now}, missing_tokens)
       when is_list(attachments),
       do: {:user, text, mark_attachments_missing(attachments, missing_tokens), :sent_now}

  defp mark_message_missing_images(message, _missing_tokens), do: message

  @spec mark_attachments_missing([MingaAgent.Message.image_attachment()], MapSet.t(String.t())) ::
          [MingaAgent.Message.image_attachment()]
  defp mark_attachments_missing(attachments, missing_tokens) do
    Enum.map(attachments, fn
      %{reference: %Reference{token: token}} = att ->
        if MapSet.member?(missing_tokens, token) do
          att |> Map.put(:available?, false) |> Map.put(:reference, nil)
        else
          att
        end

      att ->
        att
    end)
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
    runtime = Keyword.get_lazy(opts, :artifact_runtime, &ArtifactStores.default_runtime/0)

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

    with {:ok, json} <- File.read(path),
         {:ok, data} when is_map(data) <- decode_json(json) do
      {:ok, data}
    else
      {:ok, _other} -> {:error, :invalid_session_record}
      {:error, reason} -> {:error, reason}
    end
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
  defp valid_attachment?(%{"filename" => filename, "size_kb" => size_kb} = attachment) do
    is_binary(filename) and is_integer(size_kb) and size_kb >= 0 and
      valid_optional_string?(attachment, "label") and
      valid_optional_string?(attachment, "sha256") and
      valid_optional_string?(attachment, "media_type") and
      valid_optional_non_neg_int?(attachment, "byte_size") and
      valid_optional_non_neg_int?(attachment, "start_byte") and
      valid_optional_non_neg_int?(attachment, "end_byte") and
      valid_optional_boolean?(attachment, "available") and
      valid_optional_reference?(attachment)
  end

  defp valid_attachment?(_attachment), do: false

  @spec valid_optional_string?(map(), String.t()) :: boolean()
  defp valid_optional_string?(map, key) do
    case Map.fetch(map, key) do
      :error -> true
      {:ok, nil} -> true
      {:ok, value} -> is_binary(value)
    end
  end

  @spec valid_optional_non_neg_int?(map(), String.t()) :: boolean()
  defp valid_optional_non_neg_int?(map, key) do
    case Map.fetch(map, key) do
      :error -> true
      {:ok, nil} -> true
      {:ok, value} -> is_integer(value) and value >= 0
    end
  end

  @spec valid_optional_boolean?(map(), String.t()) :: boolean()
  defp valid_optional_boolean?(map, key) do
    case Map.fetch(map, key) do
      :error -> true
      {:ok, value} -> is_boolean(value)
    end
  end

  @spec valid_optional_reference?(map()) :: boolean()
  defp valid_optional_reference?(map) do
    case Map.fetch(map, "reference") do
      :error ->
        true

      {:ok, nil} ->
        true

      {:ok, encoded} when is_map(encoded) ->
        match?({:ok, %Reference{}}, decode_attachment_reference(encoded))

      _invalid ->
        false
    end
  end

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
    if SessionCatalog.running?() do
      {_version, %{sessions: sessions}} = SessionCatalog.reconcile(config_dir)
      sessions
    else
      config_dir
      |> list_records(fn record, _path -> conversation_meta(record_conversation(record)) end)
      |> Enum.sort_by(& &1.last_message_at, :desc)
    end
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

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&(String.ends_with?(&1, ".json") and not String.ends_with?(&1, ".tmp")))
        |> scan_scratch_records(dir, scratch_dir, :ok)

      {:error, :enoent} ->
        {:ok, :unused}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Lists conversations and non-empty draft-only records without exposing unsent input.

  A conversation that was never prompted and holds no draft is not listed: there is nothing in it to go back to. Such a record, for example the session a resume started before it restored the chosen conversation, stays on disk untouched; it is only left out of the list.
  """
  @spec list_recoverable(String.t() | nil) :: [recovery_entry()]
  def list_recoverable(config_dir \\ nil) do
    if SessionCatalog.running?() do
      {_version, %{recoverable: recoverable}} = SessionCatalog.reconcile(config_dir)
      recoverable
    else
      config_dir
      |> list_records(&recovery_entry/2)
      |> Enum.sort_by(&recovery_timestamp/1, :desc)
    end
  end

  @doc false
  @spec read_catalog_entry(String.t(), integer()) :: SessionCatalog.catalog_entry()
  def read_catalog_entry(path, mtime) when is_binary(path) and is_integer(mtime) do
    with {:ok, json} <- File.read(path),
         {:ok, record} when is_map(record) <- decode_json(json) do
      meta = conversation_meta(record_conversation(record))
      recovery = recovery_entry_from_meta(meta, record, path, mtime)
      {meta, recovery}
    else
      _other -> {nil, nil}
    end
  rescue
    _error -> {nil, nil}
  end

  @spec list_records(String.t() | nil, (map(), String.t() -> item | nil)) :: [item]
        when item: term()
  defp list_records(config_dir, project) do
    dir = sessions_dir(config_dir)

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.reject(&String.ends_with?(&1, ".tmp"))
        |> Enum.map(&project_listed_record(Path.join(dir, &1), project))
        |> Enum.reject(&is_nil/1)

      {:error, _} ->
        []
    end
  end

  @spec project_listed_record(String.t(), (map(), String.t() -> item | nil)) :: item | nil
        when item: term()
  defp project_listed_record(path, project) do
    with {:ok, json} <- File.read(path),
         {:ok, record} when is_map(record) <- decode_json(json) do
      project.(record, path)
    else
      _ -> nil
    end
  end

  # Every boundary save lands here, and the directory is almost always already private. A raw stat answers that
  # with one system call in this process. File.mkdir_p and File.chmod go through the VM's single file server,
  # twice for every component of the path, so a busy VM made each save queue behind every other file operation.
  @spec ensure_private_dir(String.t()) :: :ok | {:error, term()}
  defp ensure_private_dir(dir) do
    case :file.read_file_info(dir, [:raw]) do
      {:ok, info} -> ensure_private_dir(dir, File.Stat.from_record(info))
      {:error, _reason} -> create_private_dir(dir)
    end
  end

  @spec ensure_private_dir(String.t(), File.Stat.t()) :: :ok | {:error, term()}
  defp ensure_private_dir(_dir, %File.Stat{type: :directory, mode: mode})
       when Bitwise.band(mode, 0o7777) == 0o700,
       do: :ok

  defp ensure_private_dir(dir, %File.Stat{}), do: create_private_dir(dir)

  @spec create_private_dir(String.t()) :: :ok | {:error, term()}
  defp create_private_dir(dir) do
    case File.mkdir_p(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, _reason} = error -> error
    end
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

  @spec atomic_write_private_result(
          String.t(),
          String.t(),
          FaultInjector.t(),
          :full | :off,
          keyword()
        ) :: {:ok, :durable} | {:error, term(), :before_rename | :after_rename}
  defp atomic_write_private_result(path, contents, fault_injector, synchronous, opts \\ []) do
    tmp_path = path <> ".tmp"
    directory = Path.dirname(path)

    before_rename =
      with :ok <- ensure_private_dir(directory),
           :ok <- write_private_file(tmp_path, contents, synchronous),
           :ok <- FaultInjector.run(fault_injector, :before_session_snapshot_rename),
           :ok <- run_before_rename(Keyword.get(opts, :before_rename)),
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

  @spec run_before_rename((-> :ok | {:error, term()}) | nil) :: :ok | {:error, term()}
  defp run_before_rename(nil), do: :ok

  defp run_before_rename(fun) when is_function(fun, 0) do
    case fun.() do
      :ok -> :ok
      {:error, _reason} = error -> error
      other -> {:error, {:before_commit_failed, other}}
    end
  rescue
    exception -> {:error, {:before_commit_failed, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {:before_commit_failed, {kind, reason}}}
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

  @doc "Durably unlinks only a transcript record without dropping its retained artifact record."
  @spec remove_transcript(String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def remove_transcript(session_id, config_dir \\ nil, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    path = session_record_path(session_id, config_dir)

    with :ok <- validate_artifact_opts(opts) do
      with_record_workflow(path, fn -> remove_session_record(path, synchronous_mode(opts)) end)
    end
  end

  @doc "Drops a session's retained artifact record through the existing artifact cleanup path."
  @spec delete_artifacts(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_artifacts(session_id, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    with :ok <- validate_artifact_opts(opts) do
      delete_artifact_record(session_id, opts)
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
    result =
      case File.rm(path) do
        :ok -> sync_directory(Path.dirname(path), synchronous)
        {:error, :enoent} -> sync_existing_directory(Path.dirname(path), synchronous)
        {:error, _reason} = error -> error
      end

    case result do
      :ok -> SessionCatalog.notify_file_deleted(path)
      {:error, _reason} = error -> error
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
    |> put_completed_turns(Map.get(data, :completed_turns))
    |> put_interrupted(Map.get(data, :interrupted?, false))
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

  @spec put_completed_turns(map(), non_neg_integer() | nil) :: map()
  defp put_completed_turns(data, count) when is_integer(count) and count >= 0,
    do: Map.put(data, "completed_turns", count)

  defp put_completed_turns(data, _unknown), do: data

  @spec deserialize_completed_turns(term()) :: non_neg_integer() | nil
  defp deserialize_completed_turns(count) when is_integer(count) and count >= 0, do: count
  defp deserialize_completed_turns(_unknown), do: nil

  @spec put_interrupted(map(), boolean()) :: map()
  defp put_interrupted(data, true), do: Map.put(data, "interrupted", true)
  defp put_interrupted(data, _false), do: data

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
    %{
      "type" => "user",
      "text" => text,
      "attachments" => Enum.map(attachments, &serialize_attachment/1)
    }
  end

  defp serialize_message({:user, text, attachments, :sent_now}) do
    %{
      "type" => "user",
      "text" => text,
      "attachments" => Enum.map(attachments, &serialize_attachment/1),
      "sent_now" => true
    }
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

  @spec serialize_attachment(MingaAgent.Message.image_attachment()) :: map()
  defp serialize_attachment(attachment) do
    base = %{
      "filename" => Map.get(attachment, :filename, "image"),
      "size_kb" => Map.get(attachment, :size_kb, 0)
    }

    base =
      Enum.reduce(
        [:label, :sha256, :media_type, :byte_size, :start_byte, :end_byte],
        base,
        fn key, acc ->
          case Map.get(attachment, key) do
            nil -> acc
            value -> Map.put(acc, Atom.to_string(key), value)
          end
        end
      )

    base =
      case Map.fetch(attachment, :available?) do
        {:ok, value} when is_boolean(value) -> Map.put(base, "available", value)
        _missing -> base
      end

    case {Map.get(attachment, :reference), Map.get(attachment, :available?, true)} do
      {%Reference{} = ref, true} -> Map.put(base, "reference", encode_attachment_reference(ref))
      _none_or_unavailable -> base
    end
  end

  @spec encode_attachment_reference(Reference.t()) :: map()
  defp encode_attachment_reference(%Reference{} = reference) do
    %{
      "token" => reference.token,
      "media_type" => reference.media_type,
      "bytes" => reference.bytes,
      "items" => reference.items,
      "sha256" => reference.sha256
    }
  end

  @spec decode_attachment_reference(map()) :: {:ok, Reference.t()} | {:error, term()}
  defp decode_attachment_reference(
         %{
           "token" => token,
           "media_type" => media_type,
           "bytes" => bytes,
           "sha256" => sha256
         } = encoded
       ) do
    Reference.new(
      token: token,
      media_type: media_type,
      bytes: bytes,
      items: encoded["items"],
      sha256: sha256
    )
  end

  defp decode_attachment_reference(_encoded), do: {:error, :invalid_reference}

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
    usage = MingaAgent.TurnUsage.normalize(usage)

    %{
      "input" => usage.input,
      "output" => usage.output,
      "cache_read" => usage.cache_read,
      "cache_write" => usage.cache_write,
      "cost" => usage.cost,
      "tokens_provenance" => Atom.to_string(usage.tokens_provenance),
      "cost_provenance" => Atom.to_string(usage.cost_provenance),
      "cache_read_reported" => usage.cache_read_reported?,
      "cache_write_reported" => usage.cache_write_reported?,
      "missing_usage" => usage.missing_usage?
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
      completed_turns: deserialize_completed_turns(data["completed_turns"]),
      interrupted?: data["interrupted"] == true,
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

    base = %{
      filename: Map.get(attachment, "filename", "image"),
      size_kb: Map.get(attachment, "size_kb", 0)
    }

    base =
      Enum.reduce(
        [
          {"label", :label},
          {"sha256", :sha256},
          {"media_type", :media_type},
          {"byte_size", :byte_size},
          {"start_byte", :start_byte},
          {"end_byte", :end_byte}
        ],
        base,
        fn {str_key, atom_key}, acc ->
          case Map.get(attachment, str_key) do
            nil -> acc
            value -> Map.put(acc, atom_key, value)
          end
        end
      )

    base =
      case Map.fetch(attachment, "available") do
        {:ok, value} when is_boolean(value) -> Map.put(base, :available?, value)
        _missing -> base
      end

    case Map.get(attachment, "reference") do
      encoded when is_map(encoded) ->
        case decode_attachment_reference(encoded) do
          {:ok, %Reference{} = ref} -> Map.put(base, :reference, ref)
          _invalid -> base
        end

      _none ->
        base
    end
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
    input = data["input"] || 0
    output = data["output"] || 0
    cache_read = data["cache_read"] || 0
    cache_write = data["cache_write"] || 0
    cost = data["cost"] || 0.0

    default_tokens_prov =
      if input > 0 or output > 0 or cache_read > 0 or cache_write > 0,
        do: :reported,
        else: :unknown

    default_cost_prov = if cost != 0.0, do: :reported, else: :unknown

    tokens_provenance = parse_provenance(data["tokens_provenance"], default_tokens_prov)

    %MingaAgent.TurnUsage{
      input: input,
      output: output,
      cache_read: cache_read,
      cache_write: cache_write,
      cost: cost,
      tokens_provenance: tokens_provenance,
      cost_provenance: parse_provenance(data["cost_provenance"], default_cost_prov),
      cache_read_reported?: parse_reported_flag(data["cache_read_reported"], cache_read > 0),
      cache_write_reported?: parse_reported_flag(data["cache_write_reported"], cache_write > 0),
      missing_usage?: parse_reported_flag(data["missing_usage"], false)
    }
  end

  @spec parse_reported_flag(term(), boolean()) :: boolean()
  defp parse_reported_flag(flag, _default) when is_boolean(flag), do: flag
  defp parse_reported_flag(_other, default), do: default

  @spec parse_provenance(term(), MingaAgent.TurnUsage.provenance()) ::
          MingaAgent.TurnUsage.provenance()
  defp parse_provenance("reported", _default), do: :reported
  defp parse_provenance("estimated", _default), do: :estimated
  defp parse_provenance("unknown", _default), do: :unknown
  defp parse_provenance(_other, default), do: default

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
  defp recovery_entry(record, path), do: recovery_entry(record, path, nil)

  @spec recovery_entry(map(), String.t(), integer() | nil) :: recovery_entry() | nil
  defp recovery_entry(record, path, mtime) do
    record
    |> record_conversation()
    |> conversation_meta()
    |> recovery_entry_from_meta(record, path, mtime)
  end

  @spec recovery_entry_from_meta(session_meta() | nil, map(), String.t(), integer() | nil) ::
          recovery_entry() | nil
  defp recovery_entry_from_meta(nil, record, path, mtime),
    do: draft_recovery_entry(record, path, mtime)

  defp recovery_entry_from_meta(meta, record, _path, _mtime),
    do: recovery_entry_for_meta(meta, draft?(record))

  @spec recovery_entry_for_meta(session_meta() | nil, boolean()) :: recovery_entry() | nil
  defp recovery_entry_for_meta(nil, _has_draft?), do: nil
  defp recovery_entry_for_meta(%{turn_count: 0} = meta, true), do: {:conversation, meta}
  defp recovery_entry_for_meta(%{turn_count: 0}, false), do: nil
  defp recovery_entry_for_meta(meta, _has_draft?), do: {:conversation, meta}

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
    case File.read(path) do
      {:ok, json} ->
        case decode_json(json) do
          {:ok, record} when is_map(record) -> record_scratch_claim(record, scratch_dir)
          {:ok, _other} -> {:error, :invalid_session_record}
          {:error, reason} -> {:error, reason}
        end

      {:error, :enoent} ->
        {:ok, :unused}

      {:error, reason} ->
        {:error, reason}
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
          non_empty_continuation?(conversation)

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

  defp valid_working_folder_shape?(%{"kind" => kind}) when is_binary(kind) and kind != "scratch",
    do: true

  defp valid_working_folder_shape?(_other), do: false

  @spec matching_scratch_claim(map(), boolean(), String.t()) ::
          {:ok, :resumable | :unused} | {:error, term()}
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

  @spec draft_recovery_entry(map(), String.t(), integer() | nil) :: recovery_entry() | nil
  defp draft_recovery_entry(
         %{"version" => @envelope_version, "id" => id, "conversation" => nil} = record,
         path,
         mtime
       )
       when is_binary(id) do
    with :ok <- validate_presentation_id(id),
         ^id <- Path.basename(path, ".json"),
         {:ok, {_revision, %DraftSnapshot{}}} <- decode_presentation(record),
         {:ok, unix_mtime} <- resolve_mtime(path, mtime),
         {:ok, time} <- DateTime.from_unix(unix_mtime) do
      {:draft_only, id, DateTime.to_iso8601(time)}
    else
      _ -> nil
    end
  end

  defp draft_recovery_entry(_record, _path, _mtime), do: nil

  @spec resolve_mtime(String.t(), integer() | nil) :: {:ok, integer()} | {:error, term()}
  defp resolve_mtime(_path, mtime) when is_integer(mtime), do: {:ok, mtime}

  defp resolve_mtime(path, nil) do
    case :file.read_file_info(String.to_charlist(path), [:raw, time: :posix]) do
      {:ok, info} -> {:ok, File.Stat.from_record(info).mtime}
      {:error, _reason} = error -> error
    end
  end

  @spec recovery_timestamp(recovery_entry()) :: String.t()
  defp recovery_timestamp({:conversation, meta}), do: meta.last_message_at
  defp recovery_timestamp({:draft_only, _id, timestamp}), do: timestamp

  @spec conversation_meta(term()) :: session_meta() | nil
  defp conversation_meta(%{"id" => id} = data) when is_binary(id) do
    if valid_meta_shape?(data) do
      messages = data["messages"] || []
      preview = first_user_preview(messages)
      turns = count_user_messages(messages)
      timestamp = data["timestamp"] || ""
      last_message_at = data["last_message_at"] || timestamp

      %{
        id: id,
        timestamp: timestamp,
        last_message_at: last_message_at,
        title:
          stored_custom_title(data) ||
            default_title_from_stored_messages(messages) ||
            bounded_string(data["title"], 256) ||
            preview,
        custom_title: stored_custom_title(data),
        archived?: data["archived"] == true,
        project_path: stored_working_folder_root(data["working_folder"]),
        model_name: bounded_string(data["model_name"], 128) || "unknown",
        provider_name: bounded_string(data["provider_name"], 128) || "unknown",
        preview: preview,
        recent_messages: recent_messages(messages),
        message_count: Enum.count(messages),
        turn_count: turns,
        cost: total_cost(data, messages),
        continuation_kind: continuation_kind(data),
        saved_outcome: saved_outcome(data, turns)
      }
    end
  end

  defp conversation_meta(_conversation), do: nil

  @spec valid_meta_shape?(map()) :: boolean()
  defp valid_meta_shape?(data) do
    data["version"] in [nil, 1, 2, 3, 4, 5, @version] and
      valid_messages_shape?(Map.get(data, "messages")) and
      optional_binary?(Map.get(data, "timestamp")) and
      optional_binary?(Map.get(data, "last_message_at"))
  end

  @spec optional_binary?(term()) :: boolean()
  defp optional_binary?(nil), do: true
  defp optional_binary?(value), do: is_binary(value)

  @spec stored_working_folder_root(term()) :: String.t() | nil
  defp stored_working_folder_root(%{"kind" => kind, "root" => root})
       when kind in ["project", "folder"] and is_binary(root) and root != "",
       do: root

  defp stored_working_folder_root(_other), do: nil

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

  @spec saved_outcome(map(), non_neg_integer()) :: saved_outcome() | nil
  defp saved_outcome(data, turns) do
    cond do
      data["interrupted"] == true -> :interrupted
      interrupted_saved_jobs?(data["jobs"]) -> :interrupted
      interrupted_saved_tool_calls?(data["messages"]) -> :interrupted
      blocked_saved_checklist?(data["checklist"]) -> :blocked
      turns > 0 -> :unknown
      true -> nil
    end
  end

  @spec interrupted_saved_tool_calls?(term()) :: boolean()
  defp interrupted_saved_tool_calls?(messages) when is_list(messages) do
    Enum.any?(messages, fn
      %{"type" => "tool_call", "status" => "running"} -> true
      _other -> false
    end)
  end

  defp interrupted_saved_tool_calls?(_other), do: false

  @spec interrupted_saved_jobs?(term()) :: boolean()
  defp interrupted_saved_jobs?(%{"records" => records}) when is_list(records) do
    Enum.any?(records, fn
      %{"record" => %{"status" => %{"state" => state}}}
      when state in ["running", "interrupted"] ->
        true

      _other ->
        false
    end)
  end

  defp interrupted_saved_jobs?(_other), do: false

  @spec blocked_saved_checklist?(term()) :: boolean()
  defp blocked_saved_checklist?(%{"items" => items}) when is_list(items) do
    Enum.any?(items, fn
      %{"status" => "blocked"} -> true
      _other -> false
    end)
  end

  defp blocked_saved_checklist?(_other), do: false

  @spec default_title_from_stored_messages([map()]) :: String.t() | nil
  defp default_title_from_stored_messages(messages) do
    messages
    |> Enum.flat_map(fn
      %{"type" => "user", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> MingaAgent.SessionMetadata.default_title_from_prompts()
  end

  @spec title_from_messages([MingaAgent.Message.t()]) :: String.t()
  defp title_from_messages(messages) do
    messages
    |> Enum.flat_map(fn
      {:user, text} when is_binary(text) -> [text]
      {:user, text, _attachments} when is_binary(text) -> [text]
      _ -> []
    end)
    |> MingaAgent.SessionMetadata.default_title_from_prompts()
    |> case do
      nil -> "(empty)"
      title -> title
    end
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
    |> Enum.map_join(" ", &message_text/1)
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate(240)
  end

  @spec message_text(map()) :: String.t()
  defp message_text(%{"text" => text}) when is_binary(text), do: text
  defp message_text(_message), do: ""

  @spec count_user_messages([map()]) :: non_neg_integer()
  defp count_user_messages(messages) do
    Enum.count(messages, fn m -> m["type"] == "user" end)
  end

  @spec total_cost(map(), [map()]) :: float()
  defp total_cost(data, messages) do
    case data["usage"] do
      %{"cost" => cost} when is_number(cost) -> cost
      _ -> Enum.reduce(messages, 0.0, &accumulate_message_cost/2)
    end
  end

  @spec accumulate_message_cost(map(), float()) :: float()
  defp accumulate_message_cost(%{"data" => %{"cost" => cost}}, acc) when is_number(cost),
    do: acc + cost

  defp accumulate_message_cost(_message, acc), do: acc

  @spec bounded_string(term(), pos_integer()) :: String.t() | nil
  defp bounded_string(value, max_length) when is_binary(value), do: truncate(value, max_length)
  defp bounded_string(_value, _max_length), do: nil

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
