import '../../ir/ir_function.dart';
import '../../ir/ir_inst.dart';
import '../../ir/ir_operand.dart';
import '../../ir/ir_pass.dart';

/// Simplifies branches whose condition operand is already a constant.
///
/// `ConstPropagationPass` handles the common case where constness is only
/// known from a tracked fact; this pass is the safety net for `Branch`
/// instructions that carry a literal [Const] condition directly.
class BranchSimplificationPass implements IrPass {
  const BranchSimplificationPass();

  @override
  String get name => 'branch-simplification';

  @override
  void run(IrFunction fn) {
    for (int i = 0; i < fn.blocks.length; i++) {
      final nextBlockId = i + 1 < fn.blocks.length ? fn.blocks[i + 1].id : -1;
      _runBlock(fn.blocks[i], nextBlockId);
    }
  }

  void _runBlock(IrBlock block, int nextBlockId) {
    final out = <IrInst>[];
    for (final inst in block.insts) {
      if (inst is Branch && inst.cond is Const) {
        final value = (inst.cond as Const).ref.value;
        if (_isTruthy(value)) {
          if (inst.trueBlockId < 0 || inst.trueBlockId == nextBlockId) {
            continue;
          }
          out.add(Jump(inst.line, inst.trueBlockId, inst.closeFromSlot));
          continue;
        }
        if (inst.falseBlockId >= 0) {
          out.add(Jump(inst.line, inst.falseBlockId, inst.closeFromSlot));
          continue;
        }
      }
      out.add(inst);
    }
    block.insts
      ..clear()
      ..addAll(out);
  }

  bool _isTruthy(Object? value) => value != null && value != false;
}
