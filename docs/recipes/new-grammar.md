# Add a tree-sitter grammar

Compile a grammar into the parser so every frontend gets the same syntax analysis. Start with the grammar source and a query that matches that exact grammar version.

1. Vendor the grammar's `src/` directory under `rust/minga-treesitter-sys/vendor/grammars/`, in a directory named for the language. Include `parser.c` and `scanner.c` when required. Add a `VERSION` file with the upstream git tag or commit hash.
2. Add `highlights.scm` under the language's directory in `priv/queries/`. Start with the upstream query and use Minga's supported captures: `keyword`, `string`, `comment`, `function`, `type`, `number`, `operator`, `punctuation`, `variable`, `constant`, `property`, `tag`, `attribute`, `namespace`, `label`, and `special`.
3. Add a `GrammarSpec` entry to the `GRAMMARS` array in `rust/minga-treesitter-sys/build.rs`. Set `has_scanner: true` when the grammar has `scanner.c`.
4. Add the `extern "C"` `fn tree_sitter_<language>()` declaration and entries in `BUILTIN_LANGUAGES` and `builtin_language` in `rust/minga-treesitter-sys/src/languages.rs`.
5. For a new filetype, add extension and filename mappings in `lib/minga/language/filetype.ex` so the BEAM sends the correct language name. Follow the existing language definitions under `lib/minga/language/`.

From the repository root, compile every shipped query against its grammar and verify filetype detection. Run `mix codegen` first only if you changed a generator input such as `config/language_aliases.json`.

```bash
(cd rust && cargo clippy --locked --workspace --all-targets -- -D warnings && cargo test --locked -p minga-treesitter-sys -p minga-parser)
mix test.debug test/minga/language/filetype_test.exs
```

Query compilation tests run under `cargo test --locked -p minga-treesitter-sys -p minga-parser`. See the [Rust guide](../../rust/AGENTS.md) for workspace conventions.
