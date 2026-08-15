import 'dart:typed_data';

import '../../binchunk/binary_chunk.dart';
import '../../vm/instruction.dart';
import '../../vm/opcodes.dart';
import '../ir/ir_inst.dart';
import '../lir/lir_builder.dart';

/// Encodes an [LirFunction] into a Lua 5.3 [Prototype].
class Lua53Backend implements Backend {
  @override
  Prototype emitModule(LirFunction root) => emitFunction(root);

  @override
  Prototype emitFunction(LirFunction fn) {
    final state = _State(fn);
    return state.emit();
  }
}

abstract class Backend {
  Prototype emitModule(LirFunction root);
  Prototype emitFunction(LirFunction fn);
}

/// Patch descriptor: pcIdx → jump instruction (which carries its own
/// targetBlockId).
class _PendingJump {
  final int pcIdx;
  final int targetBlockId;
  final JumpKind kind;
  _PendingJump(this.pcIdx, this.targetBlockId, this.kind);
}

enum JumpKind { jmp, forPrep, forLoop, tForLoop }

class _LocVarBuilder {
  final String name;
  final int startPC;
  int endPC = 0;
  _LocVarBuilder(this.name, this.startPC);
}

class _State {
  final LirFunction fn;
  final List<int> code = <int>[];
  final List<int> lineNums = <int>[];
  final Map<int, _LocVarBuilder> locVarBuilders = <int, _LocVarBuilder>{};
  final List<_PendingJump> pending = <_PendingJump>[];
  // For each block, the code index of its first instruction.
  final Map<int, int> blockStartPc = <int, int>{};
  // FORPREP pc -> matching FORLOOP pc, and the reverse. Function-wide:
  // the FORLOOP may live in a different block than its FORPREP when the
  // loop body contains if/goto statements.
  final Map<int, int> forPrepToForLoop = <int, int>{};
  final Map<int, int> forLoopToForPrep = <int, int>{};

  _State(this.fn);

  Prototype emit() {
    _emitBlocks();
    _patchJmps();
    _patchForLoops();
    final proto = Prototype();
    proto.source = '';
    proto.lineDefined = fn.line == 0 ? 0 : fn.line;
    proto.lastLineDefined =
        fn.line == 0 ? 0 : (fn.lastLine == 0 ? 0 : fn.lastLine);
    proto.numParams = fn.numParams;
    proto.isVararg = fn.isVararg ? 1 : 0;
    proto.maxStackSize = fn.maxStackSize;
    proto.code = Uint32List.fromList(code);
    proto.lineInfo = Uint32List.fromList(lineNums);
    proto.constants = List<Object?>.from(fn.ir.consts);
    proto.upvalues = _buildUpvalues();
    proto.upvalueNames = _buildUpvalueNames();
    proto.locVars = _buildLocVars();
    proto.protos =
        fn.subFuncs.map((sub) => Lua53Backend().emitFunction(sub)).toList();
    return proto;
  }

  void _emitBlocks() {
    for (int bi = 0; bi < fn.blocks.length; bi++) {
      final lb = fn.blocks[bi];
      blockStartPc[bi] = code.length;
      for (int i = 0; i < lb.insts.length; i++) {
        final inst = lb.insts[i];
        if (inst is LirForPrep) {
          forPrepToForLoop[code.length] = -1; // patched by _patchForLoops
        } else if (inst is LirForLoop) {
          // Pair with the most recent FORPREP that's still unpaired
          // (stack order, so nested loops pair correctly).
          int? pendingKey;
          for (final k in forPrepToForLoop.keys) {
            if (forPrepToForLoop[k] == -1) pendingKey = k;
          }
          if (pendingKey != null) {
            forPrepToForLoop[pendingKey] = code.length;
            forLoopToForPrep[code.length] = pendingKey;
          }
        }
        _emitOne(inst, lb.lineNums[i]);
      }
    }
  }

  /// Resolves FORPREP/FORLOOP pairs now that every block's code is known.
  void _patchForLoops() {
    forPrepToForLoop.forEach((prepPc, loopPc) {
      if (loopPc < 0) return;
      // FORPREP forward jump: targetPc - (pcIdx + 1)
      final sBx = loopPc - (prepPc + 1);
      final i = code[prepPc];
      code[prepPc] =
          (i & 0x3FFF) | (((sBx + Instruction.maxArg_sbx) & 0x3FFFF) << 14);
    });
    forLoopToForPrep.forEach((loopPc, prepPc) {
      if (prepPc < 0) return;
      // FORLOOP backward jump: targetPc - pcIdx
      final sBx = prepPc - loopPc;
      final i = code[loopPc];
      code[loopPc] =
          (i & 0x3FFF) | (((sBx + Instruction.maxArg_sbx) & 0x3FFFF) << 14);
    });
  }

  void _emitOne(LirInst inst, int line) {
    if (inst is LirMove) {
      _emitABC(line, OpCodeKind.MOVE, inst.a, inst.b, 0);
    } else if (inst is LirLoadK) {
      if (inst.bx < (1 << 18)) {
        _emitABx(line, OpCodeKind.LOADK, inst.a, inst.bx);
      } else {
        _emitABx(line, OpCodeKind.LOADKX, inst.a, 0);
        _emitAx(line, OpCodeKind.EXTRAARG, inst.bx);
      }
    } else if (inst is LirLoadKx) {
      _emitABx(line, OpCodeKind.LOADKX, inst.a, 0);
    } else if (inst is LirExtraArg) {
      _emitAx(line, OpCodeKind.EXTRAARG, inst.ax);
    } else if (inst is LirLoadNil) {
      _emitABC(line, OpCodeKind.LOADNIL, inst.a, inst.b, 0);
    } else if (inst is LirLoadBool) {
      _emitABC(line, OpCodeKind.LOADBOOL, inst.a, inst.b, inst.c);
    } else if (inst is LirCall) {
      final op = inst.async ? OpCodeKind.ACALL : OpCodeKind.CALL;
      _emitABC(line, op, inst.a, inst.b, inst.c);
    } else if (inst is LirTailCall) {
      _emitABC(line, OpCodeKind.TAILCALL, inst.a, inst.b, 0);
    } else if (inst is LirReturn) {
      _emitABC(line, OpCodeKind.RETURN, inst.a, inst.b, 0);
    } else if (inst is LirVararg) {
      _emitABC(line, OpCodeKind.VARARG, inst.a, inst.b, 0);
    } else if (inst is LirClosure) {
      _emitABx(line, OpCodeKind.CLOSURE, inst.a, inst.bx);
    } else if (inst is LirNewTable) {
      _emitABC(line, OpCodeKind.NEWTABLE, inst.a, inst.b, inst.c);
    } else if (inst is LirSetList) {
      _emitABC(line, OpCodeKind.SETLIST, inst.a, inst.b, inst.c);
    } else if (inst is LirGetTable) {
      _emitABC(line, OpCodeKind.GETTABLE, inst.a, inst.b, inst.c);
    } else if (inst is LirSetTable) {
      _emitABC(line, OpCodeKind.SETTABLE, inst.a, inst.b, inst.c);
    } else if (inst is LirGetUpval) {
      _emitABC(line, OpCodeKind.GETUPVAL, inst.a, inst.b, 0);
    } else if (inst is LirSetUpval) {
      _emitABC(line, OpCodeKind.SETUPVAL, inst.a, inst.b, 0);
    } else if (inst is LirGetTabUp) {
      _emitABC(line, OpCodeKind.GETTABUP, inst.a, inst.b, inst.c);
    } else if (inst is LirSetTabUp) {
      _emitABC(line, OpCodeKind.SETTABUP, inst.a, inst.b, inst.c);
    } else if (inst is LirSelf) {
      _emitABC(line, OpCodeKind.SELF, inst.a, inst.b, inst.c);
    } else if (inst is LirUnaryOp) {
      _emitABC(line, _unOp(inst.kind), inst.a, inst.b, 0);
    } else if (inst is LirBinaryOp) {
      // Comparison ops in Lua 5.3 are "test-and-skip" instructions:
      // A=1 means "if (RK(B) <=> RK(C)) then pc++". Arith/bitwise ops
      // use the A field as the destination register.
      final isCmp = _isComparison(inst.kind);
      if (isCmp) {
        final (op, b, c, a) = _cmpEncode(inst.kind, inst.b, inst.c);
        _emitABC(line, op, a, b, c);
      } else {
        _emitABC(line, _binOp(inst.kind), inst.a, inst.b, inst.c);
      }
    } else if (inst is LirConcat) {
      _emitABC(line, OpCodeKind.CONCAT, inst.a, inst.b, inst.c);
    } else if (inst is LirTest) {
      _emitABC(line, OpCodeKind.TEST, inst.a, 0, inst.c);
    } else if (inst is LirTestSet) {
      _emitABC(line, OpCodeKind.TESTSET, inst.a, inst.b, inst.c);
    } else if (inst is LirJmp) {
      if (inst.fixed) {
        _emitAsBx(line, OpCodeKind.JMP, inst.a, inst.sBx);
      } else {
        _emitAsBx(line, OpCodeKind.JMP, inst.a, inst.sBx);
        pending.add(
            _PendingJump(code.length - 1, inst.targetBlockId, JumpKind.jmp));
      }
    } else if (inst is LirForPrep) {
      _emitAsBx(line, OpCodeKind.FORPREP, inst.a, inst.sBx);
      // FORPREP/FORLOOP sBx is patched intra-block by _emitBlocks.
    } else if (inst is LirForLoop) {
      _emitAsBx(line, OpCodeKind.FORLOOP, inst.a, inst.sBx);
    } else if (inst is LirTForCall) {
      _emitABC(line, OpCodeKind.TFORCALL, inst.a, 0, inst.c);
    } else if (inst is LirTForLoop) {
      _emitAsBx(line, OpCodeKind.TFORLOOP, inst.a, inst.sBx);
      pending.add(
          _PendingJump(code.length - 1, inst.targetBlockId, JumpKind.tForLoop));
    } else if (inst is LirOpenLocal) {
      locVarBuilders.putIfAbsent(
          inst.slot, () => _LocVarBuilder(inst.name, code.length));
    } else if (inst is LirCloseLocal) {
      final b = locVarBuilders[inst.slot];
      if (b != null) {
        var end = code.length + inst.endPcDelta;
        if (end < 0) end = 0;
        b.endPC = end;
      }
    }
  }

  void _patchJmps() {
    for (final p in pending) {
      final targetPc = blockStartPc[p.targetBlockId] ?? code.length;
      // FORPREP uses `target - (source + 1)` (skips body on iteration end).
      // FORLOOP uses `target - source` (jumps back to FORPREP directly).
      // JMP and TFORLOOP use the same `target - (source + 1)` form.
      final sBx = switch (p.kind) {
        JumpKind.forLoop => targetPc - p.pcIdx,
        _ => targetPc - (p.pcIdx + 1),
      };
      final i = code[p.pcIdx];
      final newI =
          (i & 0x3FFF) | (((sBx + Instruction.maxArg_sbx) & 0x3FFFF) << 14);
      code[p.pcIdx] = newI;
    }
  }

  OpCodeKind _unOp(UnOpKind k) {
    switch (k) {
      case UnOpKind.not_:
        return OpCodeKind.NOT;
      case UnOpKind.neg:
        return OpCodeKind.UNM;
      case UnOpKind.bnot:
        return OpCodeKind.BNOT;
      case UnOpKind.len:
        return OpCodeKind.LEN;
    }
  }

  OpCodeKind _binOp(BinOpKind k) {
    switch (k) {
      case BinOpKind.add:
        return OpCodeKind.ADD;
      case BinOpKind.sub:
        return OpCodeKind.SUB;
      case BinOpKind.mul:
        return OpCodeKind.MUL;
      case BinOpKind.mod:
        return OpCodeKind.MOD;
      case BinOpKind.pow:
        return OpCodeKind.POW;
      case BinOpKind.div:
        return OpCodeKind.DIV;
      case BinOpKind.idiv:
        return OpCodeKind.IDIV;
      case BinOpKind.band:
        return OpCodeKind.BAND;
      case BinOpKind.bor:
        return OpCodeKind.BOR;
      case BinOpKind.bxor:
        return OpCodeKind.BXOR;
      case BinOpKind.shl:
        return OpCodeKind.SHL;
      case BinOpKind.shr:
        return OpCodeKind.SHR;
      case BinOpKind.eq:
      case BinOpKind.ne:
        return OpCodeKind.EQ;
      case BinOpKind.lt:
      case BinOpKind.gt:
        return OpCodeKind.LT;
      case BinOpKind.le:
      case BinOpKind.ge:
        return OpCodeKind.LE;
      case BinOpKind.and_:
      case BinOpKind.or_:
        return OpCodeKind.MOVE;
    }
  }

  bool _isComparison(BinOpKind k) {
    switch (k) {
      case BinOpKind.eq:
      case BinOpKind.ne:
      case BinOpKind.lt:
      case BinOpKind.gt:
      case BinOpKind.le:
      case BinOpKind.ge:
        return true;
      default:
        return false;
    }
  }

  /// Encodes a comparison as a test-and-skip instruction: A=1 skips the
  /// next instruction when the comparison is false (matching the
  /// materialization pattern `cmp A=1; JMP +1; LOADBOOL x2`). `ne` uses
  /// A=0 (skip when true); `gt`/`ge` swap the operands.
  (OpCodeKind, int, int, int) _cmpEncode(BinOpKind k, int b, int c) {
    switch (k) {
      case BinOpKind.eq:
        return (OpCodeKind.EQ, b, c, 1);
      case BinOpKind.ne:
        return (OpCodeKind.EQ, b, c, 0);
      case BinOpKind.lt:
        return (OpCodeKind.LT, b, c, 1);
      case BinOpKind.gt:
        return (OpCodeKind.LT, c, b, 1);
      case BinOpKind.le:
        return (OpCodeKind.LE, b, c, 1);
      case BinOpKind.ge:
        return (OpCodeKind.LE, c, b, 1);
      default:
        throw Exception('not a comparison: $k');
    }
  }

  List<Upvalue?> _buildUpvalues() {
    final list = List<Upvalue?>.filled(fn.upvals.length, null);
    for (int i = 0; i < fn.upvals.length; i++) {
      final uv = fn.upvals[i];
      final up = Upvalue();
      up.instack = uv.instack ? 1 : 0;
      up.idx = uv.idx;
      list[i] = up;
    }
    return list;
  }

  List<String?> _buildUpvalueNames() {
    final list = List<String?>.filled(fn.upvals.length, null);
    fn.upvalNames.forEach((name, idx) {
      list[idx] = name;
    });
    return list;
  }

  List<LocVar?> _buildLocVars() {
    final result = <LocVar?>[];
    for (final ls in fn.ir.locals) {
      final b = locVarBuilders[ls.slot];
      if (b == null) continue;
      final lv = LocVar();
      lv.varName = b.name;
      lv.startPC = b.startPC;
      lv.endPC = b.endPC > 0 ? b.endPC : code.length;
      result.add(lv);
    }
    return result;
  }

  void _emitABC(int line, OpCodeKind opcode, int a, int b, int c) {
    final i = (b << 23) | (c << 14) | (a << 6) | opcode.index;
    code.add(i);
    lineNums.add(line);
  }

  void _emitABx(int line, OpCodeKind opcode, int a, int bx) {
    final i = (bx << 14) | (a << 6) | opcode.index;
    code.add(i);
    lineNums.add(line);
  }

  void _emitAsBx(int line, OpCodeKind opcode, int a, int sBx) {
    final i = ((sBx + Instruction.maxArg_sbx) << 14) | (a << 6) | opcode.index;
    code.add(i);
    lineNums.add(line);
  }

  void _emitAx(int line, OpCodeKind opcode, int ax) {
    final i = (ax << 6) | opcode.index;
    code.add(i);
    lineNums.add(line);
  }
}

// (no extra placeholder types needed)
