# Repository Guidelines

## Project Overview

**luax** (LuaDardo Plus fork) is a Lua 5.3 virtual machine implemented in pure Dart. It is a maintained fork that adds async function support, goto/label syntax, an exposed parser/AST for static analysis, web platform compatibility, an incremental garbage collector, a bidirectional Dart/Lua event system, and compile-time optimization tiers.

## Project Structure

```
lib/
├── lua.dart              # Main entry point — exports public API
├── lua_parser.dart       # Parser & AST surface for static analysis tools
├── debug.dart            # Debug utilities (LuaStateDebug extension with printStack)
└── src/
    ├── api/              # Core Lua API definitions (LuaState, BasicAPI, AuxLib, Type, Coroutine, Debug, VM)
    ├── binchunk/         # Binary chunk parsing and serialization
    ├── compiler/         # Lexer, Parser, AST, and the HIR/LIR code-generation pipeline
    │   ├── ast/          # AST node types (Block, Exp, Stat, Node)
    │   ├── backend/      # Lua53Backend — encodes LIR as Lua 5.3 Prototypes
    │   ├── builder/      # HirBuilder — AST → HIR (scope tracking, ExpHelper)
    │   ├── ir/           # HIR data structures (IrFunction, IrInst, IrOperand) + pass framework
    │   ├── lexer/        # Lexer (CharSequence, Token)
    │   ├── lir/          # LirBuilder — HIR → LIR lowering, register allocation, upvalue resolution
    │   ├── opt/          # CompileOptions, OptLevel/OptPolicy, tier heuristic, HIR/LIR passes, IR verifier
    │   └── parser/       # Parser (BlockParser, ExpParser, PrefixExpParser, StatParser, Optimizer)
    ├── event/            # EventBus — unified Dart/Lua event dispatch
    ├── gc/               # Incremental garbage collector (LuaGarbageCollector, GC objects, weak tables)
    ├── number/           # Numeric helpers (LuaMath, LuaNumber)
    ├── platform/         # Platform abstraction (platform.dart, platform_io.dart, platform_web.dart)
    ├── state/            # VM state (LuaStateImpl, LuaStack, LuaTable, Closure, UpvalueHolder, LuaValue, Userdata, Arithmetic, Comparison, LuaError)
    ├── stdlib/           # Standard libraries (Basic, Math, OS, String, Table, Coroutine, Package, LuaPattern, UTF-8, Event, Constants)
    ├── types/            # Types (Exceptions)
    └── vm/               # VM instructions and opcodes (Instruction, Instructions, Opcodes, FPB)
```

## Test Structure

```
test/
├── async/        # Async function tests
├── bugfix/       # Bug fix regression tests (issues_test, issue13_gsub, chunkid, fn_map_duplicate_ref_leak, hex_float_parsing, shrink_array_hole)
├── codegen/      # goto/label tests (goto_label, goto_gremlin, goto_torture) + golden bytecode dumps (golden_dump_test)
├── compiler/     # HIR/LIR pipeline & optimization tier tests (ir_migration, proto_structure, opt_tier, opt_pipeline, opt_pass)
├── coroutine/    # Coroutine tests
├── event/        # Event system tests
├── gc/           # Incremental GC tests (gc_test, gc_incremental, gc_tricolor, gc_weak_table)
├── module/       # Module loading tests + Lua fixtures (*.lua)
├── perf/         # Performance benchmarks (lexer, stat_parser, fixed_stack, string_format, gc, compiler opt tiers)
├── platform/     # Platform abstraction tests
├── state/        # Numeric handling tests
└── stdlib/       # Standard library tests (basic, math, string, table, os, pattern, utf8, glados property tests)
```

## Build and Test Commands

| Command | Purpose |
|---|---|
| `dart pub get` | Install dependencies |
| `dart run example/example.dart` | Run example |
| `dart test` | Full test suite |
| `dart test test/stdlib` | Standard library tests only |
| `dart test test/codegen` | goto/label codegen tests only |
| `dart test test/compiler` | Compiler pipeline & optimization tier tests |
| `dart test test/gc` | Garbage collector tests |
| `dart test test/event` | Event system tests |
| `dart test test/async` | Async function tests only |
| `dart test test/bugfix` | Bug fix regression tests only |
| `dart test test/perf` | Performance benchmarks |
| `dart analyze` | Static analysis (must pass with zero issues) |

## Key Conventions

### SDK and Language

- **Dart SDK**: `>=3.0.0 <4.0.0` — null safety is enabled by default.
- All code must be null-safe. No legacy opt-out.

### Formatting

- Run `dart format .` before committing.
- Use 2-space indentation (Dart default).

### Naming

| Element | Convention |
|---|---|
| Types (classes, enums, mixins, typedefs) | `UpperCamelCase` |
| Variables, functions, parameters | `lowerCamelCase` |
| Filenames | `snake_case.dart` |

### API Design

- The public API surface in `lib/` is kept small and documented.
- All implementation code lives under `lib/src/` and is not part of the public contract.
- When adding features, prefer extending existing classes or adding to `lib/src/` and re-exporting through `lib/lua.dart` if public.

### Testing

- Tests use `package:test` for assertions and structure.
- Property-based tests use `package:glados` (see `test/stdlib/` for examples).
- goto/label codegen has dedicated stress tests in `test/codegen/` (`goto_torture`).
- Regression tests for bug fixes go in `test/bugfix/` and reference the issue number.

### Commit Messages

Format: `<type>: <description>`

Supported types: `fix`, `feat`, `docs`, `test`, `refactor`, `perf`, `chore`.

Example: `fix: correct upvalue capture in nested closures`

## Dependencies

| Package | Source | Notes |
|---|---|---|
| `dart_sprintf` | Git (NaivG fork) | Lua-compatible string formatting |
| `glados` | pub.dev | Property-based testing (dev) |
| `lints` | ^4.0.0 | Lint rules (dev) |
| `test` | ^1.25.0 | Test framework (dev) |
| `vm_service` | ^15.2.0 | VM service for perf profiling (dev) |

## Common Tasks

### Adding a new standard library function

1. Implement in the appropriate file under `lib/src/stdlib/`.
2. Register it in the library's open function.
3. Add tests under `test/stdlib/`.
4. Run `dart test test/stdlib` and `dart analyze`.

### Fixing a bug

1. Add a regression test in `test/bugfix/` that reproduces the issue.
2. Fix the bug in the relevant `lib/src/` module.
3. Run `dart test` to confirm no regressions.
4. Run `dart analyze`.

### Adding goto/label or parser features

1. Work in `lib/src/compiler/parser/` and the HIR/LIR pipeline under
   `lib/src/compiler/builder/`, `lib/src/compiler/ir/`,
   `lib/src/compiler/lir/`, and `lib/src/compiler/backend/` as needed.
2. Update AST nodes in `lib/src/compiler/ast/` if needed.
3. Add tests in `test/codegen/` — include edge cases and stress tests.
4. Verify with `dart test test/codegen`.

### Adding an optimization pass

1. HIR passes live in `lib/src/compiler/opt/hir_passes/`, LIR passes in
   `lib/src/compiler/opt/lir_passes/` — register them in `pass_pipeline.dart`.
2. New passes must preserve baseline byte-for-byte parity; verify with
   `test/codegen/golden_dump_test.dart` and the tier equivalence tests under
   `test/compiler/`.
3. Run `dart test test/compiler` and `dart analyze`.

### Adding async function support

1. Extend the relevant API in `lib/src/api/`.
2. Add tests in `test/async/`.
3. Ensure `dart test` passes.

## Reminders

- Always run `dart analyze` before committing — zero warnings expected.
- Always run `dart format .` before committing.
- Do not modify `pubspec.yaml` dependencies without discussion.
- When in doubt, check existing patterns in `lib/src/` and mirror them.
