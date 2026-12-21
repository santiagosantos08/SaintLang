# SaintLang (`saint`)

Bootstrap compiler for **SaintLang** (`.st`), implemented in Zig (`0.16.0`) — **Milestone 2 (M2) Complete**.

SaintLang is a systems & application language built around **Mutable Value Semantics (MVS)**, compile-time memory safety (no GC, no refcounting, no lifetime annotations), static lock inference, deterministic `sync` reactivity, and native compilation via Zig.

## Features Implemented (Milestones 1 & 2)

- **Multi-Phase Modular Compiler Pipeline**:
  `ModuleLoader (Lexer + Parser + Import/Cycle check) -> Type & Contract Checker -> MVS & Scratch Escape Checker -> Concurrency Analyzer -> Reactivity Analyzer -> Reachability DCE -> Zig Codegen -> zig build-exe`
- **Multi-File Modules & Reachability DCE** ([src/modules.zig](src/modules.zig), [src/dce.zig](src/dce.zig)):
  - 1 `.st` file = 1 module (`import foo`, `import foo::bar`, `std::` namespace) with circular import detection and `pub` cross-module visibility enforcement.
  - Whole-program reachability DCE from `main()` strips unused functions, structs, enums, machines, and unused runtime subsystems (`bg` runtime, scratch arena).
- **Contracts, State Machines & Typestate** ([src/checker.zig](src/checker.zig), [src/mvs.zig](src/mvs.zig)):
  - Range-bounded integers `int<min..max>` verified statically (or with `@runtime_check`), function `requires(cond)`, and `comptime assert(cond)`.
  - `machine` blocks with compile-time transition graph verification and exhaustive `match`.
  - Typestate resources (`File<Open>`, `Process<Running>`) where consuming methods (`f.close()`, `proc.wait()`) invalidate the variable at compile time.
- **Standard Library Data Structures** ([src/runtime/saint_rt.zig](src/runtime/saint_rt.zig)):
  - `List<T>`, `Map<K, V>`, `Set<T>`.
  - 64-bit generational handle-based structures (`(index: u32, gen: u32)`, stale handles return `None`): `SlotMap<T>`, `Graph<N, E>`, `Tree<T>`, `LinkedList<T>`.
  - Concurrency primitives: lock-free `RingBuffer<T, N>`, MPMC `Channel<T>`, `Atomic<T>`.
- **Structured Parallelism & Static Lock Inference** ([src/concurrency.zig](src/concurrency.zig)):
  - `parallel { ... }` and `parallel for inout item in list { ... }` with guaranteed thread join before scope exit.
  - Automatic lock inference: read-only/disjoint -> no lock; shared mutated primitives -> `Atomic<T>`; shared mutated structs -> `RwLock` / `Mutex` acquired in deterministic ascending global `lock_id` order.
  - `-Wauto-lock` CLI flag and `@warn_lock` attribute.
- **Background Tasks (`bg`), `sync`/`sync_wait`, Static Reactivity & Frame Scratch Arena** ([src/reactivity.zig](src/reactivity.zig), [src/runtime/saint_rt.zig](src/runtime/saint_rt.zig)):
  - `bg <expr>` dispatches work to background threads; `sync` (non-blocking) and `sync_wait` (0%-CPU futex sleep) commit completed results and reset the per-thread O(1) bump-pointer Frame Scratch Arena.
  - `react { ... }` static dependency graph (decoupled from any UI backend for M3 `view { ... }`) only re-executes dirty reactive units when their specific bound variables change.
  - Compile-time scratch escape checking in `mvs.zig` requires `.to_owned()` before storing scratch-allocated values into outer persistent variables.

## Building & Running Tests

Requires Zig `0.16.0`.

```bash
# Build compiler & run all unit tests
zig build && zig build test

# Run M1 + M2 positive tests (all verified with 0 leaks under DebugAllocator)
./zig-out/bin/saint run tests/hello.st
./zig-out/bin/saint run tests/cli_file_cmd.st
./zig-out/bin/saint run tests/match_exhaustive.st
./zig-out/bin/saint run tests/modules_import.st
./zig-out/bin/saint run tests/machine_valid.st
./zig-out/bin/saint run tests/contracts_range.st
./zig-out/bin/saint run tests/containers.st
./zig-out/bin/saint run tests/parallel_sum.st -Wauto-lock
./zig-out/bin/saint run tests/bg_sync_react.st

# Negative compile-time safety tests (all expected to fail compilation)
./zig-out/bin/saint check tests/match_non_exhaustive_fail.st
./zig-out/bin/saint check tests/mvs_fail_double_inout.st
./zig-out/bin/saint check tests/mvs_fail_use_after_move.st
./zig-out/bin/saint check tests/modules_private_fail.st
./zig-out/bin/saint check tests/machine_invalid_fail.st
./zig-out/bin/saint check tests/typestate_fail_use_after_close.st
./zig-out/bin/saint check tests/contracts_fail.st
```
