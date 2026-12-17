//! Checks the parser wire codecs and Port runtime through `minga_wire_fuzz::parser::check_bytes`.
#![no_main]

libfuzzer_sys::fuzz_target!(|data: &[u8]| minga_wire_fuzz::parser::check_bytes(data));
