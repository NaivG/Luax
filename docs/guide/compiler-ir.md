---
title: "Compiler IR Pipeline"
description: "HIR and LIR — the two-stage intermediate representation between the Lua AST and Lua 5.3 bytecode"
outline: [2, 3]
library: "guide"
---

# Compiler IR Pipeline

This page documents the intermediate-representation (IR) pipeline introduced in
the compiler migration that replaced the monolithic legacy code generator.
It is aimed at VM contributors who work in `lib/src/compiler/`; embedding Luax
does not require any of this.

Luax compiles a Lua chunk in five stages:

```
 Source String
      │  Lexer
      ▼
   Tokens
      │  Parser (+ constant folding)
      ▼
    Block (AST)
      │  HirBuilder
      ▼
  IrFunction (HIR)
      │  LirBuilder
      ▼
  LirFunction (LIR)
      │  Lua53Backend
      ▼
   Prototype (Lua 5.3 bytecode)
```

## Why two IRs?

The legacy code generator (`CodeGen` → `FuncInfo` → `Fi2Proto`) walked the AST
and emitted bytecode in one pass. The replacement splits that into two
representations with a separate backend:

- **HIR** (`lib/src/compiler/ir/`) is *semantic*. Instructions operate on
  symbolic operands (`Local`, `Upval`, `Const`, `Temp`), are grouped into basic
  blocks, and are deliberately decoupled from Lua 5.3 instruction encoding.
  One HIR instruction may lower to several LIR instructions.
- **LIR** (`lib/src/compiler/lir/`) is *bytecode-shaped*. Every instruction is
  near 1:1 with a Lua 5.3 opcode, and all operands are concrete register
  numbers, constant-pool indices, or upvalue indices.
- **The backend** (`lib/src/compiler/backend/`) is the only layer that knows
  how to serialize a `Prototype`. Encoding choices such as `LOADK` vs
  `LOADKX`, `CALL` vs `ACALL`, and the test-and-skip form of comparisons are
  deferred to the LIR builder and backend.

The separation keeps an optimization/pass seam (`IrPass`) between HIR and LIR
and makes the IR reusable by non-Lua-5.3 backends later.

**Phase A of the migration prioritizes byte-for-byte parity with the legacy
code generator.** The register allocator is therefore still a stack-style
bump allocator that reproduces the legacy `FuncInfo.allocReg` ordering rather
than a linear-scan allocator. Linear-scan allocation and real optimization
passes are planned follow-ups.

## Source layout

| Path | Responsibility |
|---|---|
| `lib/src/compiler/compiler.dart` | Orchestrates `HirBuilder` → `LirBuilder` → `Lua53Backend` |
| `lib/src/compiler/builder/hir_builder.dart` | AST → HIR construction |
| `lib/src/compiler/builder/scope.dart` | Lexical scopes, pending gotos, and label shadowing |
| `lib/src/compiler/builder/exp_helper.dart` | Pure AST utilities migrated from the legacy expression helper |
| `lib/src/compiler/ir/ir_function.dart` | `IrFunction`, `IrBlock`, `LocalSlot` |
| `lib/src/compiler/ir/ir_inst.dart` | The sealed `IrInst` family |
| `lib/src/compiler/ir/ir_operand.dart` | The sealed `IrOperand` family |
| `lib/src/compiler/ir/ir_pass.dart` | `IrPass` / `PassManager` pass framework |
| `lib/src/compiler/lir/lir_builder.dart` | HIR → LIR lowering, register allocation, constant/upvalue resolution |
| `lib/src/compiler/backend/lua53_backend.dart` | LIR → `Prototype` encoding and jump patching |

The files live under `lib/src/`, so none of this is public API.

## HIR — semantic intermediate representation

### Functions, blocks, locals, constants

`IrFunction` is a single Lua function in HIR form:

- `blocks` — basic blocks in emission order; block `0` is the entry block and
  each block has a monotonically increasing `id`.
- `subFuncs` — nested `IrFunction`s in declaration order.
- `locals` — `LocalSlot` entries in declaration order. Each slot has a source
  name, a lexical slot id, and an instruction-ordinal lifetime
  (`startEmit` inclusive, `endEmit` exclusive).
- `capturedNames` — names from *enclosing* functions captured by this function
  or one of its descendants. It drives upvalue resolution at LIR time.
- `capturedLocals` — the defining `LocalSlot` for each captured name, recorded
  where the closure was built. This disambiguates shadowed same-name locals,
  since a later lookup by name alone could select the wrong scope.
- `consts` — the constant pool in insertion order, deduplicated by equality
  through `internConst`. Integer and float constants are interned in separate
  maps so `1` and `1.0` remain distinct Lua values.

`IrBlock` is just a list of `IrInst`s; each instruction carries its source
line number.

### Operands

`IrOperand` is a sealed family. Operands are symbolic: physical registers
and upvalue indices are assigned later by the LIR builder, while
constant-pool indices are interned at HIR-build time.

| Operand | Meaning |
|---|---|
| `Local(name, slot)` | A local variable. `slot` is the lexical slot id assigned at HIR-build time. LIR never re-resolves a local by name because nested scopes reuse names such as `(for index)`. |
| `Upval(name)` | A closure-captured variable, keyed by source name. Resolved to a prototype upvalue index during LIR lowering. |
| `Const(ref)` | A reference into `IrFunction.consts` via `ConstRef(poolIdx, value)`. |
| `Temp(id)` | A short-lived subexpression temporary with no local-variable home. |
| `BlockRef(id)` / `LabelRef(name)` | Declared for future use; the current builder encodes targets as plain `int` block ids on control-flow instructions. |

`ConstRef.poolIdx` is interned when the builder creates the reference; LIR
rejects a `null` index, which only ever occurs on placeholder operands that
are never resolved (for example the operand of a zero-value `Return`).

### Instruction set

HIR op granularity is semantic, not encoding-level. The main categories:

**Materialization**

- `Reserve dst` / `ReserveLocal slot` — claim a register without emitting
  bytecode. These markers reproduce the legacy code generator's allocation
  ordering (for example, a call's result register is reserved *before* its
  prefix is evaluated).
- `LoadConst dst, ref` — load from the constant pool.
- `LoadNil dst` / `LoadBool dst, value` — nil and boolean literals.
- `Move dst, src` — register copy.
- `Closure dst, subFuncId` — create a closure over `subFuncs[subFuncId]`.
- `NewTable dst, nArr, nRec` — table constructor allocation.

**Computation**

- `BinOp dst, kind, left, right` — arithmetic, bitwise, and comparison
  operators (`BinOpKind`).
- `UnOp dst, kind, src` — `not`, unary minus, bitwise not, and length
  (`UnOpKind` includes `len`).
- `Concat dst, srcs` — concatenation of sequential source operands.
- `Len dst, src` — a dedicated length instruction whose lowering exists, but
  `HirBuilder` currently emits length through `UnOp` instead.

**Access**

- `GetTable` / `SetTable` — indexed access through a register-resident table.
- `GetUpval` / `SetUpval` — named upvalue access.
- `GetTabUp` / `SetTabUp` — indexed access through a named upvalue (used for
  `_ENV`-based globals).
- `Self dst, src, key` — evaluate `src[key]` into `dst` and `dst+1` for
  method calls.

**Calls, returns, and varargs**

- `Call func, nArgs, nRet, kind` — `kind` is `CallKind.sync` or
  `CallKind.async` (an `await` expression); `hasSelf` marks `obj:name(...)`
  calls; `resultSlots` are multi-assign targets beyond the func register.
- `TailCall func, nArgs` — a `return f(...)` tail call.
- `Return dst, n` — `n == -1` means multi-return.
- `Vararg dst, n` — materialize `...`.

**Constructors**

- `SetList dst, count, chunk, elements` — flush array-constructor elements
  into `dst`. For a normal chunked flush (`count > 0`) the LIR builder moves
  the element temps into `R(dst+1)...` first; `count == 0` is the
  `SETLIST B=0` multi-value form, whose register layout is preserved by the
  HIR builder keeping the preceding element temps live until the flush.

**Control flow**

- `NumericFor base` / `LoopBack base` — the FORPREP and FORLOOP halves of a
  numeric `for`.
- `IterFor generator, nResults, blockId` / `TForCall generator, nResults` —
  the TFORLOOP and TFORCALL halves of a generic `for`.
- `Branch cond, trueBlockId, falseBlockId` — the true path falls through into
  the block that immediately follows; the false path is an explicit JMP whose
  block id is patched once the exit block exists.
- `Jump targetBlockId` — unconditional jump.
- `Break` — a `break` statement; replaced with a `Jump` to the enclosing
  loop's exit block when that scope closes.
- `Goto labelName, targetBlockId, closeFromSlot` — a resolved `goto`; the
  LIR builder encodes `closeFromSlot` in the JMP A field so the VM closes
  open upvalues while taking the jump.
- `TestSet dst, src, c` — materialization of `and` / `or` short-circuit
  values (TESTSET).
- `CloseUpvals fromSlot` — upvalue-close marker, lowered to a fixed `JMP` to
  the next instruction with the A field set.
- `Label name` — declared for future use; the builder currently models labels
  as block boundaries only.

**Debug markers**

- `OpenLocal name, slot` / `CloseLocal slot` — record LocVar start/end PCs.
  `CloseLocal.debugDelta` emulates the legacy `fixEndPC` adjustments for
  loop-variable debug ranges.

### How `HirBuilder` produces HIR

`HirBuilder.build` walks the AST depth-first, matching the emission order of
the legacy `processExp` walk. A few behaviors are worth knowing:

- **Root chunk.** The chunk is compiled as an anonymous vararg function whose
  synthetic parent scope supplies `_ENV` as slot 0. The first global access
  marks `_ENV` captured, so the prototype gets `instack=1, idx=0` as upvalue
  0. Sub-functions inherit `_ENV` the same way.
- **Local declarations.** Register slots are reserved before initializer
  expressions are evaluated (legacy allocation order), but names enter the
  lexical scope only after the declaration, so `local x = x` sees the outer
  `x`. `ReserveLocal` causes the LIR allocator to claim the physical
  register at the declaration point; `OpenLocal` separately records the
  debug-info start PC.
- **Multi-values.** Calls and varargs in final position carry
  `resultSlots`/`n == -1` so the LIR builder can bind contiguous result
  registers `A`, `A+1`, ... exactly like the legacy `nRet` handling.
- **Control flow.** Each branch target, loop condition, and label splits the
  current block. `HirBuilder` patches `Branch.falseBlockId`, `Break` targets,
  and if-chain end jumps once the target block exists.
- **Gotos and labels.** `Scope`/`LabelInfo` implement label shadowing;
  forward gotos stay pending until their label appears, and jumping over an
  active local is rejected. Jumping out of locals records
  `closeFromSlot` so the emitted JMP closes open upvalues.
- **Upvalue capture.** `Scope.markCaptured` bubbles a captured name up to the
  function root; `IrFunction.capturedNames` then contains every outer name
  that must appear in this function's upvalue table — even when only a
  *nested* closure references it. The defining `LocalSlot` travels alongside
  the name in `capturedLocals`, preserving shadowed-variable identity.
- **Operand classification.** `_regOperand` and `_rkOperand` mirror the legacy
  `ARG_REG`/`ARG_RK` rules: visible locals are used in place, literals become
  `Const` when their pool index fits the RK field, and everything else is
  evaluated into a `Temp`.

## HIR passes

`ir_pass.dart` defines `IrPass` and `PassManager`, giving the pipeline a
natural seam between HIR construction and LIR lowering. `PassPipeline` wires
the tier-selected pass lists into `Compiler`; see
[compiler-optimization-tiers.md](./compiler-optimization-tiers.md) for the
pass contracts and the `none`/`baseline`/`optimized` policy.

## LIR — lowering and register allocation

### Data model

`LirBuilder.lower(hir, {parent})` produces a `LirFunction`:

- `blocks` — `LirBlock`s carrying `LirInst`s. Each instruction owns its
  source line number, so no parallel line array is needed.
- `maxStackSize` — high-water mark of the register allocator (minimum 2).
- `upvalNames` / `upvals` — name → index map and per-index
  `LirUpval(instack, idx)` encodings.
- `localSlots` — HIR local slot id → physical register. Child functions need
  this to encode `instack` upvalues against the parent's register layout.
- `subFuncs` — lowered children, built after the parent so upvalue resolution
  can walk the parent chain.

`LirInst` is near 1:1 with Lua 5.3 encodings: `LirMove`, `LirLoadK`
(the backend expands oversized pool indices to `LOADKX` + `EXTRAARG`),
`LirLoadNil`, `LirLoadBool`, `LirCall`
(with `async`), `LirTailCall`, `LirReturn`, `LirVararg`, `LirClosure`,
`LirNewTable`, `LirSetList`, `LirGetTable`/`LirSetTable`, `LirGetUpval`/
`LirSetUpval`, `LirGetTabUp`/`LirSetTabUp`, `LirSelf`, `LirUnaryOp`,
`LirBinaryOp`, `LirConcat`, `LirTest`, `LirTestSet`, `LirJmp`,
`LirForPrep`/`LirForLoop`, `LirTForCall`/`LirTForLoop`, and the debug markers
`LirOpenLocal`/`LirCloseLocal`. `LirGetField`/`LirSetField` exist as
scaffolding but are not emitted yet.

### Lowering sequence

For each HIR block in order, `LirBuilder`:

1. **Binds destination operands first** (`_bindDefs`), mirroring the legacy
   allocator's allocation order — a `Call`'s function register is claimed
   before prefix/argument temps.
2. **Lowers the instruction**, adding zero or more LIR instructions and
   alignment `LirMove`s.
3. **Frees temporaries at their last use**, in LIFO order so the highest freed
   register is reused next. A liveness pre-pass computes each temp's last-use
   ordinal across all blocks in emission order.

### Register allocation

Phase A uses the legacy stack-style scheme: `allocReg()` bumps `usedRegs` and
records the high-water mark; `freeReg()` pops the top register. HIR
`Reserve`/`ReserveLocal` markers and `CloseLocal` markers reproduce exactly
when the legacy code generator allocated and released slots, which is what
preserves byte-level parity for `SETLIST B=0`, call result regions, and debug
ranges.

### Operand resolution

- `Local` → physical register from the lexical slot map, allocated on first
  touch if no `ReserveLocal` preceded it.
- `Temp` → register from the temp map, allocated on first touch.
- `Upval` → `_ensureUpval(name)`, which interns the upvalue (see below).
- `Const` → RK form `0x100 + poolIndex` when `poolIndex <= 0xFF`. Larger
  indices are loaded into a scratch register with `LirLoadK` that stays live
  through the consuming instruction.
- Call arguments, multi-value returns, chunked `SETLIST` elements, and
  `CONCAT` sources get explicit `LirMove`s so operands sit in the contiguous
  registers the VM expects (`R(A+1)...` for arguments and array elements,
  and so on).

### Upvalue resolution

`_ensureUpval` resolves each name against the immediate parent
`LirFunction` using the capture-site binding recorded in
`IrFunction.capturedLocals`:

1. If the binding's defining function is the immediate parent → `instack =
   true`, `idx = parent.localSlots[binding.slot]` (the parent's *physical*
   register, not its lexical slot).
2. Otherwise, if it is already an upvalue of the immediate parent →
   `instack = false`, `idx = parentUpvalIdx`.
3. For the synthetic chunk wrapper, `_ENV` is slot 0 of the imaginary parent
   frame → `instack = true, idx = 0`.

Resolving by name alone would be wrong when an enclosing function declares
two same-named locals in different scopes; the capture-site slot keeps the
two bindings distinct. `IrFunction.capturedNames` is pre-resolved so names
captured only by *nested* closures still get prototype upvalue entries in
intermediate functions — each level in the parent chain then finds the name
as an existing upvalue of its immediate parent (case 2).

### Control-flow lowering

- `Branch` → `LirTest` (truthy skips the next instruction) + patchable
  `LirJmp` to the false block.
- `Goto`/`Jump` → patchable `LirJmp` carrying `closeFromSlot`.
- `CloseUpvals` → fixed `LirJmp` to the next instruction (sBx 0) whose A field
  is `fromSlot`.
- `NumericFor`/`LoopBack` → `LirForPrep`/`LirForLoop`; the backend pairs them
  and patches their sBx offsets.
- `IterFor`/`TForCall` → `LirTForLoop` (patchable, targeting the body block)
  and `LirTForCall`.
- Comparisons → the Lua 5.3 test-and-skip pattern: `EQ/LT/LE` with the skip
  bit set, a fixed `JMP +1`, then two `LOADBOOL`s that materialize the result
  (with operand swap / skip-bit inversion for `ne`, `gt`, and `ge`).

## `Lua53Backend` — LIR → `Prototype`

`Lua53Backend` is the only component that constructs `Prototype` objects:

- Emits each LIR block in order and records every block's start PC.
- Registers pending jumps (`JMP`, `TFORLOOP`) and patches their sBx to
  `targetPc - (pc + 1)` once every target block's start PC is known.
- Pairs `FORPREP`/`FORLOOP` by nesting order and patches their sBx fields:
  `targetPc - (pc + 1)` for `FORPREP`, `targetPc - pc` for `FORLOOP`.
- Chooses `LOADK` vs `LOADKX` + `EXTRAARG` based on the 18-bit Bx limit.
- Emits `ACALL` for `CallKind.async` and `CALL` otherwise.
- Encodes comparisons as test-and-skip instructions (including operand swaps
  for `gt`/`ge` and skip-bit inversion for `ne`).
- Builds upvalue descriptors from `LirFunction.upvals`, debug names from
  `upvalNames`, and `LocVar` entries from `LirOpenLocal`/`LirCloseLocal`
  markers (with the legacy end-PC deltas applied).
- Serializes constants directly from the HIR `IrFunction.consts` list and
  recursively emits `subFuncs`.

## Worked example

```lua
local y = 1
local x = y + 2
return x
```

The parser cannot constant-fold `y + 2` because `y` is a variable, so
`HirBuilder` emits:

```text
ReserveLocal slot 0              ; claim the register for y
LoadConst Local(y@0) Const(1)
OpenLocal y slot 0               ; y is visible starting here
ReserveLocal slot 1              ; claim the register for x
Reserve Local(x@1)               ; claim the result register before operands
BinOp Local(x@1), add, Local(y@0), Const(2)
OpenLocal x slot 1
Return Local(x@1), n=1
```

`LirBuilder` assigns y → register 0 and x → register 1, interns the constants
`[1, 2]`, and lowers to:

```text
LirLoadK        a=0 bx=0     ; R(0) = kst[0] (1)
LirOpenLocal    y slot 0
LirBinaryOp ADD a=1 b=0 c=0x101  ; R(1) = R(0) + kst[1] (c is RK)
LirOpenLocal    x slot 1
LirReturn       a=1 b=2      ; return R(1)
```

`Lua53Backend` emits the final instructions `LOADK 0 0`, `ADD 1 0 257`,
`RETURN 1 2 0`, with `maxStackSize = 2`.

## Parity strategy and current limitations

Because Phase A prioritizes byte-for-byte parity with the removed legacy
generator, several behaviors are intentionally conservative:

- `LoadNil` currently emits one `LOADNIL` with `B=0` per nil; folding
  consecutive nils is a future peephole pass.
- `IrPass`/`PassManager`, `LirGetField`/`LirSetField`, `BlockRef`/`LabelRef`,
  the HIR `Label` instruction, and the dedicated HIR `Len` instruction are
  scaffolding that nothing consumes yet.
- Register allocation is stack-style, not linear-scan, as noted above.

## Tests

Three test groups protect the pipeline:

- `test/compiler/ir_migration_test.dart` — behavioral regressions (nested
  loops, goto+upvalue, generic-for, method calls, multi-value table
  constructors) plus HIR structural invariants (slot uniqueness, lifetime
  bounds).
- `test/compiler/proto_structure_test.dart` — prototype invariants: code/line
  info lengths, opcode validity, upvalue encodings, LocVar PC ranges, and a
  binary-chunk round trip.
- `test/codegen/golden_dump_test.dart` — golden hashes of the full
  `BinaryChunk.dump` output for ~30 snippets, guarding byte-level parity.
  Regenerate the baseline deliberately with
  `RECORD_GOLDEN=1 dart test test/codegen/golden_dump_test.dart` (CI must
  never set `RECORD_GOLDEN`).

The existing goto/label suites under `test/codegen/` continue to run against
the new pipeline unchanged.
