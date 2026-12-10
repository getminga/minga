# Add a render command

1. Edit `docs/protocol_schema.toml`.
2. Run `mix codegen` and commit the refreshed checked-in sources.
3. Fix what fails. Consumer contracts are generated in `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolConsumers.generated.swift` and `go/internal/generated/consumers.go`; opcode constants are generated in `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolOpcodes.generated.swift` and `go/internal/generated/opcodes.go`.
