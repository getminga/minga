module
public import Aeneas
public import Mathlib.Tactic.IntervalCases
public meta import Lean
public meta import Aeneas
public section
open Lean Meta Elab Command Term

namespace MingaProofs

/-- What a decoder promises about its cursor: when it returns `Ok`, the cursor is where it started or further on. -/
@[expose] def OkForward {T E : Type _} (r : Aeneas.Std.core.result.Result T E) (before after : Nat) : Prop :=
  match r with
  | .Ok _ => before ≤ after
  | .Err _ => True

@[simp, scalar_tac_simps] theorem OkForward_ok {T E : Type _} (v : T) (before after : Nat) :
    OkForward (.Ok v : Aeneas.Std.core.result.Result T E) before after ↔ before ≤ after := Iff.rfl

@[simp, scalar_tac_simps] theorem OkForward_err {T E : Type _} (e : E) (before after : Nat) :
    OkForward (.Err e : Aeneas.Std.core.result.Result T E) before after ↔ True := Iff.rfl

/-- A cursor that did not move back from `before` did not move back from anywhere earlier. -/
theorem OkForward.mono {T E : Type _} {r : Aeneas.Std.core.result.Result T E} {before before' after : Nat}
    (h' : before' ≤ before) (h : OkForward r before after) : OkForward r before' after := by
  cases r with
  | Ok _ => exact Nat.le_trans h' h
  | Err _ => trivial

/-- The crate's cursor type. -/
meta def cursorType : Name := `minga_wire.codec.Cursor

/-- `c.pos.val` for a cursor `c`. -/
meta def posOf (c : Expr) : MetaM Expr := do
  mkAppM ``Aeneas.Std.UScalar.val #[mkApp (mkConst (cursorType ++ `pos)) c]

/-- `c.bytes` for a cursor `c`. -/
meta def bytesOf (c : Expr) : Expr := mkApp (mkConst (cursorType ++ `bytes)) c

/-- The conjunction of `parts`, `True` when there is none. -/
meta def mkConj (parts : Array Expr) : Expr :=
  match parts.toList.reverse with
  | [] => mkConst ``True
  | last :: rest => rest.foldl (fun acc part => mkAnd part acc) last

/-- What every function that takes a cursor `c` and returns a cursor `after` promises on every path: the cursor is over the same bytes, and it is not past their end unless it started there. -/
meta def withinParts (c after : Expr) : MetaM (Array Expr) := do
  let len ← mkAppM ``Aeneas.Std.Slice.length #[bytesOf c]
  return #[← mkEq (bytesOf after) (bytesOf c),
    ← mkAppM ``LE.le #[← posOf after, ← mkAppM ``Max.max #[← posOf c, len]]]

/-- The component types of a right-nested tuple type `A × B × C`. -/
meta partial def prodTypes (ty : Expr) : List Expr :=
  if ty.isAppOfArity ``Prod 2 then ty.appFn!.appArg! :: prodTypes ty.appArg! else [ty]

/-- Whether `ty` is one of Rust's unsigned integer types. -/
meta def isScalar (ty : Expr) : MetaM Bool := do
  return (← whnfR ty).isAppOfArity ``Aeneas.Std.UScalar 1

/-- The largest value of the unsigned integer type `ty`, as the constant `scalar_tac` knows the bound by. -/
meta def scalarMax (ty : Expr) : MetaM Expr := do
  let ty ← whnfR ty
  let kind ← whnfR ty.appArg!
  if kind.isConstOf ``Aeneas.Std.UScalarTy.U8 then return mkConst ``Aeneas.Std.U8.max
  if kind.isConstOf ``Aeneas.Std.UScalarTy.U16 then return mkConst ``Aeneas.Std.U16.max
  if kind.isConstOf ``Aeneas.Std.UScalarTy.U32 then return mkConst ``Aeneas.Std.U32.max
  if kind.isConstOf ``Aeneas.Std.UScalarTy.U64 then return mkConst ``Aeneas.Std.U64.max
  if kind.isConstOf ``Aeneas.Std.UScalarTy.Usize then return mkConst ``Aeneas.Std.Usize.max
  throwError "no largest value known for {ty}"

/-- Whether `ty` is a `Vec`. -/
meta def isVec (ty : Expr) : MetaM Bool := do
  return (← instantiateMVars ty).isAppOfArity ``Aeneas.Std.alloc.vec.Vec 1

/-- The vectors a function hands back beside its result and its cursor: the types of the `Vec` components of `resTy = Result _ _ × Cursor × …` after the cursor. Each is a `&mut Vec` the Rust function pushes onto for its caller. -/
meta def accumulatorTypes (resTy : Expr) : MetaM (Array Expr) := do
  match prodTypes resTy with
  | a :: b :: rest =>
    unless a.isAppOfArity ``Aeneas.Std.core.result.Result 2 && b.isConstOf cursorType do return #[]
    rest.toArray.filterM isVec
  | _ => return #[]

/-- Whether the vector `v` is one of the accumulators with types `accs`. -/
meta def isAccumulator (accs : Array Expr) (v : Expr) : MetaM Bool := do
  let ty ← inferType v
  accs.anyM (isDefEq · ty)

/-- `v.length ≤ c.pos`: an accumulator is never longer than the cursor is far into its bytes, because every element pushed onto it took at least a byte to read. That keeps `push` inside the vector's capacity. -/
meta def accBound (v c : Expr) : MetaM Expr := do
  mkAppM ``LE.le #[← mkAppM ``Aeneas.Std.alloc.vec.Vec.length #[v], ← posOf c]

/-- The components of a right-nested tuple `(a, b, c)`. -/
meta partial def tupleComponents (e : Expr) : List Expr :=
  if e.isAppOfArity ``Prod.mk 4 then e.appFn!.appArg! :: tupleComponents e.appArg! else [e]

/-- Component `k` of the `n`-tuple `p`. -/
meta def tupleProj (p : Expr) (k n : Nat) : MetaM Expr := do
  let mut e := p
  for _ in [0:k] do e ← mkAppM ``Prod.snd #[e]
  if k + 1 < n then mkAppM ``Prod.fst #[e] else pure e

/-- The state of a translated loop `f_loop`: the positions, among the function's parameters, of the values the loop carries from one iteration to the next. `none` when `f` is not a loop. -/
meta def loopState (fn : Name) : MetaM (Option (Array Nat)) := do
  let some value := (← getConstInfo fn).value? | return none
  lambdaTelescope value fun xs body => do
    unless body.isAppOfArity ``Aeneas.Std.loop 4 do return none
    let mut out := #[]
    for c in tupleComponents body.appArg! do
      let some i := xs.idxOf? c | return none
      out := out.push i
    return some out

/-- What a loop's proof is built from: its cursor, the vectors it grows, and the counter it steps. Each is a position in the loop's state. -/
structure LoopShape where
  cursor : Option Nat
  vecs : Array Nat
  index : Option Nat

/-- Reads the shape off the types of the state `xs`: the first cursor, every vector, and the last unsigned integer. -/
meta def loopShape (xs : Array Expr) : MetaM LoopShape := do
  let mut shape : LoopShape := { cursor := none, vecs := #[], index := none }
  for h : i in [0:xs.size] do
    let ty ← inferType xs[i]
    if ty.isConstOf cursorType then
      if shape.cursor.isNone then shape := { shape with cursor := some i }
    else if ← isVec ty then shape := { shape with vecs := shape.vecs.push i }
    else if ← isScalar ty then shape := { shape with index := some i }
  return shape

/-- `v.length ≤ i.val`: a vector that gains at most one element per step of the counter `i` is never longer than `i`, which is what keeps `push` inside the vector's capacity. -/
meta def vecBound (v i : Expr) : MetaM Expr := do
  mkAppM ``LE.le #[← mkAppM ``Aeneas.Std.alloc.vec.Vec.length #[v], ← mkAppM ``Aeneas.Std.UScalar.val #[i]]

/-- `i.val ≤ count.val → v.length + (count.val - i.val) ≤ Usize.max`: an append-into loop that checked `count ≤ Usize.max - v.length` upfront stays inside the vector's capacity. -/
meta def capBound (v count i : Expr) : MetaM Expr := do
  let iv ← mkAppM ``Aeneas.Std.UScalar.val #[i]
  let cv ← mkAppM ``Aeneas.Std.UScalar.val #[count]
  let vl ← mkAppM ``Aeneas.Std.alloc.vec.Vec.length #[v]
  let rem ← mkAppM ``HSub.hSub #[cv, iv]
  let sum ← mkAppM ``HAdd.hAdd #[vl, rem]
  mkArrow (← mkAppM ``LE.le #[iv, cv]) (← mkAppM ``LE.le #[sum, mkConst ``Aeneas.Std.Usize.max])

/-- Whether `fn` is an append-into array reader or its loop, whose `Vec` starts non-empty and is guarded by `Usize.max - items.len()`. -/
meta def isIntoArrayFn (fn : Name) : Bool :=
  (`minga_wire.generated.decode).isPrefixOf fn &&
    (fn.getString!.endsWith "_into" || fn.getString!.endsWith "_into_loop")

/-- How many bytes each byte reader in `codec.rs` takes at the least when it returns `Ok`. -/
meta def readerWidths : List (Name × Nat) :=
  [(`minga_wire.codec.Cursor.read_u8, 1), (`minga_wire.codec.Cursor.read_u16, 2), (`minga_wire.codec.Cursor.read_u24, 3),
   (`minga_wire.codec.Cursor.read_u32, 4), (`minga_wire.codec.Cursor.read_u64, 8),
   (`minga_wire.codec.Cursor.read_string8, 1), (`minga_wire.codec.Cursor.read_string16, 2),
   (`minga_wire.codec.Cursor.read_string32, 4)]

/-- A guess at the fewest bytes the decoder `fn` takes when it returns `Ok`: the widths of the readers on its shortest path to an `Ok`. It is only a guess at what to state. The theorem that states it is proved like any other, so a wrong guess fails the build and cannot make a false claim. `none` when no path returns `Ok`. -/
meta partial def minAdvance (fn : Name) : MetaM (Option Nat) := do
  if let some n := readerWidths.lookup fn then return some n
  unless (`minga_wire.generated.decode).isPrefixOf fn || (`minga_wire.hand).isPrefixOf fn do return some 0
  let some value := (← getConstInfo fn).value? | return some 0
  lambdaTelescope value fun _ body => go body
where
  /-- The fewest bytes on a path through `e` that ends in `Ok`. -/
  go (e : Expr) : MetaM (Option Nat) := do
    let e := e.consumeMData
    if e.isAppOfArity ``Aeneas.Std.uncurry 5 then return ← cont e.appFn!.appArg!
    if e.isAppOfArity ``Bind.bind 6 || e.isAppOfArity ``Aeneas.Std.bind 4 then
      let first ← call e.appFn!.appArg!
      return ← afterCall first e.appArg!
    if e.isAppOfArity ``ite 5 || e.isAppOfArity ``dite 5 then
      return least (← cont e.appFn!.appArg!) (← cont e.appArg!)
    if e.isAppOfArity ``Aeneas.Std.Result.ok 2 then
      let v := e.appArg!
      let r := if v.isAppOfArity ``Prod.mk 4 then v.appFn!.appArg! else v
      return if r.isAppOf ``Aeneas.Std.core.result.Result.Err then none else some 0
    if let some app ← matchMatcherApp? e then
      let mut best := none
      for alt in app.alts do best := least best (← cont alt)
      return best
    if e.isLet then return ← go (e.letBody!.instantiate1 e.letValue!)
    call e
  /-- The fewest bytes a call that takes `first` bytes and its continuation `k` take together. When `k` starts by matching on the call's result, only the `Ok` case has taken the call's bytes: an `Err` case that goes on to return `Ok`, as an optional trailing field does, has taken none. -/
  afterCall (first : Option Nat) (k : Expr) : MetaM (Option Nat) := do
    let k := k.consumeMData
    if k.isAppOfArity ``Aeneas.Std.uncurry 4 then return ← afterCall first k.appArg!
    lambdaTelescope k fun xs body => do
      if let some app ← matchMatcherApp? body.consumeMData then
        if app.alts.size == 2 && app.discrs.size == 1 && xs.contains app.discrs[0]! &&
            (← inferType app.discrs[0]!).isAppOf ``Aeneas.Std.core.result.Result then
          let onOk ← cont app.alts[0]!
          let onErr ← cont app.alts[1]!
          return least (do some ((← first) + (← onOk))) onErr
      let rest ← go body
      return do some ((← first) + (← rest))
  /-- The fewest bytes a continuation takes, whatever its arguments. -/
  cont (k : Expr) : MetaM (Option Nat) := do
    let k := k.consumeMData
    if k.isAppOfArity ``Aeneas.Std.uncurry 4 then return ← cont k.appArg!
    lambdaTelescope k fun _ body => go body
  /-- The fewest bytes a call takes. -/
  call (m : Expr) : MetaM (Option Nat) := do
    match m.getAppFn.consumeMData with
    | .const f _ => if f.getString!.endsWith "_loop" then pure (some 0) else minAdvance f
    | _ => pure (some 0)
  least : Option Nat → Option Nat → Option Nat
    | some a, some b => some (min a b)
    | some a, none => some a
    | none, b => b

/-- The postcondition every translated function is proved against. A function that takes one cursor and returns `(Result _ _, Cursor)` or `(Result _ _, Cursor, …)` promises, on every path, that the cursor is over the same bytes and is not past their end unless it started there (`withinParts`); and, when it returns `Ok`, that the cursor is at least `least` bytes on (`OkForward`) and that each vector it hands back is no longer than the cursor is far in. Without `forward` it does not promise how far on the cursor is: a section decoder that skips an unknown section by putting the cursor at the end of its bytes moves it back when it was given a cursor past that end. Any other function promises only that it returns. -/
meta def forwardPost (cursor? : Option Expr) (resTy : Expr) (least : Nat := 0) (forward : Bool := true)
    (accPost : Bool := true) : MetaM Expr := do
  let trivial := mkLambda `r .default resTy (mkConst ``True)
  let some cursor := cursor? | return trivial
  unless resTy.isAppOfArity ``Prod 2 do return trivial
  let a := resTy.appFn!.appArg!
  let b := resTy.appArg!
  unless a.isAppOfArity ``Aeneas.Std.core.result.Result 2 do return trivial
  let start ← if least == 0 then posOf cursor else mkAppM ``HAdd.hAdd #[← posOf cursor, mkNatLit least]
  if b.isConstOf cursorType then
    withLocalDeclD `r a fun r => withLocalDeclD `after b fun c' => do
      let mut parts ← withinParts cursor c'
      if forward then parts := parts.push (← mkAppM ``OkForward #[r, start, ← posOf c'])
      let p := mkConj parts
      mkAppM ``Aeneas.Std.WP.uncurry' #[← mkLambdaFVars #[r, c'] p]
  else if b.isAppOfArity ``Prod 2 && b.appFn!.appArg!.isConstOf cursorType then
    withLocalDeclD `r a fun r => withLocalDeclD `after b.appFn!.appArg! fun c' =>
        withLocalDeclD `rest b.appArg! fun x => do
      let restTys := (prodTypes b.appArg!).toArray
      let mut parts ← withinParts cursor c'
      if forward then parts := parts.push (← mkAppM ``OkForward #[r, start, ← posOf c'])
      if accPost then
        for h : k in [0:restTys.size] do
          if ← isVec restTys[k] then
            let v ← tupleProj x k restTys.size
            parts := parts.push (← mkAppM ``OkForward
              #[r, ← mkAppM ``Aeneas.Std.alloc.vec.Vec.length #[v], ← posOf c'])
      let inner ← mkAppM ``Aeneas.Std.WP.uncurry' #[← mkLambdaFVars #[c', x] (mkConj parts)]
      mkAppM ``Aeneas.Std.WP.uncurry' #[← mkLambdaFVars #[r] inner]
  else return trivial

/-- The statement proved of a translated function `f`: for every argument, `f` returns a value, and if it takes a cursor it keeps the promises of `forwardPost`. A decoder also promises the fewest bytes it takes (`minAdvance`), which is what an array reader divides the bytes left by; `least` overrides that guess. In the Aeneas model an index past the end, an arithmetic overflow and a panic all make a function `fail`, so returning a value says none of them happens.

A function is stated for the vectors it can be given. A vector it hands back to its caller (`accumulatorTypes`) is no longer than the cursor is far in. A vector a loop grows for itself is no longer than the loop's counter; its caller starts it empty with a counter of zero. -/
meta def totalStatement (declName : Name) (least? : Option Nat := none) (forward : Bool := true) : MetaM Expr := do
  let info ← getConstInfo declName
  let state? ← loopState declName
  forallTelescope info.type fun xs body => do
    let body ← whnfR body
    unless body.isAppOfArity ``Aeneas.Std.Result 1 do
      throwError "{declName} does not return a `Result`"
    let call := mkAppN (mkConst declName (info.levelParams.map mkLevelParam)) xs
    let cursors ← xs.filterM fun x => return (← inferType x).isConstOf cursorType
    let cursor? := if cursors.size == 1 then some cursors[0]! else none
    let least ← match least? with
      | some n => pure n
      | none => pure ((← minAdvance declName).getD 0)
    let isInto := isIntoArrayFn declName
    let post ← forwardPost cursor? body.appArg! least forward (!isInto)
    let accs ← if cursor?.isSome && !isInto then accumulatorTypes body.appArg! else pure #[]
    let mut stmt ← mkAppM ``Aeneas.Std.WP.spec #[call, post]
    let index? ← match state? with
      | some state => pure ((← loopShape (state.map (xs[·]!))).index.map (xs[state[·]!]!))
      | none => pure none
    let grown : Array Expr := match state? with
      | some state => state.map (xs[·]!)
      | none => #[]
    let count? ← if isInto && state?.isSome then
        xs.findM? fun x => do
          return !grown.contains x && (← isScalar (← inferType x))
      else pure none
    for x in xs.reverse do
      unless ← isVec (← inferType x) do continue
      if isInto then
        if declName.getString!.endsWith "_into_loop" then
          if let some count := count? then
            if let some i := index? then stmt ← mkArrow (← capBound x count i) stmt
      else if ← isAccumulator accs x then
        if let some c := cursor? then stmt ← mkArrow (← accBound x c) stmt
      else if grown.contains x then
        if let some i := index? then stmt ← mkArrow (← vecBound x i) stmt
    mkForallFVars xs stmt

/-- `total_of% f` is the statement proved of `f`: see `totalStatement`. `total_of% f n` states it with `n` as the fewest bytes `f` takes. `total_of% f within` states it without a promise of how far on the cursor is. -/
syntax "total_of% " ident (num <|> &"within")? : term
elab_rules : term
  | `(total_of% $id:ident) => do totalStatement (← realizeGlobalConstNoOverloadWithInfo id)
  | `(total_of% $id:ident $n:num) => do totalStatement (← realizeGlobalConstNoOverloadWithInfo id) (some n.getNat)
  | `(total_of% $id:ident within) => do totalStatement (← realizeGlobalConstNoOverloadWithInfo id) (some 0) false

/-- Whether a constant is a translated function: a definition that returns a `Result`. -/
meta def returnsResult (info : ConstantInfo) : MetaM Bool :=
  if !info.isDefinition then pure false else
  forallTelescope info.type fun _ body => do
    return (← whnfR body).isAppOfArity ``Aeneas.Std.Result 1

/-- Whether `fn` belongs to a derived `Clone`, `PartialEq` or `Eq` impl. No decoder calls one, so they are not part of what is proved. -/
meta def isDerivedImpl (fn : Name) : Bool :=
  fn.components.any fun c =>
    let s := c.toString
    s.startsWith "CoreCloneClone" || s.startsWith "CoreCmpPartialEq" || s.startsWith "CoreCmpEq" ||
      s.startsWith "CoreMarkerStructuralPartialEq"

/-- The translated functions under the namespace `ns`, callee before caller, so each proof finds the theorems of the functions it calls. Loop bodies are left out: a loop is proved as a whole. So are derived `Clone` and `==` impls. With `part`, just the functions whose name contains it. So is a method of a trait, which is a field of the trait's structure and not a function of the crate: each implementation of it is a function, and is listed. -/
meta partial def translatedFunctions (ns : Name) (part : Option String := none) : MetaM (Array Name) := do
  let env ← getEnv
  let roots := (env.constants.map₁.toList.filterMap fun (fn, _) =>
    if ns.isPrefixOf fn && !fn.isInternal then some fn else none).toArray.qsort (fun a b => a.toString < b.toString)
  let rec visit (fn : Name) : StateT (NameSet × Array Name) MetaM Unit := do
    if (← get).1.contains fn then return
    modify fun (seen, out) => (seen.insert fn, out)
    let some info := env.find? fn | return
    let some value := info.value? | return
    for used in value.getUsedConstants do
      if ns.getRoot.isPrefixOf used then visit used
    let wanted := match part with
      | some p => (fn.toString.splitOn p).length > 1
      | none => true
    if ns.isPrefixOf fn && wanted && fn.getString! != "body" && !isDerivedImpl fn && !env.isProjectionFn fn
        && (← returnsResult info) then
      modify fun (seen, out) => (seen, out.push fn)
  let (_, (_, out)) ← (roots.forM visit).run ({}, #[])
  return out

/-- Closes one fact about positions, lengths and counters once the result it speaks of is a known `Ok` or `Err`. -/
macro "total_leaf" : tactic =>
  `(tactic| first
    | trivial
    | scalar_tac
    | omega
    | (simp_all [global_simps]; done)
    | (simp_all [global_simps]; scalar_tac)
    | (simp_all [global_simps]; omega))

/-- Closes one fact about positions, lengths and counters. -/
macro "total_atom" : tactic =>
  `(tactic| first
    | assumption
    | trivial
    | scalar_tac
    | omega
    | (intro _; total_leaf)
    | (refine OkForward.mono ?_ ‹OkForward _ _ _›; scalar_tac)
    | (unfold OkForward; split <;> total_leaf)
    | (simp only [OkForward] at *; split <;> total_leaf))

/-- Takes the `Ok` and `Err` cases of a result the goal still speaks of as unknown, and closes each. -/
macro "total_cases" : tactic =>
  `(tactic| (split <;> first
    | (simp_all [global_simps]; done)
    | (simp_all [global_simps]; and_intros <;> total_leaf)
    | (and_intros <;> total_leaf)))

/-- Closes what is left after stepping through a function: facts about positions, lengths and counters, one conjunct at a time. `global_simps` gives the values of the crate's constants. When the function returns a callee's result as it is, the facts depend on whether that result is `Ok`, so the last two alternatives take its cases first. -/
macro "total_close" : tactic =>
  `(tactic| first
    | trivial
    | (simp_all [global_simps]; done)
    | (simp_all [global_simps]; and_intros <;> total_atom)
    | (and_intros <;> total_atom)
    | (simp_all [global_simps]; simp only [OkForward] at *; total_cases)
    | (simp only [OkForward] at *; total_cases))

/-- Splits a `dite` whose `else` branch ignores its `¬P` proof, without adding `¬P` to the local context. -/
theorem spec_dite_ignore {β : Type _} {P : Prop} [d : Decidable P]
    {a : P → Aeneas.Std.Result β} {b : Aeneas.Std.Result β} {Q : β → Prop}
    (ht : ∀ h : P, Aeneas.Std.WP.spec (a h) Q)
    (hf : Aeneas.Std.WP.spec b Q) :
    Aeneas.Std.WP.spec (dite P a (fun _ => b)) Q := by
  cases d with
  | isTrue h => exact ht h
  | isFalse _ => exact hf

/-- Splits a `match` on a `U8` variable directly along its `dite` chain into one subgoal per explicit arm plus one wildcard subgoal, without expanding all 256 byte values or accumulating negated equalities in the context. Fails when the match does not unfold to a linear `dite` chain whose wildcard ignores those negations, letting `total_steps` fall back to `split`. -/
elab "byte_cases" : tactic => Tactic.withMainContext do
  let goal ← Tactic.getMainGoal
  let target := (← instantiateMVars (← goal.getType)).consumeMData
  unless target.isAppOfArity ``Aeneas.Std.WP.spec 3 do throwError "byte_cases: not a specification"
  let some app ← matchMatcherApp? target.appFn!.appArg!.consumeMData | throwError "byte_cases: not a match"
  unless app.alts.size ≥ 24 && app.discrs.size == 1 && app.discrs[0]!.isFVar do
    throwError "byte_cases: not a match on a variable"
  let vExpr := app.discrs[0]!
  let vTy ← whnfR (← inferType vExpr)
  unless vTy.isAppOfArity ``Aeneas.Std.UScalar 1 do
    throwError "byte_cases: discriminant is not U8"
  unless (← whnfR vTy.appArg!).isConstOf ``Aeneas.Std.UScalarTy.U8 do
    throwError "byte_cases: discriminant is not U8"
  let nArms := app.alts.size - 1
  let subgoals ← goal.cases vExpr.fvarId!
  let #[sg] := subgoals | throwError "byte_cases: unexpected cases result"
  let mut cur := sg.mvarId
  cur ← cur.withContext do
    let tgt := (← instantiateMVars (← cur.getType)).consumeMData
    unless tgt.isAppOfArity ``Aeneas.Std.WP.spec 3 do
      throwError "byte_cases: target after cases is not a specification"
    let prog := tgt.appFn!.appArg!.consumeMData
    let some unfolded ← delta? prog (· == app.matcherName) | throwError "byte_cases: failed to unfold matcher"
    let reduced ← whnfI unfolded
    cur.replaceTargetDefEq (mkApp (tgt.appFn!.appFn!.app reduced) tgt.appArg!)
  let mut outGoals : Array MVarId := #[]
  for _ in [0:nArms] do
    let (armGoal, restGoal) ← cur.withContext do
      let tgt := (← instantiateMVars (← cur.getType)).consumeMData
      unless tgt.isAppOfArity ``Aeneas.Std.WP.spec 3 do
        throwError "byte_cases: remaining target is not a specification"
      let prog := tgt.appFn!.appArg!.consumeMData
      unless prog.isAppOfArity ``dite 5 do
        throwError "byte_cases: expected dite, got {prog.getAppFn}"
      let elseFn := prog.appArg!
      unless elseFn.isLambda && !elseFn.bindingBody!.hasLooseBVars do
        throwError "byte_cases: wildcard depends on negated equality"
      let gs ← cur.applyConst ``spec_dite_ignore
      let #[g1, g2] := gs.toArray | throwError "byte_cases: expected 2 subgoals"
      let (hFVar, g1') ← g1.intro1
      let g1'' ← subst g1' hFVar
      let g1''' ← g1''.withContext do
        let t := (← instantiateMVars (← g1''.getType)).consumeMData
        unless t.isAppOfArity ``Aeneas.Std.WP.spec 3 do
          throwError "byte_cases: branch target is not a specification"
        let p ← whnfI t.appFn!.appArg!.consumeMData
        g1''.replaceTargetDefEq (mkApp (t.appFn!.appFn!.app p) t.appArg!)
      pure (g1''', g2)
    outGoals := outGoals.push armGoal
    cur := restGoal
  outGoals := outGoals.push cur
  Tactic.replaceMainGoal outGoals.toList

/-- Takes apart every pair among the hypotheses, so a `let (a, b) := p` in the goal reduces. Fails when there is none. -/
elab "split_pairs" : tactic => do
  let mut again := true
  let mut found := false
  while again do
    again := false
    let goal ← Tactic.getMainGoal
    for decl in ← goal.withContext getLCtx do
      if decl.isImplementationDetail then continue
      let ty ← goal.withContext (whnfR (← instantiateMVars decl.type))
      if ty.isAppOfArity ``Prod 2 then
        let subgoals ← goal.cases decl.fvarId
        Tactic.replaceMainGoal (subgoals.toList.map (·.mvarId))
        again := true
        found := true
        break
  unless found do throwError "split_pairs: no pair among the hypotheses"
  Tactic.evalTactic (← `(tactic| try simp only [Aeneas.Std.uncurry_apply_pair]))

/-- Steps through a function body with the theorems of the functions it calls, then closes what is left. It takes one step at a time, and takes the cases of a `match` or an `if` itself: by `byte_cases` when the `match` is a `U8` dispatch, and by `split` otherwise. When a `let` is in the way of either, it reduces the `let`, and when the first computation of a bind is itself a block, it flattens the two. -/
syntax "total_steps" : tactic
macro_rules
  | `(tactic| total_steps) =>
    `(tactic| first
      | (byte_cases <;> total_steps)
      | (step; all_goals total_steps)
      | (split_pairs; total_steps)
      | (split <;> total_steps)
      | (simp only []; total_steps)
      | (simp only [Aeneas.Std.bind_assoc_eq, Aeneas.Std.bind_assoc, Aeneas.Std.bind_tc_ok, Aeneas.Std.bind_ok,
          Aeneas.Std.uncurry_apply_pair]; total_steps)
      | total_close)

/-- Proves a translated loop against `total_of%`. The measure is how far the loop's counter is from the largest value of its type, or how far its cursor is when it has no counter. The invariant is that the cursor has not moved back, is over the same bytes and is not past their end unless it started there, that each vector the loop grows for itself is no longer than the counter, and that each vector it hands back is no longer than the cursor is far in. -/
elab "loop_total" : tactic => Tactic.withMainContext do
  let goal ← Tactic.getMainGoal
  let target := (← instantiateMVars (← goal.getType)).consumeMData
  unless target.isAppOfArity ``Aeneas.Std.WP.spec 3 do throwError "loop_total: not a specification"
  let program := target.appFn!.appArg!
  unless program.isAppOfArity ``Aeneas.Std.loop 4 do throwError "loop_total: not a loop"
  let x := program.appArg!
  let comps := (tupleComponents x).toArray
  let n := comps.size
  let shape ← loopShape comps
  let stateTy ← inferType x
  let measure ← withLocalDeclD `p stateTy fun p => do
    let (limit, at_) ← match shape.index, shape.cursor with
      | some i, _ => pure (← scalarMax (← inferType comps[i]!), ← mkAppM ``Aeneas.Std.UScalar.val #[← tupleProj p i n])
      | none, some c => pure (mkConst ``Aeneas.Std.Usize.max, ← posOf (← tupleProj p c n))
      | none, none => throwError "loop_total: the loop has neither a counter nor a cursor"
    mkLambdaFVars #[p] (← mkAppM ``HSub.hSub #[limit, at_])
  let fnBody := program.appFn!.appArg!
  let isIntoBody := fnBody.getUsedConstants.any fun fn =>
    (`minga_wire.generated.decode).isPrefixOf fn && fn.getPrefix.getString!.endsWith "_into_loop"
  let intoCount? ← if isIntoBody then do
      let fvars := (Lean.collectFVars {} fnBody).fvarIds
      fvars.findSomeM? fun fv => do
        let decl ← fv.getDecl
        if ← isScalar decl.type then return some (mkFVar fv) else return none
    else pure none
  let programTy ← whnfR (← inferType program)
  let accs ← if intoCount?.isSome then pure #[] else accumulatorTypes programTy.appArg!
  let inv ← withLocalDeclD `p stateTy fun p => do
    let mut parts : Array Expr := #[]
    if let some c := shape.cursor then
      let now ← tupleProj p c n
      parts := parts.push (← mkAppM ``LE.le #[← posOf comps[c]!, ← posOf now])
      parts := parts ++ (← withinParts comps[c]! now)
    for v in shape.vecs do
      if let some count := intoCount? then
        if let some i := shape.index then
          parts := parts.push (← capBound (← tupleProj p v n) count (← tupleProj p i n))
      else if ← isAccumulator accs comps[v]! then
        if let some c := shape.cursor then
          parts := parts.push (← accBound (← tupleProj p v n) (← tupleProj p c n))
      else if let some i := shape.index then
        parts := parts.push (← vecBound (← tupleProj p v n) (← tupleProj p i n))
    mkLambdaFVars #[p] (mkConj parts)
  let rule ← mkAppM ``Aeneas.Std.loop.spec_decr_nat
    #[measure, inv, target.appArg!, program.appFn!.appArg!, x]
  Tactic.replaceMainGoal (← goal.apply rule)

/-- Whether `fn` takes exactly one cursor, so `forwardPost` says something of it. -/
meta def takesCursor (fn : Name) : MetaM Bool := do
  forallTelescope (← getConstInfo fn).type fun xs _ => do
    return (← xs.filterM fun x => return (← inferType x).isConstOf cursorType).size == 1

/-- The theorem command for one function. A loop is proved by `loop_total`. Everything else is proved by stepping through its body with the theorems of the functions it calls. `weaker` is how much less the statement promises than `total_of% f`: at 1 no fewest number of bytes, at 2 nothing about how far on the cursor is. When `runAsync` is true, Lean elaborates each proof body asynchronously across cores. -/
meta def totalTheorem (fn : Name) (weaker : Nat := 0) (runAsync : Bool := false) : CommandElabM Syntax := do
  let thm := mkIdent (`_root_ ++ fn ++ `total)
  let f := mkIdent (`_root_ ++ fn)
  let body := mkIdent (`_root_ ++ fn ++ `body)
  let stmt ← match weaker with
    | 0 => `(total_of% $f)
    | 1 => `(total_of% $f 0)
    | _ => `(total_of% $f within)
  if (← liftTermElabM (loopState fn)).isSome then
    if runAsync then
      `(command|
        set_option maxRecDepth 8192 in
        set_option maxHeartbeats 40000000 in
        @[step] theorem $thm : $stmt := by
          intros
          unfold $f
          loop_total
          · simp only [Prod.forall]
            intros
            unfold $body
            total_steps
          · total_close)
    else
      `(command|
        set_option Elab.async false in
        set_option maxRecDepth 8192 in
        set_option maxHeartbeats 40000000 in
        @[step] theorem $thm : $stmt := by
          intros
          unfold $f
          loop_total
          · simp only [Prod.forall]
            intros
            unfold $body
            total_steps
          · total_close)
  else if runAsync then
    `(command|
      set_option maxRecDepth 8192 in
      set_option maxHeartbeats 40000000 in
      @[step] theorem $thm : $stmt := by
        intros
        unfold $f
        total_steps)
  else
    `(command|
      set_option Elab.async false in
      set_option maxRecDepth 8192 in
      set_option maxHeartbeats 40000000 in
      @[step] theorem $thm : $stmt := by
        intros
        unfold $f
        total_steps)

/-- The crate's constants `f` uses, directly or through the functions it calls. -/
meta partial def calledBy (root f : Name) : CoreM NameSet := do
  let env ← getEnv
  let rec visit (fn : Name) : StateT NameSet CoreM Unit := do
    if (← get).contains fn then return
    modify (·.insert fn)
    let some value := (env.find? fn).bind (·.value?) | return
    for used in value.getUsedConstants do
      if root.isPrefixOf used then visit used
  let (_, seen) ← (visit f).run {}
  return seen

/-- What a run of `proveTotal` did: the functions it proved, split by how much the statement promises, and the ones it could not prove. -/
structure TotalRun where
  proved : Nat := 0
  noLeast : Array Name := #[]
  noForward : Array Name := #[]
  failed : Array Name := #[]

/-- Functions under `ns` called by at least one other function under `ns`, so sharded files can prove them once in a shared base module. -/
meta def sharedFunctions (ns : Name) : MetaM NameSet := do
  let fns ← translatedFunctions ns none
  let root := ns.getRoot
  let mut shared : NameSet := {}
  for fn in fns do
    let below ← calledBy root fn
    for c in below.toList do
      if c != fn && ns.isPrefixOf c then
        shared := shared.insert c
  return shared

/-- The functions `prove_total` may prove against a statement that promises less than `total_of% f`: that they return and keep the cursor inside its bytes, without the promise that it only moves forward. Each sets `cursor.pos` from a length it read. A function that is not here and needs the weaker statement fails the build, so a theorem cannot be weakened without a change to this list. -/
meta def weakerStatementAllowed : Array Name := #[
  `minga_wire.hand.window_rows.decode_window_section,
  `minga_wire.hand.gui_agent_chat.read_section_body,
  `minga_wire.hand.gui_status_bar.decode_section]

/-- Proves `f.total` for each function under `ns` that has neither `f.total` nor `f.spec`, leaving out the sub-namespaces in `skipped`. Optional `filter?` and `shard?` select a deterministic subset for parallel Lean module builds. -/
meta def proveTotal (ns : Name) (part : Option String) (skipped : Array Name) (stopAtFailure : Bool)
    (calleesOf : Option Name := none) (filter? : Option (Name → Bool) := none)
    (shard? : Option (Nat × Nat) := none) : CommandElabM TotalRun := do
  let fns ← liftTermElabM (translatedFunctions ns part)
  let fns ← match calleesOf with
    | none => pure fns
    | some f => do
      let below ← liftCoreM (calledBy ns.getRoot f)
      pure (fns.filter fun fn => fn != f && below.contains fn)
  let env ← getEnv
  let mut unproven : Array Name := #[]
  for fn in fns do
    if env.contains (fn ++ `total) || env.contains (fn ++ `spec) then continue
    if skipped.any (fun sub => (ns ++ sub).isPrefixOf fn) then continue
    if let some pred := filter? then
      unless pred fn do continue
    unproven := unproven.push fn
  let selected ← match shard? with
    | none => pure unproven
    | some (shardPart, shardTotal) =>
      if shardTotal == 0 || shardPart == 0 || shardPart > shardTotal then
        throwError m!"invalid shard {shardPart}/{shardTotal}, expected 1 ≤ part ≤ total"
      else
        let mut out : Array Name := #[]
        let mut idx := 0
        for fn in unproven do
          if idx % shardTotal == shardPart - 1 then
            out := out.push fn
          idx := idx + 1
        pure out
  let mut run : TotalRun := {}
  if stopAtFailure then
    for fn in selected do
      let curEnv ← getEnv
      if curEnv.contains (fn ++ `total) || curEnv.contains (fn ++ `spec) then continue
      let weaker := if weakerStatementAllowed.contains fn then 2 else 0
      elabCommand (← totalTheorem fn weaker (runAsync := true))
      run := { run with proved := run.proved + 1 }
      if weaker == 2 then run := { run with noForward := run.noForward.push fn }
    return run
  for fn in selected do
    let curEnv ← getEnv
    if curEnv.contains (fn ++ `total) || curEnv.contains (fn ++ `spec) then continue
    let saved ← get
    let weakerOnly := weakerStatementAllowed.contains fn
    let firstWeaker := if weakerOnly then 2 else 0
    elabCommand (← totalTheorem fn firstWeaker (runAsync := false))
    let mut ok := !((← get).messages.hasErrors && !saved.messages.hasErrors)
    let mut weaker := firstWeaker
    if !ok && !weakerOnly && (← liftTermElabM (minAdvance fn)).getD 0 != 0 then
      -- The guess at the fewest bytes was wrong, or true but out of the stepper's reach: state the function without it.
      set saved
      elabCommand (← totalTheorem fn 1 (runAsync := false))
      ok := !((← get).messages.hasErrors && !saved.messages.hasErrors)
      weaker := 1
    if !ok && !weakerOnly && (← liftTermElabM (takesCursor fn)) then
      -- Some functions do move their cursor back on `Ok` when it starts past the end: state only where it stays.
      set saved
      elabCommand (← totalTheorem fn 2 (runAsync := false))
      ok := !((← get).messages.hasErrors && !saved.messages.hasErrors)
      weaker := 2
    if ok then
      run := { run with proved := run.proved + 1 }
      if weaker == 1 then run := { run with noLeast := run.noLeast.push fn }
      if weaker == 2 then run := { run with noForward := run.noForward.push fn }
    else
      run := { run with failed := run.failed.push fn }
      set saved
  return run

/-- Fails for a function that was proved against a statement that promises less than `total_of% f` and is not in `weakerStatementAllowed`, and names in the build log the ones that are. -/
meta def TotalRun.report (run : TotalRun) : CommandElabM Unit := do
  unless run.noLeast.isEmpty do
    logError m!"proved only without a fewest number of bytes, which no function is allowed: {run.noLeast}"
  let unlisted := run.noForward.filter (!weakerStatementAllowed.contains ·)
  unless unlisted.isEmpty do
    logError m!"proved only without a promise of how far on the cursor is, and not in `weakerStatementAllowed`: {unlisted}"
  let listed := run.noForward.filter (weakerStatementAllowed.contains ·)
  unless listed.isEmpty do
    logInfo m!"proved without a promise of how far on the cursor is, as `weakerStatementAllowed` lists: {listed}"

/-- `prove_total ns` states and proves `f.total : total_of% f` for every translated function under `ns` that has no `f.total` or `f.spec` yet, and registers it for `step`. A function it cannot prove is an error. `prove_total ns "part"` does the same for the functions whose name contains `part`, and `prove_total ns except a b` leaves out the sub-namespaces `ns.a` and `ns.b`.

When a function cannot be proved against `total_of% f`, it is tried against a statement that promises less, first without a fewest number of bytes and then without any promise of how far on the cursor is. It still promises that the function returns and that the cursor stays over the same bytes and inside them. The functions that needed that are listed in the build log. -/
syntax "prove_total " ident (str)? ("except" ident+)? : command
elab_rules : command
  | `(prove_total $ns:ident $[$part:str]? $[except $[$subs:ident]*]?) => do
    let skipped := (subs.getD #[]).map (·.getId)
    let run ← proveTotal ns.getId (part.map (·.getString)) skipped true
    run.report
    unless run.failed.isEmpty do logError m!"could not prove that {run.failed} never panics"

/-- `prove_total_callees ns f` is `prove_total ns` for just the functions `f` calls, directly or through others. It is for a function whose theorem is written by hand: the theorems of what it calls have to be there first. -/
elab "prove_total_callees " ns:ident f:ident : command => do
  let fn ← liftCoreM (realizeGlobalConstNoOverloadWithInfo f)
  let run ← proveTotal ns.getId none #[] true (some fn)
  run.report
  unless run.failed.isEmpty do logError m!"could not prove that {run.failed} never panics"

/-- `prove_total_shared ns` proves every function under `ns` that another function under `ns` calls, preparing a shared base for parallel shards. -/
elab "prove_total_shared " ns:ident : command => do
  let shared ← liftTermElabM (sharedFunctions ns.getId)
  let run ← proveTotal ns.getId none #[] true none (some shared.contains)
  run.report
  unless run.failed.isEmpty do logError m!"could not prove that {run.failed} never panics"

/-- `prove_total_shard ns part total` proves shard `part` of `total` (1-indexed) of the unproven functions under `ns`. -/
elab "prove_total_shard " ns:ident part:num total:num : command => do
  let run ← proveTotal ns.getId none #[] true none none (some (part.getNat, total.getNat))
  run.report
  unless run.failed.isEmpty do logError m!"could not prove that {run.failed} never panics"

/-- The exploring form of `prove_total`, for writing proofs: it goes on past failures and lists them. -/
elab "prove_total_report " ns:ident part:(str)? : command => do
  let run ← proveTotal ns.getId (part.map (·.getString)) #[] false
  run.report
  logInfo m!"proved {run.proved}, failed {run.failed.size}: {run.failed}"

/-- The axioms Lean's own logic uses. A proof that used `sorry` would add `sorryAx`, one that used `bv_decide` or `native_decide` a native-evaluation axiom, and one that called an untranslated function that function's axiom. -/
meta def standardAxioms : Array Name := #[``propext, ``Classical.choice, ``Quot.sound]

/-- `audit_total ns` fails unless every translated function under `ns` has an `f.total` or `f.spec` theorem that rests on Lean's three standard axioms only. It prints how many functions it checked, so the count is in the build log.

It checks that the theorem exists and what it rests on, not what it says. An `f.total` is stated by `prove_total` against `total_of% f`, so it has no precondition. An `f.spec` is written by hand and may have preconditions, or be about one implementation of a trait, so the log counts the two apart and names the functions with an `f.spec`. -/
elab "audit_total " ns:ident part:(str)? : command => do
  let fns ← liftTermElabM (translatedFunctions ns.getId (part.map (·.getString)))
  let env ← getEnv
  let mut bad : Array MessageData := #[]
  let mut byHand : Array Name := #[]
  for fn in fns do
    let thm := if env.contains (fn ++ `spec) then fn ++ `spec else fn ++ `total
    if !env.contains thm then
      bad := bad.push m!"{fn} has no theorem"
      continue
    if env.contains (fn ++ `spec) then byHand := byHand.push fn
    let extra := (← liftCoreM (collectAxioms thm)).filter (!standardAxioms.contains ·)
    unless extra.isEmpty do bad := bad.push m!"{thm} depends on {extra}"
  if fns.isEmpty then
    logError m!"no translated function under {ns.getId}"
  else if bad.isEmpty then
    logInfo m!"{ns.getId}: {fns.size} functions, each with a theorem on the standard axioms only. {fns.size - byHand.size} have a generated `total` theorem, that the function returns a value on every input. {byHand.size} have a hand-written `spec`, which may have preconditions or be about one implementation of a trait (rust/proofs/README.md says which): {byHand}"
  else
    logError m!"{ns.getId}: {MessageData.joinSep bad.toList ", "}"

/-- `audit_theorems t₁ … tₙ` fails unless each named theorem rests on Lean's three standard axioms only. -/
elab "audit_theorems " thms:ident+ : command => do
  for thm in thms do
    let declName ← liftCoreM (realizeGlobalConstNoOverloadWithInfo thm)
    let extra := (← liftCoreM (collectAxioms declName)).filter (!standardAxioms.contains ·)
    unless extra.isEmpty do logErrorAt thm m!"{declName} depends on {extra}"

end MingaProofs
