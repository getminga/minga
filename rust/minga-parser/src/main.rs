//! Minga parser process: tree-sitter parsing and highlighting over Packet4 stdin/stdout Port I/O.

use std::io;
use std::panic;
use std::process::ExitCode;

use minga_parser::port::{ParserRuntime, PortError, StreamSink, emit_panic_log_to_stdout};

fn main() -> ExitCode {
    panic::set_hook(Box::new(|info| {
        emit_panic_log_to_stdout(&format!("minga-parser panic: {info}"));
    }));

    let mut runtime = ParserRuntime::new();
    let stdin = io::stdin().lock();
    let stdout = io::stdout();
    let mut sink = StreamSink::new(stdout.lock());

    match runtime.run_stream(stdin, &mut sink) {
        Ok(()) => ExitCode::SUCCESS,
        Err(PortError::FrameTooLarge { .. }) => ExitCode::from(1),
        Err(PortError::Io(_)) => ExitCode::from(1),
    }
}
