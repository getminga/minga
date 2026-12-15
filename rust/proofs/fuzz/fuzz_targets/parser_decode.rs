//! The cargo-fuzz entry point for `minga-parser-core`. Everything it checks is in `minga_wire_fuzz::parser::check_bytes`.
#![no_main]

libfuzzer_sys::fuzz_target!(|data: &[u8]| minga_wire_fuzz::parser::check_bytes(data));
