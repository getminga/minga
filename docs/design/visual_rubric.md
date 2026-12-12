# Visual review rubric

The local Storyboard check tests a scenario's behavior, draws both frontends and measures the layout. The visual look-back catches a surface that passes those checks and still reads badly, or one that tells a different story on each frontend.

This page is the fixed rubric the reviewer agents and the polish critic apply. The procedure that runs them is in [Run the visual review](https://github.com/getminga/minga/blob/main/docs/recipes/visual-review.md).

## Boards are structure, never pixels

Each scenario's board in `design/boards/` fixes **structure**: which parts a surface has, their order, their words, the keys it shows, and the glyphs and marks it uses. A board is never compared pixel for pixel with a render, never measured, and never a diff target. Spacing, sizes and colours come from [anatomy.md](anatomy.md), [themes.md](themes.md) and the token scales on both frontends. A render that differs from its board in polish is judged against anatomy, not against the board.

## What a reviewer is given

- the scenario IDs selected from the local Storyboard run;
- for each selected scenario, the available frames in every theme and size: TUI frames as PNGs drawn cell by cell from the Go renderer's text grid and colours (the grid itself is there too, for exact cells), macOS frames as captured;
- the scenario's board, rendered to a PNG with headless Chrome;
- this rubric, [anatomy.md](anatomy.md), and [style_guide.md](https://github.com/getminga/minga/blob/main/docs/design/style_guide.md).

Reviewers never see each other's verdicts, and the critic never sees the reviewers'.

## Structure, against the board

Answer each question for both frontends. A difference the board explains as platform-specific (for example a native control on macOS) is not a concern.

1. **Parts.** Every part the board shows is present, and nothing is present that the board does not show.
2. **Order.** Parts appear in the board's order: left to right, top to bottom, and in the board's grouping.
3. **Words.** Labels, titles, state words and hints use the board's words, in sentence case or the case the board shows. Nothing is abbreviated that the board spells out.
4. **Keys shown.** Every key the board shows on the surface is shown, in the same notation (`SPC f f`, `⌃\ ⌃N`, `esc`).
5. **Glyphs and marks.** States use the shapes in [marks.md](marks.md); a glyph means the same thing everywhere it appears.
6. **One story on both frontends.** Someone who sees only the macOS frame and someone who sees only the TUI frame would describe the same surface, in the same state, with the same next action.

## Polish, against anatomy and style_guide.md

1. **Hierarchy.** The eye lands first on what the surface is for: the title or the selected row, then the content, then hints. Weight and colour role carry hierarchy, never size alone in the TUI.
2. **Colour roles.** Every colour is the role [themes.md](themes.md) assigns to that meaning: text, text_muted, group, minga, needs_you and so on. A role is never reused for a different meaning on the same screen. Syntax colours in code read at a glance in every theme.
3. **Spacing rhythm.** Gaps follow the order in anatomy and [style_guide.md](https://github.com/getminga/minga/blob/main/docs/design/style_guide.md): a key sits closer to its label than one hint sits to the next, internal padding keeps text off dividers and controls, and blocks are separated more than rows. Nothing looks cramped or floats loose.
4. **Line metrics and alignment.** Check [anatomy.md](anatomy.md) and [style_guide.md](https://github.com/getminga/minga/blob/main/docs/design/style_guide.md) for the surface's typography step (`title` 14 pt reading prose, `emphasis` 13 pt interactive rows, `body` 12 pt controls, `small` 11 pt section headers and hints) and `xl` (16 pt) pane rail; in the TUI each single-line row takes one terminal row. Put row icons inside fixed-width centred slots so text labels start on one vertical axis, right-align trailing meta, and keep at least `xl` before labels truncate with `…`.
5. **Control proportion and surface grammar.** Controls scale to neighbouring text and the modeline (`24 pt` standard icons/capsules, `26 pt` primary send/stop actions), keep one shape language per surface rather than mixing stretched boxes with round pills, distinguish unsent drafts (dashed borders or collapsed outbox strips) from sent history (open tinted turn cards with a leading stripe), and dock bottom trays edge-to-edge above the modeline with no clipped gutter behind outer gaps.
6. **Truncation and clipping.** Text either fits or ends in `…` at a word boundary where the part allows it, and multi-word pills stay on one line in narrow splits. A clipped glyph, half a key or a label cut without `…` is a concern.
7. **Light and dark.** Catppuccin Latte reads as clearly as Catppuccin Frappé and AstroDark: nothing washed out, no border that disappears, and contrast comes from theme RGB luminance rather than system dark mode.

## The quality bar

The critic compares changed surfaces with the best current Minga surfaces, which set the bar:

- the editor with highlighted code (`edit.plain`) on both frontends;
- the which-key panel (`edit.whichkey.leader`) on macOS;
- the modeline in Normal and Visual mode (`edit.plain`, `edit.visual`).

and with Apple's Human Interface Guidelines for macOS: [Layout](https://developer.apple.com/design/human-interface-guidelines/layout), [Typography](https://developer.apple.com/design/human-interface-guidelines/typography) and [Color](https://developer.apple.com/design/human-interface-guidelines/color).

## Output

Each reviewer returns one line per changed scenario:

```json
{"scenario": "edit.whichkey.leader", "reviewer": "structure-1", "verdict": "pass", "notes": "..."}
```

`verdict` is `pass` or `concern`. `notes` names the frontend, theme, size and part, and the rubric question it fails ("Structure 3, words"). The critic returns a list:

```json
{"scenario": "edit.whichkey.leader", "part": "whichKey.entry", "issue": "...", "suggested": "26 pt row pill on 32 pt pitch (anatomy: which-key panel)"}
```

The critic runs once. Items where the build is wrong against the board get fixed; the rest are dropped.

## What happens to a concern

Every concern, disagreement and critic item is fixed in the pull request that caused it, or dropped. None is filed as a follow-up, and none changes the merge decision.
