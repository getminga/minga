module
public import MingaProofs.Total
public meta import Lean
public section
open Lean Meta Elab Command Term

namespace MingaProofs

/-- The declarations with no model a theorem rests on, beyond Lean's three standard axioms, with the ones declared outside `allowed` reported as errors. -/
meta def externalsOf (thm : Syntax) (declName : Name) (allowed : Array Name) : CommandElabM NameSet := do
  let env ← getEnv
  let mut used : NameSet := {}
  for ax in ← liftCoreM (collectAxioms declName) do
    if standardAxioms.contains ax then continue
    let declaredThere := match env.getModuleIdxFor? ax with
      | some idx => allowed.contains env.header.moduleNames[idx.toNat]!
      | none => false
    if declaredThere then used := used.insert ax
    else logErrorAt thm m!"{declName} depends on {ax}"
  return used

/-- `audit_over_types t₁ … tₙ` fails unless each named theorem rests only on Lean's three standard axioms and on the types of `Model/TypesExternal.lean`. Such a type has no model, so a theorem whose statement mentions it holds whatever the type is; no function without a model is involved. -/
elab "audit_over_types " thms:ident+ : command => do
  let mut used : NameSet := {}
  for thm in thms do
    let declName ← liftCoreM (realizeGlobalConstNoOverloadWithInfo thm)
    used := used.union (← externalsOf thm declName #[`MingaModelProofs.Model.TypesExternal])
  logInfo m!"{thms.size} theorems, on the standard axioms and these types with no model: {used.toList}"

/-- `audit_over_externals t₁ … tₙ` fails unless each named theorem rests only on Lean's three standard axioms and on the declarations of `Model/FunsExternal.lean` and `Model/TypesExternal.lean`. It prints the declarations they rest on, so the list is in the build log. -/
elab "audit_over_externals " thms:ident+ : command => do
  let mut used : NameSet := {}
  for thm in thms do
    let declName ← liftCoreM (realizeGlobalConstNoOverloadWithInfo thm)
    used := used.union (← externalsOf thm declName
      #[`MingaModelProofs.Model.FunsExternal, `MingaModelProofs.Model.TypesExternal])
  logInfo m!"{thms.size} theorems, on the standard axioms and these declarations with no model: {used.toList}"

meta def auditTotalWithExcept (ns : Ident) (subs : Array Ident) (allowedTypes : Array Name) : CommandElabM Unit := do
  let excepted := subs.map (ns.getId ++ ·.getId)
  let fns ← liftTermElabM (translatedFunctions ns.getId)
  let env ← getEnv
  let mut used : NameSet := {}
  let mut proved : Nat := 0
  for skipped in excepted do
    unless fns.contains skipped do
      logError m!"{skipped} is excepted but is not a translated function under {ns.getId}"
      continue
    -- An exception has to be earned: the function itself must rest on a function declared with no model.
    let unmodelled ← (← liftCoreM (collectAxioms skipped)).filterM fun ax =>
      return match env.getModuleIdxFor? ax with
        | some idx => env.header.moduleNames[idx.toNat]! == `MingaModelProofs.Model.FunsExternal
        | none => false
    if unmodelled.isEmpty then
      logError m!"{skipped} is excepted but calls no function without a model (no axiom of Model/FunsExternal.lean): prove that it returns and take it off the list"
  for fn in fns do
    if excepted.contains fn then continue
    let thm := if env.contains (fn ++ `spec) then fn ++ `spec else fn ++ `total
    if !env.contains thm then
      logError m!"{fn} has no theorem: prove one, or name it after `except` with the reason in rust/proofs/README.md"
      continue
    used := used.union (← externalsOf ns thm allowedTypes)
    proved := proved + 1
  if fns.isEmpty then logError m!"no translated function under {ns.getId}"
  if allowedTypes.isEmpty then
    logInfo m!"{ns.getId}: {proved} functions, each with a theorem on the standard axioms only. No theorem on the standard axioms alone, because it calls a function with no model: {excepted}"
  else
    logInfo m!"{ns.getId}: {proved} functions, each with a theorem on the standard axioms and these types with no model: {used.toList}. No theorem that it returns, because it calls a function with no model: {excepted}"

/-- `audit_total_over_types ns except f₁ … fₙ` is `audit_total ns` for a namespace whose functions take values of the types of `Model/TypesExternal.lean`. Every translated function under `ns` has an `f.total` or `f.spec` theorem that rests only on the three standard axioms and those types, apart from the functions `ns.f₁ … ns.fₙ`, which are named because they call a function with no model and cannot have one. A new function under `ns` with no theorem fails the build. So does a name in the list that is no longer a translated function, and one whose definition does not rest on any axiom of `Model/FunsExternal.lean`: a function that calls nothing without a model can be proved, so it may not be excepted. -/
elab "audit_total_over_types " ns:ident " except " subs:ident+ : command => do
  auditTotalWithExcept ns subs #[`MingaModelProofs.Model.TypesExternal]

/-- `audit_total_except ns except f₁ … fₙ` is `audit_total ns` for every function under `ns` except `ns.f₁ … ns.fₙ`, which must each call a function declared in `Model/FunsExternal.lean`. Every other translated function under `ns` must have an `f.total` or `f.spec` theorem resting on Lean's three standard axioms only. -/
elab "audit_total_except " ns:ident " except " subs:ident+ : command => do
  auditTotalWithExcept ns subs #[]

end MingaProofs
