import '../../ir/ir_function.dart';
import '../../ir/ir_inst.dart';
import '../../ir/ir_operand.dart';
import '../../ir/ir_pass.dart';

/// Conservative MOVE coalescing.
///
/// Only two patterns are handled:
///
/// 1. `Move dst, dst` — self copy, deleted.
/// 2. `LoadConst src, ref` immediately followed by `Move dst, src` (same
///    for `LoadBool` / `LoadNil`) — both replaced by a single load into
///    `dst`.
///
/// Pattern 2 only fires when:
///
/// - `dst` was already reserved earlier in the same block
///   (`Reserve`/`ReserveLocal`), and
/// - the loaded source has exactly one use (the following `Move`), so
///   removing the load cannot leave later uses reading an undefined
///   register.
///
/// The reservation condition keeps the register-allocation ordering
/// identical to the uncoalesced sequence, which matters for the
/// call-result and `SETLIST B=0` contiguity assumptions.
class MoveCoalescingPass implements IrPass {
  const MoveCoalescingPass();

  @override
  String get name => 'move-coalescing';

  @override
  void run(IrFunction fn) {
    final tempUses = <int, int>{};
    final localUses = <int, int>{};
    _collectUseCounts(fn, tempUses, localUses);

    for (final block in fn.blocks) {
      _runBlock(block, tempUses, localUses);
    }
  }

  void _runBlock(
      IrBlock block, Map<int, int> tempUses, Map<int, int> localUses) {
    final out = <IrInst>[];
    final reserved = <String>{};
    var i = 0;

    while (i < block.insts.length) {
      final inst = block.insts[i];
      _markReserved(inst, reserved);

      final src = _dstOf(inst);
      final next = i + 1 < block.insts.length ? block.insts[i + 1] : null;
      if (src != null &&
          next is Move &&
          _sameOperand(next.src, src) &&
          _useCount(src, tempUses, localUses) == 1 &&
          _isReserved(next.dst, reserved)) {
        if (inst is LoadConst) {
          out.add(LoadConst(next.line, next.dst, inst.ref));
          i += 2;
          continue;
        }
        if (inst is LoadBool) {
          out.add(LoadBool(next.line, next.dst, inst.value));
          i += 2;
          continue;
        }
        if (inst is LoadNil) {
          out.add(LoadNil(next.line, next.dst));
          i += 2;
          continue;
        }
      }

      if (inst is Move && _sameOperand(inst.dst, inst.src)) {
        i++;
        continue;
      }

      out.add(inst);
      i++;
    }

    block.insts
      ..clear()
      ..addAll(out);
  }

  IrOperand? _dstOf(IrInst inst) {
    if (inst is LoadConst) return inst.dst;
    if (inst is LoadBool) return inst.dst;
    if (inst is LoadNil) return inst.dst;
    return null;
  }

  int _useCount(IrOperand op, Map<int, int> tempUses, Map<int, int> localUses) {
    if (op is Temp) return tempUses[op.id] ?? 0;
    if (op is Local) return localUses[op.slot] ?? 0;
    return 0;
  }

  void _collectUseCounts(
      IrFunction fn, Map<int, int> tempUses, Map<int, int> localUses) {
    for (final block in fn.blocks) {
      for (final inst in block.insts) {
        for (final op in _readOperandsOf(inst)) {
          if (op is Temp) {
            tempUses[op.id] = (tempUses[op.id] ?? 0) + 1;
          } else if (op is Local) {
            localUses[op.slot] = (localUses[op.slot] ?? 0) + 1;
          }
        }
      }
    }
  }

  List<IrOperand> _readOperandsOf(IrInst inst) {
    final ops = <IrOperand>[];

    void add(IrOperand? op) {
      if (op != null) ops.add(op);
    }

    void addAll(List<IrOperand> list) => ops.addAll(list);

    if (inst is Move) {
      add(inst.src);
    } else if (inst is BinOp) {
      add(inst.left);
      add(inst.right);
    } else if (inst is UnOp) {
      add(inst.src);
    } else if (inst is Concat) {
      addAll(inst.srcs);
    } else if (inst is Len) {
      add(inst.src);
    } else if (inst is GetTable) {
      add(inst.src);
      add(inst.key);
    } else if (inst is SetTable) {
      add(inst.src);
      add(inst.key);
      add(inst.value);
    } else if (inst is SetUpval) {
      add(inst.src);
    } else if (inst is GetTabUp) {
      add(inst.upval);
      add(inst.key);
    } else if (inst is SetTabUp) {
      add(inst.upval);
      add(inst.key);
      add(inst.value);
    } else if (inst is SetList) {
      add(inst.dst);
      addAll(inst.elements);
    } else if (inst is Call) {
      add(inst.func);
      addAll(inst.args);
    } else if (inst is TailCall) {
      add(inst.func);
      addAll(inst.args);
    } else if (inst is Self) {
      add(inst.src);
      add(inst.key);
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
      add(inst.src);
    } else if (inst is Branch) {
      add(inst.cond);
    }
    return ops;
  }

  void _markReserved(IrInst inst, Set<String> reserved) {
    if (inst is Reserve) {
      final key = _key(inst.dst);
      if (key != null) reserved.add(key);
    } else if (inst is ReserveLocal) {
      reserved.add('L${inst.slot}');
    }
  }

  bool _isReserved(IrOperand op, Set<String> reserved) {
    final key = _key(op);
    return key != null && reserved.contains(key);
  }

  String? _key(IrOperand op) {
    if (op is Local) return 'L${op.slot}';
    if (op is Temp) return 'T${op.id}';
    return null;
  }

  bool _sameOperand(IrOperand a, IrOperand b) {
    if (a is Local && b is Local) return a.slot == b.slot;
    if (a is Temp && b is Temp) return a.id == b.id;
    if (a is Upval && b is Upval) return a.name == b.name;
    if (a is Const && b is Const) return identical(a.ref, b.ref);
    return false;
  }
}
