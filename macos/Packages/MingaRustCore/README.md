# MingaRustCore

Swift 6 package wrapping `rust/minga-macos-core` (`libminga_macos_core.a`) via `CMingaMacosCore`.

## Building and Testing

Generate the Swift protocol sources and build the Rust static library before running `swift test` (the differential test suite imports `MingaProtocol`, which requires generated files from `mix protocol.gen`):

```bash
mix protocol.gen
(cd rust && cargo build --locked --release -p minga-macos-core)
swift test --package-path macos/Packages/MingaRustCore
```

`Package.swift` configures linker search paths for `rust/target/release` and `rust/target/debug`, so `swift test` links `libminga_macos_core.a` directly without extra `-Xlinker` flags. If you build into a custom target directory, pass `-Xlinker -L<dir>` to `swift build` or `swift test`.
