defmodule Minga.Diagnostics do
  @moduledoc """
  Source-agnostic diagnostic framework.

  Any diagnostic producer — LSP servers, external linters, compilers, test
  runners — publishes diagnostics through this module. The display layer
  (gutter signs, picker, navigation, minibuffer hints) queries this module
  and doesn't know or care where diagnostics came from.

  Backed by protected ETS tables with `read_concurrency: true` for lock-free reads on the render path. The GenServer is the only writer. Each write merges the URI's sources once and publishes one committed row holding a revision, the merged list, severity counts and gutter signs, plus one row per diagnostic line so line readers copy only that line. Readers only look up committed rows; they never populate caches. The row is written before the change is broadcast via `Minga.Events`.

  ## Revisions

  Every retained publication, including an explicit empty checker report, carries a fresh VM-unique positive revision from `:erlang.unique_integer/1`. Revision `0` means no retained publication for the URI. Clearing the last source deletes its row; no per-URI counter or tombstone survives. Consumers that retain derived state compare revisions with `changed_since/3` instead of copying an unchanged list.

  Modeled on Neovim's `vim.diagnostic` and Emacs's `flymake`.

  ## Producer API

  Producers call `publish/3` to replace all diagnostics for a given
  `{source, uri}` pair:

      Diagnostics.publish(:expert, "file:///path/to/file.ex", [%Diagnostic{...}])
      Diagnostics.publish(:mix_compile, "file:///path/to/file.ex", [%Diagnostic{...}])

  ## Consumer API

  The display layer queries merged diagnostics:

      Diagnostics.for_uri("file:///path/to/file.ex")  # sorted, all sources
      Diagnostics.for_buffer(buffer_pid)               # same, from a buffer's file path
      Diagnostics.severity_by_line("file:///...")       # highest per line
      Diagnostics.next("file:///...", current_line)     # next diagnostic
      Diagnostics.count("file:///...")                  # {error: N, ...}

  ## Notifications

  After each publish or clear, the GenServer broadcasts a
  `{:minga_event, :diagnostics_updated, %DiagnosticsUpdatedEvent{}}` event
  via `Minga.Events`. Subscribers (e.g., the Editor) react to re-render
  gutter signs and minibuffer hints.
  """

  use GenServer

  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer

  @default_table :"#{__MODULE__}_ets"
  @default_version_key {__MODULE__, @default_table}
  @max_recent_changes 64

  @typedoc "A named producer, or a language server instance whose publications expire when its process exits."
  @type source :: atom() | {atom(), pid()}

  @typedoc "A file URI string (e.g., `\"file:///path/to/file.ex\"`)."
  @type uri :: String.t()

  @typedoc "A committed publication revision. `0` means no publication."
  @type revision :: non_neg_integer()

  @typedoc "Table-level store version carrying a fresh non-zero 64-bit random epoch and revision."
  @type version :: {pos_integer(), pos_integer()}

  @typedoc "Gutter sign per line: a severity, or `:diag_advisory` when only advisory diagnostics exist."
  @type gutter_signs :: %{non_neg_integer() => Diagnostic.severity() | :diag_advisory}

  @typedoc "Severity counts as `{errors, warnings, info, hints}`."
  @type count_tuple ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @typedoc "Internal state: protected ETS table references and table-level version."
  @type state :: %{
          table: :ets.table(),
          uri_index: :ets.table(),
          published: :ets.table(),
          lines: :ets.table(),
          version_table: :ets.table(),
          events_registry: Minga.Events.registry(),
          epoch: pos_integer(),
          rev: pos_integer(),
          recent_changes: :queue.queue({pos_integer(), uri()}),
          recent_count: non_neg_integer(),
          monitors: %{pid() => {reference(), source()}}
        }

  defguardp is_source(source)
            when is_atom(source) or
                   (is_tuple(source) and tuple_size(source) == 2 and is_atom(elem(source, 0)) and
                      is_pid(elem(source, 1)))

  # ── Client API: Lifecycle ──────────────────────────────────────────────────

  @doc "Starts the diagnostics server and creates the backing ETS table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())

    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(__MODULE__, {:anonymous, events_registry}, [])
      {:ok, name} -> GenServer.start_link(__MODULE__, {name, events_registry}, name: name)
      :error -> GenServer.start_link(__MODULE__, {__MODULE__, events_registry}, name: __MODULE__)
    end
  end

  # ── Client API: Producers (writes go through GenServer for event broadcasts) ──

  @doc """
  Publishes diagnostics for a `{source, uri}` pair.

  Replaces all existing diagnostics for this source+URI combination.
  An empty list clears a named producer's publication. For a process-owned checker (`{name, pid}`), it records a successful empty report until the document is closed, the source is cleared, or the process exits.
  Broadcasts `:diagnostics_updated` via `Minga.Events`.
  """
  @spec publish(GenServer.server(), source(), uri(), [Diagnostic.t()]) :: :ok
  def publish(server \\ __MODULE__, source, uri, diagnostics)
      when is_source(source) and is_binary(uri) and is_list(diagnostics) do
    GenServer.call(server, {:publish, source, uri, diagnostics})
  end

  @doc """
  Clears all diagnostics for a specific `{source, uri}` pair.

  Broadcasts `:diagnostics_updated` via `Minga.Events`.
  """
  @spec clear(GenServer.server(), source(), uri()) :: :ok
  def clear(server \\ __MODULE__, source, uri)
      when is_source(source) and is_binary(uri) do
    GenServer.call(server, {:clear, source, uri})
  end

  @doc """
  Clears all diagnostics from a specific source across all URIs.

  Broadcasts `:diagnostics_updated` for each affected URI.
  """
  @spec clear_source(GenServer.server(), source()) :: :ok
  def clear_source(server \\ __MODULE__, source) when is_source(source) do
    GenServer.call(server, {:clear_source, source})
  end

  # ── Client API: Consumers (reads go directly to ETS) ───────────────────────

  @doc """
  Returns all diagnostics for a URI, merged from all sources, sorted by
  line then column then severity.
  """
  @spec for_uri(GenServer.server(), uri()) :: [Diagnostic.t()]
  def for_uri(server \\ __MODULE__, uri) when is_binary(uri) do
    server
    |> resolve_secondary_tables()
    |> merged_for_uri(uri)
  end

  @doc """
  Returns all diagnostics for a buffer, merged from all sources and sorted like `for_uri/2`.

  Pass the buffer pid. The helper reads the buffer's file path and converts it
  to a `file://` URI, so callers never build URIs. A buffer without a file path
  (a scratch buffer) has no published diagnostics and returns `[]`.

  The buffer call exits when the pid is not alive.

  ## Examples

      errors =
        buffer_pid
        |> Minga.Diagnostics.for_buffer()
        |> Enum.count(&(&1.severity == :error))
  """
  @spec for_buffer(pid()) :: [Diagnostic.t()]
  @spec for_buffer(GenServer.server(), pid()) :: [Diagnostic.t()]
  def for_buffer(server \\ __MODULE__, buffer_pid) when is_pid(buffer_pid) do
    case Minga.Buffer.file_path(buffer_pid) do
      nil -> []
      path -> for_uri(server, SyncServer.path_to_uri(path))
    end
  end

  @doc "Returns one committed revision and its merged URI list, read atomically from the same row."
  @spec snapshot(GenServer.server(), uri()) :: {revision(), [Diagnostic.t()]}
  def snapshot(server \\ __MODULE__, uri) when is_binary(uri) do
    {revision, diagnostics, _sources} = report(server, uri)
    {revision, diagnostics}
  end

  @doc "Returns one committed publication with its contributing sources, including explicit empty reports."
  @spec report(GenServer.server(), uri()) :: {revision(), [Diagnostic.t()], [source()]}
  def report(server \\ __MODULE__, uri) when is_binary(uri) do
    case server |> resolve_secondary_tables() |> published_row(uri) do
      nil -> {0, [], []}
      {^uri, revision, diagnostics, _counts, _signs, sources} -> {revision, diagnostics, sources}
    end
  end

  @doc "Returns the default store's table-level `{epoch, rev}` version in `O(1)` without copying diagnostic payloads, or `nil` if unavailable."
  @spec version() :: version() | nil
  def version, do: lookup_version(@default_version_key)

  @doc "Returns the table-level `{epoch, rev}` version for `server` in `O(1)` without copying diagnostic payloads, or `nil` if unavailable."
  @spec version(GenServer.server()) :: version() | nil
  def version(__MODULE__), do: lookup_version(@default_version_key)
  def version(name) when is_atom(name), do: lookup_version({__MODULE__, table_name(name)})

  def version(pid) when is_pid(pid) do
    case Minga.EtsTableRegistry.lookup(__MODULE__, pid) do
      {_table, {_uri_index, _published, _lines, version_table}} ->
        :ets.lookup_element(version_table, :global_version, 2, nil)

      nil ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec lookup_version({module(), atom()}) :: version() | nil
  defp lookup_version(key) do
    case :persistent_term.get(key, nil) do
      {_uri_index, _published, _lines, version_table} ->
        :ets.lookup_element(version_table, :global_version, 2, nil)

      nil ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Returns the committed revision for a URI without copying its diagnostics. `0` means no publication."
  @spec revision(GenServer.server(), uri()) :: revision()
  def revision(server \\ __MODULE__, uri) when is_binary(uri) do
    {_uri_index, published, _lines, _version_table} = resolve_secondary_tables(server)
    :ets.lookup_element(published, uri, 2, 0)
  end

  @doc """
  Returns the committed publication for a URI only when its revision differs from `known_revision`.

  An unchanged revision copies one integer and no diagnostic list. A changed revision returns the revision, merged list and gutter signs from the same committed row.
  """
  @spec changed_since(GenServer.server(), uri(), revision()) ::
          :unchanged | {:changed, revision(), [Diagnostic.t()], gutter_signs()}
  def changed_since(server \\ __MODULE__, uri, known_revision)
      when is_binary(uri) and is_integer(known_revision) and known_revision >= 0 do
    {_uri_index, published, _lines, _version_table} = secondary = resolve_secondary_tables(server)

    if :ets.lookup_element(published, uri, 2, 0) == known_revision do
      :unchanged
    else
      changed_publication(published_row(secondary, uri), uri, known_revision)
    end
  end

  @spec changed_publication(tuple() | nil, uri(), revision()) ::
          :unchanged | {:changed, revision(), [Diagnostic.t()], gutter_signs()}
  defp changed_publication(nil, _uri, 0), do: :unchanged
  defp changed_publication(nil, _uri, _known), do: {:changed, 0, [], %{}}

  defp changed_publication({_uri, known, _diagnostics, _counts, _signs, _sources}, _uri2, known),
    do: :unchanged

  defp changed_publication(
         {_uri, revision, diagnostics, _counts, signs, _sources},
         _uri2,
         _known
       ),
       do: {:changed, revision, diagnostics, signs}

  @doc "Counts diagnostics by severity."
  @spec severity_counts([Diagnostic.t()]) :: %{atom() => non_neg_integer()}
  def severity_counts(diagnostics) when is_list(diagnostics) do
    Enum.reduce(diagnostics, %{error: 0, warning: 0, info: 0, hint: 0}, fn diagnostic, counts ->
      Map.update!(counts, diagnostic.severity, &(&1 + 1))
    end)
  end

  @doc """
  Returns the highest severity diagnostic per line for a URI.

  Used by the gutter renderer to pick the sign icon for each line.
  """
  @spec severity_by_line(GenServer.server(), uri()) :: %{
          non_neg_integer() => Diagnostic.severity()
        }
  def severity_by_line(server \\ __MODULE__, uri) when is_binary(uri) do
    server
    |> resolve_secondary_tables()
    |> merged_for_uri(uri)
    |> Enum.reduce(%{}, fn diag, acc ->
      line = diag.range.start_line

      Map.update(acc, line, diag.severity, fn existing ->
        Diagnostic.more_severe(existing, diag.severity)
      end)
    end)
  end

  @doc """
  Returns the gutter sign per line for a URI: a severity for normal
  producers, or `:diag_advisory` for lines whose only diagnostics are
  advisory (`Diagnostic.advisory: true`, e.g. extension/LLM hints).

  Lines that carry any non-advisory diagnostic use that producer's most
  severe sign, so compiler/LSP signs always win over advice on the same
  line. Used by the gutter renderer to pick the sign icon.
  """
  @spec gutter_signs_by_line(GenServer.server(), uri()) :: %{
          non_neg_integer() => Diagnostic.severity() | :diag_advisory
        }
  def gutter_signs_by_line(server \\ __MODULE__, uri) when is_binary(uri) do
    {_uri_index, published, _lines, _version_table} = resolve_secondary_tables(server)
    :ets.lookup_element(published, uri, 5, %{})
  end

  @spec line_gutter_sign([Diagnostic.t()]) :: Diagnostic.severity() | :diag_advisory
  defp line_gutter_sign(diags) do
    case Enum.reject(diags, &advisory?/1) do
      [] -> :diag_advisory
      real -> real |> Enum.map(& &1.severity) |> Enum.reduce(&Diagnostic.more_severe/2)
    end
  end

  @spec advisory?(Diagnostic.t()) :: boolean()
  defp advisory?(%Diagnostic{advisory: advisory}), do: advisory == true

  @doc """
  Returns the next diagnostic after `current_line` for a URI, or `nil`.

  Wraps around to the first diagnostic if past the last one.
  """
  @spec next(GenServer.server(), uri(), non_neg_integer()) :: Diagnostic.t() | nil
  def next(server \\ __MODULE__, uri, current_line)
      when is_binary(uri) and is_integer(current_line) do
    server
    |> resolve_secondary_tables()
    |> merged_for_uri(uri)
    |> find_next(current_line)
  end

  @doc """
  Returns the previous diagnostic before `current_line` for a URI, or `nil`.

  Wraps around to the last diagnostic if before the first one.
  """
  @spec prev(GenServer.server(), uri(), non_neg_integer()) :: Diagnostic.t() | nil
  def prev(server \\ __MODULE__, uri, current_line)
      when is_binary(uri) and is_integer(current_line) do
    server
    |> resolve_secondary_tables()
    |> merged_for_uri(uri)
    |> find_prev(current_line)
  end

  @doc """
  Returns diagnostic counts by severity for a URI.

  Useful for modeline display (e.g., `E:2 W:1`).
  """
  @spec count(GenServer.server(), uri()) :: %{
          error: non_neg_integer(),
          warning: non_neg_integer(),
          info: non_neg_integer(),
          hint: non_neg_integer()
        }
  def count(server \\ __MODULE__, uri) when is_binary(uri) do
    case count_tuple(server, uri) do
      nil -> %{error: 0, warning: 0, info: 0, hint: 0}
      {e, w, i, h} -> %{error: e, warning: w, info: i, hint: h}
    end
  end

  @doc """
  Returns diagnostic counts as a tuple for the modeline, or nil if none.

  Returns `{errors, warnings, info, hints}` when any diagnostics exist,
  or `nil` when there are none. Used by both the TUI modeline and the
  GUI status bar protocol encoder.
  """
  @spec count_tuple(GenServer.server(), uri()) :: count_tuple() | nil
  def count_tuple(server \\ __MODULE__, uri) when is_binary(uri) do
    server
    |> resolve_secondary_tables()
    |> count_tuple_from_tables(uri)
  end

  @doc """
  Returns diagnostic count tuples for URIs under a prefix.

  This is used by project-level status surfaces, such as the file tree, to build a path-keyed diagnostic summary without scanning unrelated diagnostic payloads or walking the filesystem.
  """
  @spec count_tuples_by_uri_prefix(GenServer.server(), uri()) :: %{
          uri() => {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
        }
  def count_tuples_by_uri_prefix(server \\ __MODULE__, uri_prefix) when is_binary(uri_prefix) do
    server
    |> resolve_secondary_tables()
    |> do_count_tuples_by_uri_prefix(uri_prefix)
  end

  @doc """
  Returns an atomic `{version(), [{uri(), [Diagnostic.t()]}]}` snapshot for all URIs under `uri_prefix` (or all URIs when `nil`), serialized through the owner GenServer so the version and payload can never tear.

  Returns `nil` when the store is unavailable. Local render paths continue to use lock-free `version/1`, `revision/2`, `on_line/3`, and `changed_since/3`.
  """
  @spec snapshot_prefix(GenServer.server(), uri() | nil) ::
          {version(), [{uri(), [Diagnostic.t()]}]} | nil
  def snapshot_prefix(server \\ __MODULE__, uri_prefix \\ nil)
      when is_binary(uri_prefix) or is_nil(uri_prefix) do
    GenServer.call(server, {:snapshot_prefix, uri_prefix})
  catch
    :exit, _reason -> nil
  end

  @doc """
  Returns an atomic `{version(), [{uri(), :deleted | [Diagnostic.t()]}]}` snapshot for only the requested `uris`, serialized through the owner GenServer so the version and URI rows can never tear or stamp a newer row with an older revision.

  When `since_rev` is supplied, the server verifies that every mutation in `(since_rev, current_rev]` (optionally scoped to `uri_prefix`) is covered by `uris`; if not, it returns `:resync` so callers never emit a partial delta stamped with a newer revision. Returns `nil` when the store is unavailable.
  """
  @spec dirty_snapshot(GenServer.server(), [uri()], non_neg_integer() | nil, uri() | nil) ::
          {version(), [{uri(), :deleted | [Diagnostic.t()]}]} | :resync | nil
  def dirty_snapshot(server \\ __MODULE__, uris, since_rev \\ nil, uri_prefix \\ nil)
      when is_list(uris) and (is_nil(since_rev) or (is_integer(since_rev) and since_rev >= 0)) and
             (is_nil(uri_prefix) or is_binary(uri_prefix)) do
    GenServer.call(server, {:dirty_snapshot, uris, since_rev, uri_prefix})
  catch
    :exit, _reason -> nil
  end

  @doc """
  Returns all committed `{uri, diagnostics}` pairs whose URI falls under `uri_prefix` (or all URIs when `uri_prefix` is `nil`), read lock-free from ETS.
  """
  @spec all_for_uri_prefix(GenServer.server(), uri() | nil) :: [{uri(), [Diagnostic.t()]}]
  def all_for_uri_prefix(server \\ __MODULE__, uri_prefix)
      when is_binary(uri_prefix) or is_nil(uri_prefix) do
    case resolve_secondary_tables_safe(server) do
      {_uri_index, published, _lines, _version_table} ->
        published
        |> collect_matching_prefix(uri_prefix)
        |> Enum.sort_by(&elem(&1, 0))

      nil ->
        []
    end
  rescue
    ArgumentError -> []
  end

  @spec collect_matching_prefix(:ets.table(), uri() | nil) :: [{uri(), [Diagnostic.t()]}]
  defp collect_matching_prefix(published, nil) do
    :ets.foldl(
      fn {uri, _rev, diags, _counts, _signs, _sources}, acc -> [{uri, diags} | acc] end,
      [],
      published
    )
  end

  defp collect_matching_prefix(published, uri_prefix) do
    :ets.foldl(
      fn {uri, _rev, diags, _counts, _signs, _sources}, acc ->
        if uri_under_prefix?(uri, uri_prefix), do: [{uri, diags} | acc], else: acc
      end,
      [],
      published
    )
  end

  @doc """
  Returns all diagnostics on a specific line for a URI, from all sources.

  Useful for showing diagnostic messages in the minibuffer when the cursor
  is on a line with diagnostics.
  """
  @spec on_line(GenServer.server(), uri(), non_neg_integer()) :: [Diagnostic.t()]
  def on_line(server \\ __MODULE__, uri, line)
      when is_binary(uri) and is_integer(line) do
    {_uri_index, _published, lines, _version_table} = resolve_secondary_tables(server)
    :ets.lookup_element(lines, {uri, line}, 2, [])
  end

  @doc """
  Returns the diagnostics for a URI whose ranges cover a byte position, from all sources.

  `line_text` is the text of the position's line. Real diagnostics come before advisory ones, most severe first.
  Use this for pointer-precise questions; `on_line/3` answers for a whole line.
  """
  @spec at(GenServer.server(), uri(), Diagnostic.position(), String.t()) :: [Diagnostic.t()]
  def at(server \\ __MODULE__, uri, position, line_text)
      when is_binary(uri) and is_binary(line_text) do
    server
    |> for_uri(uri)
    |> Enum.filter(&Diagnostic.covers?(&1, position, line_text))
    |> Enum.sort(&precedes?/2)
  end

  @spec precedes?(Diagnostic.t(), Diagnostic.t()) :: boolean()
  defp precedes?(%Diagnostic{advisory: false}, %Diagnostic{advisory: true}), do: true
  defp precedes?(%Diagnostic{advisory: true}, %Diagnostic{advisory: false}), do: false

  defp precedes?(first, second),
    do: Diagnostic.compare_severity(first.severity, second.severity) != :gt

  # ── Server Callbacks ───────────────────────────────────────────────────────

  @impl GenServer
  @spec init({atom(), Minga.Events.registry()}) :: {:ok, state()}
  def init({:anonymous, events_registry}) do
    # All tables are protected: this process is their only writer.
    table = :ets.new(:diagnostics, [:set, :protected, read_concurrency: true])
    uri_index = :ets.new(:diagnostics_uri_idx, [:set, :protected, read_concurrency: true])
    published = :ets.new(:diagnostics_published, [:set, :protected, read_concurrency: true])
    lines = :ets.new(:diagnostics_lines, [:set, :protected, read_concurrency: true])
    version_table = :ets.new(:diagnostics_version, [:set, :protected, read_concurrency: true])

    finish_init(table, {uri_index, published, lines, version_table}, events_registry)
  end

  def init({name, events_registry}) do
    tname = table_name(name)
    # All tables are protected: this process is their only writer.
    table = :ets.new(tname, [:set, :protected, :named_table, read_concurrency: true])

    # Secondary index: maps URI to its publishing sources, including empty reports.
    # Enables O(1) URI lookups instead of scanning the entire table.
    uri_index = :ets.new(:"#{tname}_uri_idx", [:set, :protected, read_concurrency: true])

    # Committed publications: {uri, revision, merged, counts, signs, sources}.
    # Written once per change, before the change is broadcast.
    published = :ets.new(:"#{tname}_published", [:set, :protected, read_concurrency: true])

    # Per-line projection of each committed list: {{uri, line}, diagnostics}.
    # Lets line readers copy only that line instead of the whole URI list.
    lines = :ets.new(:"#{tname}_lines", [:set, :protected, read_concurrency: true])

    # Single atomic row holding `{:global_version, {epoch, rev}}` so the other tables
    # hold zero tombstones when cleared.
    version_table = :ets.new(:"#{tname}_version", [:set, :protected, read_concurrency: true])

    secondary = {uri_index, published, lines, version_table}
    # Store refs so named readers can find the secondary tables without a registry lookup.
    :persistent_term.put({__MODULE__, tname}, secondary)

    finish_init(table, secondary, events_registry)
  end

  @spec finish_init(:ets.table(), secondary_tables(), Minga.Events.registry()) :: {:ok, state()}
  defp finish_init(
         table,
         {uri_index, published, lines, version_table} = secondary,
         events_registry
       ) do
    epoch = new_epoch()
    :ets.insert(version_table, {:global_version, {epoch, 1}})
    :ok = Minga.EtsTableRegistry.register(__MODULE__, {table, secondary})

    Minga.Events.broadcast(
      :diagnostics_started,
      %Minga.Events.DiagnosticsStartedEvent{version: {epoch, 1}},
      events_registry
    )

    {:ok,
     %{
       table: table,
       uri_index: uri_index,
       published: published,
       lines: lines,
       version_table: version_table,
       events_registry: events_registry,
       epoch: epoch,
       rev: 1,
       recent_changes: :queue.new(),
       recent_count: 0,
       monitors: %{}
     }}
  end

  @impl GenServer
  def handle_call({:publish, source, uri, diagnostics}, _from, state) do
    state = monitor_source(state, source)
    store_published_diagnostics(state, source, uri, diagnostics)
    state = commit_uri(state, uri)
    broadcast_diagnostics_updated(state.events_registry, uri, source)
    {:reply, :ok, state}
  end

  def handle_call({:clear, source, uri}, _from, state) do
    :ets.delete(state.table, {source, uri})
    update_uri_index(state.uri_index, uri, source, :remove)
    state = commit_uri(state, uri)
    broadcast_diagnostics_updated(state.events_registry, uri, source)
    {:reply, :ok, state}
  end

  def handle_call(:table_name, _from, state) do
    {:reply, state.table, state}
  end

  def handle_call({:snapshot_prefix, uri_prefix}, _from, state) do
    rows =
      state.published
      |> collect_matching_prefix(uri_prefix)
      |> Enum.sort_by(&elem(&1, 0))

    {:reply, {{state.epoch, state.rev}, rows}, state}
  end

  def handle_call({:dirty_snapshot, uris, since_rev, uri_prefix}, _from, state) do
    {:reply, build_dirty_snapshot_reply(state, uris, since_rev, uri_prefix), state}
  end

  def handle_call({:clear_source, source}, _from, state) do
    {:reply, :ok, remove_source(state, source)}
  end

  @impl GenServer
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.fetch(state.monitors, pid) do
      {:ok, {^ref, source}} ->
        {:noreply, remove_source(%{state | monitors: Map.delete(state.monitors, pid)}, source)}

      _unrelated ->
        {:noreply, state}
    end
  end

  @spec monitor_source(state(), source()) :: state()
  defp monitor_source(state, {name, pid} = source) when is_atom(name) and is_pid(pid) do
    if Map.has_key?(state.monitors, pid) do
      state
    else
      %{state | monitors: Map.put(state.monitors, pid, {Process.monitor(pid), source})}
    end
  end

  defp monitor_source(state, source) when is_atom(source), do: state

  @spec remove_source(state(), source()) :: state()
  defp remove_source(state, source) do
    # Find all keys for this source, collect affected URIs, then delete
    affected_uris =
      :ets.foldl(
        fn
          {{src, uri}, _diags}, acc when src == source -> MapSet.put(acc, uri)
          _other, acc -> acc
        end,
        MapSet.new(),
        state.table
      )

    :ets.match_delete(state.table, {{source, :_}, :_})

    state =
      Enum.reduce(affected_uris, state, fn uri, acc ->
        update_uri_index(acc.uri_index, uri, source, :remove)
        commit_uri(acc, uri)
      end)

    Enum.each(affected_uris, &broadcast_diagnostics_updated(state.events_registry, &1, source))
    state
  end

  # ── Private ────────────────────────────────────────────────────────────────

  # Merges the URI's sources and replaces its committed row in one insert.
  # Only removing the last source deletes the row, so an explicit empty report has a revision.
  # Line rows are replaced before the publication and obsolete lines removed before broadcasting.
  @spec commit_uri(state(), uri()) :: state()
  defp commit_uri(state, uri) do
    had_publication? = :ets.member(state.published, uri)
    previous_lines = state.published |> :ets.lookup_element(uri, 5, %{}) |> Map.keys()

    sources = :ets.lookup_element(state.uri_index, uri, 2, [])

    case sources do
      [] ->
        :ets.delete(state.published, uri)
        delete_lines(state.lines, uri, previous_lines, %{})
        if had_publication?, do: bump_version(state, uri), else: state

      sources ->
        merged = merge_from_index(state.table, uri, sources)
        revision = :erlang.unique_integer([:positive, :monotonic])
        by_line = by_line(merged)
        :ets.insert(state.lines, Enum.map(by_line, fn {line, diags} -> {{uri, line}, diags} end))

        :ets.insert(
          state.published,
          {uri, revision, merged, counts(merged), gutter_signs(by_line), sources}
        )

        delete_lines(state.lines, uri, previous_lines, by_line)
        bump_version(state, uri)
    end
  end

  @spec bump_version(state(), uri()) :: state()
  defp bump_version(state, uri) do
    rev = state.rev + 1
    :ets.insert(state.version_table, {:global_version, {state.epoch, rev}})
    {recent_changes, recent_count} = record_recent_change(state, rev, uri)
    %{state | rev: rev, recent_changes: recent_changes, recent_count: recent_count}
  end

  @spec record_recent_change(state(), pos_integer(), uri()) ::
          {:queue.queue({pos_integer(), uri()}), non_neg_integer()}
  defp record_recent_change(state, rev, uri) do
    queue = :queue.in({rev, uri}, state.recent_changes)
    count = state.recent_count + 1

    if count > @max_recent_changes do
      {{:value, _dropped}, trimmed} = :queue.out(queue)
      {trimmed, count - 1}
    else
      {queue, count}
    end
  end

  @spec build_dirty_snapshot_reply(state(), [uri()], non_neg_integer() | nil, uri() | nil) ::
          {version(), [{uri(), :deleted | [Diagnostic.t()]}]} | :resync
  defp build_dirty_snapshot_reply(state, uris, nil, _uri_prefix) do
    {{state.epoch, state.rev}, lookup_dirty_rows(state.published, uris)}
  end

  defp build_dirty_snapshot_reply(state, _uris, since_rev, _uri_prefix)
       when since_rev == state.rev do
    {{state.epoch, state.rev}, []}
  end

  defp build_dirty_snapshot_reply(state, uris, since_rev, uri_prefix)
       when since_rev < state.rev and state.rev - since_rev <= state.recent_count do
    requested = MapSet.new(uris)

    if dirty_uris_cover_recent?(state.recent_changes, since_rev, uri_prefix, requested) do
      {{state.epoch, state.rev}, lookup_dirty_rows(state.published, uris)}
    else
      :resync
    end
  end

  defp build_dirty_snapshot_reply(_state, _uris, _since_rev, _uri_prefix), do: :resync

  @spec dirty_uris_cover_recent?(
          :queue.queue({pos_integer(), uri()}),
          non_neg_integer(),
          uri() | nil,
          MapSet.t(uri())
        ) :: boolean()
  defp dirty_uris_cover_recent?(recent_changes, since_rev, uri_prefix, requested) do
    recent_changes
    |> :queue.to_list()
    |> Enum.all?(fn {rev, uri} ->
      rev <= since_rev or not matches_recent_prefix?(uri, uri_prefix) or
        MapSet.member?(requested, uri)
    end)
  end

  @spec matches_recent_prefix?(uri(), uri() | nil) :: boolean()
  defp matches_recent_prefix?(_uri, nil), do: true
  defp matches_recent_prefix?(uri, uri_prefix), do: uri_under_prefix?(uri, uri_prefix)

  @spec lookup_dirty_rows(:ets.table(), [uri()]) :: [{uri(), :deleted | [Diagnostic.t()]}]
  defp lookup_dirty_rows(published, uris) do
    Enum.map(uris, fn uri ->
      case :ets.lookup(published, uri) do
        [{^uri, _rev, diags, _counts, _signs, _sources}] -> {uri, diags}
        [] -> {uri, :deleted}
      end
    end)
  end

  @spec new_epoch() :: pos_integer()
  defp new_epoch do
    case :crypto.strong_rand_bytes(8) do
      <<0::64>> -> new_epoch()
      <<epoch::64>> -> epoch
    end
  end

  @spec delete_lines(:ets.table(), uri(), [non_neg_integer()], map()) :: :ok
  defp delete_lines(lines, uri, previous_lines, retained) do
    Enum.each(previous_lines, fn line ->
      unless Map.has_key?(retained, line), do: :ets.delete(lines, {uri, line})
    end)
  end

  # Groups the merged list by start line, preserving published order and duplicates.
  @spec by_line([Diagnostic.t()]) :: %{non_neg_integer() => [Diagnostic.t()]}
  defp by_line(merged) do
    merged
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn diag, acc ->
      Map.update(acc, diag.range.start_line, [diag], &[diag | &1])
    end)
  end

  @spec gutter_signs(%{non_neg_integer() => [Diagnostic.t()]}) :: gutter_signs()
  defp gutter_signs(by_line),
    do: Map.new(by_line, fn {line, diags} -> {line, line_gutter_sign(diags)} end)

  @spec counts([Diagnostic.t()]) :: count_tuple()
  defp counts(merged) do
    Enum.reduce(merged, {0, 0, 0, 0}, fn
      %{severity: :error}, {e, w, i, h} -> {e + 1, w, i, h}
      %{severity: :warning}, {e, w, i, h} -> {e, w + 1, i, h}
      %{severity: :info}, {e, w, i, h} -> {e, w, i + 1, h}
      %{severity: :hint}, {e, w, i, h} -> {e, w, i, h + 1}
    end)
  end

  @spec store_published_diagnostics(state(), source(), uri(), [Diagnostic.t()]) :: :ok
  defp store_published_diagnostics(state, source, uri, []) when is_atom(source) do
    :ets.delete(state.table, {source, uri})
    update_uri_index(state.uri_index, uri, source, :remove)
  end

  defp store_published_diagnostics(state, source, uri, diagnostics) do
    :ets.insert(state.table, {{source, uri}, diagnostics})
    update_uri_index(state.uri_index, uri, source, :add)
  end

  @typep secondary_tables :: {:ets.table(), :ets.table(), :ets.table(), :ets.table()}

  @spec resolve_secondary_tables(GenServer.server()) :: secondary_tables()
  defp resolve_secondary_tables(name) when is_atom(name),
    do: :persistent_term.get({__MODULE__, table_name(name)})

  defp resolve_secondary_tables(pid) when is_pid(pid) do
    case Minga.EtsTableRegistry.lookup(__MODULE__, pid) do
      {_table, secondary} -> secondary
      nil -> exit({:noproc, {__MODULE__, :table_name, [pid]}})
    end
  end

  @spec resolve_secondary_tables_safe(GenServer.server()) :: secondary_tables() | nil
  defp resolve_secondary_tables_safe(name) when is_atom(name),
    do: :persistent_term.get({__MODULE__, table_name(name)}, nil)

  defp resolve_secondary_tables_safe(pid) when is_pid(pid) do
    case Minga.EtsTableRegistry.lookup(__MODULE__, pid) do
      {_table, secondary} -> secondary
      nil -> nil
    end
  end

  @spec published_row(secondary_tables(), uri()) :: tuple() | nil
  defp published_row({_uri_index, published, _lines, _version_table}, uri) do
    case :ets.lookup(published, uri) do
      [row] -> row
      [] -> nil
    end
  end

  # Committed merged diagnostics for a URI. Readers never write.
  @spec merged_for_uri(secondary_tables(), uri()) :: [Diagnostic.t()]
  defp merged_for_uri({_uri_index, published, _lines, _version_table}, uri) do
    :ets.lookup_element(published, uri, 3, [])
  end

  @spec merge_from_index(:ets.table(), uri(), [source()]) :: [Diagnostic.t()]
  defp merge_from_index(table, uri, sources) do
    sources
    |> Enum.flat_map(fn source ->
      case :ets.lookup(table, {source, uri}) do
        [{{^source, ^uri}, diags}] -> diags
        [] -> []
      end
    end)
    |> Diagnostic.sort()
  end

  @spec do_count_tuples_by_uri_prefix(secondary_tables(), uri()) :: %{
          uri() => {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
        }
  defp do_count_tuples_by_uri_prefix(
         {uri_index, _published, _lines, _version_table} = secondary,
         uri_prefix
       ) do
    :ets.foldl(
      fn {uri, _sources}, acc ->
        maybe_put_count_tuple(acc, secondary, uri, uri_prefix)
      end,
      %{},
      uri_index
    )
  end

  @spec maybe_put_count_tuple(map(), secondary_tables(), uri(), uri()) :: map()
  defp maybe_put_count_tuple(acc, secondary, uri, uri_prefix) do
    if uri_under_prefix?(uri, uri_prefix) do
      case count_tuple_from_tables(secondary, uri) do
        nil -> acc
        counts -> Map.put(acc, uri, counts)
      end
    else
      acc
    end
  end

  @spec uri_under_prefix?(uri(), uri()) :: boolean()
  defp uri_under_prefix?(uri, uri_prefix),
    do: uri == uri_prefix or String.starts_with?(uri, prefix_dir(uri_prefix))

  @spec prefix_dir(uri()) :: uri()
  defp prefix_dir(uri_prefix) do
    if String.ends_with?(uri_prefix, "/"), do: uri_prefix, else: uri_prefix <> "/"
  end

  # Empty publications are check evidence, not a modeline or file tree diagnostic count.
  @spec count_tuple_from_tables(secondary_tables(), uri()) :: count_tuple() | nil
  defp count_tuple_from_tables({_uri_index, published, _lines, _version_table}, uri) do
    case :ets.lookup_element(published, uri, 4, nil) do
      {0, 0, 0, 0} -> nil
      counts -> counts
    end
  end

  @spec find_next([Diagnostic.t()], non_neg_integer()) :: Diagnostic.t() | nil
  defp find_next([], _current_line), do: nil

  defp find_next(sorted_diags, current_line) do
    case Enum.find(sorted_diags, fn d -> d.range.start_line > current_line end) do
      nil -> List.first(sorted_diags)
      diag -> diag
    end
  end

  @spec find_prev([Diagnostic.t()], non_neg_integer()) :: Diagnostic.t() | nil
  defp find_prev([], _current_line), do: nil

  defp find_prev([first | _] = sorted_diags, current_line)
       when first.range.start_line >= current_line,
       do: List.last(sorted_diags)

  defp find_prev([first | rest], current_line), do: last_before_line(rest, current_line, first)

  @spec last_before_line([Diagnostic.t()], non_neg_integer(), Diagnostic.t()) :: Diagnostic.t()
  defp last_before_line([diag | rest], current_line, _previous)
       when diag.range.start_line < current_line,
       do: last_before_line(rest, current_line, diag)

  defp last_before_line(_rest, _current_line, previous), do: previous

  @spec update_uri_index(:ets.table(), uri(), source(), :add | :remove) :: :ok
  defp update_uri_index(uri_index, uri, source, :add) do
    case :ets.lookup(uri_index, uri) do
      [{^uri, sources}] ->
        unless source in sources do
          :ets.insert(uri_index, {uri, [source | sources]})
        end

      [] ->
        :ets.insert(uri_index, {uri, [source]})
    end

    :ok
  end

  defp update_uri_index(uri_index, uri, source, :remove) do
    case :ets.lookup(uri_index, uri) do
      [{^uri, sources}] ->
        new_sources = List.delete(sources, source)

        if new_sources == [] do
          :ets.delete(uri_index, uri)
        else
          :ets.insert(uri_index, {uri, new_sources})
        end

      [] ->
        :ok
    end

    :ok
  end

  @spec broadcast_diagnostics_updated(Minga.Events.registry(), uri(), source()) :: :ok
  defp broadcast_diagnostics_updated(events_registry, uri, {name, _pid}),
    do: broadcast_diagnostics_updated(events_registry, uri, name)

  defp broadcast_diagnostics_updated(events_registry, uri, source) do
    Minga.Events.broadcast(
      :diagnostics_updated,
      %Minga.Events.DiagnosticsUpdatedEvent{uri: uri, source: source},
      events_registry
    )
  end

  @spec table_name(atom()) :: atom()
  defp table_name(__MODULE__), do: @default_table
  defp table_name(name) when is_atom(name), do: :"#{name}_ets"
end
