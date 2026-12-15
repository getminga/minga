module
import MingaParserProofs.ParserCodec
import MingaParserProofs.ParserFraming
import MingaParserProofs.ParserDecode
import MingaParserProofs.ParserEncode
import MingaParserProofs.ParserState
import MingaParserProofs.ParserAuditTools
open MingaProofs

/-! # Axiom audit for `MingaParserProofs`

Every translated function across `codec`, `types`, `framing`, `decode`, and `state`, plus 50 of the 53 functions in `encode`, must have a `.spec` theorem resting on Lean's three standard axioms only (`propext`, `Classical.choice`, `Quot.sound`). The three top-level dispatchers (`encode_event_body`, `encode_event`, `encode_event_into`) call the opaque axiom `encode_fold_ranges` (`Parser/FunsExternal.lean`), so their theorems cover all non-`FoldRanges` variants and are audited to depend only on the standard axioms and that declaration. -/

audit_total minga_parser_core.codec
audit_total minga_parser_core.types
audit_total minga_parser_core.framing
audit_total minga_parser_core.decode
audit_parser_except minga_parser_core.encode except encode_event_body encode_event encode_event_into
audit_total minga_parser_core.state

audit_theorems
  minga_parser_core.write_u8_reads_u8
  minga_parser_core.write_u16_reads_u16
  minga_parser_core.write_u32_reads_u32
  minga_parser_core.write_bytes_roundtrip
  minga_parser_core.write_string16_roundtrip
  minga_parser_core.write_string32_roundtrip
  minga_parser_core.types.TextobjectKind.roundtrip
  minga_parser_core.types.TextobjectDirection.roundtrip
  minga_parser_core.types.StructuralNavAction.from_wire_reserved
  minga_parser_core.types.StructuralNavAction.roundtrip
  minga_parser_core.types.SymbolKind.roundtrip
  minga_parser_core.types.BudgetSubject.roundtrip
  minga_parser_core.types.LogLevel.roundtrip
  minga_parser_core.framing.split_packets.spec
  minga_parser_core.framing.split_commands.spec
  minga_parser_core.decode.decode_command.spec
  minga_parser_core.decode.decode_packet.spec
  minga_parser_core.state.validate_edit_deltas.spec

audit_parser_theorems_ext
  minga_parser_core.encode.encode_event.spec
  minga_parser_core.encode.encode_event_into.spec
