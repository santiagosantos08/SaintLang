# SaintLang (`saint`)

Bootstrap compiler for **SaintLang** (`.st`), implemented in Zig (`0.16.0`) — Milestone 1 (M1).

SaintLang is a systems & application language built around **Mutable Value Semantics (MVS)**, compile-time memory safety (no GC, no refcounting, no lifetime annotations), exhaustive matching, and native compilation via Zig.

## Features Implemented (Milestone 1)

- **Clean Multi-Phase Compiler Architecture**:
  `Lexer -> Parser -> Arena AST -> Type & Exhaustive Match Checker -> MVS Safety Checker -> Zig Codegen -> zig build-exe`
  (Designed so M2–M4 features and M4 whole-program DCE plug cleanly between Semantic/MVS and Codegen.)
- **Lexer (`src/lexer.zig`, `src/token.zig`)**: Nestable `/* ... */` comments, `//` line comments, Automatic Semicolon Insertion (ASI), and all M2–M4 keywords reserved up front.
- **Parser (`src/parser.zig`, `src/ast.zig`)**: Recursive-descent declarations/statements + Pratt expression parser, arena-allocated AST with `Span` on every node, and `StructInit` disambiguation in control-flow conditions.
- **Type System & Checker (`src/types.zig`, `src/checker.zig`)**:
  - Primitives (`i8`..`i64`, `u8`..`u64`, `int`, `f32`, `f64`, `bool`, `char`, `string`), `struct`, `enum`, `List<T>`, `Option<T>`, `Result<T, E>`, `File`, `Cmd`, `CmdOutput`.
  - Exhaustive `match` checking on `enum`, `Option`, `Result`, `bool`, and primitives.
  - `?` error/option propagation validation.
  - Recursive default values (`Type::default()`, `@default` enum variants, `-Wimplicit-default` warning).
  - Immutable `let` enforcement.
- **MVS Safety Pass (`src/mvs.zig`)**:
  - Move tracking across blocks, branches, and loops with use-after-move detection and reassignment recovery.
  - Call-site Law of Exclusivity enforcement (rejects double `inout`, `let`+`inout`, and dynamic index aliasing; allows disjoint struct fields and distinct constant indices).
- **Zig Codegen & Runtime (`src/codegen_zig.zig`, `src/runtime/saint_rt.zig`)**:
  - Emits standalone `.saint-cache/main.zig` + `.saint-cache/saint_rt.zig` and invokes `zig build-exe`.
  - Hidden runtime allocator (`DebugAllocator` with leak checking in debug mode, `c_allocator`/`smp_allocator` in release).
  - Built-in `SaintList`, `SaintString`, `SaintOption`, `SaintResult`, `SaintFile`, `SaintCmd` (shell-free process execution + `.pipe()`), and `print`.

## Building & Usage

Requires Zig `0.16.0`.

```bash
# Build the saint compiler
zig build

# Run compiler unit tests
zig build test

# Run a SaintLang program
./zig-out/bin/saint run tests/hello.st

# Build a standalone native binary
./zig-out/bin/saint build tests/hello.st -o hello
./hello

# Type-check and MVS-check only
./zig-out/bin/saint check tests/cli_file_cmd.st
```

## M1 Acceptance Tests

```bash
./zig-out/bin/saint run tests/hello.st
./zig-out/bin/saint run tests/cli_file_cmd.st
./zig-out/bin/saint run tests/match_exhaustive.st
./zig-out/bin/saint check tests/match_non_exhaustive_fail.st   # expected compile error
./zig-out/bin/saint check tests/mvs_fail_double_inout.st       # expected compile error
./zig-out/bin/saint check tests/mvs_fail_use_after_move.st     # expected compile error
```
