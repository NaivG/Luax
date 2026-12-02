import '../ir/ir_function.dart';
import '../ir/ir_inst.dart';
import '../ir/ir_operand.dart';

/// Structural invariant checks for HIR.
///
/// This is a development aid, not a production pass: tests run it after
/// `HirBuilder.build` and after each optimization pass.
class IrVerifier {
  static List<String> verify(IrFunction fn) {
    final errors = <String>[];
    _verifyFn(fn, errors);
    return errors;
  }

  static void _verifyFn(IrFunction fn, List<String> errors) {
    final seenBlockIds = <int>{};
    for (final block in fn.blocks) {
      if (!seenBlockIds.add(block.id)) {
        errors.add('${fn.name}: duplicate block id ${block.id}');
      }
      if (block.id < 0 || block.id >= fn.blocks.length) {
        errors.add('${fn.name}: block id ${block.id} out of range');
      }
      _verifyBlock(fn, block, errors);
    }

    for (final local in fn.locals) {
      if (local.endEmit < local.startEmit) {
        errors.add(
            '${fn.name}: local ${local.name}@${local.slot} endEmit < startEmit');
      }
    }

    for (final sub in fn.subFuncs) {
      _verifyFn(sub, errors);
    }
  }

  static void _verifyBlock(IrFunction fn, IrBlock block, List<String> errors) {
    String where(String msg) => '${fn.name}: block ${block.id}: $msg';

    for (final inst in block.insts) {
      if (inst is Break) {
        errors.add(where('unresolved Break after HIR building'));
      }
      if (inst is Jump && inst.targetBlockId < 0) {
        errors.add(where('Jump with unresolved target'));
      }
      if (inst is Goto && inst.targetBlockId < 0) {
        errors.add(where('Goto with unresolved target'));
      }
      _verifyOperands(fn, inst, errors, where);
    }
  }

  static void _verifyOperands(
    IrFunction fn,
    IrInst inst,
    List<String> errors,
    String Function(String) where,
  ) {
    final operands = operandsOf(inst);
    for (final op in operands) {
      if (op is Local) {
        if (op.slot < 0 || op.slot >= fn.locals.length) {
          errors.add(where('Local slot ${op.slot} out of range'));
        }
      } else if (op is Temp) {
        if (op.id < 0) {
          errors.add(where('negative Temp id'));
        }
      } else if (op is Const) {
        final idx = op.ref.poolIdx;
        if (idx == null) {
          // Documented placeholder form (Const(null, null)); only null
          // values may use it.
          if (op.ref.value != null) {
            errors.add(where('Const with null poolIdx and non-null value'));
          }
        } else if (idx < 0 || idx >= fn.consts.length) {
          errors.add(where('Const pool index $idx out of range'));
        }
      }
    }
  }
}
