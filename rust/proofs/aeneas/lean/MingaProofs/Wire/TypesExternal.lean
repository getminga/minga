module
public import Aeneas
@[expose] public section

/-- Decoders observe only whether UTF-8 validation failed, not the error's location or length. -/
@[rust_type "core::str::error::Utf8Error"]
def core.str.error.Utf8Error : Type := Unit
