# Add a render command

1. Edit `docs/protocol_schema.toml`.
2. Run `mix codegen` and commit the refreshed checked-in sources.
3. Fix what fails. Consumer contracts are generated in `go/internal/generated/consumers.go`, and Rust generates a `Command` variant for every opcode in `rust/minga-wire/src/generated/command.rs`, so an opcode without a decoder fails `cargo build`. Opcode constants are generated in `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolOpcodes.generated.swift` and `go/internal/generated/opcodes.go`. The macOS app decodes through the shared Rust core (`rust/minga-macos-core`), so a command macOS reads needs no Swift decoder: commit it in the core and read it from the core's snapshot.
