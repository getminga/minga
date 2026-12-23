defmodule Minga.Test.Storyboard.Scenarios.Code do
  @moduledoc "Registry entries for the `code` journey: diagnostics, hover, code actions and references."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Diagnostics.Diagnostic
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Scenarios.Edit
  alias Minga.Test.Storyboard.Session

  @search Session.default_file()
  @root "lib/ledger/workspace/root.ex"

  # The cursor sits on the captured parser in `search_with_rg/4`, and the hover documents it.
  @hover_line 318
  @hover_doc """
  ```elixir
  parse_rg_json_line(line :: String.t()) :: {:ok, match()} | :skip
  ```

  Parses a single ripgrep JSON line into a match map.

  Returns `{:ok, match}` for match lines and `:skip` for summary and context lines. The match keeps the file, line, column and text that ripgrep reported, so UTF-8 text such as `Café Crème 東京駅 ☕` comes back exactly as written.

  ## Examples

  ```elixir
  json = ~s({"type":"match","data":{"path":{"text":"lib/foo.ex"},"lines":{"text":"defmodule Foo\\n"},"line_number":1,"submatches":[{"match":{"text":"Foo"},"start":10,"end":13}]}})
  parse_rg_json_line(json)
  #=> {:ok, %{file: "lib/foo.ex", line: 1, col: 10, text: "defmodule Foo"}}
  ```

  See the [ripgrep JSON output reference](https://docs.rs/grep-printer/latest/grep_printer/struct.JSON.html) for every message type.
  """
  @hover_summary "Parses a single ripgrep JSON line into a match map."
  @hover_signature "parse_rg_json_line(line :: String.t())"

  @diagnostic "Function parse_rg_json_line/1 is public but only called inside Ledger.Search.ProjectSearch"
  @diagnostic_error "The pattern %{col: 0} can never match the type %{col: pos_integer()}"
  @diagnostic_warning "variable \"flags\" is unused (if the variable is not meant to be used, prefix it with an underscore)"
  @diagnostic_info "Say how long the scan ran before it timed out"
  @diagnostic_long "This diagnostic message is intentionally long to verify that the drawer ellipsizes the message cleanly before the line, column, and language server label without clipping or overlapping adjacent text, even at wide desktop window widths"

  @list_extra_diagnostics [
    {:warning, 122, "search_pattern", @diagnostic_long},
    {:error, 125, "rg_coverage",
     "undefined function rg_coverage/4 (expected Ledger.Search.ProjectSearch to define such a function)"},
    {:warning, 136, "Search options require ripgrep",
     "the result of calling search_with_grep/3 may omit ignored files"},
    {:info, 145, "unrestricted",
     "Consider extracting rg_coverage/4 into a dedicated flag parser module"},
    {:warning, 150, "hidden?", "variable \"hidden?\" is shadowed by a later clause"},
    {:error, 251, "case data[\"submatches\"]",
     "pattern match can never succeed for non-list submatches"},
    {:warning, 286, "parse_grep_line", "Function parse_grep_line/1 has no @doc since attribute"}
  ]

  # A working day's problems: three in the open file below the cursor (error first), two more in another file.
  @diagnostics [
    {@search,
     [
       {:error, 295, "col: 0", @diagnostic_error},
       {:warning, 314, "flags", @diagnostic_warning},
       {:info, 380, ~S'"#{label} timed out"', @diagnostic_info}
     ]},
    {@root,
     [
       {:warning, 7, "@max_symlink_depth",
        "module attribute @max_symlink_depth was set but never used"},
       {:error, 86, "canonical_path",
        "undefined function canonical_path/1 (expected Ledger.Workspace.Root to define such a function or for it to be imported, but none are available)"}
     ]}
  ]

  # The open file's diagnostic lines: `] e` and `[ e` step between them.
  @in_file_lines for {file, records} <- @diagnostics,
                     file == @search,
                     {_severity, line, _token, _message} <- records,
                     do: line

  # The open file's diagnostic lines once `code.diagnostics.list` adds its rows.
  @list_lines @in_file_lines ++
                for({_severity, line, _token, _message} <- @list_extra_diagnostics, do: line)

  @doc "Every `code` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("code.diagnostics.in_file",
        start: [diagnostics: diagnostics(), options: [scroll_margin: 0]],
        reach: "] e z t",
        recognize: &in_file_diagnostics?/1,
        checks: [
          Check.new("the diagnostic key lands on the error without a duplicate echo", fn model ->
            assert in_file_diagnostics?(model)
            refute (model.echo || "") =~ @diagnostic_error
            model
          end)
        ]
      ),
      Entry.built("code.hover",
        start: [cursor: hover_position(), hover_source: [markdown: @hover_doc]],
        reach: "K",
        recognize: fn model ->
          Enum.any?(hover_lines(model, false), &String.contains?(&1, @hover_summary)) and
            not diagnostic_hover?(model)
        end,
        checks: [
          Check.new(
            "the compact hover previews the signature and one paragraph",
            &compact_hover/1
          )
        ]
      ),
      Entry.built("code.diagnostics.hover",
        start: [
          cursor: hover_position(),
          diagnostics: diagnostics([{:warning, @hover_line, "parse_rg_json_line", @diagnostic}]),
          hover_source: [markdown: @hover_doc]
        ],
        reach: "K",
        recognize: &diagnostic_hover?/1,
        checks: [
          Check.new(
            "the warning and checker precede the message, signature and docs, with one Act menu",
            &diagnostic_hover/1
          )
        ]
      ),
      Entry.built("code.diagnostics.list",
        start: [diagnostics: diagnostics(@list_extra_diagnostics)],
        reach: "SPC c x",
        recognize: &diagnostics_listing?/1,
        checks: [
          Check.new(
            "the open file's diagnostics (including long and overflowing rows) appear in the focused drawer",
            fn model ->
              drawer = diagnostics_drawer(model)
              assert drawer.focused?
              rows = Minga.RenderModel.UI.StructuredList.rows(drawer)
              assert length(rows) == 10
              [first | _] = rows
              assert drawer.selected_id == first.id
              messages = Enum.map(rows, & &1.title)
              assert @diagnostic_error in messages
              assert @diagnostic_warning in messages
              assert @diagnostic_info in messages
              assert @diagnostic_long in messages
            end
          )
        ]
      ),
      Entry.built("code.diagnostics.none",
        reach: "1 SPC c x",
        recognize: &empty_diagnostics_drawer?(&1, "This file is not checked."),
        checks: [
          Check.new("an unchecked file says so and offers the applicable remedies", fn model ->
            drawer = diagnostics_drawer(model)
            empty = drawer.empty
            assert drawer.focused?
            assert empty.title == "This file is not checked."
            assert empty.selected == 0
            assert empty.why == "No language server checks this file."

            assert Enum.map(empty.actions, &{&1.key, &1.label}) == [
                     {"", "Install a language server"},
                     {"", "Show what ran"}
                   ]
          end)
        ]
      ),
      Entry.built("code.diagnostics.clean",
        start: [diagnostics: {:connected_empty, :expert}],
        reach: "SPC c x",
        recognize: &empty_diagnostics_drawer?(&1, "No problems reported."),
        checks: [
          Check.new("the current file's explicit empty report identifies its checker", fn model ->
            drawer = diagnostics_drawer(model)
            empty = drawer.empty
            assert drawer.focused?
            assert empty.title == "No problems reported."
            assert empty.why == "expert reported no problems in project_search.ex."
            assert empty.selected == 0

            assert Enum.map(empty.actions, &{&1.id, &1.key, &1.label}) == [
                     {"lsp_restart", "r", "Restart language server"},
                     {"lsp_info", "", "Show what ran"}
                   ]
          end)
        ]
      ),
      Entry.built("code.actions.none",
        reach: "SPC c a",
        start: [lsp_replies: %{"textDocument/codeAction" => []}],
        recognize: &(notice_answer?(&1, "No code actions", "(no language server)") == :connected),
        checks: [
          Check.new(
            "the echo line answers and names the next step, and nothing opens",
            fn model ->
              model
              |> assert_notice("No code actions at 294:22", [
                {"SPC a ?", "ask Minga"}
              ])
              |> assert_resting()
            end
          )
        ]
      ),
      Entry.built("code.references.none",
        reach: "SPC c D",
        start: [
          lsp_replies: %{
            "textDocument/references" => [],
            "textDocument/definition" => &definition_location/1
          }
        ],
        recognize: &(notice_answer?(&1, "No references", "(no server)") == :connected),
        checks: [
          Check.new(
            "the echo line answers and names the next step, and nothing opens",
            fn model ->
              model
              |> assert_notice("No references to normalize_path", [
                {"SPC c d", "go to definition"}
              ])
              |> assert_resting()
            end
          )
        ]
      ),
      Entry.built("code.actions.no_server",
        reach: "1 SPC c a",
        recognize:
          &(notice_answer?(&1, "No code actions", "(no language server)") == :unavailable),
        checks: [
          Check.new("the unavailable server is distinct from an empty reply", fn model ->
            model
            |> assert_notice("No code actions at 294:22 (no language server)", [
              {"SPC a ?", "ask Minga"}
            ])
            |> assert_resting()
          end)
        ]
      ),
      Entry.built("code.references.no_server",
        reach: "1 SPC c D",
        recognize: &(notice_answer?(&1, "No references", "(no server)") == :unavailable),
        checks: [
          Check.new(
            "without a server, references offer project search rather than definition",
            fn model ->
              model
              |> assert_notice("No references to normalize_path (no server)", [
                {"SPC s p", "search the project"}
              ])
              |> assert_resting()
            end
          )
        ]
      ),
      Entry.built("code.hover.focused",
        start: [cursor: hover_position(), hover_source: [markdown: @hover_doc]],
        reach: "K K",
        recognize: &focused_hover?/1,
        checks: [
          Check.new(
            "the focused hover opens on the signature and retains the action hint",
            &focused_hover/1
          )
        ]
      )
    ]
  end

  @spec notice_answer?(Model.t(), String.t(), String.t()) :: :connected | :unavailable | nil
  defp notice_answer?(%Model{echo: echo}, prefix, qualifier) when is_binary(echo) do
    if String.starts_with?(echo, prefix) do
      if String.ends_with?(echo, qualifier), do: :unavailable, else: :connected
    end
  end

  defp notice_answer?(_model, _prefix, _qualifier), do: nil

  @spec definition_location(map()) :: map()
  defp definition_location(%{"textDocument" => %{"uri" => uri}}) do
    {line, col} = Session.fixture_position(@search, 404, "normalize_path")
    position = %{"line" => line, "character" => col}

    %{
      "uri" => uri,
      "range" => %{"start" => position, "end" => position}
    }
  end

  @spec diagnostics_drawer(Model.t()) :: Minga.RenderModel.UI.StructuredList.t() | nil
  defp diagnostics_drawer(%Model{ui: %{structured_lists: lists}}) when is_list(lists) do
    Enum.find(lists, &(&1.surface_id == :diagnostics))
  end

  defp diagnostics_drawer(_model), do: nil

  @spec diagnostics_listing?(Model.t()) :: boolean()
  defp diagnostics_listing?(model) do
    case diagnostics_drawer(model) do
      %{offer: offer} = drawer ->
        offer > 0 and Minga.RenderModel.UI.StructuredList.row_count(drawer) > 0

      _ ->
        false
    end
  end

  @spec empty_diagnostics_drawer?(Model.t(), String.t()) :: boolean()
  defp empty_diagnostics_drawer?(model, title) do
    match?(%{offer: offer, empty: %{title: ^title}} when offer > 0, diagnostics_drawer(model))
  end

  @spec hover_position() :: Minga.Buffer.Document.position()
  defp hover_position, do: Session.fixture_position(@search, @hover_line, "parse_rg_json_line")

  # The working day's diagnostics, with `extra` records added to the open file.
  @spec diagnostics([{Diagnostic.severity(), non_neg_integer(), String.t(), String.t()}]) ::
          [{Path.t(), [Diagnostic.t()]}]
  defp diagnostics(extra \\ []) do
    for {file, records} <- @diagnostics do
      records = if file == @search, do: extra ++ records, else: records
      {file, Enum.map(records, &diagnostic(file, &1))}
    end
  end

  # A diagnostic on the first occurrence of `token` on a 0-indexed line of a fixture file.
  @spec diagnostic(Path.t(), {Diagnostic.severity(), non_neg_integer(), String.t(), String.t()}) ::
          Diagnostic.t()
  defp diagnostic(file, {severity, line, token, message}) do
    {line, col} = Session.fixture_position(file, line, token)

    %Diagnostic{
      range: %{start_line: line, start_col: col, end_line: line, end_col: col + byte_size(token)},
      severity: severity,
      source: "Expert",
      message: message
    }
  end

  @spec in_file_diagnostics?(Model.t()) :: boolean()
  defp in_file_diagnostics?(
         %Model{
           ui: %{
             status_bar: %{
               data: %{cursor: %{line: line}, diagnostics: %{counts: {1, 1, 1, 0}}}
             }
           }
         } = model
       )
       when line in @in_file_lines,
       do: Edit.home?(model)

  # Opening a row of `code.diagnostics.list` lands on that diagnostic with the list's larger seed still published.
  defp in_file_diagnostics?(
         %Model{
           ui: %{
             status_bar: %{
               data: %{cursor: %{line: line}, diagnostics: %{counts: {3, 5, 2, 0}}}
             }
           }
         } = model
       )
       when line in @list_lines,
       do: Edit.home?(model)

  defp in_file_diagnostics?(_model), do: false

  @spec compact_hover(Model.t()) :: Model.t()
  defp compact_hover(model) do
    assert [heading, signature, _fence, "", @hover_summary] = hover_lines(model, false)

    assert heading =~ "elixir"
    assert signature =~ @hover_signature
    card = Model.popover_card(model, :hover)
    assert Model.popover_action(card, "actions") != nil
    assert Model.popover_action(card, "open") == nil
    assert Enum.count(card.blocks, &(&1.kind == :rule)) == 1
    model
  end

  @spec diagnostic_hover?(Model.t()) :: boolean()
  defp diagnostic_hover?(model) do
    case leading_diagnostic(hover_lines(model, false)) do
      {diagnostic, _rest}
      when diagnostic in [
             "▌ Error · Expert " <> @diagnostic_error,
             "▌ Warning · Expert " <> @diagnostic_warning,
             "▌ Info · Expert " <> @diagnostic_info
           ] ->
        true

      {diagnostic, rest} ->
        diagnostic == "▌ Warning · Expert " <> @diagnostic and
          Enum.any?(rest, &String.contains?(&1, @hover_summary))

      nil ->
        false
    end
  end

  @spec diagnostic_hover(Model.t()) :: Model.t()
  defp diagnostic_hover(model) do
    assert {diagnostic, [_language, signature, _fence, "", docs]} =
             leading_diagnostic(hover_lines(model, false))

    assert diagnostic == "▌ Warning · Expert " <> @diagnostic
    assert signature =~ @hover_signature
    assert docs =~ @hover_summary
    card = Model.popover_card(model, :hover)
    assert Model.popover_action(card, "actions") != nil
    assert Model.popover_action(card, "open") == nil
    assert Enum.count(card.blocks, &(&1.kind == :rule)) == 2
    model
  end

  # A diagnostic longer than the hover wraps: rejoin its lines up to the section divider, and return the lines after it.
  @spec leading_diagnostic([String.t()]) :: {String.t(), [String.t()]} | nil
  defp leading_diagnostic([]), do: nil

  defp leading_diagnostic(lines) do
    {diagnostic, rest} = Enum.split_while(lines, &(&1 != ""))
    {diagnostic |> Enum.join(" ") |> String.split() |> Enum.join(" "), Enum.drop(rest, 1)}
  end

  @spec focused_hover?(Model.t()) :: boolean()
  defp focused_hover?(model) do
    Enum.any?(hover_lines(model, true), &String.contains?(&1, @hover_signature))
  end

  @spec focused_hover(Model.t()) :: Model.t()
  defp focused_hover(model) do
    assert focused_hover?(model)
    card = Model.popover_card(model, :hover)
    assert Model.popover_action(card, "actions") != nil
    assert Model.popover_action(card, "open") == nil
    assert Model.popover_action(card, "copy") != nil
    assert Model.popover_action(card, "close") != nil
    assert card.focused?
    model
  end

  @spec hover_lines(Model.t(), boolean()) :: [String.t()]
  defp hover_lines(%Model{} = model, focused) do
    case Model.popover_card(model, :hover) do
      %{offer: offer, focused?: ^focused, blocks: blocks} when offer > 0 ->
        Enum.map(blocks, &Model.popover_block_text/1)

      _ ->
        []
    end
  end
end
