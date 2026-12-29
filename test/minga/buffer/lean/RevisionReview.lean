import Std

/-
Two projections of a live file buffer (ADR-0012, decisions 4-7; specs/live-edits).
FileMutation.revision/3 hashes the full source identity, generation and bytes. We compare its inputs, assuming equal digests imply equal inputs. A token is not an ordered number.
The mailbox serializes admission, save and FIFO retry. We model successful storage operations at the disk check, not the documented outside-write race between that check and rename. Cancellation, target approval and I/O failures can additionally refuse a write.
The history projection forgets the balanced tree's shape, not run order. The two projections share no assumption that an undoable version is a monotone clock.
-/
namespace Minga.LiveEdits

abbrev Bytes := List UInt8

structure Revision where
  owner : String
  generation : Option Nat
  bytes : Bytes
  deriving DecidableEq

inductive Operation where
  | replace (bytes : Bytes)
  | edit (old new : Bytes)

structure Request where
  read : Revision
  op : Operation

structure File where
  owner : String
  projectView : Bool
  version : Nat
  savedVersion : Nat
  nextVersion : Nat
  sequence : Nat
  text : Bytes
  saved : Bytes
  disk : Bytes
  observed : Option Revision
  waits : List Request

-- Buffer.Process.mutation_generation/2 uses nil for a project view, not the text version.
def fullRead (f : File) : Revision :=
  ⟨f.owner, if f.projectView then none else some f.version, f.text⟩

def save (f : File) : File :=
  { f with savedVersion := f.version, saved := f.text, disk := f.text }

-- One ChangeLog.append per delta. Restore may reuse an older version; the next allocation never does.
def change (f : File) (text : Bytes) (version : Nat) : File :=
  { f with text, version, nextVersion := max f.nextVersion (version + 1), sequence := f.sequence + 1 }

def install (f : File) (text : Bytes) : File := save (change f text f.nextVersion)

-- FileMutation.unique_match/2 includes overlapping occurrences. A successful edit witnesses the exact current prefix and suffix, not offsets cached at admission.
def Unique (now left old right : Bytes) : Prop :=
  now = left ++ old ++ right ∧ old ≠ [] ∧
    ∀ a b, now = a ++ old ++ b → a = left

-- One prepare_edits step. A batch repeats these steps on the prepared text and additionally rejects overlaps. Omitting that refusal over-approximates the allowed writes.
inductive Prepared (now : Bytes) : Operation → Bytes → Prop where
  | whole (new : Bytes) : Prepared now (.replace new) new
  | append (new : Bytes) (ne : new ≠ []) : Prepared now (.edit [] new)
      (now ++ (if now = [] ∨ now.getLast? = some 10 ∨ new.head? = some 10 then [] else [10]) ++ new)
  | splice (left old new right : Bytes) (matched : Unique now left old right) :
      Prepared now (.edit old new) (left ++ new ++ right)

-- FileMutation.prepare checks the full token *before* parking, even on a dirty buffer. The head can run in this same turn when it is clean.
noncomputable def admit (f : File) (op : Operation) : File := by
  classical
  exact if f.observed = some (fullRead f) ∧ ∃ new, Prepared f.text op new then
    { f with waits := f.waits ++ [⟨fullRead f, op⟩] }
  else f

theorem stale_cannot_park (f : File) (op : Operation) (h : f.observed ≠ some (fullRead f)) :
    admit f op = f := by simp [admit, h]

theorem admitted_from_full_read (f : File) (op : Operation) (h : admit f op ≠ f) :
    f.observed = some (fullRead f) ∧ (admit f op).waits = f.waits ++ [⟨fullRead f, op⟩] := by
  unfold admit at *
  split <;> simp_all

-- Buffer.Process.changed_on_disk reloads first. FileMutation.rebase requires identical bytes for replace, but an edit searches the current bytes again.
def reloaded (f : File) : File := if f.saved = f.disk then f else install f f.disk

def permits (r : Request) (now : Bytes) : Prop :=
  match r.op with
  | .replace _ => r.read.bytes = now
  | .edit _ _ => True

-- This relation describes a committed write, not a refusal. The checked preparation is based on the post-reload text. A refusal may still retain the reload.
inductive Commit : File → Request → File → Prop where
  | head (f : File) (r : Request) (rest : List Request) (new : Bytes)
      (fifo : f.waits = r :: rest) (clean : f.version = f.savedVersion)
      (same : permits r (reloaded f).text) (prepared : Prepared (reloaded f).text r.op new) :
      Commit f r { install (reloaded f) new with waits := rest }

theorem dirty_cannot_commit {f : File} (dirty : f.version ≠ f.savedVersion) :
    ∀ r out, ¬ Commit f r out := by
  intro r out h
  cases h with | head _ _ _ clean => exact dirty clean

-- In a clean buffer the saved baseline is the document. Establish this relationship over the transitions below rather than assuming it for a trace.
def Coherent (f : File) := f.version = f.savedVersion → f.text = f.saved

theorem checked_current {f : File} (inv : Coherent f) (clean : f.version = f.savedVersion) :
    (reloaded f).text = f.disk := by
  unfold reloaded
  split
  · exact (inv clean).trans (by assumption)
  · rfl

theorem no_stale_overwrite {f out : File} {r : Request} {new : Bytes} (inv : Coherent f)
    (h : Commit f r out) (whole : r.op = .replace new) :
    r.read.bytes = f.disk ∧ out.disk = new ∧ (f.saved = f.disk → r.read.bytes = f.text) := by
  cases h with
  | head rest result _ clean same prepared =>
    rw [whole] at prepared
    cases prepared
    have eq := checked_current inv clean
    simp only [permits, whole, eq] at same
    exact ⟨same, rfl, fun disk => same.trans (disk.symm.trans (inv clean).symm)⟩

theorem edit_preserves_surroundings {f out : File} {r : Request} {old new : Bytes}
    (inv : Coherent f) (h : Commit f r out) (edit : r.op = .edit old new) (ne : old ≠ []) :
    ∃ left right, Unique f.disk left old right ∧ out.disk = left ++ new ++ right := by
  cases h with
  | head rest result _ clean _ prepared =>
    rw [edit, checked_current inv clean] at prepared
    cases prepared with
    | append => contradiction
    | splice =>
      refine ⟨_, _, ?_, rfl⟩
      assumption

-- SaveState.restore_version/2 takes a previously recorded version and its document together. Only a restore of the saved version must recover the saved bytes.
inductive Step : File → File → Prop where
  | read (f) : Step f { f with observed := some (fullRead f) }
  | propose (f op) : Step f (admit f op)
  | user (f : File) (text) : Step f (change f text f.nextVersion)
  | undo (f : File) (text version) (restore : version = f.savedVersion → text = f.saved) :
      Step f (change f text version)
  | saveFile (f) : Step f (save f)
  | external (f : File) (bytes) : Step f { f with disk := bytes }
  | reload (f : File) (clean : f.version = f.savedVersion) : Step f (reloaded f)
  | refuse (f : File) (r rest) (fifo : f.waits = r :: rest) : Step f { f with waits := rest }
  | write {f r out} (h : Commit f r out) : Step f out

def Valid (f : File) := Coherent f ∧ f.version < f.nextVersion ∧ f.savedVersion < f.nextVersion

theorem step_safe {f g} (h : Step f g) (v : Valid f) :
    Valid g ∧ f.sequence ≤ g.sequence ∧ f.nextVersion ≤ g.nextVersion := by
  rcases v with ⟨coh, hv, hs⟩
  cases h
  case' write h => cases h
  case' propose => unfold admit; split
  case' reload => unfold reloaded; split
  case' write => unfold reloaded; split
  all_goals simp_all [Valid, Coherent, install, save, change] <;> omega

inductive Trace : File → File → Prop where
  | refl (f : File) : Trace f f
  | tail {f g k} : Trace f g → Step g k → Trace f k

theorem trace_safe {f g} (trace : Trace f g) (v : Valid f) :
    Valid g ∧ f.sequence ≤ g.sequence ∧ f.nextVersion ≤ g.nextVersion := by
  induction trace with
  | refl => exact ⟨v, Nat.le_refl _, Nat.le_refl _⟩
  | tail _ step ih =>
    obtain ⟨valid, seq, next⟩ := step_safe step ih.1
    exact ⟨valid, Nat.le_trans ih.2.1 seq, Nat.le_trans ih.2.2 next⟩

-- A queued request cannot manufacture a token. Trace its read back across edits, disk changes, reloads and every earlier FIFO drain to the exact buffer snapshot at admission.
theorem waiting_origin {f g : File} {r : Request} (trace : Trace f g)
    (empty : f.waits = []) (queued : r ∈ g.waits) :
    ∃ prior, Trace f prior ∧ prior.observed = some r.read ∧ r.read = fullRead prior := by
  induction trace with
  | refl => simp [empty] at queued
  | @tail prior out before step ih =>
    cases step
    case propose op =>
      unfold admit at queued
      split at queued
      · rename_i checked
        rcases List.mem_append.mp queued with old | fresh
        · exact ih old
        · obtain rfl := List.mem_singleton.mp fresh
          exact ⟨prior, before, checked.1, rfl⟩
      · exact ih queued
    case reload =>
      unfold reloaded at queued
      split at queued <;> exact ih queued
    case refuse fifo =>
      apply ih
      rw [fifo]
      exact List.mem_cons_of_mem _ queued
    case write h =>
      cases h with
      | head rest _ fifo =>
        apply ih
        rw [fifo]
        exact List.mem_cons_of_mem _ queued
    all_goals exact ih queued

theorem authorized_write {start f out : File} {r : Request} (trace : Trace start f)
    (empty : start.waits = []) (valid : Valid start) (write : Commit f r out) :
    f.text = f.saved ∧
    ∃ prior, Trace start prior ∧ prior.observed = some r.read ∧ r.read = fullRead prior := by
  cases write with
  | head rest _ fifo clean =>
    refine ⟨(trace_safe trace valid).1.1 clean, waiting_origin trace empty ?_⟩
    simp [fifo]

-- UndoHistory.review_revision is next_tick, not SaveState.version. Treat a whole review unit as one ID, i.e. the equivalence class of groups flipped together. Kept groups remain applied permanently; rejected groups are unapplied. A blocked or expired offer has no effect.
structure History where
  nextTick : Nat
  pending : Nat → Bool
  applied : Nat → Bool

structure Decision where
  tick : Nat
  units : List Nat
  keep : Bool
  allowed : Bool

def review (h : History) (d : Decision) : History :=
  if d.tick = h.nextTick ∧ d.units ≠ [] ∧ d.units.all h.pending ∧ (d.keep || d.allowed) then
    { nextTick := h.nextTick + 1
      pending := fun g => h.pending g && !d.units.contains g
      applied := fun g => h.applied g && (d.keep || !d.units.contains g) }
  else h

theorem stale_review_inert (h : History) (d : Decision) (old : d.tick ≠ h.nextTick) :
    review h d = h := by simp [review, old]

theorem changed_invalidates_offer (h : History) (d : Decision) (changed : review h d ≠ h) :
    (review h d).nextTick = h.nextTick + 1 ∧
    (∀ g ∈ d.units, (review h d).pending g = false ∧ (d.keep = false → (review h d).applied g = false)) := by
  unfold review at *
  split <;> simp_all

-- Provenance.live?/2 and append_review_sites/4. A tombstone has no live width; its direct deletion marks are zero-width sites, even at EOF. Several gaps may coincide, including inside a joined text region.
structure Run where
  text : Bytes
  writer : Option Nat
  deletions : List Nat
  directGaps : List Nat

def visible (h : History) (r : Run) : Bytes :=
  if (r.writer.all h.applied) && !(r.deletions.any h.applied) then r.text else []

def document (h : History) (rs : List Run) := rs.flatMap (visible h)

theorem keep_preserves_bytes (h : History) (d : Decision) (keep : d.keep = true) (rs : List Run) :
    document (review h d) rs = document h rs := by
  unfold review
  split
  · unfold document
    congr 1
    funext r
    simp [visible, keep]
  · rfl

structure Region where
  unit : Nat
  start : Nat
  stop : Nat

-- UndoHistory.join_review_region, traversed from the right. Only adjacent text of one unit joins; gaps are projected separately.
def join (x : Region) : List Region → List Region
  | [] => [x]
  | y :: ys => if x.unit = y.unit ∧ x.stop = y.start then { x with stop := y.stop } :: ys else x :: y :: ys

def regions (h : History) (p : Nat) : List Run → List Region
  | [] => []
  | r :: rs =>
    let q := p + (visible h r).length
    let tail := regions h q rs
    match r.writer with
    | some g => if h.pending g && decide (p < q) then join ⟨g, p, q⟩ tail else tail
    | none => tail

def gaps (h : History) (p : Nat) : List Run → List Region
  | [] => []
  | r :: rs =>
    let n := (visible h r).length
    let here := if n = 0 then (r.directGaps.filter h.pending).map (fun g => Region.mk g p p) else []
    here ++ gaps h (p + n) rs

-- Each interval begins at or beyond the previous exclusive end, including after coalescing.
def Ordered (lo hi : Nat) : List Region → Prop
  | [] => True
  | x :: xs => lo ≤ x.start ∧ x.start < x.stop ∧ x.stop ≤ hi ∧ Ordered x.stop hi xs

theorem ordered_join {lo hi : Nat} {x : Region} {xs : List Region}
    (a : lo ≤ x.start) (b : x.start < x.stop) (c : x.stop ≤ hi) (t : Ordered x.stop hi xs) :
    Ordered lo hi (join x xs) := by
  cases xs with
  | nil => simp [join, Ordered, a, b, c]
  | cons y ys =>
    rw [join]
    split
    · exact ⟨a, Nat.lt_trans b (Nat.lt_of_le_of_lt t.1 t.2.1), t.2.2⟩
    · exact ⟨a, b, c, t⟩

theorem regions_ordered (h : History) (rs : List Run) (p : Nat) :
    Ordered p (p + (document h rs).length) (regions h p rs) := by
  induction rs generalizing p with
  | nil => trivial
  | cons r rs ih =>
    let q := p + (visible h r).length
    have tail := ih q
    have skipRun : Ordered p (q + (document h rs).length) (regions h q rs) := by
      cases e : regions h q rs with
      | nil => trivial
      | cons y ys =>
        rw [e] at tail
        exact ⟨Nat.le_trans (Nat.le_add_right _ _) tail.1, tail.2⟩
    simp only [document, List.flatMap_cons, List.length_append, ← Nat.add_assoc, regions]
    cases r.writer with
    | none => exact skipRun
    | some g =>
      change Ordered p (q + (document h rs).length)
        (if h.pending g && decide (p < q) then join ⟨g, p, q⟩ (regions h q rs) else regions h q rs)
      split
      · rename_i live
        have lt : p < q := of_decide_eq_true (Bool.and_eq_true_iff.mp live).2
        exact ordered_join (x := ⟨g, p, q⟩) (Nat.le_refl p) lt (Nat.le_add_right q _) tail
      · exact skipRun

theorem gaps_bounded (h : History) (rs : List Run) (p : Nat) :
    ∀ x ∈ gaps h p rs, x.start = x.stop ∧ x.stop ≤ p + (document h rs).length := by
  induction rs generalizing p with
  | nil => simp [gaps]
  | cons r rs ih =>
    intro x hx
    simp only [gaps, List.mem_append] at hx
    simp only [document, List.flatMap_cons, List.length_append, ← Nat.add_assoc]
    rcases hx with here | later
    · split at here <;> simp_all
      obtain ⟨g, _, _, rfl⟩ := here
      simp
    · exact ih _ x later

-- Position.from_point counts preceding LF bytes. Position.display_column consumes String.next_grapheme_size widths up to the target byte column. Segmentation is supplied by the Unicode library, not inferred from provenance run boundaries: a combining mark can have a different owner from its base.
def display : List Nat → Nat → Nat
  | [], _ => 0
  | _ :: _, 0 => 0
  | w :: ws, n + 1 => 1 + display ws (n + 1 - w)

theorem display_bounded (ws : List Nat) (n : Nat) : display ws n ≤ ws.length := by
  induction ws generalizing n with
  | nil => simp [display]
  | cons w ws ih =>
    cases n with
    | zero => simp [display]
    | succ n =>
      have := ih (n + 1 - w)
      rw [display, List.length_cons]
      omega

def coordinateSafe (text : Bytes) (p : Nat) : Prop :=
  let before := text.take p
  let column := (before.reverse.takeWhile (· != 10)).length
  before.count 10 < text.count 10 + 1 ∧ column ≤ p ∧ p ≤ text.length ∧
    ∀ widths : List Nat, display widths column ≤ widths.length

theorem point_safe {text : Bytes} {p : Nat} (bound : p ≤ text.length) : coordinateSafe text p := by
  have lines : (text.take p).count 10 + (text.drop p).count 10 = text.count 10 := by
    rw [← List.count_append, List.take_append_drop]
  have col := (List.takeWhile_prefix (l := (text.take p).reverse) (fun b : UInt8 => b != 10)).length_le
  simp only [List.length_reverse, List.length_take] at col
  exact ⟨by omega, by omega, bound, fun ws => display_bounded ws _⟩

theorem ordered_points {text : Bytes} {xs : List Region} {lo : Nat}
    (ok : Ordered lo text.length xs) :
    ∀ x ∈ xs, coordinateSafe text x.start ∧ coordinateSafe text x.stop := by
  induction xs generalizing lo with
  | nil => simp
  | cons y ys ih =>
    intro x hx
    rcases List.mem_cons.mp hx with rfl | next
    · exact ⟨point_safe (Nat.le_trans (Nat.le_of_lt ok.2.1) ok.2.2.1), point_safe ok.2.2.1⟩
    · exact ih ok.2.2.2 x next

-- The input list is unrestricted: every permutation, repeated decision, stale offer and blocked reject is included. The regions are recomputed from live runs, never by reusing an old offset.
theorem review_trace (h : History) (rs : List Run) (ds : List Decision) :
    let after := ds.foldl review h
    h.nextTick ≤ after.nextTick ∧
    Ordered 0 (document after rs).length (regions after 0 rs) ∧
    ∀ x ∈ gaps after 0 rs, x.start = x.stop ∧ x.stop ≤ (document after rs).length := by
  refine ⟨?_, by simpa using regions_ordered (ds.foldl review h) rs 0,
    by simpa using gaps_bounded (ds.foldl review h) rs 0⟩
  induction ds generalizing h with
  | nil => exact Nat.le_refl _
  | cons d ds ih =>
    apply Nat.le_trans _ (ih (review h d))
    unfold review
    split <;> simp

end Minga.LiveEdits
