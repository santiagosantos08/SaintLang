# SaintLang (`saint`)

Bootstrap compiler for **SaintLang** (`.st`), implemented in Zig (`0.16.0`) — **Milestones 1, 2 & 3 Complete**.

SaintLang is a systems, CLI, desktop, and game programming language built around **Mutable Value Semantics (MVS)**, compile-time memory safety (no GC, no refcounting, no lifetime annotations), static lock inference, deterministic `sync` reactivity, zero-bloat whole-program DCE, and native compilation via Zig.

## Features Implemented (Milestones 1–3)

- **Clean Multi-Phase Compiler Architecture** (M4 self-hosting ready):
  `ModuleLoader (Lexer + Parser + Import/Cycle check) -> Type & Contract Checker -> MVS & Scratch Escape Checker -> Concurrency Analyzer -> Reactivity Analyzer -> Reachability DCE -> Zig Codegen -> zig build-exe`
- **Multi-File Modules & Zero-Bloat Reachability DCE** ([src/modules.zig](src/modules.zig), [src/dce.zig](src/dce.zig)):
  - 1 `.st` file = 1 module with `pub` cross-module visibility and circular import detection.
  - Whole-program reachability DCE from `main()` strips unused functions, types, C libraries, and runtime subsystems — a pure CLI binary links **zero** UI, SDL3, audio, or networking code.
- **Contracts, State Machines & Typestate** ([src/checker.zig](src/checker.zig), [src/mvs.zig](src/mvs.zig)):
  - `int<min..max>` static range verification + `@runtime_check`, `requires(cond)`, `comptime assert(cond)`.
  - `machine` blocks with compile-time transition validation and exhaustive `match`.
  - Typestate resources (`File<Open>`, `Process<Running>`, `TcpStream<Connected>`, `AudioStream<Running>`) rejecting use-after-close/wait/stop at compile time.
- **FFI (`extern "C"`), `raw_ptr<T>`, `unsafe`, and `@export_c`**:
  - `extern "C" library("name") { fn ... }` with DCE-gated `-l<name>` linking.
  - `raw_ptr<T>` dereferencing (`*p`), pointer arithmetic, and extern calls restricted to `unsafe { ... }` blocks.
  - `@export_c` emits C-ABI `export fn ... callconv(.c)` callbacks.
- **Compile-Time CLI Parsing (`@cli` / `@arg`)**:
  - Generates zero-overhead `Struct::parse()` with short/long flags, positional arguments, defaults, `--help`, and `--version`.
- **Standard Library Containers, Networking & Audio**:
  - `List`, `Map`, `Set`, 64-bit generational handle `SlotMap`, `Graph`, `Tree`, `LinkedList`, lock-free `RingBuffer<T, N>`, MPMC `Channel<T>`, `Atomic<T>` ([src/runtime/saint_rt.zig](src/runtime/saint_rt.zig)).
  - DCE-gated networking (`TcpListener`, `TcpStream<Connected>`, `UdpSocket`, `http_get`, `http_post`) ([src/runtime/saint_net.zig](src/runtime/saint_net.zig)).
  - DCE-gated low-latency `AudioStream<Running>` fed exclusively via lock-free `RingBuffer<f32, N>` with headless/null fallback ([src/runtime/saint_audio.zig](src/runtime/saint_audio.zig)).
- **Structured Parallelism, `bg`/`sync`/`react`, Reactive `view` UI & Accessibility**:
  - `parallel { ... }` & `parallel for inout` with static lock inference, deterministic ascending global `lock_id` acquisition, and `-Wauto-lock` / `@warn_lock` ([src/concurrency.zig](src/concurrency.zig)).
  - `bg <expr>`, `sync`, `sync_wait` (0%-CPU futex sleep), Frame Scratch Arena (O(1) reset at `sync` + escape check), and UI-agnostic static dependency graph ([src/reactivity.zig](src/reactivity.zig)).
  - `window(...)` & `view { ... }` with required `key` on dynamic loops, `@a11y(role, label)`, 2-pass layout engine (measure -> draw), built-in Accessibility Tree with C-ABI bridge hook, and headless CI renderer ([src/runtime/saint_ui.zig](src/runtime/saint_ui.zig)).
- **Package Manager (`pkg.toml`, `pkg.lock`)** ([src/pkg.zig](src/pkg.zig)):
  - `saint new <name> [--cli | --app | --lib]`, `saint add <name> --path <dir> | --git <url>`, `saint test` (parallel `@test` runner), and zero-arg `saint build` / `saint run`.

## Building & Running Tests

Requires Zig `0.16.0`.

```bash
# Build compiler & run all unit tests (including DCE & pkg.toml tests)
zig build && zig build test

# Run M1–M3 acceptance tests (0 leaks verified under DebugAllocator)
./zig-out/bin/saint run tests/hello.st
./zig-out/bin/saint run tests/cli_file_cmd.st
./zig-out/bin/saint run tests/match_exhaustive.st
./zig-out/bin/saint run tests/modules_import.st
./zig-out/bin/saint run tests/machine_valid.st
./zig-out/bin/saint run tests/contracts_range.st
./zig-out/bin/saint run tests/containers.st
./zig-out/bin/saint run tests/parallel_sum.st -Wauto-lock
./zig-out/bin/saint run tests/bg_sync_react.st
./zig-out/bin/saint run tests/ffi_c.st
./zig-out/bin/saint run tests/cli_args.st -- -o report.txt --count 7 data.csv
./zig-out/bin/saint run tests/net_tcp_loopback.st
./zig-out/bin/saint run tests/audio_ringbuffer.st
SAINT_HEADLESS=1 ./zig-out/bin/saint run tests/ui_view_headless.st --headless
./zig-out/bin/saint test tests/pkg_and_test.st
```
