import '../ir/ir_function.dart';
import '../ir/ir_pass.dart';
import '../lir/lir_builder.dart';
import '../lir/lir_pass.dart';
import 'compile_options.dart';
import 'hir_passes/branch_simplification_pass.dart';
import 'hir_passes/const_propagation_pass.dart';
import 'hir_passes/move_coalescing_pass.dart';
import 'lir_passes/load_nil_folding_pass.dart';
import 'tier_heuristic.dart';

/// Classifies the HIR function tree once, then runs the per-function pass
/// lists for HIR and (after lowering) LIR.
class PassPipeline {
  final CompileOptions options;
  final TierHeuristic _heuristic;
  final Map<IrFunction, OptLevel> _tiers = <IrFunction, OptLevel>{};

  PassPipeline(this.options)
      : _heuristic = options.heuristic ?? const ComplexityHeuristic();

  OptLevel tierOf(IrFunction fn) {
    final tier = _tiers[fn];
    if (tier == null) {
      throw StateError('No tier recorded for ${fn.name}; run runHir first');
    }
    return tier;
  }

  void runHir(IrFunction fn) {
    _classify(fn);
    _runHir(fn);
  }

  void runLir(LirFunction lir) {
    for (final sub in lir.subFuncs) {
      runLir(sub);
    }
    for (final pass in lirPassesFor(tierOf(lir.ir))) {
      pass.run(lir);
    }
  }

  void _classify(IrFunction fn) {
    _tiers[fn] = options.policy == OptPolicy.fixed
        ? options.level
        : _heuristic.choose(fn);
    for (final sub in fn.subFuncs) {
      _classify(sub);
    }
  }

  void _runHir(IrFunction fn) {
    for (final sub in fn.subFuncs) {
      _runHir(sub);
    }
    for (final pass in hirPassesFor(tierOf(fn))) {
      pass.run(fn);
    }
  }

  List<IrPass> hirPassesFor(OptLevel level) {
    switch (level) {
      case OptLevel.none:
      case OptLevel.baseline:
        return const [];
      case OptLevel.optimized:
        return const [
          ConstPropagationPass(),
          MoveCoalescingPass(),
          BranchSimplificationPass(),
        ];
    }
  }

  List<LirPass> lirPassesFor(OptLevel level) {
    switch (level) {
      case OptLevel.none:
      case OptLevel.baseline:
        return const [];
      case OptLevel.optimized:
        return const [LoadNilFoldingPass()];
    }
  }
}
