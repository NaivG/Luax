import 'ir_operand.dart';

/// Sealed family of HIR instructions.
///
/// Op granularity is at the *semantic* level — Lua 5.3 bytecode encoding
/// choices (LOADK vs LOADKX, CALL vs ACALL, etc.) are deferred to the
/// backend. One HIR op may lower to multiple LIR instructions.
sealed class IrInst {
  final int line;
  IrInst(this.line);
}

/// Allocate the register for [dst] without emitting bytecode.
///
/// The legacy codegen allocates a function-call's result register *before*
/// evaluating the call prefix. This marker reproduces that ordering: it
/// forces [dst] to be bound ahead of any prefix sub-expression temps so the
/// function register stays contiguous with the surrounding operands (this
/// matters for SETLIST B=0, which derives the preceding-element count from
/// the call's A field).
class Reserve extends IrInst {
  final IrOperand dst;
  Reserve(super.line, this.dst);
}

/// Allocate a physical register for local slot [slot] without emitting
/// bytecode. Separated from [OpenLocal]: this marker models the legacy
/// `addLocVar` register allocation at declaration time, while [OpenLocal]
/// only records the debug-information start PC.
class ReserveLocal extends IrInst {
  final int slot;
  ReserveLocal(super.line, this.slot);
}

/// r[dst] = literal(value) — references the IR-level constant pool.
class LoadConst extends IrInst {
  final IrOperand dst;
  final ConstRef ref;
  LoadConst(super.line, this.dst, this.ref);
}

/// r[dst] = nil
class LoadNil extends IrInst {
  final IrOperand dst;
  LoadNil(super.line, this.dst);
}

/// r[dst] = boolean
class LoadBool extends IrInst {
  final IrOperand dst;
  final bool value;
  LoadBool(super.line, this.dst, this.value);
}

/// r[dst] = r[src]
class Move extends IrInst {
  final IrOperand dst;
  final IrOperand src;
  Move(super.line, this.dst, this.src);
}

/// r[dst] = op(left, right) for arith / bitwise / comparison ops.
class BinOp extends IrInst {
  final IrOperand dst;
  final BinOpKind kind;
  final IrOperand left;
  final IrOperand right;
  BinOp(super.line, this.dst, this.kind, this.left, this.right);
}

/// r[dst] = op src for unary ops.
class UnOp extends IrInst {
  final IrOperand dst;
  final UnOpKind kind;
  final IrOperand src;
  UnOp(super.line, this.dst, this.kind, this.src);
}

/// r[dst] = src1 .. src2 .. ... (variadic, sequential regs).
class Concat extends IrInst {
  final IrOperand dst;
  final List<IrOperand> srcs;
  Concat(super.line, this.dst, this.srcs);
}

/// r[dst] = #src
class Len extends IrInst {
  final IrOperand dst;
  final IrOperand src;
  Len(super.line, this.dst, this.src);
}

/// r[dst] = src[key]
class GetTable extends IrInst {
  final IrOperand dst;
  final IrOperand src;
  final IrOperand key;
  GetTable(super.line, this.dst, this.src, this.key);
}

/// src[key] = value
class SetTable extends IrInst {
  final IrOperand src;
  final IrOperand key;
  final IrOperand value;
  SetTable(super.line, this.src, this.key, this.value);
}

/// r[dst] = upval[name]
class GetUpval extends IrInst {
  final IrOperand dst;
  final String name;
  GetUpval(super.line, this.dst, this.name);
}

/// upval[name] = src
class SetUpval extends IrInst {
  final String name;
  final IrOperand src;
  SetUpval(super.line, this.name, this.src);
}

/// r[dst] = upval[name][key]
class GetTabUp extends IrInst {
  final IrOperand dst;
  final IrOperand upval;
  final IrOperand key;
  GetTabUp(super.line, this.dst, this.upval, this.key);
}

/// upval[name][key] = value
class SetTabUp extends IrInst {
  final IrOperand upval;
  final IrOperand key;
  final IrOperand value;
  SetTabUp(super.line, this.upval, this.key, this.value);
}

/// r[dst] = {}
class NewTable extends IrInst {
  final IrOperand dst;
  final int nArr;
  final int nRec;
  NewTable(super.line, this.dst, this.nArr, this.nRec);
}

/// r[dst][(c-1)*FPF+i] = r[dst+i] (chunk flush for array constructors).
class SetList extends IrInst {
  final IrOperand dst;
  final int count;
  final int chunk;

  /// The element temps holding the array values (may sit anywhere; the
  /// LIR moves them into R(dst+1).. before emitting SETLIST).
  final List<IrOperand> elements;
  SetList(super.line, this.dst, this.count, this.chunk,
      {this.elements = const []});
}

/// r[a],...,r[a+c-2] = r[a](r[a+1],...,r[a+b-1])
class Call extends IrInst {
  final IrOperand func;
  final int nArgs;
  final int nRet;
  final CallKind kind;

  /// Operands holding the argument values (already evaluated into their
  /// own registers by earlier instructions).
  final List<IrOperand> args;

  /// Result slots beyond the func register itself (e.g. the second/third
  /// targets of a multi-assign). The VM writes results into the func
  /// register followed by these, so the LIR binds them to A+1...
  final List<IrOperand> resultSlots;

  /// True for `obj:name(...)` calls: R(A+1) holds `obj` and the explicit
  /// [args] start at R(A+2).
  final bool hasSelf;
  Call(super.line, this.func, this.nArgs, this.nRet, this.kind,
      {this.args = const [],
      this.resultSlots = const [],
      this.hasSelf = false});
}

enum CallKind { sync, async }

/// return r[a](r[a+1],...,r[a+b-1])
class TailCall extends IrInst {
  final IrOperand func;
  final int nArgs;
  final List<IrOperand> args;

  /// True for `return obj:name(...)`: R(A+1) holds `obj`.
  final bool hasSelf;
  TailCall(super.line, this.func, this.nArgs,
      {this.args = const [], this.hasSelf = false});
}

/// r[a+1] = src; r[a] = src[key]
class Self extends IrInst {
  final IrOperand dst;
  final IrOperand src;
  final IrOperand key;
  Self(super.line, this.dst, this.src, this.key);
}

/// r[a],...,r[a+b-2] = vararg
class Vararg extends IrInst {
  final IrOperand dst;
  final int n;

  /// Result slots beyond the dst register (multi-assign targets).
  final List<IrOperand> resultSlots;
  Vararg(super.line, this.dst, this.n, {this.resultSlots = const []});
}

/// r[dst] = closure(subFuncId)
class Closure extends IrInst {
  final IrOperand dst;
  final int subFuncId;
  Closure(super.line, this.dst, this.subFuncId);
}

/// return r[a],...,r[a+n-2]
class Return extends IrInst {
  final IrOperand dst;
  final int n;

  /// Result slots beyond the dst register that must sit contiguously at
  /// R(A+1).. when RETURN is emitted.
  final List<IrOperand> resultSlots;
  Return(super.line, this.dst, this.n, {this.resultSlots = const []});
}

/// Numeric for-loop FORPREP. The sBx is patched at LIR/backend time to
/// point at the matching FORLOOP (the next instruction emitted after the
/// loop body in the same block).
class NumericFor extends IrInst {
  final IrOperand base; // R(base), R(base+1), R(base+2) = init/limit/step
  NumericFor(super.line, this.base);
}

/// Back-edge of a numeric for-loop: encodes FORLOOP that re-checks the
/// loop condition and jumps back to FORPREP if continuing.
class LoopBack extends IrInst {
  final IrOperand base;
  LoopBack(super.line, this.base);
}

/// Generic for-in: encodes TFORCALL+TFORLOOP.
class IterFor extends IrInst {
  final IrOperand generator;
  final int nResults;
  final int blockId;
  IterFor(super.line, this.generator, this.nResults, this.blockId);
}

/// Generic for-in: encodes TFORCALL (invokes the iterator).
/// Emitted into the tfor-call block; the body's [IterFor] (TFORLOOP) jumps
/// back to this instruction while the iterator yields values.
class TForCall extends IrInst {
  final IrOperand generator;
  final int nResults;
  TForCall(super.line, this.generator, this.nResults);
}

/// Close upvalues >= R(fromSlot - 1). Translated into JMP A-field by backend.
class CloseUpvals extends IrInst {
  final int fromSlot;
  final int? closeFromSlot;
  CloseUpvals(super.line, this.fromSlot, [this.closeFromSlot]);
}

/// Debug-only marker: declare a local opened in `slot` starting at current PC.
/// Backend records startPC for the corresponding LocVar.
class OpenLocal extends IrInst {
  final String name;
  final int slot;
  OpenLocal(super.line, this.name, this.slot);
}

/// Debug-only marker: close a local in `slot` ending at current PC.
/// [debugDelta] is added to the backend PC, emulating the legacy
/// `fixEndPC` adjustments for loop-variable debug ranges.
class CloseLocal extends IrInst {
  final int slot;
  int debugDelta;
  CloseLocal(super.line, this.slot, [this.debugDelta = 0]);
}

/// Marker: the next instruction's PC is a valid jump target for `name`.
class Label extends IrInst {
  final String name;
  Label(super.line, this.name);
}

/// Marker: a pending goto was patched to jump to `target`. Records the
/// upvalue-close-from-slot annotation that the backend must encode.
class Goto extends IrInst {
  final String labelName;
  final int targetBlockId;
  final int? closeFromSlot;
  Goto(super.line, this.labelName, this.targetBlockId, this.closeFromSlot);
}

/// Short-circuit materialization for `and` / `or`, mirroring the legacy
/// TESTSET sequence: `if (R(src) ~= (c != 0)) R(dst) = R(src) else pc++`.
class TestSet extends IrInst {
  final IrOperand dst;
  final IrOperand src;
  final int c; // 0 for `and`, 1 for `or`
  TestSet(super.line, this.dst, this.src, this.c);
}

/// Conditional branch: lowered to `TEST cond; JMP -> falseBlock`. The TEST
/// (C=0) skips the JMP when `cond` is truthy, so the TRUE path is the
/// fall-through into the block that immediately follows the branch block;
/// the JMP is taken on the FALSE path. [falseBlockId] starts as -1 and is
/// patched once the exit / next-condition block exists.
class Branch extends IrInst {
  final IrOperand cond;
  final int trueBlockId;
  int falseBlockId;
  final int? closeFromSlot;
  Branch(super.line, this.cond, this.trueBlockId, this.falseBlockId,
      this.closeFromSlot);
}

/// Unconditional jump (loop back-edge, break, etc).
class Jump extends IrInst {
  final int targetBlockId;
  final int? closeFromSlot;
  Jump(super.line, this.targetBlockId, this.closeFromSlot);
}

/// `break` statement — jumps to the exit block of the enclosing loop.
/// The exit-block id is patched in by [HirBuilder._exitScope].
class Break extends IrInst {
  final int pcInBlock; // pc within current block; patched at exit time
  final int scopeLevel; // index into _cur.breaks
  Break(super.line, this.pcInBlock, this.scopeLevel);
}

enum BinOpKind {
  add,
  sub,
  mul,
  mod,
  pow,
  div,
  idiv,
  band,
  bor,
  bxor,
  shl,
  shr,
  eq,
  ne,
  lt,
  gt,
  le,
  ge,
}

enum UnOpKind { not_, neg, bnot, len }

/// Operands *read* by [inst]. Destinations are intentionally excluded; use
/// [operandsOf] when both reads and writes matter.
List<IrOperand> readOperandsOf(IrInst inst) => switch (inst) {
      Move(:final src) => [src],
      BinOp(:final left, :final right) => [left, right],
      UnOp(:final src) => [src],
      Concat(:final srcs) => srcs,
      Len(:final src) => [src],
      GetTable(:final src, :final key) => [src, key],
      SetTable(:final src, :final key, :final value) => [src, key, value],
      SetUpval(:final src) => [src],
      GetTabUp(:final upval, :final key) => [upval, key],
      SetTabUp(:final upval, :final key, :final value) => [upval, key, value],
      SetList(:final dst, :final elements) => [dst, ...elements],
      Call(:final func, :final args) => [func, ...args],
      TailCall(:final func, :final args) => [func, ...args],
      Self(:final src, :final key) => [src, key],
      Return(:final dst, :final resultSlots) => [dst, ...resultSlots],
      NumericFor(:final base) => [base],
      LoopBack(:final base) => [base],
      IterFor(:final generator) => [generator],
      TForCall(:final generator) => [generator],
      TestSet(:final src) => [src],
      Branch(:final cond) => [cond],
      _ => const <IrOperand>[],
    };

/// Operands *written* by [inst].
List<IrOperand> writtenOperandsOf(IrInst inst) => switch (inst) {
      Reserve(:final dst) => [dst],
      LoadConst(:final dst) => [dst],
      LoadNil(:final dst) => [dst],
      LoadBool(:final dst) => [dst],
      Move(:final dst) => [dst],
      BinOp(:final dst) => [dst],
      UnOp(:final dst) => [dst],
      Concat(:final dst) => [dst],
      Len(:final dst) => [dst],
      GetTable(:final dst) => [dst],
      GetUpval(:final dst) => [dst],
      GetTabUp(:final dst) => [dst],
      NewTable(:final dst) => [dst],
      Call(:final resultSlots) => resultSlots,
      Self(:final dst) => [dst],
      Vararg(:final dst, :final resultSlots) => [dst, ...resultSlots],
      Closure(:final dst) => [dst],
      TestSet(:final dst) => [dst],
      _ => const <IrOperand>[],
    };

/// All operands referenced by [inst] (reads followed by writes).
List<IrOperand> operandsOf(IrInst inst) =>
    [...readOperandsOf(inst), ...writtenOperandsOf(inst)];
