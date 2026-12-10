//! The cargo-fuzz entry point. Everything it checks is in `minga_wire_fuzz::check_bytes`.
#![no_main]

libfuzzer_sys::fuzz_target!(|data: &[u8]| minga_wire_fuzz::check_bytes(data));
