#![forbid(unsafe_code)]

use std::env;
use std::io;
use std::process;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let stdin = io::stdin();
    let mut out = io::stdout();
    let stderr = io::stderr();
    let mut err_out = stderr.lock();
    let code = minga_mcp::cli::run(&args, stdin.lock(), &mut out, &mut err_out);
    process::exit(code);
}
