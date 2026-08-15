import '../../lir/lir_builder.dart';
import '../../lir/lir_pass.dart';

/// Peephole: fold consecutive single-register `LOADNIL`s into one
/// `LOADNIL` with `B = count - 1`.
///
/// `LirBuilder` currently emits `B=0` for every HIR `LoadNil`. Consecutive
/// nil definitions with contiguous registers are merged here; any
/// intervening LIR instruction (including debug markers) stops a run.
class LoadNilFoldingPass implements LirPass {
  const LoadNilFoldingPass();

  @override
  String get name => 'load-nil-folding';

  @override
  void run(LirFunction fn) {
    for (final block in fn.blocks) {
      _runBlock(block);
    }
  }

  void _runBlock(LirBlock block) {
    final insts = block.insts;
    final lines = block.lineNums;
    final outInsts = <LirInst>[];
    final outLines = <int>[];

    var i = 0;
    while (i < insts.length) {
      final first = insts[i];
      if (first is! LirLoadNil || first.b != 0) {
        outInsts.add(first);
        outLines.add(lines[i]);
        i++;
        continue;
      }

      var count = 1;
      var nextReg = first.a + 1;
      while (i + count < insts.length && count < 255) {
        final next = insts[i + count];
        if (next is! LirLoadNil || next.b != 0 || next.a != nextReg) break;
        count++;
        nextReg++;
      }

      if (count == 1) {
        outInsts.add(first);
        outLines.add(lines[i]);
      } else {
        outInsts.add(LirLoadNil(first.line, first.a, count - 1));
        outLines.add(lines[i]);
      }
      i += count;
    }

    insts
      ..clear()
      ..addAll(outInsts);
    lines
      ..clear()
      ..addAll(outLines);
  }
}
