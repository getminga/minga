defmodule MingaAgent.CommandHelp do
  @moduledoc "A private editor attachment and a bounded Help read for an admitted tool worker."

  alias Minga.Help.{Lookup, Reference}
  alias MingaAgent.CommandHelp.Freshness
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.WorkingFolder

  @timeout 400
  @enforce_keys [:editor, :conversation, :generation, :gate, :working_root]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          editor: pid(),
          conversation: String.t(),
          generation: reference(),
          gate: :atomics.atomics_ref(),
          working_root: String.t() | nil
        }
  @type candidate :: %{
          answer: Lookup.answer(),
          fallback: Lookup.answer(),
          generation: reference() | nil,
          freshness: Freshness.t() | nil
        }

  @doc "Finds the project context against which a Session grant is checked."
  @spec workspace_root(WorkingFolder.t() | nil) :: String.t() | nil
  def workspace_root(nil), do: nil
  def workspace_root({:scratch, _path}), do: nil
  def workspace_root(folder), do: WorkingFolder.root(folder)

  @doc "Creates a fresh attachment owned by this Editor process."
  @spec new(String.t(), String.t() | nil) :: t()
  def new(conversation, working_root) do
    %__MODULE__{
      editor: self(),
      conversation: conversation,
      generation: make_ref(),
      gate: :atomics.new(2, []),
      working_root: working_root
    }
  end

  @doc "Sends the local Session its private attachment before prompting."
  @spec attach(pid(), t()) :: :ok
  def attach(session, %__MODULE__{} = grant),
    do: GenServer.cast(session, {:attach_command_help, grant})

  @doc "Invalidates the private attachment immediately."
  @spec revoke(t() | nil) :: :ok
  def revoke(nil), do: :ok
  def revoke(%__MODULE__{gate: gate}), do: :atomics.put(gate, 1, 1)

  @doc "Checks the gate and the exact editor process."
  @spec active?(t() | nil) :: boolean()
  def active?(nil), do: false

  def active?(%__MODULE__{editor: editor, gate: gate}),
    do: Process.alive?(editor) and :atomics.get(gate, 1) == 0

  @doc "Reads the pane generation visible to the final retention owner."
  @spec pane_revision(t()) :: non_neg_integer()
  def pane_revision(%__MODULE__{gate: gate}), do: :atomics.get(gate, 2)

  @doc "Invalidates receipts that observed the previous pane state."
  @spec advance_pane(t()) :: :ok
  def advance_pane(%__MODULE__{gate: gate}), do: :atomics.add(gate, 2, 1)

  @doc "Builds inline output from a bounded Help answer."
  @spec output(String.t()) :: Output.t()
  def output(text) do
    size = byte_size(text)
    {:ok, range} = Range.new(:full, :bytes, 0, size, size)
    {:ok, output} = Output.new(text, :complete, range)
    output
  end

  @doc "Looks up Help using the exact editor granted to this worker, checking it again before retention."
  @spec lookup(term(), Lookup.host_role(), t() | nil, pid()) ::
          {:ok, candidate()} | {:error, :invalid_arguments}
  def lookup(args, role, grant, session) do
    with {:ok, %{"query" => query}} <- Lookup.validate(args),
         {:ok, static} <- Lookup.resolve(args, role, &Reference.load/0) do
      selection = Lookup.command_query(query)

      case {selection, active?(grant)} do
        {_, false} -> {:ok, candidate(Lookup.without_commands(static, query, :no_subject))}
        {:static, true} -> {:ok, candidate(static)}
        {selection, true} -> {:ok, read_candidate(grant, session, static, query, selection)}
      end
    end
  end

  @doc "Releases only results still authorized by the requesting Session."
  @spec release(candidate(), t() | nil) :: Lookup.answer()
  def release(%{generation: nil, answer: answer}, _grant), do: answer

  def release(
        %{generation: generation, answer: answer, fallback: fallback, freshness: freshness},
        grant
      ) do
    if active?(grant) and grant.generation == generation and
         current_pane?(grant, freshness),
       do: answer,
       else: fallback
  end

  @spec current_pane?(t(), Freshness.t()) :: boolean()
  defp current_pane?(grant, freshness) do
    revision = pane_revision(grant)

    Freshness.current?(freshness, revision) and active?(grant) and
      pane_revision(grant) == revision
  end

  @spec candidate(Lookup.answer()) :: candidate()
  defp candidate(answer), do: %{answer: answer, fallback: answer, generation: nil, freshness: nil}

  @spec read_candidate(t(), pid(), Lookup.answer(), String.t(), Lookup.command_query()) ::
          candidate()
  defp read_candidate(grant, session, static, query, selection) do
    fallback = Lookup.without_commands(static, query, :unverified)

    with {:ok, facts, receipt} <- editor_read(grant, session, {:read, selection}),
         answer = Lookup.with_commands(static, query, facts),
         {:ok, %Freshness{} = freshness} <-
           editor_read(grant, session, {:verify, selection, receipt}),
         :ok <- attachment_status(grant) do
      %{answer: answer, fallback: fallback, generation: grant.generation, freshness: freshness}
    else
      {:error, reason} when reason in [:no_subject, :reload_in_progress, :partial_config] ->
        candidate(Lookup.without_commands(static, query, reason))

      _stale ->
        candidate(fallback)
    end
  end

  @spec attachment_status(t()) :: :ok | {:error, :no_subject}
  defp attachment_status(grant), do: if(active?(grant), do: :ok, else: {:error, :no_subject})

  @spec editor_read(t(), pid(), term()) :: term()
  defp editor_read(%__MODULE__{} = grant, session, request) do
    GenServer.call(
      grant.editor,
      {:read_attached_command_help, session, grant.generation, self(), request},
      @timeout
    )
  catch
    :exit, _ -> {:error, :unverified}
  end
end
