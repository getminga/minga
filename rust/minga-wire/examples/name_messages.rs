//! Names every command in a captured stream of BEAM output.
//!
//! The input is the bytes the BEAM wrote to a frontend's stdin: packets, each with a 4-byte big-endian length prefix. Pass a file path, or pipe the stream in.
//!
//! ```text
//! cargo run --example name_messages -- capture.bin
//! ```

use std::io::Read;

use minga_wire::{ErrorKind, decode_command, split_commands, split_packets};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut stream = Vec::new();
    match std::env::args().nth(1) {
        Some(path) => stream = std::fs::read(path)?,
        None => {
            std::io::stdin().read_to_end(&mut stream)?;
        }
    }
    for (number, packet) in split_packets(&stream)?.into_iter().enumerate() {
        let bytes = &stream[packet.start..packet.end];
        println!("packet {number}: {} bytes", bytes.len());
        for command in split_commands(bytes)? {
            let status = match decode_command(bytes, command.start) {
                Ok(_) => "decoded".to_string(),
                Err(e) if e.kind == ErrorKind::NotDecodedYet => "not decoded yet".to_string(),
                Err(e) => format!("error: {e}"),
            };
            println!(
                "  {:>8}  0x{:02X}  {:<32}  {} bytes, {status}",
                command.start,
                command.opcode,
                command.name().unwrap_or("unknown"),
                command.end - command.start
            );
        }
    }
    Ok(())
}
