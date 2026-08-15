---
title: "Compile-Time Optimization Tiers"
description: "Static, per-function optimization levels selected by a compile-time heuristic"
outline: [2, 3]
library: "guide"
---

# Compile-Time Optimization Tiers

Luax exposes a small set of named compile-time optimization levels so
callers can trade off bytecode size against compile cost. A "tier" means
*which compile-time passes run*, not a runtime JIT — there is
intentionally no profiling feedback loop, no OSR, no deoptimization, and
no machine-code backend.

## 1. Goals and non-goals

### Goals

- Support a small set of named optimization levels:
  `none`, `baseline`, `optimized`.
- Support two policies:
  - `fixed` — the caller explicitly chooses one level for the whole chunk.
  - `auto` — a compile-time heuristic ("semi-smart") chooses the level
    **per function**.
- Keep the existing default pipeline **byte-for-byte identical** to today's
  output. Turning the feature off or not opting in changes nothing.
- Keep every tier output a valid Lua 5.3 prototype that the existing VM
  executes identically (same observable Lua semantics).
- Keep the implementation incremental and testable, one pass at a time.

### Non-goals (v1)

- Runtime/JIT tiering, hot counters, on-stack replacement, deoptimization.
- Replacing the stack-style register allocator with linear-scan. Register
  allocation strategy is orthogonal to pass selection and is deliberately
  left unchanged.
- Cross-block dataflow analysis, CFG restructuring, dead-block elimination,
  or block merging.
- Disabling the parser's existing AST constant folding. It is cheap and
  semantically safe; `none` means "no HIR/LIR optimization passes", not a
  full `-O0`.
- Rewriting the golden bytecode baseline. The baseline tier must still pass
  the existing `golden_dump_test.dart` unchanged.

## 2. Pipeline overview

```
Source → Lexer → Parser (+ AST constant folding) → Block (AST)
       → HirBuilder → IrFunction (HIR)
       → LirBuilder → LirFunction (LIR)
       → Lua53Backend → Prototype
```

Pipeline facts that callers and pass authors need to know:

- `Compiler.compile` (`lib/src/compiler/compiler.dart`) accepts a
  `CompileOptions` and threads it through the pipeline.
- `PassPipeline` classifies every `IrFunction` once (with the configured
  heuristic under `OptPolicy.auto`, or a single level under
  `OptPolicy.fixed`), then runs the per-tier HIR pass list
  recursively over the function tree and the per-tier LIR pass list
  over each lowered subtree.
- The only optimization that runs unconditionally is AST-level constant
  folding, hard-wired in
  `lib/src/compiler/parser/exp_parser.dart` through the static `Optimizer`
  helper.
- `LirBuilder` performs stack-style register allocation and computes a
  simple last-use ordinal map for `Temp` operands across all blocks in
  emission order (`lib/src/compiler/lir/lir_builder.dart`, `_State.lower`).
- HIR `blocks` are *emission units*, not strict basic blocks. A `Goto`,
  `Break`, or `Jump` can appear before the end of a block, and the
  instructions after it are unreachable code that LIR still emits.
  Optimization passes must therefore treat control-transfer instructions
  as barriers rather than assuming the basic-block property.
- Most `IrInst` fields are `final`. Passes rewrite instructions by
  producing new instruction objects and replacing `IrBlock.insts`
  contents, not by mutating fields (the deliberate exceptions are
  `Branch.falseBlockId` and `CloseLocal.debugDelta`).
- `test/codegen/golden_dump_test.dart` pins byte-level parity for the
  current pipeline.

## 3. Concepts and defaults

### 3.1 Levels

```dart
enum OptLevel {
  /// No HIR/LIR optimization passes. Debug-friendly; still runs parser
  /// constant folding.
  none,

  /// Exactly today's pipeline. Must remain byte-for-byte identical to the
  /// pre-tiering compiler.
  baseline,

  /// Baseline plus the v1 pass set described in §8.
  optimized,
}
```

### 3.2 Policies

```dart
enum OptPolicy {
  /// Use one OptLevel for every function in the chunk.
  fixed,

  /// Classify each IrFunction with a compile-time heuristic and pick the
  /// level independently for that function.
  auto,
}
```

### 3.3 Defaults

| Setting | Default | Rationale |
|---|---|---|
| `level` | `OptLevel.baseline` | Preserves behavior and golden bytes |
| `policy` | `OptPolicy.fixed` | `auto` is an explicit opt-in |
| per-function tier in `auto` | `baseline` unless heuristic says `optimized` | Optimize only functions that look worth it |

`auto` never selects `none`. A debug build can use
`fixed` + `none` explicitly.

## 4. Source layout

New code lives under `lib/src/compiler/opt/`:

```
lib/src/compiler/opt/
├── compile_options.dart     // OptLevel, OptPolicy, TierHeuristic, CompileOptions
├── tier_heuristic.dart      // ComplexityHeuristic, FunctionMetrics, HeuristicWeights
├── pass_pipeline.dart       // tier classification + recursive HIR/LIR pass runs
├── ir_verifier.dart         // structural invariant checks (debug/test aid)
├── hir_passes/
│   ├── const_propagation_pass.dart
│   ├── move_coalescing_pass.dart
│   └── branch_simplification_pass.dart
└── lir_passes/
    └── load_nil_folding_pass.dart

lib/src/compiler/lir/
└── lir_pass.dart            // LirPass contract (lives next to LirFunction)
```

Existing files change only where the pipeline is orchestrated or the
pass abstraction is reused:

- `lib/src/compiler/compiler.dart` — accept and honor `CompileOptions`.
- `lib/src/compiler/ir/ir_pass.dart` — keep `IrPass` as the HIR pass
  contract; optionally add a matching `LirPass` contract here or in
  `lir_builder.dart`.
- `lib/src/state/lua_state_impl.dart` — forward load-time options to
  `Compiler.compile`.
- `lib/lua.dart` — export the public option types (see §5).

## 5. API surface

### 5.1 Compiler

```dart
class CompileOptions {
  final OptLevel level;
  final OptPolicy policy;

  /// Heuristic used by `OptPolicy.auto`. When null, `PassPipeline`
  /// resolves the default `ComplexityHeuristic` (kept nullable here only to
  /// avoid an import cycle between `compile_options.dart` and
  /// `tier_heuristic.dart`).
  final TierHeuristic? heuristic;

  const CompileOptions({
    this.level = OptLevel.baseline,
    this.policy = OptPolicy.fixed,
    this.heuristic,
  });

  /// Preserves today's behavior exactly.
  static const baseline = CompileOptions();

  /// Enables per-function heuristic tiering.
  static const auto = CompileOptions(policy: OptPolicy.auto);
}
```

`Compiler.compile` gains an optional named parameter with a const default,
so every existing call site remains valid:

```dart
class Compiler {
  static Prototype compile(String chunk, String chunkName,
      {CompileOptions options = CompileOptions.baseline}) {
    final ast = Parser.parse(chunk, chunkName); // unchanged in v1
    final hir = HirBuilder.build(ast);
    final pipeline = PassPipeline(options);
    pipeline.runHir(hir);
    final lir = LirBuilder.lower(hir);
    pipeline.runLir(lir);
    final proto = Lua53Backend().emitModule(lir);
    _setSource(proto, chunkName);
    return proto;
  }
}
```

### 5.2 LuaState loading

Two options are on the table; **option A is recommended**:

**Option A (recommended).** Add an optional named parameter to the load
entry points:

```dart
ThreadStatus load(Uint8List chunk, String chunkName, String? mode,
    {CompileOptions compileOptions = CompileOptions.baseline});
```

`LuaStateImpl.load` forwards `compileOptions` to `Compiler.compile`.
Callers that omit the parameter get today's behavior. This is a
source-compatible change for callers but requires external implementers of
the `LuaState` interface to adopt the new parameter.

**Option B.** Keep `load` unchanged and expose options only through
`Compiler.compile`, which is re-exported through `lib/lua.dart`. Less API
churn, but embedding users cannot select a tier through `load`/`loadfile`/
`loadstring`.

Recommendation: implement option A, and re-export `CompileOptions` from
`lib/lua.dart`.

## 6. Semi-smart tier selection (`auto` policy)

### 6.1 Requirements

The classifier must be:

- **Static and cheap** — a single O(n) walk over the HIR, no dataflow.
- **Deterministic** — same input always yields the same tier map; this is
  what makes tests stable.
- **Decoupled from the passes** — metrics are collected on the *original*
  HIR before any pass runs. If metrics were collected after passes, tier
  selection would depend on pass ordering and would be harder to reason
  about.
- **Per function** — `IrFunction.subFuncs` is already a tree, so
  classifying each node is free. Large outer functions and small leaf
  closures can take different tiers.

### 6.2 Metrics

`FunctionMetrics.collect(IrFunction fn)` walks all blocks once and counts:

| Metric | Source |
|---|---|
| `instructions` | sum of `block.insts.length` |
| `blocks` | `fn.blocks.length` |
| `backEdges` | `Jump`, `Goto`, and resolved `Branch` targets whose `targetBlockId <= currentBlock.id` (block ids increase in creation order, so a target at or before the current block is a backward edge — the cheap approximation of "loop") |
| `calls` | `Call`, `TailCall`, `TForCall` |
| `branches` | `Branch` |
| `arithBitwise` | `BinOp` with arithmetic/bitwise kinds |
| `moves` | `Move` |
| `constLoads` | `LoadConst` + `LoadBool` + `LoadNil` |

Counts are structural, so collection needs no register or liveness
information.

### 6.3 Default scoring and rules

```dart
class ComplexityHeuristic implements TierHeuristic {
  final HeuristicWeights weights;
  final int optimizeThreshold;

  /// Calibrated default. With the surface gate enabled, every
  /// surface-positive function in the calibration corpus saved bytes
  /// once optimized, so the threshold functions as a small backstop
  /// rather than the primary filter.
  static const int defaultOptimizeThreshold = 8;

  const ComplexityHeuristic({
    this.weights = const HeuristicWeights(
      instructions: 1, blocks: 2, backEdges: 8,
      calls: 3, branches: 2, arithBitwise: 1,
    ),
    this.optimizeThreshold = defaultOptimizeThreshold,
  });

  @override
  OptLevel choose(IrFunction fn) {
    final m = FunctionMetrics.collect(fn);

    // Tiny functions are not worth extra passes.
    if (m.instructions < 8) return OptLevel.baseline;

    // Functions with no const-loads, no Move candidates, and no
    // arithmetic operands cannot benefit from the v1 pass set.
    if (!m.hasOptimizationSurface) return OptLevel.baseline;

    // Loops are the clearest static "will execute a lot" signal.
    if (m.backEdges > 0 && m.instructions >= 16) {
      return OptLevel.optimized;
    }

    final score = m.instructions * weights.instructions
        + m.blocks * weights.blocks
        + m.backEdges * weights.backEdges
        + m.calls * weights.calls
        + m.branches * weights.branches
        + m.arithBitwise * weights.arithBitwise;

    return score >= optimizeThreshold ? OptLevel.optimized : OptLevel.baseline;
  }
}
```

The constants above are calibrated against the corpus, not initial
guesses. Re-run the calibration harness
(`test/perf/compiler_opt_calibration_test.dart`) after any future
change to the pass set and adjust the constants as data, not code.

### 6.4 Surface gate

[FunctionMetrics] carries two extra counters that gate the heuristic:

| Counter | Source |
|---|---|
| `constLoads` | `LoadConst` + `LoadBool` + `LoadNil` |
| `moves` | `Move` |

`hasOptimizationSurface` is `constLoads >= 2 || moves >= 2 || arithBitwise >= 2`.
The gate exists because the v1 passes are **no-ops** on functions that
contain neither a const-load to fold nor a `Move` to coalesce. Without
the gate, the calibration corpus showed:

- 13/21 functions in the test set got `optimized` for zero byte savings,
- 2/21 functions *regressed* by +9 bytes each (`local x = 1; local y = x
  + 2; return y`-style snippets have only one `LoadConst` and one
  arithmetic BinOp — the const-prop fold re-emits the const but with an
  extra pool entry, so the const-pool serializer produces a slightly
  larger prototype).

With the gate, both regressions are filtered out and every
surface-positive function in the corpus saves bytes. The threshold
value (8) becomes a small backstop rather than the primary filter.

### 6.5 Classification and pass ordering

`PassPipeline` classifies the whole tree **before** running any pass:

```dart
class PassPipeline {
  final CompileOptions options;
  final Map<IrFunction, OptLevel> _tiers = <IrFunction, OptLevel>{};

  void _classify(IrFunction fn) {
    _tiers[fn] = options.policy == OptPolicy.fixed
        ? options.level
        : options.heuristic.choose(fn);
    for (final sub in fn.subFuncs) {
      _classify(sub);
    }
  }

  void runHir(IrFunction fn) {
    _classify(fn);
    for (final sub in fn.subFuncs) {
      runHir(sub);
    }
    for (final pass in hirPassesFor(_tiers[fn]!)) {
      pass.run(fn);
    }
  }

  void runLir(LirFunction lir) {
    // LirFunction.ir is the source IrFunction; reuse the same tier map.
    for (final pass in lirPassesFor(_tiers[lir.ir]!)) {
      pass.run(lir);
    }
    for (final sub in lir.subFuncs) {
      runLir(sub);
    }
  }
}
```

Pass lists:

```dart
List<IrPass> hirPassesFor(OptLevel level) => switch (level) {
  OptLevel.none || OptLevel.baseline => const [],
  OptLevel.optimized => const [
    ConstPropagationPass(),
    MoveCoalescingPass(),
    BranchSimplificationPass(),
  ],
};

List<LirPass> lirPassesFor(OptLevel level) => switch (level) {
  OptLevel.none || OptLevel.baseline => const [],
  OptLevel.optimized => const [LoadNilFoldingPass()],
};
```

## 7. Pass contracts

Every HIR pass must satisfy these invariants; the verifier in §9 checks
them.

1. **No sub-function changes.** `fn.subFuncs`, `fn.name`, `fn.numParams`,
   `fn.isVararg`, `fn.parList`, and `fn.capturedNames` are untouched.
2. **Constants only grow.** Use `fn.internConst(value)` to add constants.
   Never remove or reorder existing pool entries (the backend serializes
   the whole list; removing entries would invalidate indices).
3. **No new temps in v1.** `Temp` ids are minted by `HirBuilder` via its
   private counter; `IrFunction` has no counter yet. v1 passes only
   replace operands with existing `Local`/`Temp`/`Const` operands and never
   create new ones. A future pass that needs fresh temps will first add a
   `nextTempId` field to `IrFunction`.
4. **Control-flow barriers and loop boundaries.** Because HIR blocks are
   emission units, a pass that scans instructions sequentially must clear
   any block-local fact map after `Return`, `TailCall`, `Jump`, `Goto`,
   `Break`, or `Branch`; code after such an instruction is unreachable and
   must not be "optimized" as if it executed. It must also clear facts at
   `NumericFor` / `LoopBack` / `IterFor` / `TForCall`: a numeric-for body
   lives in the same HIR block as its FORPREP, so a pre-loop fact is only
   true on the first iteration and must not be baked into instructions
   after the loop boundary.
5. **Const operands only where lowering accepts them.** `LirBuilder` uses
   `_resolveRK` for these positions: `BinOp.left/right`, `GetTable.key`,
   `SetTable.key/value`, `GetTabUp.key`, `SetTabUp.key/value`, and
   `Self.key`. Other operand positions resolve through `_resolveOperand`,
   which rejects `Const`. v1 propagation therefore replaces uses only in
   RK positions.
6. **Preserve side-effect and layout semantics.** Never remove or reorder
   `Call`, `TailCall`, `SetTable`, `SetTabUp`, `SetUpval`, `SetList`,
   `CloseUpvals`, `OpenLocal`, `CloseLocal`, `Label`, `Goto`, or `Return`
   in a way that changes their effect or relative order. Preserve
   `closeFromSlot` on any surviving control-flow instruction.
7. **Rewrite, don't mutate.** `IrInst` fields are final. Build a new
   instruction and replace it in the `IrBlock.insts` list. Keep the
   original `line` on replacements.

## 8. v1 pass specifications

### 8.1 `ConstPropagationPass` (HIR)

A block-local forward scan. It maintains a fact map from operand identity
(`Local.slot` / `Temp.id`) to a constant value for **definitions that occur
inside the current block**:

- `LoadConst dst, ref` records `ref.value` for `dst`.
- `LoadBool dst, v` records `v`; `LoadNil dst` records `null`.
- Any other instruction that defines operands (`Move`, `BinOp`, `UnOp`,
  `Concat`, `Len`, `GetTable`, `GetUpval`, `GetTabUp`, `Self`, `Vararg`,
  `Call.func`/`resultSlots`, `TailCall.func`, `Closure`, `NewTable`,
  `SetList.dst`, `TestSet.dst`, `IterFor`/`TForCall` generator slots, etc.)
  kills the tracked facts for its defined operands.
- `Reserve` / `ReserveLocal` / `OpenLocal` / `CloseLocal` / `Label` do not
  change facts.

Replacements, all within the same block after a recorded definition:

1. A tracked operand used in an **RK position** is replaced by
   `Const(ConstRef(fn.internConst(value), value))`.
2. A `BinOp` whose two operands are now both `Const` is folded into:
   - `LoadConst` for arithmetic/bitwise results (reusing the same fold
     semantics as the parser `Optimizer`, including `0` divisor guards and
     integer/float rules);
   - `LoadBool` for comparisons;
   - `LoadConst` of the selected operand for `and_`/`or_` under Lua
     truthiness rules.
3. A `Branch` whose condition operand has a tracked fact is replaced:
   - truthy → `Jump(trueBlockId, closeFromSlot)` when the true block is not
     the physical next block, otherwise removed;
   - falsy → `Jump(falseBlockId, closeFromSlot)`.
   The surviving jump keeps the original `closeFromSlot`.

The fact map is discarded at the end of each block and cleared after any
control-flow barrier (contract 4). Calls and table/upvalue writes do **not**
clear facts: they cannot change the value of a local slot or temp, and HIR
operands are symbolic, so there is no register-aliasing issue at this level.

This one pass is where most of the v1 benefit comes from. Example:

```text
LoadConst Local(x@0) Const(1)     ; fact: Local@0 = 1
BinOp Temp(2), add, Local(x@0), Const(2)
```

becomes:

```text
LoadConst Local(x@0) Const(1)
BinOp Temp(2), add, Const(1), Const(2)   ; operand replaced
```

and then folds to:

```text
LoadConst Local(x@0) Const(1)
LoadConst Temp(2) Const(3)               ; folded BinOp
```

### 8.2 `MoveCoalescingPass` (HIR)

Two conservative patterns only:

1. `Move dst, dst` → delete.
2. Adjacent `LoadConst src, ref` immediately followed by `Move dst, src`
   (no intervening instruction, including no `OpenLocal`/`CloseLocal`) →
   replace both with a single `LoadConst dst, ref`.
   The same pattern applies to `LoadBool`/`LoadNil` followed by `Move`.

Pattern 2 additionally requires that the loaded source has **exactly one
use** (the `Move` being folded), so removing the load cannot strand a later
use, and that `dst` was already reserved earlier in the same block, so the
register-allocation ordering is unchanged.

### 8.3 `BranchSimplificationPass` (HIR)

Handles `Branch` instructions whose condition operand is already `Const`
(for example a residual produced by a future pass, or any HIR pattern that
starts that way):

- truthy constant → `Jump` to the true block or delete if the true block is
  the fall-through block;
- falsy constant → `Jump(falseBlockId, closeFromSlot)`;
- otherwise leave unchanged.

This is a safety-net pass. `ConstPropagationPass` handles the common case
where the condition's constness is only known from a tracked fact.

### 8.4 `LoadNilFoldingPass` (LIR peephole)

Runs after lowering, on `LirBlock.insts`:

- Consecutive `LirLoadNil(a, 0)`, `LirLoadNil(a+1, 0)`, ... within the same
  block and with no intervening LIR instruction are merged into one
  `LirLoadNil(firstA, count - 1)`.
- If a run exceeds 255 registers, split at 255 (`B` is a 9-bit field; the
  register allocator already rejects more than 255 registers).
- The merged instruction keeps the first instruction's line, and the
  parallel `LirBlock.lineNums` list is rebuilt with the same rule.
- Debug markers (`LirOpenLocal`/`LirCloseLocal`) are separate instructions,
  so they naturally prevent merging across them.

This fixes the behavior documented in `compiler-ir.md`: `LirBuilder`
currently emits `B=0` per nil, and consecutive-nil folding is an explicit
planned peephole. The pass is only enabled for the `optimized` tier, so the
baseline golden output is untouched.

## 9. IR verifier

Add `IrVerifier` under `lib/src/compiler/opt/`. It is not a production
optimization; it runs in tests and can be enabled by a debug flag.

Checks:

- block ids are unique and in `[0, blocks.length)`;
- every `Local.slot` is in `[0, fn.locals.length)`;
- every `LocalSlot.endEmit >= startEmit`;
- every `Temp.id >= 0` and every `Const.poolIdx` is `null` only on the
  documented placeholder positions (`Return` with `n == 0`, null-key/array
  placeholder operands in `HirBuilder`), otherwise `< fn.consts.length`;
- `Goto.targetBlockId >= 0` after building; `Branch.falseBlockId >= 0`
  after building; `Jump.targetBlockId >= 0`;
- no `Break` remains after `HirBuilder.build`;
- `resultSlots` lists do not overlap their owning operand;
- `OpenLocal`/`CloseLocal` slots exist and open/close pairs are balanced
  per block;
- `subFuncs` are not modified by passes (identity check against a snapshot
  taken before the pipeline runs).

Run the verifier before lowering in every tier test and after each
individual pass in pass unit tests.

## 10. Testing strategy

### 10.1 Existing suites must stay green

- `dart test` (full suite).
- `test/codegen/golden_dump_test.dart` unchanged — this is the regression
  net for "baseline is byte-identical".
- `dart analyze` with zero issues, `dart format .`.

### 10.2 New tests

| Test | Purpose |
|---|---|
| `test/compiler/opt_tier_test.dart` | `FunctionMetrics` counts and `ComplexityHeuristic` decisions on hand-built HIR fixtures (small, loop, call-heavy) |
| `test/compiler/opt_pipeline_test.dart` | `fixed` + each level compiles and runs a behavior corpus; `auto` produces a valid prototype |
| `test/compiler/opt_behavior_equivalence_test.dart` | The same Lua snippets (`arith`, `and/or`, closures, loops, `goto`, varargs, table constructors, async) produce identical observable results under `none`, `baseline`, `optimized`, and `auto` |
| `test/compiler/opt_pass_test.dart` | Per-pass unit tests: patterns that must fold and patterns that must be left alone (metamethod-visible operations, `0` divisors, `goto` with `closeFromSlot`) |
| `test/compiler/opt_golden_test.dart` | Optional per-tier golden bytecodes. The existing baseline golden stays authoritative; `optimized`/`none` goldens record *intended* differences and catch accidental pass drift |
| `test/perf/compiler_opt_tier_perf_test.dart` | Compile-time benchmarks: `baseline` vs `optimized` and `baseline` vs `auto`, plus a pre-flight report of per-script auto tier decisions and serialized prototype sizes (calibration input for the heuristic thresholds) |
| `test/codegen/goto_torture` under `auto` | Stress control-flow and upvalue-close edge cases through the optimized tier |

The behavior-equivalence corpus should include operations that are easy to
break: `//` and `%` with zero, integer overflow at the 64-bit boundary,
NaN comparisons, `and`/`or` returning operand *values* rather than
booleans, and `__index`/`__newindex` metamethod calls through table
accesses.

## 11. Risks and mitigations

| Risk | Mitigation |
|---|---|
| A pass changes Lua semantics (metamethods, NaN, integer/float, multi-returns) | v1 folds only what the parser `Optimizer` already folds or what is value-preserving by construction; behavior-equivalence corpus covers the tricky cases |
| Passes break the legacy register-layout assumptions | v1 passes never create temps, never reorder side effects, and preserve `Reserve`/`ReserveLocal`/`CloseLocal` markers; register allocation is untouched |
| Passes corrupt debug info (`LocVar` ranges) | Passes keep `OpenLocal`/`CloseLocal` in place and use original line numbers; debug-sensitive tests run under every tier |
| `auto` picks the wrong tier and makes compilation slower | Classifier is cheap and thresholds are configurable; calibration step in §6.3 before enabling `auto` in examples |
| Pass rewrites invalidate golden output | `optimized`/`none` have their own goldens; the baseline golden is never regenerated for tier work |
| Public `load` API change breaks implementers | Optional named parameter with a default keeps callers source-compatible; if that is unacceptable, fall back to option B in §5.2 |
| HIR "blocks" are not true basic blocks | Pass contract 4 mandates control-flow barriers and the verifier checks terminal-adjacent invariants; no pass assumes basic-block semantics |

## 12. Open questions for review

1. **API shape:** option A (optional `compileOptions` on `load`) or
   option B (`Compiler.compile` only) from §5.2?
2. **Defaults:** keep `fixed` + `baseline` as the default (recommended),
   or make `auto` the default later once callers have collected
   enough evidence that the heuristic pays for itself?
3. **v1 pass set:** is the conservative set
   (const propagation + move coalescing + branch simplification +
   LOADNIL peephole) the right scope, or should `LoadNilFoldingPass` be
   deferred to v2?
4. **`none` semantics:** keep parser constant folding always on in v1
   (recommended), or also add a `foldConstants` switch to the parser so
   `none` is a true `-O0`?
5. **Thresholds:** the calibrated defaults are `gate + threshold = 8`.
   Re-run the calibration harness
   (`test/perf/compiler_opt_calibration_test.dart`) after any future
   change to the v1 pass set and adjust the constants as data, not code.
