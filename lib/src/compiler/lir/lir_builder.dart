import '../ir/ir_function.dart';
import '../ir/ir_inst.dart';
import '../ir/ir_operand.dart';

/// HIR → LIR lowering + register allocation + constant pool + upvalue
/// resolution. Produces a [LirFunction] ready for bytecode emission.
///
/// **Phase A simplification**: this builder does *stack-style* register
/// allocation (same as the legacy `FuncInfo.allocReg`) rather than
/// linear-scan. The plan calls for linear-scan later — for now, getting
/// byte-for-byte parity with the legacy codegen is the priority.
class LirBuilder {
  static LirFunction lower(IrFunction hir, {LirFunction? parent}) {
    final state = _State(hir, parent: parent);
    return state.lower();
  }
}

class LirFunction {
  final IrFunction ir;
  final int maxStackSize;
  final int numParams;
  final bool isVararg;
  final int line;
  final int lastLine;
  final List<LirBlock> blocks;
  final List<LirFunction> subFuncs;

  /// Source-name → concrete upvalue index in the resulting prototype.
  final Map<String, int> upvalNames;

  /// Upvalue encoding per index: ('inst', locSlot) or ('upval', parentIdx).
  final List<LirUpval> upvals;

  /// HIR local slot id → physical register, used by children to encode
  /// `instack` upvalues against the legacy register layout.
  final Map<int, int> localSlots;

  LirFunction({
    required this.ir,
    required this.maxStackSize,
    required this.numParams,
    required this.isVararg,
    required this.line,
    required this.lastLine,
    required this.blocks,
    required this.subFuncs,
    required this.upvalNames,
    required this.upvals,
    required this.localSlots,
  });
}

class LirUpval {
  final bool instack;
  final int idx;
  const LirUpval(this.instack, this.idx);
}

class LirBlock {
  final int id;
  final List<LirInst> insts;
  final List<int> lineNums;
  LirBlock(this.id)
      : insts = <LirInst>[],
        lineNums = <int>[];
  void add(LirInst inst, int line) {
    insts.add(inst);
    lineNums.add(line);
  }
}

/// Sealed family of LIR instructions. Each variant maps 1:1 to one or more
/// Lua 5.3 bytecode encodings.
sealed class LirInst {
  final int line;
  LirInst(this.line);
}

/// r[a] = r[b]
class LirMove extends LirInst {
  final int a;
  final int b;
  LirMove(super.line, this.a, this.b);
}

/// r[a] = kst[bx]
class LirLoadK extends LirInst {
  final int a;
  final int bx;
  LirLoadK(super.line, this.a, this.bx);
}

/// r[a] = kst[extra_arg] (when kx index too large)
class LirLoadKx extends LirInst {
  final int a;
  LirLoadKx(super.line, this.a);
}

/// r[a],...,r[a+b] = nil
class LirLoadNil extends LirInst {
  final int a;
  final int b;
  LirLoadNil(super.line, this.a, this.b);
}

/// r[a] = (bool)b; if (c) pc++
class LirLoadBool extends LirInst {
  final int a;
  final int b;
  final int c;
  LirLoadBool(super.line, this.a, this.b, this.c);
}

/// r[a],...,r[a+c-2] = r[a](r[a+1],...,r[a+b-1])
class LirCall extends LirInst {
  final int a;
  final int b;
  final int c;
  final bool async;
  LirCall(super.line, this.a, this.b, this.c, {this.async = false});
}

class LirTailCall extends LirInst {
  final int a;
  final int b;
  LirTailCall(super.line, this.a, this.b);
}

class LirReturn extends LirInst {
  final int a;
  final int b;
  LirReturn(super.line, this.a, this.b);
}

class LirVararg extends LirInst {
  final int a;
  final int b;
  LirVararg(super.line, this.a, this.b);
}

class LirClosure extends LirInst {
  final int a;
  final int bx;
  LirClosure(super.line, this.a, this.bx);
}

class LirNewTable extends LirInst {
  final int a;
  final int b;
  final int c;
  LirNewTable(super.line, this.a, this.b, this.c);
}

class LirSetList extends LirInst {
  final int a;
  final int b;
  final int c;
  LirSetList(super.line, this.a, this.b, this.c);
}

class LirGetTable extends LirInst {
  final int a;
  final int b;
  final int c;
  LirGetTable(super.line, this.a, this.b, this.c);
}

class LirSetTable extends LirInst {
  final int a;
  final int b;
  final int c;
  LirSetTable(super.line, this.a, this.b, this.c);
}

class LirGetField extends LirInst {
  final int a;
  final int b;
  final int c;
  LirGetField(super.line, this.a, this.b, this.c);
}

class LirSetField extends LirInst {
  final int a;
  final int b;
  final int c;
  LirSetField(super.line, this.a, this.b, this.c);
}

class LirGetUpval extends LirInst {
  final int a;
  final int b;
  LirGetUpval(super.line, this.a, this.b);
}

class LirSetUpval extends LirInst {
  final int a;
  final int b;
  LirSetUpval(super.line, this.a, this.b);
}

class LirGetTabUp extends LirInst {
  final int a;
  final int b;
  final int c;
  LirGetTabUp(super.line, this.a, this.b, this.c);
}

class LirSetTabUp extends LirInst {
  final int a;
  final int b;
  final int c;
  LirSetTabUp(super.line, this.a, this.b, this.c);
}

class LirSelf extends LirInst {
  final int a;
  final int b;
  final int c;
  LirSelf(super.line, this.a, this.b, this.c);
}

class LirUnaryOp extends LirInst {
  final int a;
  final int b;
  final UnOpKind kind;
  LirUnaryOp(super.line, this.a, this.b, this.kind);
}

class LirBinaryOp extends LirInst {
  final int a;
  final int b;
  final int c;
  final BinOpKind kind;
  LirBinaryOp(super.line, this.a, this.b, this.c, this.kind);
}

class LirConcat extends LirInst {
  final int a;
  final int b;
  final int c;
  LirConcat(super.line, this.a, this.b, this.c);
}

class LirTest extends LirInst {
  final int a;
  final int c;
  LirTest(super.line, this.a, this.c);
}

class LirTestSet extends LirInst {
  final int a;
  final int b;
  final int c;
  LirTestSet(super.line, this.a, this.b, this.c);
}

class LirJmp extends LirInst {
  final int a;
  int sBx; // patchable
  final int? closeFromSlot; // semantic; encoded by backend
  final int targetBlockId; // -1 if unpatched
  /// When true the backend emits the JMP verbatim without sBx patching
  /// (used for intra-sequence skips like comparison materialization).
  final bool fixed;
  LirJmp(super.line, this.a, this.sBx, this.closeFromSlot, this.targetBlockId,
      {this.fixed = false});
}

class LirForPrep extends LirInst {
  final int a;
  int sBx;
  final int targetBlockId;
  LirForPrep(super.line, this.a, this.sBx, this.targetBlockId);
}

class LirForLoop extends LirInst {
  final int a;
  int sBx;
  final int targetBlockId;
  LirForLoop(super.line, this.a, this.sBx, this.targetBlockId);
}

class LirTForCall extends LirInst {
  final int a;
  final int c;
  LirTForCall(super.line, this.a, this.c);
}

class LirTForLoop extends LirInst {
  final int a;
  int sBx;
  final int targetBlockId;
  LirTForLoop(super.line, this.a, this.sBx, this.targetBlockId);
}

class LirExtraArg extends LirInst {
  final int ax;
  LirExtraArg(super.line, this.ax);
}

/// Local-variable debug-info open marker: backend records startPC.
class LirOpenLocal extends LirInst {
  final String name;
  final int slot;
  LirOpenLocal(super.line, this.name, this.slot);
}

/// Local-variable debug-info close marker: backend records endPC.
class LirCloseLocal extends LirInst {
  final int slot;
  final int endPcDelta;
  LirCloseLocal(super.line, this.slot, this.endPcDelta);
}

class _State {
  final IrFunction hir;
  final LirFunction? parent;
  final List<LirBlock> lBlocks = <LirBlock>[];
  int usedRegs = 0;
  int maxRegs = 0;
  final List<LirInst> currentInsts = <LirInst>[];
  final List<int> currentLineNums = <int>[];

  final Map<String, int> _upvalNames = <String, int>{};
  final List<LirUpval> _upvals = <LirUpval>[];

  /// Map from HIR temp id to allocated register slot.
  final Map<int, int> _tempSlots = <int, int>{};

  /// Map from HIR local slot id to the physical register assigned by the
  /// legacy-style stack allocator. Entries are removed when a scope exits.
  final Map<int, int> _localSlots = <int, int>{};

  /// Permanent record of every local's assigned physical register, used to
  /// encode `instack` upvalues for child closures even after the parent's
  /// scope has exited and the register has been reused.
  final Map<int, int> _declaredLocalSlots = <int, int>{};

  /// Registers allocated by [_resolveRK] for const-pool indices > 0xFF.
  /// They are released after the consuming instruction is emitted.
  final List<int> _rkScratch = <int>[];

  /// Last-use ordinal of each temp: the instruction index (in the linear
  /// block walk) after which the temp's register can be reused.
  final Map<int, int> _lastUse = <int, int>{};

  _State(this.hir, {this.parent});

  LirFunction lower() {
    // Legacy stack allocation starts empty; `ReserveLocal` markers allocate
    // local slots in declaration order and `CloseLocal` releases them.
    usedRegs = 0;
    maxRegs = 0;

    // Liveness pre-pass: record the last instruction that references each
    // temp (across all blocks, in emission order).
    int ord = 0;
    for (final hBlock in hir.blocks) {
      for (final inst in hBlock.insts) {
        for (final op in _operandsOf(inst)) {
          if (op is Temp) _lastUse[op.id] = ord;
        }
        ord++;
      }
    }

    // Pre-resolve upvalues captured through this function by nested
    // closures: names that never appear as a GetUpval/SetUpval operand in
    // this function's own body but must still exist in the prototype's
    // upvalue table so descendant closures can capture them transitively.
    for (final name in hir.capturedNames) {
      if (hir.locals.any((l) => l.name == name)) continue;
      _ensureUpval(name);
    }

    // Walk HIR blocks in order, lowering each instruction.
    int ord2 = 0;
    for (int bi = 0; bi < hir.blocks.length; bi++) {
      final hBlock = hir.blocks[bi];
      final lBlock = LirBlock(hBlock.id);
      currentInsts.clear();
      currentLineNums.clear();
      for (final inst in hBlock.insts) {
        _ordinal = ord2++;
        _lower(inst);
      }
      lBlock.insts.addAll(currentInsts);
      lBlock.lineNums.addAll(currentLineNums);
      lBlocks.add(lBlock);
    }

    // Build the LIR result first so sub-functions can use its
    // `upvalNames` / `upvals` for upvalue-resolution encoding.
    final self = LirFunction(
      ir: hir,
      maxStackSize: maxRegs < 2 ? 2 : maxRegs,
      numParams: hir.numParams,
      isVararg: hir.isVararg,
      line: hir.line,
      lastLine: hir.lastLine,
      blocks: lBlocks,
      subFuncs: const <LirFunction>[],
      upvalNames: Map<String, int>.from(_upvalNames),
      upvals: List<LirUpval>.from(_upvals),
      localSlots: Map<int, int>.from(_declaredLocalSlots),
    );
    final children = <LirFunction>[];
    for (final sub in hir.subFuncs) {
      children.add(LirBuilder.lower(sub, parent: self));
    }
    // Patch subFuncs in self now that we have them.
    final result = LirFunction(
      ir: self.ir,
      maxStackSize: self.maxStackSize,
      numParams: self.numParams,
      isVararg: self.isVararg,
      line: self.line,
      lastLine: self.lastLine,
      blocks: self.blocks,
      subFuncs: children,
      upvalNames: self.upvalNames,
      upvals: self.upvals,
      localSlots: self.localSlots,
    );
    return result;
  }

  int allocReg() {
    usedRegs++;
    if (usedRegs >= 255) {
      throw Exception("function or expression needs too many registers");
    }
    if (usedRegs > maxRegs) maxRegs = usedRegs;
    return usedRegs - 1;
  }

  /// Ensures the register window includes [reg] (inclusive).
  void _occupyReg(int reg) {
    if (usedRegs <= reg) usedRegs = reg + 1;
    if (usedRegs > maxRegs) maxRegs = usedRegs;
  }

  void freeReg() {
    if (usedRegs <= 0) throw Exception("usedRegs <= 0!");
    usedRegs--;
  }

  void freeRegs(int n) {
    for (int i = 0; i < n; i++) {
      freeReg();
    }
  }

  void _lower(IrInst inst) {
    _bindDefs(inst);
    if (inst is Reserve) {
      // Register bound by _bindDefs; emits no bytecode.
    } else if (inst is ReserveLocal) {
      final reg = _localSlots.putIfAbsent(inst.slot, allocReg);
      _declaredLocalSlots[inst.slot] = reg;
    } else if (inst is LoadConst) {
      final a = _resolveOperand(inst.dst);
      final k = inst.ref.poolIdx;
      if (k == null) {
        throw Exception("LoadConst with null poolIdx: ${inst.ref.value}");
      }
      if (k < (1 << 18)) {
        currentInsts.add(LirLoadK(inst.line, a, k));
      } else {
        currentInsts.add(LirLoadKx(inst.line, a));
        currentInsts.add(LirExtraArg(inst.line, k));
      }
      currentLineNums.add(inst.line);
    } else if (inst is LoadNil) {
      final a = _resolveOperand(inst.dst);
      // r[a..a+b] = nil where b = (number of consecutive nils - 1).
      // In HIR we emit one LoadNil per local. The legacy codegen uses
      // LOADNIL with B = N-1 for the *last* in a consecutive run. For now
      // emit B=0 (single nil) which is functionally identical at the BC
      // level — multi-nil folding is a peephole pass candidate.
      currentInsts.add(LirLoadNil(inst.line, a, 0));
      currentLineNums.add(inst.line);
    } else if (inst is LoadBool) {
      final a = _resolveOperand(inst.dst);
      currentInsts.add(LirLoadBool(inst.line, a, inst.value ? 1 : 0, 0));
      currentLineNums.add(inst.line);
    } else if (inst is Move) {
      final a = _resolveOperand(inst.dst);
      final b = _resolveOperand(inst.src);
      currentInsts.add(LirMove(inst.line, a, b));
      currentLineNums.add(inst.line);
    } else if (inst is BinOp) {
      _lowerBinOp(inst);
    } else if (inst is UnOp) {
      _lowerUnOp(inst);
    } else if (inst is Concat) {
      _lowerConcat(inst);
    } else if (inst is Len) {
      final a = _resolveOperand(inst.dst);
      final b = _resolveOperand(inst.src);
      currentInsts.add(LirUnaryOp(inst.line, a, b, UnOpKind.len));
      currentLineNums.add(inst.line);
    } else if (inst is GetTable) {
      final a = _resolveOperand(inst.dst);
      final b = _resolveOperand(inst.src);
      final c = _resolveRK(inst.key, inst.line);
      currentInsts.add(LirGetTable(inst.line, a, b, c));
      currentLineNums.add(inst.line);
    } else if (inst is SetTable) {
      final a = _resolveOperand(inst.src);
      final b = _resolveRK(inst.key, inst.line);
      final c = _resolveRK(inst.value, inst.line);
      currentInsts.add(LirSetTable(inst.line, a, b, c));
      currentLineNums.add(inst.line);
    } else if (inst is GetUpval) {
      final a = _resolveOperand(inst.dst);
      final b = _ensureUpval(inst.name);
      currentInsts.add(LirGetUpval(inst.line, a, b));
      currentLineNums.add(inst.line);
    } else if (inst is SetUpval) {
      final a = _resolveOperand(inst.src);
      final b = _ensureUpval(inst.name);
      currentInsts.add(LirSetUpval(inst.line, a, b));
      currentLineNums.add(inst.line);
    } else if (inst is GetTabUp) {
      final a = _resolveOperand(inst.dst);
      final b = _resolveOperand(inst.upval);
      final c = _resolveRK(inst.key, inst.line);
      currentInsts.add(LirGetTabUp(inst.line, a, b, c));
      currentLineNums.add(inst.line);
    } else if (inst is SetTabUp) {
      final a = _resolveOperand(inst.upval);
      final b = _resolveRK(inst.key, inst.line);
      final c = _resolveRK(inst.value, inst.line);
      currentInsts.add(LirSetTabUp(inst.line, a, b, c));
      currentLineNums.add(inst.line);
    } else if (inst is NewTable) {
      final a = _resolveOperand(inst.dst);
      currentInsts.add(LirNewTable(
          inst.line, a, _encodeFb(inst.nArr), _encodeFb(inst.nRec)));
      currentLineNums.add(inst.line);
    } else if (inst is SetList) {
      final a = _resolveOperand(inst.dst);
      // SETLIST reads R(A+1)..R(A+B); move the element temps (which may
      // sit at scattered registers) into position.
      for (int i = 0; i < inst.elements.length && i < inst.count; i++) {
        final expected = a + i + 1;
        final reg = _resolveOperand(inst.elements[i]);
        if (reg != expected) {
          currentInsts.add(LirMove(inst.line, expected, reg));
          currentLineNums.add(inst.line);
        }
      }
      currentInsts.add(LirSetList(inst.line, a, inst.count, inst.chunk));
      currentLineNums.add(inst.line);
    } else if (inst is Call) {
      _lowerCall(inst);
    } else if (inst is TailCall) {
      final a = _resolveOperand(inst.func);
      _alignArgs(inst.args, a, inst.nArgs, inst.line,
          baseOffset: inst.hasSelf ? 1 : 0);
      final b = inst.nArgs == -1 ? 0 : inst.nArgs + 1;
      if (inst.nArgs >= 1) _occupyReg(a + inst.nArgs);
      currentInsts.add(LirTailCall(inst.line, a, b));
      currentLineNums.add(inst.line);
    } else if (inst is Self) {
      final a = _resolveOperand(inst.dst);
      final b = _resolveOperand(inst.src);
      final c = _resolveRK(inst.key, inst.line);
      // SELF writes both R(A) and R(A+1); keep the second slot inside the
      // register window even when no Dart-side temp tracks it.
      _occupyReg(a + 1);
      currentInsts.add(LirSelf(inst.line, a, b, c));
      currentLineNums.add(inst.line);
    } else if (inst is Vararg) {
      final a = _resolveOperand(inst.dst);
      final b = inst.n == -1 ? 0 : inst.n + 1;
      currentInsts.add(LirVararg(inst.line, a, b));
      currentLineNums.add(inst.line);
      _bindResultSlots(inst.resultSlots, a, inst.line);
    } else if (inst is Closure) {
      final a = _resolveOperand(inst.dst);
      currentInsts.add(LirClosure(inst.line, a, inst.subFuncId));
      currentLineNums.add(inst.line);
    } else if (inst is Return) {
      final a = inst.n == 0 ? 0 : _resolveOperand(inst.dst);
      // RETURN reads R(A)..R(A+B-1); align multi-value result temps.
      if (inst.n != -1) {
        for (int k = 0; k < inst.resultSlots.length && k < inst.n - 1; k++) {
          final expected = a + k + 1;
          final reg = _resolveOperand(inst.resultSlots[k]);
          if (reg != expected) {
            currentInsts.add(LirMove(inst.line, expected, reg));
            currentLineNums.add(inst.line);
          }
        }
      }
      final b = inst.n == -1 ? 0 : inst.n + 1;
      currentInsts.add(LirReturn(inst.line, a, b));
      currentLineNums.add(inst.line);
    } else if (inst is NumericFor) {
      _lowerNumericFor(inst);
    } else if (inst is LoopBack) {
      _lowerLoopBack(inst);
    } else if (inst is IterFor) {
      _lowerIterFor(inst);
    } else if (inst is TForCall) {
      final a = _resolveOperand(inst.generator);
      currentInsts.add(LirTForCall(inst.line, a, inst.nResults));
      currentLineNums.add(inst.line);
    } else if (inst is CloseUpvals) {
      // Translated to JMP with A field set.
      // We model it as a Jmp to next instruction; the backend reads
      // closeFromSlot and encodes it in the A field.
      currentInsts.add(
          LirJmp(inst.line, inst.fromSlot, 0, inst.fromSlot, -1, fixed: true));
      currentLineNums.add(inst.line);
    } else if (inst is OpenLocal) {
      currentInsts.add(LirOpenLocal(inst.line, inst.name, inst.slot));
      currentLineNums.add(inst.line);
    } else if (inst is CloseLocal) {
      currentInsts.add(LirCloseLocal(inst.line, inst.slot, inst.debugDelta));
      currentLineNums.add(inst.line);
      final reg = _localSlots.remove(inst.slot);
      if (reg != null) {
        // Legacy `removeLocVar` assumes LIFO scope nesting; close markers
        // are emitted in reverse declaration order to match it.
        freeReg();
      }
    } else if (inst is Label) {
      // debug-only marker; backend records currentPC.
    } else if (inst is Goto) {
      _lowerGoto(inst);
    } else if (inst is Jump) {
      _lowerJump(inst);
    } else if (inst is Break) {
      // Break is replaced by a Jump to the enclosing loop's exit block at
      // HIR time (see HirBuilder._exitScope), so it never reaches LIR.
      // This branch exists only for defensive coverage.
    } else if (inst is TestSet) {
      final a = _resolveOperand(inst.dst);
      final b = _resolveOperand(inst.src);
      currentInsts.add(LirTestSet(inst.line, a, b, inst.c));
      currentLineNums.add(inst.line);
    } else if (inst is Branch) {
      _lowerBranch(inst);
    }
    // Free registers of temps whose last use was this instruction (unless
    // it's a call/variadic op whose operand region stays reserved).
    if (inst is Call) {
      _freeCallArgs(inst);
    } else if (inst is! TailCall && inst is! Vararg) {
      _freeAtLastUse(inst);
    }
    _freeRkScratch();
  }

  /// Releases scratch registers allocated by [_resolveRK]. Only top-most
  /// registers are returned to the pool; others stay reserved (harmless:
  /// they only increase maxStackSize).
  void _freeRkScratch() {
    if (_rkScratch.isEmpty) return;
    _rkScratch.sort((x, y) => y.compareTo(x));
    for (final reg in _rkScratch) {
      if (usedRegs - 1 == reg) freeReg();
    }
    _rkScratch.clear();
  }

  /// Frees argument registers above the result region. Legacy `prepFuncCall`
  /// releases every explicit argument register before emitting CALL, so all
  /// result arities do the same here. Zero-result call statements also
  /// release the func temp. Multi-result regions added by
  /// [_bindResultSlots] stay reserved.
  void _freeCallArgs(Call inst) {
    final toFree = <int>[];
    if (inst.nRet == 0) {
      final func = inst.func;
      if (func is Temp) {
        final reg = _tempSlots[func.id];
        if (reg != null) toFree.add(reg);
      }
    }
    for (final arg in inst.args) {
      if (arg is Temp) {
        final reg = _tempSlots[arg.id];
        if (reg != null && !toFree.contains(reg)) toFree.add(reg);
      }
    }
    if (toFree.isEmpty) return;
    toFree.sort((x, y) => y.compareTo(x));
    for (final reg in toFree) {
      if (usedRegs - 1 == reg) freeReg();
    }
  }

  /// All operands referenced by [inst] (for liveness analysis).
  List<IrOperand> _operandsOf(IrInst inst) {
    final ops = <IrOperand>[];
    void add(IrOperand? op) {
      if (op != null) ops.add(op);
    }

    void addAll(List<IrOperand> list) => ops.addAll(list);
    if (inst is Reserve) {
      add(inst.dst);
    } else if (inst is LoadConst) {
      add(inst.dst);
    } else if (inst is LoadNil) {
      add(inst.dst);
    } else if (inst is LoadBool) {
      add(inst.dst);
    } else if (inst is Move) {
      add(inst.dst);
      add(inst.src);
    } else if (inst is BinOp) {
      add(inst.dst);
      add(inst.left);
      add(inst.right);
    } else if (inst is UnOp) {
      add(inst.dst);
      add(inst.src);
    } else if (inst is Concat) {
      add(inst.dst);
      addAll(inst.srcs);
    } else if (inst is Len) {
      add(inst.dst);
      add(inst.src);
    } else if (inst is GetTable) {
      add(inst.dst);
      add(inst.src);
      add(inst.key);
    } else if (inst is SetTable) {
      add(inst.src);
      add(inst.key);
      add(inst.value);
    } else if (inst is GetUpval) {
      add(inst.dst);
    } else if (inst is SetUpval) {
      add(inst.src);
    } else if (inst is GetTabUp) {
      add(inst.dst);
      add(inst.upval);
      add(inst.key);
    } else if (inst is SetTabUp) {
      add(inst.upval);
      add(inst.key);
      add(inst.value);
    } else if (inst is NewTable) {
      add(inst.dst);
    } else if (inst is SetList) {
      add(inst.dst);
      addAll(inst.elements);
    } else if (inst is Call) {
      add(inst.func);
      addAll(inst.args);
      addAll(inst.resultSlots);
    } else if (inst is TailCall) {
      add(inst.func);
      addAll(inst.args);
    } else if (inst is Self) {
      add(inst.dst);
      add(inst.src);
      add(inst.key);
    } else if (inst is Vararg) {
      add(inst.dst);
      addAll(inst.resultSlots);
    } else if (inst is Closure) {
      add(inst.dst);
    } else if (inst is Return) {
      add(inst.dst);
      addAll(inst.resultSlots);
    } else if (inst is NumericFor) {
      add(inst.base);
    } else if (inst is LoopBack) {
      add(inst.base);
    } else if (inst is IterFor) {
      add(inst.generator);
    } else if (inst is TForCall) {
      add(inst.generator);
    } else if (inst is TestSet) {
      add(inst.dst);
      add(inst.src);
    } else if (inst is Branch) {
      add(inst.cond);
    }
    return ops;
  }

  /// Binds the registers of temps defined by [inst] (dst positions),
  /// mirroring the legacy allocator's allocation order.
  void _bindDefs(IrInst inst) {
    void bind(IrOperand? op) {
      if (op is Temp) {
        _tempSlots.putIfAbsent(op.id, () => allocReg());
      } else if (op is Local) {
        final reg = _localSlots.putIfAbsent(op.slot, allocReg);
        _declaredLocalSlots[op.slot] = reg;
      }
    }

    if (inst is Reserve) {
      bind(inst.dst);
    } else if (inst is LoadConst) {
      bind(inst.dst);
    } else if (inst is LoadNil) {
      bind(inst.dst);
    } else if (inst is LoadBool) {
      bind(inst.dst);
    } else if (inst is Move) {
      bind(inst.dst);
    } else if (inst is BinOp) {
      bind(inst.dst);
    } else if (inst is UnOp) {
      bind(inst.dst);
    } else if (inst is TestSet) {
      bind(inst.dst);
    } else if (inst is Concat) {
      bind(inst.dst);
    } else if (inst is Len) {
      bind(inst.dst);
    } else if (inst is GetTable) {
      bind(inst.dst);
    } else if (inst is GetUpval) {
      bind(inst.dst);
    } else if (inst is GetTabUp) {
      bind(inst.dst);
    } else if (inst is NewTable) {
      bind(inst.dst);
    } else if (inst is Self) {
      bind(inst.dst);
    } else if (inst is Vararg) {
      bind(inst.dst);
    } else if (inst is Closure) {
      bind(inst.dst);
    } else if (inst is Call) {
      // The func register is the result region start; bind it if the
      // prefix evaluation didn't already (e.g. bare name).
      bind(inst.func);
    } else if (inst is TailCall) {
      bind(inst.func);
    }
  }

  /// Frees registers whose last use is [inst] (LIFO order, highest slot
  /// first, so a subsequent allocReg reuses the highest freed slot).
  void _freeAtLastUse(IrInst inst) {
    final toFree = <int>[];
    for (final op in _operandsOf(inst)) {
      if (op is Temp) {
        if (_lastUse[op.id] == null || _lastUse[op.id]! > _ordinal) continue;
        final reg = _tempSlots[op.id];
        if (reg != null && !toFree.contains(reg)) toFree.add(reg);
      }
    }
    if (toFree.isEmpty) return;
    toFree.sort((x, y) => y.compareTo(x));
    for (final reg in toFree) {
      // Only free the topmost registers (LIFO discipline).
      if (usedRegs - 1 == reg) {
        freeReg();
      }
    }
  }

  int _ordinal = 0;

  int _encodeFb(int x) {
    if (x < 8) return x;
    int e = 0;
    int v = x;
    while (v >= (8 << 4)) {
      v = (v + 0xf) >> 4;
      e += 4;
    }
    while (v >= (8 << 1)) {
      v = (v + 1) >> 1;
      e++;
    }
    return ((e + 1) << 3) | (v - 8);
  }

  int _resolveOperand(IrOperand op) {
    if (op is Local) {
      // HIR slot ids are lexical; physical registers are assigned by
      // ReserveLocal / first touch through the legacy stack allocator.
      final reg = _localSlots.putIfAbsent(op.slot, allocReg);
      _declaredLocalSlots[op.slot] = reg;
      return reg;
    }
    if (op is Temp) {
      return _tempSlots.putIfAbsent(op.id, () => allocReg());
    }
    if (op is Upval) {
      return _ensureUpval(op.name);
    }
    if (op is Const) {
      throw Exception(
          "Const should go through _resolveRK, not _resolveOperand");
    }
    throw Exception("cannot resolve $op");
  }

  int _resolveRK(IrOperand op, int line) {
    if (op is Const) {
      final idx = op.ref.poolIdx;
      if (idx == null) {
        throw Exception("Const operand with null poolIdx: ${op.ref.value}");
      }
      if (idx > 0xFF) {
        // Const index too large for RK encoding; load it into a scratch
        // register that stays live until the consuming instruction.
        final t = allocReg();
        currentInsts.add(LirLoadK(line, t, idx));
        currentLineNums.add(line);
        _rkScratch.add(t);
        return t;
      }
      return 0x100 + idx;
    }
    return _resolveOperand(op);
  }

  int _ensureUpval(String name) {
    final existing = _upvalNames[name];
    if (existing != null) return existing;
    final idx = _upvals.length;
    // Phase A upvalue resolver: walk the parent chain to decide if this
    // upvalue is captured from a local slot of an enclosing function
    // (instack=1) or from an upvalue of the immediate parent (instack=0).
    if (parent != null) {
      final p = parent!;
      final parentHirSlot = p.ir.locals.indexWhere((l) => l.name == name);
      if (parentHirSlot >= 0) {
        final physical = p.localSlots[parentHirSlot] ?? parentHirSlot;
        _upvals.add(LirUpval(true, physical));
        _upvalNames[name] = idx;
        return idx;
      }
      final parentUpvalIdx = p.upvalNames[name];
      if (parentUpvalIdx != null) {
        _upvals.add(LirUpval(false, parentUpvalIdx));
        _upvalNames[name] = idx;
        return idx;
      }
    }
    // Fallback (shouldn't normally be reached for _ENV).
    _upvals.add(const LirUpval(true, 0));
    _upvalNames[name] = idx;
    return idx;
  }

  void _lowerBinOp(BinOp inst) {
    final a = _resolveOperand(inst.dst);
    final b = _resolveRK(inst.left, inst.line);
    final c = _resolveRK(inst.right, inst.line);
    final kind = inst.kind;
    if (_isArithBitwise(kind)) {
      currentInsts.add(LirBinaryOp(inst.line, a, b, c, kind));
      currentLineNums.add(inst.line);
      return;
    }
    // Comparison ops: EQ/LT/LE. These use the pattern:
    //   if (RK(B) <=> RK(C)) ~= A then pc++
    // followed by LOADBOOL false/true to load a. In Lua 5.3, the
    // canonical pattern is:
    //   [EQ/LT/LE with A=1 to skip on mismatch, jump over LOADBOOL]
    //   LOADBOOL r[a], 0, 1
    //   LOADBOOL r[a], 1, 0
    // This pattern is replicated here.
    currentInsts.add(LirBinaryOp(inst.line, a, b, c, kind));
    currentLineNums.add(inst.line);
    currentInsts.add(LirJmp(inst.line, 0, 1, null, -1, fixed: true));
    currentLineNums.add(inst.line);
    currentInsts.add(LirLoadBool(inst.line, a, 0, 1));
    currentLineNums.add(inst.line);
    currentInsts.add(LirLoadBool(inst.line, a, 1, 0));
    currentLineNums.add(inst.line);
  }

  bool _isArithBitwise(BinOpKind k) {
    switch (k) {
      case BinOpKind.add:
      case BinOpKind.sub:
      case BinOpKind.mul:
      case BinOpKind.mod:
      case BinOpKind.pow:
      case BinOpKind.div:
      case BinOpKind.idiv:
      case BinOpKind.band:
      case BinOpKind.bor:
      case BinOpKind.bxor:
      case BinOpKind.shl:
      case BinOpKind.shr:
        return true;
      default:
        return false;
    }
  }

  void _lowerUnOp(UnOp inst) {
    final a = _resolveOperand(inst.dst);
    final b = _resolveOperand(inst.src);
    currentInsts.add(LirUnaryOp(inst.line, a, b, inst.kind));
    currentLineNums.add(inst.line);
  }

  void _lowerConcat(Concat inst) {
    final a = _resolveOperand(inst.dst);
    if (inst.srcs.isEmpty) return;
    final n = inst.srcs.length;
    final srcRegs = <int>[];
    for (final op in inst.srcs) {
      srcRegs.add(_resolveOperand(op));
    }
    // CONCAT requires operands in consecutive registers R(a+1)..R(a+n).
    // Sources that already live inside the target range would be clobbered
    // by alignment, so copy them up to scratch registers first.
    final scratch = <int?>[];
    for (int i = 0; i < n; i++) {
      final target = a + 1 + i;
      if (srcRegs[i] >= a + 1 && srcRegs[i] <= a + n && srcRegs[i] != target) {
        final s = allocReg();
        scratch.add(s);
        currentInsts.add(LirMove(inst.line, s, srcRegs[i]));
        currentLineNums.add(inst.line);
      } else {
        scratch.add(null);
      }
    }
    for (int i = 0; i < n; i++) {
      final target = a + 1 + i;
      final src = scratch[i] ?? srcRegs[i];
      if (src != target) {
        currentInsts.add(LirMove(inst.line, target, src));
        currentLineNums.add(inst.line);
      }
    }
    for (int i = n - 1; i >= 0; i--) {
      if (scratch[i] != null) freeReg();
    }
    if (usedRegs <= a + n) usedRegs = a + n + 1;
    if (usedRegs > maxRegs) maxRegs = usedRegs;
    currentInsts.add(LirConcat(inst.line, a, a + 1, a + n));
    currentLineNums.add(inst.line);
  }

  void _lowerNumericFor(NumericFor inst) {
    final a = _resolveOperand(inst.base);
    // sBx is patched at the backend by computing the offset between
    // this FORPREP's pc and the FORLOOP's pc.
    currentInsts.add(LirForPrep(inst.line, a, 0, -1));
    currentLineNums.add(inst.line);
  }

  void _lowerLoopBack(LoopBack inst) {
    final a = _resolveOperand(inst.base);
    // sBx is patched at the backend to point back to the matching FORPREP
    // earlier in the same block.
    currentInsts.add(LirForLoop(inst.line, a, 0, -1));
    currentLineNums.add(inst.line);
  }

  void _lowerIterFor(IterFor inst) {
    final a = _resolveOperand(inst.generator);
    currentInsts.add(LirTForLoop(inst.line, a + 2, 0, inst.blockId));
    currentLineNums.add(inst.line);
  }

  void _lowerCall(Call inst) {
    final a = _resolveOperand(inst.func);
    // The VM reads the function from R(A) and the arguments from
    // R(A+1)..R(A+nArgs). Temps that were lazily bound elsewhere are
    // moved into position first.
    _alignArgs(inst.args, a, inst.nArgs, inst.line,
        baseOffset: inst.hasSelf ? 1 : 0);
    final b = inst.nArgs == -1 ? 0 : inst.nArgs + 1;
    final c = inst.nRet == -1 ? 0 : inst.nRet + 1;
    if (inst.nArgs >= 1) _occupyReg(a + inst.nArgs);
    currentInsts
        .add(LirCall(inst.line, a, b, c, async: inst.kind == CallKind.async));
    currentLineNums.add(inst.line);
    // Multi-result calls write R(A)..R(A+nRet-1); bind the result slots
    // (assigned after the call) to those registers.
    _bindResultSlots(inst.resultSlots, a, inst.line);
  }

  /// Moves argument temps so they sit contiguously after R([a]) when the
  /// call is emitted. [baseOffset] is 1 for method calls (R(A+1) holds the
  /// receiver). For `nArgs == -1` (B=0, args extend to the top of the
  /// stack) only the first argument is realigned — later args are created
  /// after it in order and already adjacent.
  void _alignArgs(List<IrOperand> args, int a, int nArgs, int line,
      {int baseOffset = 0}) {
    final base = a + 1 + baseOffset;
    if (nArgs == -1) {
      if (args.isEmpty) return;
      final reg = _resolveOperand(args.first);
      if (reg != base) {
        currentInsts.add(LirMove(line, base, reg));
        currentLineNums.add(line);
      }
      return;
    }
    for (int i = 0; i < nArgs - baseOffset && i < args.length; i++) {
      final expected = base + i;
      final reg = _resolveOperand(args[i]);
      if (reg != expected) {
        currentInsts.add(LirMove(line, expected, reg));
        currentLineNums.add(line);
      }
    }
  }

  /// Binds multi-value result slots to A+1.. (the func register itself is
  /// already bound to A). Result slots are only ever read after the call,
  /// so overriding an existing (unused) binding is safe. The result region
  /// is kept occupied so later temp allocations don't clobber it.
  void _bindResultSlots(List<IrOperand> slots, int a, int line) {
    for (int k = 0; k < slots.length; k++) {
      final op = slots[k];
      if (op is Temp) {
        final reg = a + k + 1;
        _tempSlots[op.id] = reg;
        if (usedRegs <= reg) usedRegs = reg + 1;
        if (usedRegs > maxRegs) maxRegs = usedRegs;
      }
    }
  }

  void _lowerGoto(Goto inst) {
    // sBx is patched by the backend from LirJmp.targetBlockId.
    final jmp = LirJmp(
        inst.line,
        inst.closeFromSlot ?? 0,
        0, // sBx patched later
        inst.closeFromSlot,
        inst.targetBlockId);
    currentInsts.add(jmp);
    currentLineNums.add(inst.line);
  }

  void _lowerJump(Jump inst) {
    final jmp = LirJmp(inst.line, inst.closeFromSlot ?? 0, 0,
        inst.closeFromSlot, inst.targetBlockId);
    currentInsts.add(jmp);
    currentLineNums.add(inst.line);
  }

  void _lowerBranch(Branch inst) {
    final a = _resolveOperand(inst.cond);
    // TEST r[a], 0 -> if truthy then pc++ (skip the JMP below).
    // The true path falls through into the block that immediately follows;
    // the JMP (taken on the false path) targets the false block.
    currentInsts.add(LirTest(inst.line, a, 0));
    currentLineNums.add(inst.line);
    final jmp = LirJmp(inst.line, 0, 0, inst.closeFromSlot, inst.falseBlockId);
    currentInsts.add(jmp);
    currentLineNums.add(inst.line);
  }
}
