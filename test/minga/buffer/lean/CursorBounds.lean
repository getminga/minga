import Std

/-!
# Minga buffer cursor bounds

Check with `lean -DwarningAsError=true test/minga/buffer/lean/CursorBounds.lean`.

The model uses the `Minga.Buffer.Document` gap: two byte sequences in natural
order with cached `cursor_line`, `cursor_col`, and `line_count`. It does not store
presegmented rows in the gap. `lineStart` is the logical view of `Lines.build_index`
(zero followed by the byte points just after LF); clean, pending, appended, and
missing index caches must implement this view. `rowContent` is the CRLF-aware
`Lines.content_length` slice, distinct from raw byte coordinates through the gap.
The proof is a standalone model, not a proof of BEAM binary primitives, cache
updates, GenServer operations, undo, or unmodeled entry points (`new_at`,
`append_text_and_follow`, `replace_line_span`, `trim_leading_lines`, directional
movement, and `normalize_caret`).
-/

namespace Minga.CursorBounds

abbrev Bytes := List UInt8
abbrev Pos := Nat × Nat

private def lf : UInt8 := 10
private def cr : UInt8 := 13

def breaks : Bytes → Nat
  | [] => 0
  | b :: rest => (if b = lf then 1 else 0) + breaks rest

/-- `Lines.last_line_width`: the number of bytes since the last LF. -/
def width : Bytes → Nat
  | [] => 0
  | b :: rest =>
    if breaks rest = 0 then rest.length + (if b = lf then 0 else 1) else width rest

private theorem breaks_append (xs ys : Bytes) : breaks (xs ++ ys) = breaks xs + breaks ys := by
  induction xs with
  | nil => simp [breaks]
  | cons b rest ih => simp [breaks, ih, Nat.add_assoc]

private theorem width_of_no_lf (xs : Bytes) (h : breaks xs = 0) : width xs = xs.length := by
  cases xs with
  | nil => rfl
  | cons b rest =>
    by_cases hb : b = lf
    · simp [breaks, hb] at h
    · simp [breaks, hb] at h
      simp [width, h, hb]

private theorem width_append (xs ys : Bytes) :
    width (xs ++ ys) = if breaks ys = 0 then width xs + ys.length else width ys := by
  induction xs with
  | nil => by_cases h : breaks ys = 0 <;> simp [h, width, width_of_no_lf ys]
  | cons b rest ih =>
    by_cases h : breaks ys = 0
    · by_cases hr : breaks rest = 0
      · simp [width, breaks_append, h, hr, Nat.add_right_comm]
      · simp [width, breaks_append, h, hr, ih]
    · simp [width, breaks_append, h, ih]

/-- A valid row's start; callers implement `Lines.start_of`'s final-row clamp. -/
def lineStart : Bytes → Nat → Nat
  | _, 0 => 0
  | [], _ + 1 => 0
  | b :: rest, n + 1 => 1 + lineStart rest (if b = lf then n else n + 1)

private theorem lineStart_le (xs : Bytes) (row : Nat) : lineStart xs row ≤ xs.length := by
  induction xs generalizing row with
  | nil => cases row <;> simp [lineStart]
  | cons b rest ih =>
    cases row with
    | zero => simp [lineStart]
    | succ n =>
      have := ih (if b = lf then n else n + 1)
      simp only [lineStart, List.length_cons]
      omega

private theorem lineStart_mono (xs : Bytes) {i j : Nat} (h : i ≤ j) :
    lineStart xs i ≤ lineStart xs j := by
  induction xs generalizing i j with
  | nil => cases i <;> cases j <;> simp [lineStart]
  | cons b rest ih =>
    cases i with
    | zero => simp [lineStart]
    | succ i =>
      cases j with
      | zero => omega
      | succ j =>
        simp only [lineStart, Nat.add_le_add_iff_left]
        apply ih
        split <;> omega

private theorem start_prefix (xs : Bytes) {row : Nat} (h : row ≤ breaks xs) :
    let pre := xs.take (lineStart xs row)
    breaks pre = row ∧ width pre = 0 := by
  induction xs generalizing row with
  | nil =>
    have : row = 0 := by simpa [breaks] using h
    subst row
    decide
  | cons b rest ih =>
    cases row with
    | zero => simp [lineStart, breaks, width]
    | succ n =>
      by_cases hb : b = lf
      · simp [breaks, hb] at h
        have ⟨hn, hw⟩ := ih (row := n) (by omega)
        have hstart : lineStart (b :: rest) (n + 1) = 1 + lineStart rest n := by
          simp [lineStart, hb]
        change breaks (rest.take (lineStart rest n)) = n at hn
        change width (rest.take (lineStart rest n)) = 0 at hw
        rw [hstart, Nat.add_comm 1, List.take_succ_cons]
        constructor
        · simp [breaks, hb, hn, Nat.add_comm]
        · rw [width, hn]
          by_cases hz : n = 0
          · subst n
            simp [hb, lineStart]
          · simp [hz, hw]
      · simp [breaks, hb] at h
        have ⟨hn, hw⟩ := ih h
        simp [lineStart, hb, Nat.add_comm 1, breaks, width, hn, hw]

private theorem lineStart_at_gap (xs ys : Bytes) :
    lineStart (xs ++ ys) (breaks xs) + width xs = xs.length := by
  induction xs with
  | nil => simp [breaks, width, lineStart]
  | cons b rest ih =>
    by_cases hz : breaks rest = 0
    · have hw := width_of_no_lf rest hz
      by_cases hb : b = lf <;> simp [breaks, width, hb, hz, lineStart] <;> omega
    · obtain ⟨n, hn⟩ : ∃ n, breaks rest = n + 1 := ⟨breaks rest - 1, by omega⟩
      by_cases hb : b = lf
      · simp only [breaks, hb, ite_true, List.cons_append, width, hz, ite_false, List.length_cons]
        rw [Nat.add_comm 1, lineStart]
        simp only [eq_self, ite_true]
        omega
      · simp only [breaks, hb, ite_false, Nat.zero_add, List.cons_append, width, hz, List.length_cons]
        conv => lhs; arg 1; arg 2; rw [hn]
        simp only [lineStart, hb, ite_false, ← hn]
        omega

private def rawRow (suffix : Bytes) : Bytes := suffix.takeWhile (· != lf)

private theorem rawRow_cons (b : UInt8) (xs : Bytes) :
    rawRow (b :: xs) = if b = lf then [] else b :: rawRow xs := by
  by_cases h : b = lf <;> simp [rawRow, h]

def rowContent (suffix : Bytes) : Bytes :=
  let row := rawRow suffix
  if row.length < suffix.length ∧ row.getLast? = some cr then row.dropLast else row

private theorem rawRow_prefix (xs : Bytes) : xs.take (rawRow xs).length = rawRow xs := by
  induction xs with
  | nil => rfl
  | cons b rest ih => by_cases h : b = lf <;> simp [rawRow_cons, h, ih]

private theorem no_breaks_in_row (xs : Bytes) : breaks (rawRow xs) = 0 := by
  induction xs with
  | nil => rfl
  | cons b rest ih => by_cases h : b = lf <;> simp [rawRow_cons, h, breaks, ih]

private theorem rowContent_le (xs : Bytes) : (rowContent xs).length ≤ (rawRow xs).length := by
  dsimp [rowContent]
  split <;> simp

private theorem rowContent_fits (xs : Bytes) : (rowContent xs).length ≤ xs.length := by
  have h := congrArg List.length (rawRow_prefix xs)
  simp only [List.length_take] at h
  have := rowContent_le xs
  omega

private theorem row_prefix_no_breaks (xs : Bytes) {n : Nat} (hn : n ≤ (rowContent xs).length) :
    breaks (xs.take n) = 0 := by
  have h := Nat.le_trans hn (rowContent_le xs)
  have heq : (rawRow xs).take n = xs.take n := by
    rw [← rawRow_prefix xs, List.take_take, Nat.min_eq_left h]
  have hsplit := breaks_append ((rawRow xs).take n) ((rawRow xs).drop n)
  rw [List.take_append_drop, no_breaks_in_row, heq] at hsplit
  omega

/-! Grapheme algorithms use a whole-line segmentation, not the two gap halves.
`Segment` is the trusted result of the BEAM `String.next_grapheme*` walk: the
proof checks the indexing arithmetic for any nonempty byte chunks covering the
row, not UAX #29 or the optimized `Cursor.caret_in` read window. -/

structure Cluster where
  first : UInt8
  rest : Bytes

def Cluster.bytes (g : Cluster) : Bytes := g.first :: g.rest

def Cluster.size (g : Cluster) : Nat := g.bytes.length

private theorem cluster_pos (g : Cluster) : 0 < g.size := by
  simp [Cluster.size, Cluster.bytes]

def clusterBytes (gs : List Cluster) : Bytes := gs.flatMap Cluster.bytes

private theorem clusterBytes_append (xs ys : List Cluster) :
    clusterBytes (xs ++ ys) = clusterBytes xs ++ clusterBytes ys := List.flatMap_append

private theorem clusterBytes_cons (g : Cluster) (gs : List Cluster) :
    clusterBytes (g :: gs) = g.bytes ++ clusterBytes gs := rfl

structure Segmentation (text : Bytes) where
  clusters : List Cluster
  covers : clusterBytes clusters = text

abbrev Segment := (text : Bytes) → Segmentation text

/-- `Unicode.byte_col_for_grapheme`: byte prefix length, clamped to EOF. -/
def byteOf : List Cluster → Nat → Nat
  | [], _ => 0
  | _, 0 => 0
  | g :: gs, i + 1 => g.size + byteOf gs i

/-- Preceding caret boundary, including EOF. -/
def floorIndex : List Cluster → Nat → Nat
  | [], _ => 0
  | g :: gs, b => if b < g.size then 0 else 1 + floorIndex gs (b - g.size)

/-- `Position.display_column`: number of graphemes stepped to reach or pass the byte. -/
def displayIndex : List Cluster → Nat → Nat
  | [], _ => 0
  | _, 0 => 0
  | g :: gs, b + 1 => 1 + displayIndex gs (b + 1 - g.size)

/-- `Unicode.byte_offset_to_grapheme_index` returns a cluster index, not an EOF index. -/
def containingIndex (gs : List Cluster) (b : Nat) : Nat :=
  min (floorIndex gs b) (gs.length - 1)

theorem byteOf_eq_prefix (gs : List Cluster) (i : Nat) :
    byteOf gs i = (clusterBytes (gs.take i)).length := by
  induction gs generalizing i with
  | nil => simp [byteOf, clusterBytes]
  | cons g gs ih =>
    cases i with
    | zero => rfl
    | succ i => simp [byteOf, clusterBytes_cons, Cluster.size, ih]

theorem byteOf_at_or_past_eof (gs : List Cluster) {i : Nat} (hi : gs.length ≤ i) :
    byteOf gs i = (clusterBytes gs).length := by
  rw [byteOf_eq_prefix, List.take_of_length_le hi]

private theorem byteOf_le_size (gs : List Cluster) (i : Nat) :
    byteOf gs i ≤ (clusterBytes gs).length := by
  have h := clusterBytes_append (gs.take i) (gs.drop i)
  rw [List.take_append_drop] at h
  rw [byteOf_eq_prefix, h, List.length_append]
  omega

theorem floor_index_bounds (gs : List Cluster) (b : Nat) :
    floorIndex gs b ≤ gs.length ∧ byteOf gs (floorIndex gs b) ≤ b := by
  induction gs generalizing b with
  | nil => simp [floorIndex, byteOf]
  | cons g gs ih =>
    by_cases h : b < g.size
    · simp [floorIndex, h, byteOf]
    · have := ih (b - g.size)
      simp only [floorIndex, h, ite_false, Nat.add_comm 1, List.length_cons, byteOf]
      omega

theorem clamp_greatest_boundary (gs : List Cluster) (b i : Nat) (h : byteOf gs i ≤ b) :
    byteOf gs i ≤ byteOf gs (floorIndex gs b) := by
  induction gs generalizing b i with
  | nil => simp [byteOf]
  | cons g gs ih =>
    cases i with
    | zero => simp [byteOf]
    | succ i =>
      simp only [byteOf] at h
      have hb : ¬ b < g.size := by omega
      simp only [floorIndex, hb, ite_false, Nat.add_comm 1, byteOf]
      exact Nat.add_le_add_left (ih _ _ (by omega)) _

theorem index_round_trips (gs : List Cluster) {i : Nat} (hi : i ≤ gs.length) :
    floorIndex gs (byteOf gs i) = i ∧ displayIndex gs (byteOf gs i) = i := by
  induction gs generalizing i with
  | nil =>
    have : i = 0 := by simpa using hi
    subst i
    decide
  | cons g gs ih =>
    have hp := cluster_pos g
    cases i with
    | zero => simp [byteOf, floorIndex, displayIndex, hp]
    | succ i =>
      have ⟨hf, hd⟩ := ih (i := i) (by simpa using hi)
      have hsub : g.size + byteOf gs i - g.size = byteOf gs i := by omega
      have hlt : ¬ g.size + byteOf gs i < g.size := by omega
      obtain ⟨b, hb⟩ : ∃ b, g.size + byteOf gs i = b + 1 :=
        ⟨g.size + byteOf gs i - 1, by omega⟩
      constructor
      · simp [byteOf, floorIndex, hf, Nat.add_comm]
      · rw [byteOf, hb, displayIndex, ← hb, hsub, hd, Nat.add_comm]

/-- At or past the end, display saturates at EOF. Within the text it lands at
or beyond the requested byte. -/
theorem display_index_bounds (gs : List Cluster) (b : Nat) :
    displayIndex gs b ≤ gs.length ∧
    min b (clusterBytes gs).length ≤ byteOf gs (displayIndex gs b) := by
  induction gs generalizing b with
  | nil => simp [displayIndex, clusterBytes, byteOf]
  | cons g gs ih =>
    cases b with
    | zero => simp [displayIndex, byteOf]
    | succ b =>
      have := ih (b + 1 - g.size)
      simp only [displayIndex, Nat.add_comm 1, List.length_cons, byteOf, clusterBytes_cons,
        List.length_append]
      have : g.size = g.bytes.length := rfl
      omega

theorem display_least_boundary (gs : List Cluster) (b i : Nat) (h : b ≤ byteOf gs i) :
    byteOf gs (displayIndex gs b) ≤ byteOf gs i := by
  induction gs generalizing b i with
  | nil => simp [byteOf]
  | cons g gs ih =>
    cases b with
    | zero => simp [displayIndex, byteOf]
    | succ b =>
      cases i with
      | zero => simp [byteOf] at h
      | succ i =>
        simp only [byteOf] at h
        simp only [displayIndex, Nat.add_comm 1, byteOf]
        exact Nat.add_le_add_left (ih _ _ (by omega)) _

theorem containing_index_at_boundary (gs : List Cluster) {i : Nat} (hi : i ≤ gs.length) :
    containingIndex gs (byteOf gs i) = min i (gs.length - 1) := by
  rw [containingIndex, (index_round_trips gs hi).1]

/-- An encoded Unicode scalar prefix/suffix witnesses a byte boundary. -/
def encode (cs : List Char) : Bytes := cs.flatMap String.utf8EncodeChar

def ScalarBoundary (text : Bytes) (point : Nat) : Prop :=
  ∃ pre post : List Char, text = encode pre ++ encode post ∧ point = (encode pre).length

private theorem clusters_encode (gs : List Cluster)
    (h : ∀ g ∈ gs, ∃ cs, g.bytes = encode cs) : ∃ cs, clusterBytes gs = encode cs := by
  induction gs with
  | nil => exact ⟨[], rfl⟩
  | cons g gs ih =>
    obtain ⟨cs, hc⟩ := h g (by simp)
    obtain ⟨ds, hd⟩ := ih (fun g hg => h g (by simp [hg]))
    exact ⟨cs ++ ds, by rw [clusterBytes_cons, hc, hd]; exact List.flatMap_append.symm⟩

theorem grapheme_byte_is_scalar_boundary {text : Bytes} (s : Segmentation text)
    (h : ∀ g ∈ s.clusters, ∃ cs, g.bytes = encode cs) (i : Nat) :
    ScalarBoundary text (byteOf s.clusters i) := by
  have ⟨pre, hp⟩ := clusters_encode (s.clusters.take i) (fun g hg => h g (List.mem_of_mem_take hg))
  have ⟨post, hs⟩ := clusters_encode (s.clusters.drop i) (fun g hg => h g (List.mem_of_mem_drop hg))
  refine ⟨pre, post, ?_, by rw [byteOf_eq_prefix, hp]⟩
  rw [← s.covers, ← List.take_append_drop i s.clusters]
  rw [clusterBytes_append, hp, hs]

/-! Document coordinates and placement -/

structure Document where
  before : Bytes
  after : Bytes
  row : Nat
  col : Nat
  lineCount : Nat

def Document.content (d : Document) : Bytes := d.before ++ d.after

def Document.cursorOffset (d : Document) : Nat := d.before.length

/-- The gap and the three independent cached counters agree. The column is
physical, not `Lines.content_length`: a raw gap can be between CR and LF. -/
def Coherent (d : Document) : Prop :=
  d.row = breaks d.before ∧ d.col = width d.before ∧
  d.lineCount = breaks d.before + breaks d.after + 1

def new (text : Bytes) : Document := ⟨[], text, 0, 0, breaks text + 1⟩

theorem new_coherent (text : Bytes) : Coherent (new text) := by
  simp [new, Coherent, breaks, width]

/-- `Position.point_for` / `point_in`: clamp the row, then the absolute
point, NOT the byte column against that row. -/
def pointFor (text : Bytes) (p : Pos) : Nat :=
  min (lineStart text (min p.1 (breaks text)) + p.2) text.length

/-- `Position.from_point`: a LF belongs to the row it ends, not the next row. -/
def fromPoint (text : Bytes) (point : Nat) : Pos :=
  let pre := text.take point
  (breaks pre, width pre)

theorem point_round_trip (text : Bytes) (point : Nat) :
    pointFor text (fromPoint text point) = min point text.length := by
  have h := lineStart_at_gap (text.take point) (text.drop point)
  rw [List.take_append_drop, List.length_take] at h
  have hc := breaks_append (text.take point) (text.drop point)
  rw [List.take_append_drop] at hc
  have hr : breaks (text.take point) ≤ breaks text := by omega
  simp [pointFor, fromPoint, Nat.min_eq_left hr, h, Nat.min_assoc]

theorem coherent_cursor_bounds {d : Document} (h : Coherent d) :
    d.row < d.lineCount ∧ d.cursorOffset ≤ d.content.length ∧
    lineStart d.content d.row + d.col = d.cursorOffset ∧
    fromPoint d.content d.cursorOffset = (d.row, d.col) := by
  rcases h with ⟨hr, hc, hn⟩
  refine ⟨by omega, by simp [Document.cursorOffset, Document.content], ?_, ?_⟩
  · simpa [hr, hc, Document.content, Document.cursorOffset] using lineStart_at_gap d.before d.after
  · simp [Document.content, Document.cursorOffset, fromPoint, hr, hc]

/-- `Position.clamp_in` bounds the byte column but does not segment it. -/
def clampPosition (text : Bytes) (p : Pos) : Pos :=
  let row := min p.1 (breaks text)
  (row, min p.2 (rowContent (text.drop (lineStart text row))).length)

def caretColumn (seg : Segment) (row : Bytes) (target : Nat) : Nat :=
  let gs := (seg row).clusters
  byteOf gs (floorIndex gs target)

private theorem caretColumn_le (seg : Segment) (row : Bytes) (target : Nat) :
    caretColumn seg row target ≤ row.length := by
  have h := byteOf_le_size (seg row).clusters (floorIndex (seg row).clusters target)
  rwa [(seg row).covers] at h

/-- `Cursor.place` / `Document.move_to`, using the whole logical row in place
of the production implementation's bounded read and gap-aware binary split. -/
def place (seg : Segment) (d : Document) (p : Pos) : Document :=
  let row := min p.1 (d.lineCount - 1)
  let start := lineStart d.content row
  let col := caretColumn seg (rowContent (d.content.drop start)) p.2
  let point := start + col
  ⟨d.content.take point, d.content.drop point, row, col, d.lineCount⟩

theorem cursor_clamp (seg : Segment) (text : Bytes) (p : Pos) :
    let row := min p.1 (breaks text)
    let rowText := rowContent (text.drop (lineStart text row))
    let col := caretColumn seg rowText p.2
    col ≤ (clampPosition text p).2 ∧
    (∀ i, byteOf (seg rowText).clusters i ≤ p.2 → byteOf (seg rowText).clusters i ≤ col) ∧
    (rowText.length ≤ p.2 → col = rowText.length) := by
  dsimp only [clampPosition]
  refine ⟨Nat.le_min.mpr ⟨(floor_index_bounds _ _).2, caretColumn_le _ _ _⟩,
    fun i hi => clamp_greatest_boundary _ _ i hi, ?_⟩
  intro h
  apply Nat.le_antisymm (caretColumn_le _ _ _)
  let rowText := rowContent (text.drop (lineStart text (min p.1 (breaks text))))
  let gs := (seg rowText).clusters
  have heof : byteOf gs gs.length = rowText.length :=
    (byteOf_at_or_past_eof gs (Nat.le_refl _)).trans (congrArg List.length (seg rowText).covers)
  change rowText.length ≤ caretColumn seg rowText p.2
  rw [← heof]
  exact clamp_greatest_boundary gs p.2 gs.length (by rw [heof]; exact h)

theorem place_content (seg : Segment) (d : Document) (p : Pos) :
    (place seg d p).content = d.content := by
  simp [place, Document.content]

theorem place_coherent (seg : Segment) (d : Document) (p : Pos) (h : Coherent d) :
    Coherent (place seg d p) := by
  have hcount : d.lineCount = breaks d.content + 1 := by
    rw [Document.content, breaks_append]
    exact h.2.2
  let row := min p.1 (d.lineCount - 1)
  let start := lineStart d.content row
  let suffix := d.content.drop start
  let col := caretColumn seg (rowContent suffix) p.2
  have hrow : row ≤ breaks d.content := by
    simpa [row, hcount] using Nat.min_le_right p.1 (breaks d.content)
  have hcol := caretColumn_le seg (rowContent suffix) p.2
  have hb : breaks (suffix.take col) = 0 := row_prefix_no_breaks _ hcol
  have hw : width (suffix.take col) = col := by
    rw [width_of_no_lf _ hb, List.length_take]
    apply Nat.min_eq_left
    exact Nat.le_trans hcol (rowContent_fits suffix)
  have ⟨hr, hc⟩ := start_prefix d.content hrow
  have hjoin := breaks_append (d.content.take (start + col)) (d.content.drop (start + col))
  rw [List.take_append_drop] at hjoin
  change row = breaks (d.content.take (start + col)) ∧
    col = width (d.content.take (start + col)) ∧
    d.lineCount = breaks (d.content.take (start + col)) + breaks (d.content.drop (start + col)) + 1
  refine ⟨?_, ?_, by omega⟩
  · simp only [List.take_add, breaks_append]
    change row = breaks (d.content.take start) + breaks (suffix.take col)
    rw [hb, Nat.add_zero, hr]
  · simp only [List.take_add, width_append]
    change col = (if breaks (suffix.take col) = 0 then
      width (d.content.take start) + (suffix.take col).length else width (suffix.take col))
    change width (d.content.take start) = 0 at hc
    simp only [hb, eq_self, ite_true, hc, Nat.zero_add]
    exact hw.symm.trans (width_of_no_lf _ hb)

/-- Placement installs the proved clamp on the requested logical row. -/
theorem place_installs_clamp (seg : Segment) (d : Document) (p : Pos) (h : Coherent d) :
    let placed := place seg d p
    let row := min p.1 (breaks d.content)
    let rowText := rowContent (d.content.drop (lineStart d.content row))
    placed.row = row ∧ placed.col = caretColumn seg rowText p.2 ∧
    placed.cursorOffset = lineStart d.content row + placed.col := by
  have hrow : d.lineCount - 1 = breaks d.content := by
    rw [Document.content, breaks_append, h.2.2]
    omega
  have hp := (coherent_cursor_bounds (place_coherent seg d p h)).2.2.1
  simp only [place_content] at hp
  simp only [place, hrow] at hp ⊢
  exact ⟨trivial, trivial, hp.symm⟩

theorem caret_column_is_scalar_boundary (seg : Segment) (row : Bytes) (target : Nat)
    (h : ∀ g ∈ (seg row).clusters, ∃ cs, g.bytes = encode cs) :
    ScalarBoundary row (caretColumn seg row target) :=
  grapheme_byte_is_scalar_boundary (seg row) h _

/-! `Selection.span` is a half-open pair of points. This checks the spans
constructed from positions, not a manually constructed selection or the saved
`selection.cursor` (which characterwise selection may copy from the caller).
The bounds are byte bounds, not scalar/grapheme alignment or an assertion
that a span from one document remains valid after edits. -/

def lineStop (text : Bytes) (row : Nat) : Nat :=
  if row < breaks text then lineStart text (row + 1) else text.length

private theorem lineStop_le (text : Bytes) (row : Nat) : lineStop text row ≤ text.length := by
  unfold lineStop
  split
  · apply lineStart_le
  · exact Nat.le_refl _

private theorem point_le_lineStop (text : Bytes) {p : Nat} (hp : p ≤ text.length) :
    p ≤ lineStop text (fromPoint text p).1 := by
  unfold lineStop
  split
  next h =>
    let row := (fromPoint text p).1
    change p ≤ lineStart text (row + 1)
    by_cases hgood : p ≤ lineStart text (row + 1)
    · exact hgood
    · have htake : (text.take p).take (lineStart text (row + 1)) =
          text.take (lineStart text (row + 1)) := by
        rw [List.take_take, Nat.min_eq_left (by omega)]
      have hrow : row + 1 ≤ breaks text := by exact Nat.succ_le_of_lt h
      have ⟨hb, _⟩ := start_prefix text hrow
      have hs := breaks_append ((text.take p).take (lineStart text (row + 1)))
        ((text.take p).drop (lineStart text (row + 1)))
      rw [List.take_append_drop, htake, hb] at hs
      have hdef : row = breaks (text.take p) := rfl
      omega
  next _ => exact hp

def SpanBounds (text : Bytes) (span : Nat × Nat) : Prop :=
  span.1 ≤ span.2 ∧ span.2 ≤ text.length

private def inclusiveSpan (seg : Segment) (text : Bytes) (first last stop : Nat) : Nat × Nat :=
  let tail := (text.drop last).take (stop - last)
  (first, last + min (byteOf (seg tail).clusters 1) tail.length)

private theorem inclusiveSpan_bounds (seg : Segment) (text : Bytes) {first last stop : Nat}
    (h₁ : first ≤ last) (h₂ : last ≤ stop) (h₃ : stop ≤ text.length) :
    SpanBounds text (inclusiveSpan seg text first last stop) := by
  simp [SpanBounds, inclusiveSpan]
  omega

/-- `Selection.characterwise` and `characterwise_in`: the latter supplies EOF
rather than the end of the row as its upper bound for the suffix read. -/
def characterwise (seg : Segment) (text : Bytes) (a b : Pos) (snapshot : Bool) : Nat × Nat :=
  let x := pointFor text a
  let y := pointFor text b
  let last := max x y
  let stop := if snapshot then text.length else lineStop text (fromPoint text last).1
  inclusiveSpan seg text (min x y) last stop

theorem characterwise_bounds (seg : Segment) (text : Bytes) (a b : Pos) (snapshot : Bool) :
    SpanBounds text (characterwise seg text a b snapshot) := by
  have hx : pointFor text a ≤ text.length := Nat.min_le_right _ _
  have hy : pointFor text b ≤ text.length := Nat.min_le_right _ _
  have hl : max (pointFor text a) (pointFor text b) ≤ text.length := Nat.max_le.mpr ⟨hx, hy⟩
  apply inclusiveSpan_bounds
  · omega
  · cases snapshot
    · exact point_le_lineStop text hl
    · exact hl
  · cases snapshot
    · apply lineStop_le
    · exact Nat.le_refl _

theorem clamped_characterwise_bounds (seg : Segment) (text : Bytes) (a b : Pos) :
    SpanBounds text (characterwise seg text (clampPosition text a) (clampPosition text b) true) :=
  characterwise_bounds _ _ _ _ _

def linewise (text : Bytes) (a b : Nat) : Nat × Nat :=
  (lineStart text (min (min a b) (breaks text)), lineStop text (min (max a b) (breaks text)))

theorem linewise_bounds (text : Bytes) (a b : Nat) : SpanBounds text (linewise text a b) := by
  refine ⟨?_, lineStop_le _ _⟩
  dsimp [linewise, lineStop]
  split
  · apply lineStart_mono
    omega
  · apply lineStart_le

/-! Edit traces. We model the arithmetic actually used by `insert_text`,
`append_text`, `drop_before`, and `drop_after`. For deletion the resolved size
comes from segmenting the appropriate *half* (`Cursor.previous_character` or
`next_character`), or from `delete_row_bytes`. The only fact needed about that
selection is that a removed LF occurs exactly when the removed chunk is LF or
CRLF. A `splice_byte_range` checks the range and whole-result UTF-8, then
rebuilds and places. Failed splices leave the document unchanged in a trace. -/

def insert (d : Document) (text : Bytes) : Document :=
  ⟨d.before ++ text, d.after, d.row + breaks text,
    if breaks text = 0 then d.col + text.length else width text, d.lineCount + breaks text⟩

def appendText (d : Document) (text : Bytes) : Document :=
  if d.after.isEmpty then insert d text
  else {d with after := d.after ++ text, lineCount := d.lineCount + breaks text}

def newlineRemoved (bs : Bytes) : Nat := if bs = [lf] ∨ bs = [cr, lf] then 1 else 0

def deleteBefore (d : Document) (n : Nat) : Document :=
  let cut := d.before.length - n
  let kept := d.before.take cut
  let lost := newlineRemoved (d.before.drop cut)
  ⟨kept, d.after, d.row - lost, width kept, d.lineCount - lost⟩

def deleteAt (d : Document) (n : Nat) : Document :=
  let lost := newlineRemoved (d.after.take n)
  {d with after := d.after.drop n, lineCount := d.lineCount - lost}

def splice (seg : Segment) (d : Document) (start count : Nat) (text : Bytes) (p : Pos) :
    Document :=
  let result := d.content.take start ++ text ++ d.content.drop (start + count)
  if start + count ≤ d.content.length ∧ result.toByteArray.utf8Decode?.isSome then
    place seg (new result) p
  else d

private theorem insert_coherent (d : Document) (text : Bytes) (h : Coherent d) :
    Coherent (insert d text) := by
  rcases h with ⟨hr, hc, hn⟩
  simp [Coherent, insert, breaks_append, width_append, hr, hc, hn, Nat.add_assoc, Nat.add_comm,
    Nat.add_left_comm]

private theorem append_coherent (d : Document) (text : Bytes) (h : Coherent d) :
    Coherent (appendText d text) := by
  unfold appendText
  split
  · exact insert_coherent _ _ h
  · rcases h with ⟨hr, hc, hn⟩
    simp [Coherent, breaks_append, hr, hc, hn, Nat.add_comm, Nat.add_left_comm]

private theorem deleteBefore_coherent (d : Document) (n : Nat) (h : Coherent d)
    (hc : breaks (d.before.drop (d.before.length - n)) =
      newlineRemoved (d.before.drop (d.before.length - n))) :
    Coherent (deleteBefore d n) := by
  have hs := breaks_append (d.before.take (d.before.length - n)) (d.before.drop (d.before.length - n))
  rw [List.take_append_drop, hc] at hs
  rcases h with ⟨hr, _, hn⟩
  simp only [Coherent, deleteBefore]
  exact ⟨by omega, trivial, by omega⟩

private theorem deleteAt_coherent (d : Document) (n : Nat) (h : Coherent d)
    (hc : breaks (d.after.take n) = newlineRemoved (d.after.take n)) :
    Coherent (deleteAt d n) := by
  have hs := breaks_append (d.after.take n) (d.after.drop n)
  rw [List.take_append_drop, hc] at hs
  rcases h with ⟨hr, hc, hn⟩
  exact ⟨hr, hc, by dsimp [deleteAt]; omega⟩

inductive Edit where
  | insert (text : Bytes)
  | append (text : Bytes)
  | deleteBefore (n : Nat)
  | deleteAt (n : Nat)
  | splice (start count : Nat) (text : Bytes) (p : Pos)
  | place (p : Pos)

def step (seg : Segment) (d : Document) : Edit → Document
  | .insert text => insert d text
  | .append text => appendText d text
  | .deleteBefore n => deleteBefore d n
  | .deleteAt n => deleteAt d n
  | .splice start count text p => splice seg d start count text p
  | .place p => place seg d p

def Admitted (d : Document) : Edit → Prop
  | .deleteBefore n =>
    let cut := d.before.length - n
    breaks (d.before.drop cut) = newlineRemoved (d.before.drop cut)
  | .deleteAt n => breaks (d.after.take n) = newlineRemoved (d.after.take n)
  | _ => True

theorem step_coherent (seg : Segment) (d : Document) (e : Edit) (h : Coherent d)
    (ha : Admitted d e) : Coherent (step seg d e) := by
  cases e with
  | insert text => exact insert_coherent _ _ h
  | append text => exact append_coherent _ _ h
  | deleteBefore n => exact deleteBefore_coherent _ _ h ha
  | deleteAt n => exact deleteAt_coherent _ _ h ha
  | splice start count text p =>
    dsimp [step, splice]
    split
    · exact place_coherent _ _ _ (new_coherent _)
    · exact h
  | place p => exact place_coherent _ _ _ h

def run (seg : Segment) (d : Document) : List Edit → Document
  | [] => d
  | e :: es => run seg (step seg d e) es

def TraceAdmitted (seg : Segment) (admit : Document → Edit → Prop)
    (d : Document) : List Edit → Prop
  | [] => True
  | e :: es => admit d e ∧ TraceAdmitted seg admit (step seg d e) es

private theorem trace_preserves {invariant : Document → Prop} {admit : Document → Edit → Prop}
    {seg : Segment} (preserves : ∀ d e, invariant d → admit d e → invariant (step seg d e))
    (d : Document) (es : List Edit) (h : invariant d) (ha : TraceAdmitted seg admit d es) :
    invariant (run seg d es) := by
  induction es generalizing d with
  | nil => exact h
  | cons e es ih => exact ih _ (preserves d e h ha.1) ha.2

/-- Coherence holds after any finite trace, hence at every admitted prefix.
Together with `coherent_cursor_bounds`, this gives in-bounds cursor coordinates
after raw edits as well as explicit placement. It is not a global grapheme invariant. -/
theorem trace_coherent (seg : Segment) (d : Document) (es : List Edit)
    (h : Coherent d) (ha : TraceAdmitted seg Admitted d es) : Coherent (run seg d es) :=
  trace_preserves (step_coherent seg) d es h ha

/-! UTF-8 validity is about the whole document. For unvalidated operations,
the bytes inserted must encode scalars and the retained pieces must be cut
at scalar boundaries. A checked splice does not need aligned input cuts. Lean's
decoder models the contract of `Unicode.valid_utf8?`; equivalence of the two
runtime implementations is not proved here. -/

def Utf8 (text : Bytes) : Prop := ∃ cs, text = encode cs

private theorem utf8_append {xs ys : Bytes} (hx : Utf8 xs) (hy : Utf8 ys) : Utf8 (xs ++ ys) := by
  rcases hx with ⟨cs, rfl⟩
  rcases hy with ⟨ds, rfl⟩
  exact ⟨cs ++ ds, List.flatMap_append.symm⟩

private theorem utf8_halves {text : Bytes} {point : Nat} (h : ScalarBoundary text point) :
    Utf8 (text.take point) ∧ Utf8 (text.drop point) := by
  rcases h with ⟨pre, post, rfl, rfl⟩
  exact ⟨⟨pre, List.take_append_length⟩, ⟨post, List.drop_append_length⟩⟩

def Utf8Admitted (d : Document) : Edit → Prop
  | .insert text => Utf8 text ∧ ScalarBoundary d.content d.cursorOffset
  | .append text => Utf8 text
  | .deleteBefore n =>
    ScalarBoundary d.content (d.cursorOffset - n) ∧ ScalarBoundary d.content d.cursorOffset
  | .deleteAt n =>
    ScalarBoundary d.content d.cursorOffset ∧
    ScalarBoundary d.content (d.cursorOffset + min n d.after.length)
  | _ => True

theorem step_utf8 (seg : Segment) (d : Document) (e : Edit) (h : Utf8 d.content)
    (ha : Utf8Admitted d e) : Utf8 (step seg d e).content := by
  cases e with
  | insert text =>
    have ⟨hb, hs⟩ := utf8_halves ha.2
    rw [Document.content, Document.cursorOffset, List.take_append_length] at hb
    rw [Document.content, Document.cursorOffset, List.drop_append_length] at hs
    exact utf8_append (utf8_append hb ha.1) hs
  | append text =>
    have hcat := utf8_append h ha
    simp only [step, appendText]
    split
    next hempty =>
      rw [List.isEmpty_iff] at hempty
      simpa [Document.content, insert, hempty] using hcat
    next _ => simpa [Document.content, List.append_assoc] using hcat
  | deleteBefore n =>
    have hb := (utf8_halves ha.1).1
    have hs := (utf8_halves ha.2).2
    rw [Document.content, Document.cursorOffset, List.take_append_of_le_length (by omega)] at hb
    rw [Document.content, Document.cursorOffset, List.drop_append_length] at hs
    exact utf8_append hb hs
  | deleteAt n =>
    have hb := (utf8_halves ha.1).1
    have hs := (utf8_halves ha.2).2
    rw [Document.content, Document.cursorOffset, List.take_append_length] at hb
    rw [Document.content, Document.cursorOffset, List.drop_append] at hs
    simp only [List.drop_eq_nil_of_le (by omega : d.before.length ≤ d.before.length + min n d.after.length),
      List.nil_append, Nat.add_sub_cancel_left] at hs
    have hdrop : d.after.drop (min n d.after.length) = d.after.drop n := by
      by_cases hn : n ≤ d.after.length
      · rw [Nat.min_eq_left hn]
      · rw [Nat.min_eq_right (by omega), List.drop_eq_nil_of_le (by omega),
          List.drop_eq_nil_of_le (by omega)]
    rw [hdrop] at hs
    exact utf8_append hb hs
  | splice start count text p =>
    dsimp [step, splice]
    split
    next checked =>
      rw [place_content]
      obtain ⟨cs, hc⟩ := ByteArray.isSome_utf8Decode?_iff.mp checked.2
      exact ⟨cs, List.toByteArray_inj.mp hc⟩
    next _ => exact h
  | place p =>
    change Utf8 (place seg d p).content
    rwa [place_content]

theorem trace_utf8 (seg : Segment) (d : Document) (es : List Edit)
    (h : Utf8 d.content) (ha : TraceAdmitted seg Utf8Admitted d es) :
    Utf8 (run seg d es).content :=
  trace_preserves (step_utf8 seg) d es h ha

/-! Executable counterexamples to stronger invariants. The byte inputs are
literal encodings via `String.utf8EncodeChar`; the combining-mark partition
represents the one cluster returned by the BEAM for `e` + U+0301. -/

private def acute : Char := Char.ofNat 0x0301

private def combining : Segmentation (encode ['e', acute]) :=
  ⟨[⟨0x65, [0xCC, 0x81]⟩], by decide⟩

-- A raw insert ends between two scalars of a single newly formed grapheme.
example :
    let d := insert (new (encode [acute])) (encode ['e'])
    d.content = encode ['e', acute] ∧
    d.cursorOffset = 1 ∧
    d.cursorOffset ≠ byteOf combining.clusters (floorIndex combining.clusters d.cursorOffset) := by
  decide

-- A raw insert can also leave the gap between CR and LF; the logical row
-- content for placement ends before the CR. A terminal lone CR is content.
example :
    let d := insert (new [lf]) [cr]
    d.col = 1 ∧ (rowContent d.content).length = 0 ∧ rowContent [cr] = [cr] := by
  decide

-- Display columns round up inside a cluster; a caret clamp rounds down.
-- The cluster table still names the last actual cluster at EOF.
example : displayIndex combining.clusters 1 = 1 ∧ floorIndex combining.clusters 1 = 0 ∧
    floorIndex combining.clusters 3 = 1 ∧ containingIndex combining.clusters 3 = 0 := by
  decide

-- A byte-only position can point inside a scalar, even when the content is
-- valid UTF-8. `point_for` and `clamp_in` are not caret-placement functions.
example :
    let text := encode ['é']
    pointFor text (0, 1) = 1 ∧ clampPosition text (0, 1) = (0, 1) ∧
    (text.take 1).toByteArray.utf8Decode? = none := by
  decide

end Minga.CursorBounds
