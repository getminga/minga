defmodule Minga.Keymap.PromptKeys do
  @moduledoc """
  The keys of live prompts: pickers, minibuffer prompts and the `:` command line.

  While a prompt has focus, typing always edits the query, so the only bindings are the established list and picker conventions from `docs/design/keys.md`: `⌃J` / `⌃K` and the arrows move through the list, `↩` runs the selection, `esc` closes, `Tab` completes, and pickers add `⌃V` (open in a split, for the switcher), `⌃T` (pin or unpin the highlighted file, for pickers of files), `⌃Q` (send matches to Quickfix) and `⌃.` (act menu on the highlighted row). Everything else is text editing, owned by the field: printable keys insert, and `⌃A`, `⌃E`, `⌃H`, `⌃W`, `⌃U` and `⌃K` (where `⌃K` is not list movement) edit the line through `Minga.Editing.LineEdit`.

  The tries are pure data so the `:` command line (`Minga.Mode.Command`) can resolve them directly. `Minga.Keymap.Scope.Picker` and `Minga.Keymap.Scope.Prompt` publish the same tries as keymap scopes, which is how which-key, user overrides and the key-grammar guard see them.
  """

  alias Minga.Keymap.Bindings

  import Bitwise, only: [band: 2]

  @shift 0x01
  @ctrl 0x02
  @alt 0x04
  @super 0x08

  @enter 13
  @escape 27
  @tab 9

  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_up_mac 0xF700
  @arrow_down_mac 0xF701
  @page_up 57_362
  @page_down 57_363

  @typedoc "Context for the minibuffer prompt trie."
  @type prompt_option :: {:list, boolean()}

  @typedoc "Context for the picker trie."
  @type picker_option ::
          {:split, boolean()}
          | {:pin, boolean()}
          | {:complete, boolean()}
          | {:act_menu, boolean()}

  @list_movement [
    {[{?j, @ctrl}], :next, "Next"},
    {[{@arrow_down, 0}], :next, "Next"},
    {[{@arrow_down_mac, 0}], :next, "Next"},
    {[{?k, @ctrl}], :prev, "Previous"},
    {[{@arrow_up, 0}], :prev, "Previous"},
    {[{@arrow_up_mac, 0}], :prev, "Previous"}
  ]

  @picker_bindings [
    {[{@enter, 0}], :picker_select, "Open the selection"},
    {[{@escape, 0}], :picker_cancel, "Close"},
    {[{@page_down, 0}], :picker_page_down, "Page down"},
    {[{@page_up, 0}], :picker_page_up, "Page up"},
    {[{?q, @ctrl}], :picker_quickfix, "Send matches to Quickfix"}
  ]

  @picker_split {[{?v, @ctrl}], :picker_open_split, "Open in a split"}
  @picker_pin {[{?t, @ctrl}], :picker_toggle_pin, "Pin or unpin the highlighted file"}
  @picker_complete {[{@tab, 0}], :picker_complete, "Complete"}
  @picker_act_menu {[{?., @ctrl}], :picker_act_menu, "Act on the highlighted row"}

  # A picker with nothing to filter takes no text, so it is a list: its letters act, as in a special buffer.
  @picker_list_bindings [
    {[{@enter, 0}], :picker_select, "Run the selection"},
    {[{@escape, 0}], :picker_cancel, "Close"},
    {[{?q, 0}], :picker_cancel, "Close"},
    {[{?j, 0}], :picker_next, "Next"},
    {[{?k, 0}], :picker_prev, "Previous"}
  ]

  @prompt_bindings [
    {[{@enter, 0}], :prompt_submit, "Run"},
    {[{@escape, 0}], :prompt_cancel, "Cancel"},
    {[{@tab, 0}], :prompt_complete, "Complete"}
  ]

  # The tries are built once, at compile time: these lookups run on every keystroke in a prompt.
  build = fn bindings ->
    Enum.reduce(bindings, Bindings.new(), fn {keys, command, desc}, trie ->
      Bindings.bind(trie, keys, command, desc)
    end)
  end

  list_movement = fn next, prev ->
    Enum.map(@list_movement, fn
      {keys, :next, desc} -> {keys, next, desc}
      {keys, :prev, desc} -> {keys, prev, desc}
    end)
  end

  picker_base = @picker_bindings ++ list_movement.(:picker_next, :picker_prev)

  # One compile-time trie per combination of the source-dependent keys.
  @picker_tries Map.new(
                  for split? <- [false, true],
                      pin? <- [false, true],
                      complete? <- [false, true],
                      act_menu? <- [false, true] do
                    bindings =
                      picker_base ++
                        if(split?, do: [@picker_split], else: []) ++
                        if(pin?, do: [@picker_pin], else: []) ++
                        if(complete?, do: [@picker_complete], else: []) ++
                        if(act_menu?, do: [@picker_act_menu], else: [])

                    {{split?, pin?, complete?, act_menu?}, build.(bindings)}
                  end
                )
  @picker_list_trie build.(@picker_list_bindings ++ list_movement.(:picker_next, :picker_prev))
  @prompt_trie build.(@prompt_bindings)
  @prompt_list_trie build.(@prompt_bindings ++ list_movement.(:prompt_next, :prompt_prev))

  @doc """
  Returns the picker trie.

  Pass `split: true` when the picker's source shows its selection in the focused window (the switcher), so `⌃V` can open the selection in a vertical split, and `pin: true` when its rows are files that can be pinned, so `⌃T` pins or unpins the highlighted file. Pass `complete: false` for a query that is sent to the search producer rather than completed from a candidate, such as project search. Pass `act_menu: true` when the selected item offers secondary or match-set actions, so `⌃.` opens the Act Menu.
  """
  @spec picker_trie([picker_option()]) :: Bindings.node_t()
  def picker_trie(opts \\ []) do
    Map.fetch!(
      @picker_tries,
      {Keyword.get(opts, :split, false), Keyword.get(opts, :pin, false),
       Keyword.get(opts, :complete, true), Keyword.get(opts, :act_menu, false)}
    )
  end

  @doc """
  Returns the trie of a picker with nothing to filter: no candidates, so it offers only its next steps (`MingaEditor.UI.Picker.Empty`).

  Nothing is typed there, so the list keys of a special buffer apply: `j` / `k` (and `⌃J` / `⌃K`, the arrows) move, `↩` runs the selected step, and `esc` closes it like any transient picker, with `q` kept as a list alias.
  """
  @spec picker_list_trie() :: Bindings.node_t()
  def picker_list_trie, do: @picker_list_trie

  @hint_commands [
    {[:picker_next, :picker_prev], "move"},
    {[:picker_select], "run"},
    {[:picker_cancel], "close"}
  ]

  @doc """
  The footer hints of an empty picker: the keys that move, run and close, labelled for display, as `{keys, word}` pairs.

  The hints follow what the list can do: with next-step rows (`rows?`) it can move, run and close; with no rows only close is offered, since there is nothing to move to or run.

  `keys_for` returns the single keys that run a command in the picker scope as it resolves keys now, user overrides included (`MingaEditor.State.Picker.keys_for_command/3`), so the footer names keys that do what it says, and a rebind shows. A list with nothing to type (`list_keys?`) prefers plain letters to move (`j k`); a prompt prefers control keys (`⌃J ⌃K`) and named keys (`↩`). A picker is transient, so close names `esc` whenever `esc` closes it, the key that dismisses every transient surface (`docs/design/keys.md`), even where a list also closes on `q`.
  """
  @spec picker_hints(boolean(), boolean(), (atom() -> [Bindings.key()])) :: [
          {String.t(), String.t()}
        ]
  def picker_hints(rows?, list_keys?, keys_for)
      when is_boolean(rows?) and is_boolean(list_keys?) and is_function(keys_for, 1) do
    offered =
      if rows?, do: @hint_commands, else: Enum.filter(@hint_commands, &match?({_, "close"}, &1))

    resolved_hints(offered, list_keys?, keys_for)
  end

  @doc "The switcher action hints, resolved from its actual single-key bindings."
  @spec switcher_hints(boolean(), (atom() -> [Bindings.key()])) :: [{String.t(), String.t()}]
  def switcher_hints(rows?, keys_for) do
    commands =
      if rows? do
        [
          {[:picker_select], "open"},
          {[:picker_open_split], "split"},
          {[:picker_toggle_pin], "pin"},
          {[:picker_act_menu], "actions"},
          {[:picker_next, :picker_prev], "move"},
          {[:picker_cancel], "close"}
        ]
      else
        [{[:picker_cancel], "close"}]
      end

    resolved_hints(commands, false, keys_for)
  end

  @doc "The popup picker footer hints, resolved from its actual single-key bindings."
  @spec popup_hints(boolean(), String.t(), (atom() -> [Bindings.key()])) :: [
          {String.t(), String.t()}
        ]
  def popup_hints(rows?, confirm_word, keys_for)
      when is_boolean(rows?) and is_binary(confirm_word) and is_function(keys_for, 1) do
    commands =
      if rows? do
        [
          {[:picker_select], confirm_word},
          {[:picker_open_split], "split"},
          {[:picker_toggle_pin], "pin"},
          {[:picker_act_menu], "actions"},
          {[:picker_next, :picker_prev], "move"},
          {[:picker_cancel], "close"}
        ]
      else
        [{[:picker_cancel], "close"}]
      end

    resolved_hints(commands, false, keys_for)
  end

  @spec resolved_hints([{[atom()], String.t()}], boolean(), (atom() -> [Bindings.key()])) ::
          [{String.t(), String.t()}]
  defp resolved_hints(commands, list_keys?, keys_for) do
    for {commands, word} <- commands,
        keys = Enum.map(commands, &command_hint(&1, keys_for.(&1), list_keys?)),
        Enum.all?(keys),
        do: {Enum.join(keys, " "), word}
  end

  # A transient picker teaches esc for close whenever esc closes it.
  # Any other command, or a close rebound away from esc, names its preferred key.
  @spec command_hint(atom(), [Bindings.key()], boolean()) :: String.t() | nil
  defp command_hint(:picker_cancel, keys, list_keys?) do
    if {@escape, 0} in keys, do: hint_label({@escape, 0}), else: hint_key(keys, list_keys?)
  end

  defp command_hint(_command, keys, list_keys?), do: hint_key(keys, list_keys?)

  @doc "Chooses the preferred display key from a command's resolved single-key bindings."
  @spec hint_key([Bindings.key()], boolean()) :: String.t() | nil
  def hint_key(keys, list_keys?) do
    keys
    |> Enum.min_by(&{hint_rank(&1, list_keys?), &1}, fn -> nil end)
    |> hint_label()
  end

  # Lower ranks are shown first: plain letters in a list, control keys in a prompt, then named keys, then arrows,
  # then keys held with other modifiers.
  @spec hint_rank(Bindings.key(), boolean()) :: non_neg_integer()
  defp hint_rank({cp, 0}, true) when cp in ?!..?~, do: 0
  defp hint_rank({_cp, @ctrl}, _list_keys?), do: 1
  defp hint_rank({cp, 0}, _list_keys?) when cp in [@enter, @escape, @tab], do: 2
  defp hint_rank({_cp, 0}, _list_keys?), do: 3
  defp hint_rank(_key, _list_keys?), do: 4

  @doc "Formats a key tuple as macOS-style modifier glyphs and key symbol (for example, `⌘↩` or `⌃⌫`)."
  @spec format_chord(Bindings.key()) :: String.t()
  def format_chord({cp, mods}), do: modifier_label(mods) <> key_label(cp, mods)

  # Every modifier is named, so a key held with ⌥ or ⌘ never reads as the plain key, which would type in a prompt.
  @spec hint_label(Bindings.key() | nil) :: String.t() | nil
  defp hint_label(nil), do: nil
  defp hint_label(key), do: format_chord(key)

  @spec modifier_label(non_neg_integer()) :: String.t()
  defp modifier_label(mods) do
    for {bit, glyph} <- [{@ctrl, "⌃"}, {@alt, "⌥"}, {@shift, "⇧"}, {@super, "⌘"}],
        band(mods, bit) != 0,
        into: "",
        do: glyph
  end

  @spec key_label(non_neg_integer(), non_neg_integer()) :: String.t()
  defp key_label(@enter, _mods), do: "↩"
  defp key_label(@escape, _mods), do: "esc"
  defp key_label(@tab, _mods), do: "Tab"
  defp key_label(32, _mods), do: Bindings.format_key({32, 0})
  defp key_label(127, _mods), do: "⌫"
  defp key_label(cp, _mods) when cp in [@arrow_down, @arrow_down_mac], do: "↓"
  defp key_label(cp, _mods) when cp in [@arrow_up, @arrow_up_mac], do: "↑"
  defp key_label(cp, 0), do: <<cp::utf8>>

  defp key_label(cp, _mods) do
    char = <<cp::utf8>>
    upcased = String.upcase(char)

    # Preserve the bound character when uppercasing expands a single key (for example `ß` -> `SS`).
    if String.length(upcased) == 1, do: upcased, else: char
  end

  @doc """
  Returns the minibuffer prompt trie.

  Pass `list: true` when the prompt shows a list (the command line's completions), so `⌃J` / `⌃K` and the arrows move through it. A prompt without a list leaves `⌃K` to text editing.
  """
  @spec prompt_trie([prompt_option()]) :: Bindings.node_t()
  def prompt_trie(opts \\ []) do
    if Keyword.get(opts, :list, false), do: @prompt_list_trie, else: @prompt_trie
  end
end
