module
public import MingaProofs.Total
public meta import Lean
public section
open Lean Meta Elab Command Term

namespace MingaProofs

/-- `audit_parser_except ns except f₁ … fₙ` checks every translated function under `ns` has a `.spec` or `.total` theorem. Functions not in `except` must rest on Lean's three standard axioms only. Functions in `except` must call `MingaParserProofs.Parser.FunsExternal` (so nothing without an external dependency can be exempted) and must rest only on Lean's standard axioms and declarations from `MingaParserProofs.Parser.FunsExternal`. -/
elab "audit_parser_except " ns:ident " except " subs:ident+ : command => do
  let excepted := subs.map (ns.getId ++ ·.getId)
  let fns ← liftTermElabM (translatedFunctions ns.getId)
  let env ← getEnv
  let mut bad : Array MessageData := #[]
  let mut usedExternals : NameSet := {}
  for skipped in excepted do
    unless fns.contains skipped do
      logError m!"{skipped} is excepted but is not a translated function under {ns.getId}"
  for fn in fns do
    let thm := if env.contains (fn ++ `spec) then fn ++ `spec else fn ++ `total
    if !env.contains thm then
      bad := bad.push m!"{fn} has no theorem"
      continue
    let axioms ← liftCoreM (collectAxioms thm)
    let isExcepted := excepted.contains fn
    for ax in axioms do
      if standardAxioms.contains ax then continue
      let fromExternal := match env.getModuleIdxFor? ax with
        | some idx => env.header.moduleNames[idx.toNat]! == `MingaParserProofs.Parser.FunsExternal
        | none => false
      if isExcepted && fromExternal then
        usedExternals := usedExternals.insert ax
      else
        bad := bad.push m!"{thm} depends on {ax}"
  if fns.isEmpty then
    logError m!"no translated function under {ns.getId}"
  else if bad.isEmpty then
    logInfo m!"{ns.getId}: {fns.size} functions audited ({fns.size - excepted.size} on standard axioms only; {excepted.size} resting on opaque {usedExternals.toList}: {excepted})."
  else
    logError m!"{ns.getId}: {MessageData.joinSep bad.toList ", "}"

/-- `audit_parser_theorems_ext t₁ … tₙ` fails unless each named theorem rests only on Lean's three standard axioms and declarations from `MingaParserProofs.Parser.FunsExternal`. -/
elab "audit_parser_theorems_ext " thms:ident+ : command => do
  let env ← getEnv
  for thm in thms do
    let declName ← liftCoreM (realizeGlobalConstNoOverloadWithInfo thm)
    for ax in ← liftCoreM (collectAxioms declName) do
      if standardAxioms.contains ax then continue
      let fromExternal := match env.getModuleIdxFor? ax with
        | some idx => env.header.moduleNames[idx.toNat]! == `MingaParserProofs.Parser.FunsExternal
        | none => false
      unless fromExternal do
        logErrorAt thm m!"{declName} depends on {ax}"

end MingaProofs
