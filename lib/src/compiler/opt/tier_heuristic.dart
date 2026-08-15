import '../ir/ir_function.dart';
import '../ir/ir_inst.dart';
import 'compile_options.dart';

/// Tuning knobs for [ComplexityHeuristic].
class HeuristicWeights {
  final int instructions;
  final int blocks;
  final int backEdges;
  final int calls;
  final int branches;
  final int arithBitwise;

  const HeuristicWeights({
    this.instructions = 1,
    this.blocks = 2,
    this.backEdges = 8,
    this.calls = 3,
    this.branches = 2,
    this.arithBitwise = 1,
  });
}

/// Cheap structural metrics collected in one walk over the original HIR.
///
/// All counters are structural — they depend only on the shape of the HIR
/// tree, not on liveness or dataflow. The "bonus" fields ([constLoads],
/// [moves]) drive the [hasOptimizationSurface] gate: they let the
/// heuristic predict whether [ConstPropagationPass] and
/// [MoveCoalescingPass] can pay for their compile-time cost on this
/// function.
class FunctionMetrics {
  int instructions = 0;
  int blocks = 0;
  int backEdges = 0;
  int calls = 0;
  int branches = 0;
  int arithBitwise = 0;

  /// Number of `LoadConst`, `LoadBool`, and `LoadNil` instructions.
  ///
  /// Functions with very few const-loads cannot benefit from
  /// [ConstPropagationPass] — there is nothing to fold and few RK-position
  /// operands to rewrite.
  int constLoads = 0;

  /// Number of `Move` instructions.
  ///
  /// Functions with very few `Move`s cannot benefit from
  /// [MoveCoalescingPass].
  int moves = 0;

  static FunctionMetrics collect(IrFunction fn) {
    final m = FunctionMetrics();
    m.blocks = fn.blocks.length;
    for (final block in fn.blocks) {
      m.instructions += block.insts.length;
      for (final inst in block.insts) {
        if (inst is Call || inst is TailCall || inst is TForCall) {
          m.calls++;
        } else if (inst is Branch) {
          m.branches++;
          if (_isBackEdge(inst.trueBlockId, block.id)) m.backEdges++;
          if (_isBackEdge(inst.falseBlockId, block.id)) m.backEdges++;
        } else if (inst is Jump) {
          if (_isBackEdge(inst.targetBlockId, block.id)) m.backEdges++;
        } else if (inst is Goto) {
          if (_isBackEdge(inst.targetBlockId, block.id)) m.backEdges++;
        } else if (inst is LoopBack) {
          // Numeric-for back edge: always jumps to the matching FORPREP.
          m.backEdges++;
        } else if (inst is IterFor) {
          if (_isBackEdge(inst.blockId, block.id)) m.backEdges++;
        } else if (inst is BinOp && _isArithBitwise(inst.kind)) {
          m.arithBitwise++;
        } else if (inst is LoadConst || inst is LoadBool || inst is LoadNil) {
          m.constLoads++;
        } else if (inst is Move) {
          m.moves++;
        }
      }
    }
    return m;
  }

  static bool _isBackEdge(int target, int current) {
    return target >= 0 && target <= current;
  }

  static bool _isArithBitwise(BinOpKind kind) {
    switch (kind) {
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
      case BinOpKind.eq:
      case BinOpKind.ne:
      case BinOpKind.lt:
      case BinOpKind.gt:
      case BinOpKind.le:
      case BinOpKind.ge:
      case BinOpKind.and_:
      case BinOpKind.or_:
        return false;
    }
  }

  int score(HeuristicWeights weights) {
    return instructions * weights.instructions +
        blocks * weights.blocks +
        backEdges * weights.backEdges +
        calls * weights.calls +
        branches * weights.branches +
        arithBitwise * weights.arithBitwise;
  }

  /// Cheap "is this function likely to benefit from the v1 passes?" test.
  ///
  /// [ConstPropagationPass] and [MoveCoalescingPass] are no-ops on
  /// functions with very few const-loads and very few `Move`s. Without
  /// this gate, the auto policy would spend the pass-list cost on
  /// functions whose score is driven purely by call count or back
  /// edges (e.g. one-shot initialisers and dispatch closures). The
  /// threshold values were chosen against the calibration corpus; see
  /// `test/perf/compiler_opt_calibration_test.dart`.
  bool get hasOptimizationSurface =>
      constLoads >= 2 || moves >= 2 || arithBitwise >= 2;
}

/// Default "semi-smart" tier heuristic.
///
/// Static and deterministic: it never profiles and never selects
/// [OptLevel.none]. Calibration against the real Lua corpus (see
/// `test/perf/compiler_opt_calibration_test.dart`) showed three things:
///
/// 1. Functions with a numeric-for or similar back edge almost always
///    benefit from the v1 pass set, even when their overall score is low.
///    The "loop rule" handles them.
/// 2. The v1 passes ([ConstPropagationPass], [MoveCoalescingPass]) are
///    no-ops on functions that contain neither a [LoadConst]/[LoadBool]/
///    [LoadNil] to fold, nor a [Move] to coalesce, nor two arithmetic
///    operands to fold. [FunctionMetrics.hasOptimizationSurface] captures
///    this gate.
/// 3. With the gate enabled, almost every surface-positive function in the
///    calibration corpus saved bytes under [OptLevel.optimized], so the
///    score threshold can sit at a low constant (8) rather than the
///    initial 24.
///
/// The constants remain constructor parameters so further tuning is data,
/// not code.
class ComplexityHeuristic implements TierHeuristic {
  final HeuristicWeights weights;
  final int optimizeThreshold;

  /// Calibrated default. With the [FunctionMetrics.hasOptimizationSurface]
  /// gate enabled, every surface-positive function in the calibration
  /// corpus (16 scripts, 21 functions) saved bytes once optimized, so the
  /// threshold functions as a small backstop rather than the primary
  /// filter.
  static const int defaultOptimizeThreshold = 8;

  const ComplexityHeuristic({
    this.weights = const HeuristicWeights(),
    this.optimizeThreshold = defaultOptimizeThreshold,
  });

  @override
  OptLevel choose(IrFunction fn) {
    final m = FunctionMetrics.collect(fn);

    // Tiny functions are not worth extra passes.
    if (m.instructions < 8) return OptLevel.baseline;

    // Functions with no const-loads, no Move candidates, and no arith
    // operands cannot benefit from the v1 pass set — the gate prevents
    // the auto policy from spending pass-list cost on dispatch closures
    // and other tiny wrappers (calibration showed +9 bytes per such
    // function when the gate is omitted).
    if (!m.hasOptimizationSurface) return OptLevel.baseline;

    // Loops are the clearest static "will execute a lot" signal.
    if (m.backEdges > 0 && m.instructions >= 16) {
      return OptLevel.optimized;
    }

    return m.score(weights) >= optimizeThreshold
        ? OptLevel.optimized
        : OptLevel.baseline;
  }

  @override
  String toString() => 'ComplexityHeuristic($weights, $optimizeThreshold)';
}
