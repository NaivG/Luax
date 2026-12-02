import 'dart:math' as math;

import '../../../number/lua_math.dart';
import '../../../number/lua_number.dart';
import '../../ir/ir_function.dart';
import '../../ir/ir_inst.dart';
import '../../ir/ir_operand.dart';
import '../../ir/ir_pass.dart';

/// Block-local constant propagation.
///
/// Tracks constant facts for definitions that occur inside the current HIR
/// block and uses them to:
///
/// - replace register operands with [Const] in RK positions,
/// - fold constant `BinOp` / `UnOp` instructions into `LoadConst` /
///   `LoadBool`,
/// - rewrite `Branch` instructions whose condition is a known constant.
///
/// Facts are discarded at every block boundary and after any
/// control-transfer instruction: HIR blocks are emission units, not strict
/// basic blocks, so code after a jump/branch is unreachable and must not be
/// treated as if it executes.
class ConstPropagationPass implements IrPass {
  const ConstPropagationPass();

  @override
  String get name => 'const-propagation';

  @override
  void run(IrFunction fn) {
    for (int i = 0; i < fn.blocks.length; i++) {
      final nextBlockId = i + 1 < fn.blocks.length ? fn.blocks[i + 1].id : -1;
      _runBlock(fn, fn.blocks[i], nextBlockId);
    }
  }

  void _runBlock(IrFunction fn, IrBlock block, int nextBlockId) {
    final out = <IrInst>[];
    final localFacts = <int, ConstRef>{};
    final tempFacts = <int, ConstRef>{};
    var unreachable = false;

    for (final inst in block.insts) {
      if (unreachable) {
        out.add(inst);
        continue;
      }
      final rewritten = _rewrite(fn, inst, nextBlockId, localFacts, tempFacts);
      out.addAll(rewritten);
      if (_isBarrier(inst)) {
        unreachable = true;
        localFacts.clear();
        tempFacts.clear();
      } else if (_isLoopBoundary(inst)) {
        // Loop-related instructions are control-flow joins in the HIR
        // emission layout (a numeric-for body lives in the same block as
        // its FORPREP). Facts from before the loop are only valid for the
        // first iteration, so drop them at the boundary.
        localFacts.clear();
        tempFacts.clear();
      } else if (_mayInvokeUserCode(inst) && !_isPrimitiveOnly(rewritten)) {
        // User code can mutate any local captured as an upvalue, even
        // through an unrelated call or metamethod. Temps are not
        // addressable, so their facts remain valid.
        localFacts.clear();
      }
    }

    block.insts
      ..clear()
      ..addAll(out);
  }

  List<IrInst> _rewrite(
    IrFunction fn,
    IrInst inst,
    int nextBlockId,
    Map<int, ConstRef> localFacts,
    Map<int, ConstRef> tempFacts,
  ) {
    if (inst is LoadConst) {
      _recordDef(inst.dst, inst.ref, localFacts, tempFacts);
      return [inst];
    }
    if (inst is LoadBool) {
      final ref = _intern(fn, inst.value);
      _recordDef(inst.dst, ref, localFacts, tempFacts);
      return [inst];
    }
    if (inst is LoadNil) {
      final ref = _intern(fn, null);
      _recordDef(inst.dst, ref, localFacts, tempFacts);
      return [inst];
    }

    if (inst is Branch) {
      final cond = inst.cond;
      final fact =
          cond is Const ? cond.ref : _factOf(cond, localFacts, tempFacts);
      if (fact != null) {
        if (_isTruthy(fact.value)) {
          // True path: fall-through into the next block when the builder
          // encoded it as -1 (implicit) or as the physical next block.
          if (inst.trueBlockId < 0 || inst.trueBlockId == nextBlockId) {
            return const [];
          }
          return [Jump(inst.line, inst.trueBlockId, inst.closeFromSlot)];
        }
        if (inst.falseBlockId >= 0) {
          return [Jump(inst.line, inst.falseBlockId, inst.closeFromSlot)];
        }
      }
      _killDefs(inst, localFacts, tempFacts);
      return [inst];
    }

    if (inst is BinOp) {
      final left = _rk(inst.left, localFacts, tempFacts);
      final right = _rk(inst.right, localFacts, tempFacts);
      if (left is Const && right is Const) {
        final folded = _foldBinOp(fn, inst, left.ref, right.ref);
        if (folded != null) {
          _recordResult(fn, folded, localFacts, tempFacts);
          return [folded];
        }
      }
      final out = BinOp(inst.line, inst.dst, inst.kind, left, right);
      _killDefs(out, localFacts, tempFacts);
      return [out];
    }

    if (inst is UnOp) {
      final srcRef = inst.src is Const
          ? (inst.src as Const).ref
          : _factOf(inst.src, localFacts, tempFacts);
      if (srcRef != null) {
        final folded = _foldUnOp(fn, inst, srcRef);
        if (folded != null) {
          _recordResult(fn, folded, localFacts, tempFacts);
          return [folded];
        }
      }
      _killDefs(inst, localFacts, tempFacts);
      return [inst];
    }

    final rkRewritten = _rewriteRk(inst, localFacts, tempFacts);
    if (rkRewritten != null) {
      _killDefs(inst, localFacts, tempFacts);
      return [rkRewritten];
    }
    _killDefs(inst, localFacts, tempFacts);
    return [inst];
  }

  IrInst? _rewriteRk(
    IrInst inst,
    Map<int, ConstRef> localFacts,
    Map<int, ConstRef> tempFacts,
  ) {
    IrOperand rk(IrOperand op) => _rk(op, localFacts, tempFacts);

    if (inst is GetTable) {
      return GetTable(inst.line, inst.dst, inst.src, rk(inst.key));
    }
    if (inst is SetTable) {
      return SetTable(inst.line, inst.src, rk(inst.key), rk(inst.value));
    }
    if (inst is GetTabUp) {
      return GetTabUp(inst.line, inst.dst, inst.upval, rk(inst.key));
    }
    if (inst is SetTabUp) {
      return SetTabUp(inst.line, inst.upval, rk(inst.key), rk(inst.value));
    }
    if (inst is Self) {
      return Self(inst.line, inst.dst, inst.src, rk(inst.key));
    }
    return null;
  }

  IrInst? _foldBinOp(
      IrFunction fn, BinOp inst, ConstRef leftRef, ConstRef rightRef) {
    final a = leftRef.value;
    final b = rightRef.value;

    final intFolded = _foldIntArith(fn, inst, a, b);
    if (intFolded != null) return intFolded;

    final floatFolded = _foldFloatArith(fn, inst, a, b);
    if (floatFolded != null) return floatFolded;

    return _foldComparison(inst, a, b);
  }

  IrInst? _foldIntArith(IrFunction fn, BinOp inst, Object? a, Object? b) {
    final ia = _toInt(a);
    final ib = _toInt(b);
    if (ia == null || ib == null) return null;

    switch (inst.kind) {
      case BinOpKind.add:
        return _loadConst(fn, inst.line, inst.dst, ia + ib);
      case BinOpKind.sub:
        return _loadConst(fn, inst.line, inst.dst, ia - ib);
      case BinOpKind.mul:
        return _loadConst(fn, inst.line, inst.dst, ia * ib);
      case BinOpKind.idiv:
        return ib == 0
            ? null
            : _loadConst(fn, inst.line, inst.dst, LuaMath.iFloorDiv(ia, ib));
      case BinOpKind.mod:
        return ib == 0
            ? null
            : _loadConst(fn, inst.line, inst.dst, LuaMath.iFloorMod(ia, ib));
      case BinOpKind.band:
        return _loadConst(fn, inst.line, inst.dst, ia & ib);
      case BinOpKind.bor:
        return _loadConst(fn, inst.line, inst.dst, ia | ib);
      case BinOpKind.bxor:
        return _loadConst(fn, inst.line, inst.dst, ia ^ ib);
      case BinOpKind.shl:
        return _loadConst(fn, inst.line, inst.dst, LuaMath.shiftLeft(ia, ib));
      case BinOpKind.shr:
        return _loadConst(fn, inst.line, inst.dst, LuaMath.shiftRight(ia, ib));
      default:
        return null;
    }
  }

  IrInst? _foldFloatArith(IrFunction fn, BinOp inst, Object? a, Object? b) {
    final fa = _toDouble(a);
    final fb = _toDouble(b);
    if (fa == null || fb == null) return null;

    switch (inst.kind) {
      case BinOpKind.add:
        return _loadConst(fn, inst.line, inst.dst, fa + fb);
      case BinOpKind.sub:
        return _loadConst(fn, inst.line, inst.dst, fa - fb);
      case BinOpKind.mul:
        return _loadConst(fn, inst.line, inst.dst, fa * fb);
      case BinOpKind.pow:
        return _loadConst(fn, inst.line, inst.dst, math.pow(fa, fb).toDouble());
      case BinOpKind.div:
        return fb == 0 ? null : _loadConst(fn, inst.line, inst.dst, fa / fb);
      case BinOpKind.idiv:
        return fb == 0
            ? null
            : _loadConst(fn, inst.line, inst.dst, LuaMath.floorDiv(fa, fb));
      case BinOpKind.mod:
        return fb == 0
            ? null
            : _loadConst(fn, inst.line, inst.dst, LuaMath.floorMod(fa, fb));
      default:
        return null;
    }
  }

  IrInst? _foldComparison(BinOp inst, Object? a, Object? b) {
    switch (inst.kind) {
      case BinOpKind.eq:
      case BinOpKind.ne:
        if (!_isEqualityFoldable(a) || !_isEqualityFoldable(b)) return null;
        final eq = a == b;
        return LoadBool(
            inst.line, inst.dst, inst.kind == BinOpKind.eq ? eq : !eq);
      case BinOpKind.lt:
      case BinOpKind.gt:
      case BinOpKind.le:
      case BinOpKind.ge:
        int cmp;
        if (a is num && b is num) {
          cmp = a.compareTo(b);
        } else if (a is String && b is String) {
          cmp = a.compareTo(b);
        } else {
          return null;
        }
        final result = switch (inst.kind) {
          BinOpKind.lt => cmp < 0,
          BinOpKind.gt => cmp > 0,
          BinOpKind.le => cmp <= 0,
          _ => cmp >= 0,
        };
        return LoadBool(inst.line, inst.dst, result);
      default:
        return null;
    }
  }

  IrInst? _foldUnOp(IrFunction fn, UnOp inst, ConstRef srcRef) {
    final v = srcRef.value;
    switch (inst.kind) {
      case UnOpKind.not_:
        return LoadBool(inst.line, inst.dst, _isTruthy(v));
      case UnOpKind.neg:
        if (v is int) return _loadConst(fn, inst.line, inst.dst, -v);
        if (v is double) return _loadConst(fn, inst.line, inst.dst, -v);
        return null;
      case UnOpKind.bnot:
        if (v is int) return _loadConst(fn, inst.line, inst.dst, ~v);
        if (v is double && LuaNumber.isInteger(v)) {
          return _loadConst(fn, inst.line, inst.dst, ~v.toInt());
        }
        return null;
      case UnOpKind.len:
        return null;
    }
  }

  LoadConst _loadConst(IrFunction fn, int line, IrOperand dst, Object? value) {
    return LoadConst(line, dst, _intern(fn, value));
  }

  ConstRef _intern(IrFunction fn, Object? value) {
    return ConstRef(fn.internConst(value), value);
  }

  bool _isTruthy(Object? value) => value != null && value != false;

  bool _isEqualityFoldable(Object? value) {
    return value == null || value is bool || value is String || value is num;
  }

  int? _toInt(Object? value) {
    if (value is int) return value;
    if (value is double && LuaNumber.isInteger(value)) return value.toInt();
    return null;
  }

  double? _toDouble(Object? value) {
    if (value is int) return value.toDouble();
    if (value is double) return value;
    return null;
  }

  IrOperand _rk(
    IrOperand op,
    Map<int, ConstRef> localFacts,
    Map<int, ConstRef> tempFacts,
  ) {
    final fact = _factOf(op, localFacts, tempFacts);
    return fact == null ? op : Const(fact);
  }

  ConstRef? _factOf(
    IrOperand op,
    Map<int, ConstRef> localFacts,
    Map<int, ConstRef> tempFacts,
  ) {
    if (op is Local) return localFacts[op.slot];
    if (op is Temp) return tempFacts[op.id];
    return null;
  }

  void _recordDef(
    IrOperand op,
    ConstRef ref,
    Map<int, ConstRef> localFacts,
    Map<int, ConstRef> tempFacts,
  ) {
    if (op is Local) {
      localFacts[op.slot] = ref;
    } else if (op is Temp) {
      tempFacts[op.id] = ref;
    }
  }

  void _recordResult(
    IrFunction fn,
    IrInst folded,
    Map<int, ConstRef> localFacts,
    Map<int, ConstRef> tempFacts,
  ) {
    if (folded is LoadConst) {
      _recordDef(folded.dst, folded.ref, localFacts, tempFacts);
    } else if (folded is LoadBool) {
      _recordDef(folded.dst, _intern(fn, folded.value), localFacts, tempFacts);
    }
  }

  void _killDefs(
    IrInst inst,
    Map<int, ConstRef> localFacts,
    Map<int, ConstRef> tempFacts,
  ) {
    void kill(IrOperand op) {
      if (op is Local) {
        localFacts.remove(op.slot);
      } else if (op is Temp) {
        tempFacts.remove(op.id);
      }
    }

    void killAll(List<IrOperand> ops) {
      for (final op in ops) {
        kill(op);
      }
    }

    if (inst is Move) {
      kill(inst.dst);
    } else if (inst is BinOp) {
      kill(inst.dst);
    } else if (inst is UnOp) {
      kill(inst.dst);
    } else if (inst is Concat) {
      kill(inst.dst);
    } else if (inst is Len) {
      kill(inst.dst);
    } else if (inst is GetTable) {
      kill(inst.dst);
    } else if (inst is GetUpval) {
      kill(inst.dst);
    } else if (inst is GetTabUp) {
      kill(inst.dst);
    } else if (inst is NewTable) {
      kill(inst.dst);
    } else if (inst is Self) {
      kill(inst.dst);
    } else if (inst is Vararg) {
      kill(inst.dst);
      killAll(inst.resultSlots);
    } else if (inst is Call) {
      kill(inst.func);
      killAll(inst.resultSlots);
    } else if (inst is TailCall) {
      kill(inst.func);
    } else if (inst is Closure) {
      kill(inst.dst);
    } else if (inst is TestSet) {
      kill(inst.dst);
    } else if (inst is NumericFor) {
      kill(inst.base);
    } else if (inst is LoopBack) {
      kill(inst.base);
    } else if (inst is IterFor) {
      kill(inst.generator);
    } else if (inst is TForCall) {
      kill(inst.generator);
    }
  }

  /// True when [rewritten] contains only primitive-constant work, which
  /// cannot dispatch a metamethod and therefore cannot mutate a captured
  /// local. Constant-folded loads and all-constant arithmetic/concat fall
  /// into this category.
  bool _isPrimitiveOnly(List<IrInst> rewritten) {
    if (rewritten.length != 1) return false;
    final inst = rewritten.single;
    if (inst is LoadConst || inst is LoadBool || inst is LoadNil) return true;
    if (inst is BinOp) return inst.left is Const && inst.right is Const;
    if (inst is UnOp) return inst.src is Const;
    if (inst is Concat) return inst.srcs.every((src) => src is Const);
    if (inst is Len) return inst.src is Const;
    return false;
  }

  /// Instructions that can run arbitrary Lua code (calls and metamethods).
  /// Any such instruction may mutate a captured local, invalidating every
  /// fact about locals. Temps cannot be captured, so they are unaffected.
  bool _mayInvokeUserCode(IrInst inst) {
    return inst is Call ||
        inst is BinOp ||
        inst is UnOp ||
        inst is Concat ||
        inst is Len ||
        inst is GetTable ||
        inst is SetTable ||
        inst is GetTabUp ||
        inst is SetTabUp ||
        inst is Self;
  }

  bool _isBarrier(IrInst inst) {
    return inst is Return ||
        inst is TailCall ||
        inst is Jump ||
        inst is Goto ||
        inst is Break ||
        inst is Branch;
  }

  bool _isLoopBoundary(IrInst inst) {
    return inst is NumericFor ||
        inst is LoopBack ||
        inst is IterFor ||
        inst is TForCall;
  }
}
