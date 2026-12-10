module
public import Aeneas
public meta import Lean
public section
open Lean Meta Elab Command Term

namespace MingaProofs

/-- `f x₁ … xₙ ⦃ _ => True ⦄` for every argument of `f`: the translated function returns a value. In the Aeneas model an index past the end, an arithmetic overflow and a panic all make a function `fail`, so this says none of them happens. -/
meta def totalStatement (declName : Name) : MetaM Expr := do
  let info ← getConstInfo declName
  forallTelescope info.type fun xs body => do
    let body ← whnfR body
    unless body.isAppOfArity ``Aeneas.Std.Result 1 do
      throwError "{declName} does not return a `Result`"
    let call := mkAppN (mkConst declName (info.levelParams.map mkLevelParam)) xs
    let post := mkLambda `r .default body.appArg! (mkConst ``True)
    mkForallFVars xs (← mkAppM ``Aeneas.Std.WP.spec #[call, post])

/-- `total_of% f` is the statement that `f` returns a value on every input. -/
elab "total_of% " id:ident : term => do
  totalStatement (← realizeGlobalConstNoOverloadWithInfo id)

/-- Whether a constant is a translated function: a definition that returns a `Result`. -/
meta def returnsResult (info : ConstantInfo) : MetaM Bool :=
  if !info.isDefinition then pure false else
  forallTelescope info.type fun _ body => do
    return (← whnfR body).isAppOfArity ``Aeneas.Std.Result 1

/-- The translated functions under the namespace `ns`, callee before caller, so each proof finds the theorems of the functions it calls. Loop bodies are left out: a loop is proved as a whole. With `part`, just the functions whose name contains it. -/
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
    if ns.isPrefixOf fn && wanted && fn.getString! != "body" && (← returnsResult info) then
      modify fun (seen, out) => (seen, out.push fn)
  let (_, (_, out)) ← (roots.forM visit).run ({}, #[])
  return out

/-- Whether `fn` is a counted array loop: `(cursor, count, items, index)`, which pushes one element onto `items` per iteration until `index` reaches `count`. -/
meta def isArrayLoop (fn : Name) : MetaM Bool := do
  let info ← getConstInfo fn
  forallTelescope info.type fun xs _ => do
    let names ← xs.mapM fun x => return (← x.fvarId!.getUserName)
    return names == #[`cursor, `count, `items, `index]

/-- The theorem command for one function. A counted array loop is proved by its invariant (`items` is no longer than `index`, so a push cannot overflow the vector) and its measure (`count - index`). A function that is one `match` on a literal is proved by cases. Everything else is proved by stepping through its body with the theorems of the functions it calls. -/
meta def totalTheorem (fn : Name) : CommandElabM Syntax := do
  let thm := mkIdent (`_root_ ++ fn ++ `total)
  let f := mkIdent (`_root_ ++ fn)
  let body := mkIdent (`_root_ ++ fn ++ `body)
  if ← liftTermElabM (isArrayLoop fn) then
    `(command|
      set_option Elab.async false in
      @[step] theorem $thm (cursor : _) (count : Aeneas.Std.Usize) (items : Aeneas.Std.alloc.vec.Vec _)
          (index : Aeneas.Std.Usize) (h : items.length ≤ index.val) :
          Aeneas.Std.WP.spec ($f cursor count items index) (fun _ => True) := by
        unfold $f
        apply Aeneas.Std.loop.spec_decr_nat (fun p => count.val - p.2.2.val) (fun p => p.2.1.length ≤ p.2.2.val)
        · rintro ⟨c, its, i⟩ hinv
          unfold $body
          step*
          all_goals (first | trivial | (simp_all; scalar_tac))
        · simpa using h)
  else
    `(command|
      set_option Elab.async false in
      @[step] theorem $thm : total_of% $f := by
        intros
        unfold $f
        first
          | (split <;> simp <;> done)
          | (step*
             all_goals (first | trivial | (simp_all; scalar_tac))))

/-- Proves `f.total` for each function under `ns` that has neither `f.total` nor `f.spec`. With `stopAtFailure` the first function it cannot prove ends the run with that error; otherwise it returns the functions it could not prove. -/
meta def proveTotal (ns : Name) (part : Option String) (stopAtFailure : Bool) :
    CommandElabM (Nat × Array Name) := do
  let fns ← liftTermElabM (translatedFunctions ns part)
  let mut failed : Array Name := #[]
  let mut proved := 0
  for fn in fns do
    let env ← getEnv
    if env.contains (fn ++ `total) || env.contains (fn ++ `spec) then continue
    let saved ← get
    elabCommand (← totalTheorem fn)
    if (← get).messages.hasErrors && !saved.messages.hasErrors then
      if stopAtFailure then return (proved, #[fn])
      set saved
      failed := failed.push fn
    else
      proved := proved + 1
  return (proved, failed)

/-- `prove_total ns` states and proves `f.total : total_of% f` for every translated function under `ns` that has no `f.total` or `f.spec` yet, and registers it for `step`. A function it cannot prove is an error. `prove_total ns "part"` does the same for the functions whose name contains `part`. -/
elab "prove_total " ns:ident part:(str)? : command => do
  let (_, failed) ← proveTotal ns.getId (part.map (·.getString)) true
  unless failed.isEmpty do logError m!"could not prove that {failed} never panics"

/-- The exploring form of `prove_total`, for writing proofs: it goes on past failures and lists them. -/
elab "prove_total_report " ns:ident part:(str)? : command => do
  let (proved, failed) ← proveTotal ns.getId (part.map (·.getString)) false
  logInfo m!"proved {proved}, failed {failed.size}: {failed}"

/-- The axioms Lean's own logic uses. A proof that used `sorry` would add `sorryAx`, one that used `bv_decide` or `native_decide` a native-evaluation axiom, and one that called an untranslated function that function's axiom. -/
meta def standardAxioms : Array Name := #[``propext, ``Classical.choice, ``Quot.sound]

/-- `audit_total ns` fails unless every translated function under `ns` has an `f.total` or `f.spec` theorem that rests on Lean's three standard axioms only. It prints how many functions it checked, so the count is in the build log. -/
elab "audit_total " ns:ident part:(str)? : command => do
  let fns ← liftTermElabM (translatedFunctions ns.getId (part.map (·.getString)))
  let env ← getEnv
  let mut bad : Array MessageData := #[]
  for fn in fns do
    let thm := if env.contains (fn ++ `spec) then fn ++ `spec else fn ++ `total
    if !env.contains thm then
      bad := bad.push m!"{fn} has no theorem"
      continue
    let extra := (← liftCoreM (collectAxioms thm)).filter (!standardAxioms.contains ·)
    unless extra.isEmpty do bad := bad.push m!"{thm} depends on {extra}"
  if fns.isEmpty then
    logError m!"no translated function under {ns.getId}"
  else if bad.isEmpty then
    logInfo m!"{ns.getId}: {fns.size} functions, each proved to return a value on every input, on the standard axioms only"
  else
    logError m!"{ns.getId}: {MessageData.joinSep bad.toList ", "}"

/-- `audit_theorems t₁ … tₙ` fails unless each named theorem rests on Lean's three standard axioms only. -/
elab "audit_theorems " thms:ident+ : command => do
  for thm in thms do
    let declName ← liftCoreM (realizeGlobalConstNoOverloadWithInfo thm)
    let extra := (← liftCoreM (collectAxioms declName)).filter (!standardAxioms.contains ·)
    unless extra.isEmpty do logErrorAt thm m!"{declName} depends on {extra}"

end MingaProofs
