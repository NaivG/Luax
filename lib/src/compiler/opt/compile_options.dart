import '../ir/ir_function.dart';

/// Compile-time optimization level.
enum OptLevel {
  /// No HIR/LIR optimization passes. Debug-friendly; parser constant
  /// folding still runs.
  none,

  /// Exactly today's pipeline: byte-for-byte parity with the pre-tiering
  /// compiler.
  baseline,

  /// Baseline plus the v1 optimization passes.
  optimized,
}

/// How [OptLevel] is applied to the function tree of a compiled chunk.
enum OptPolicy {
  /// Use one level for every function.
  fixed,

  /// Choose a level per [IrFunction] with a [TierHeuristic].
  auto,
}

/// Picks an [OptLevel] for one [IrFunction].
abstract class TierHeuristic {
  const TierHeuristic();

  OptLevel choose(IrFunction fn);
}

/// Options controlling compile-time optimization tiers.
class CompileOptions {
  final OptLevel level;
  final OptPolicy policy;

  /// Heuristic used by [OptPolicy.auto].
  ///
  /// When null, `PassPipeline` resolves the default `ComplexityHeuristic`
  /// (keeping this file free of an import cycle with `tier_heuristic.dart`).
  final TierHeuristic? heuristic;

  const CompileOptions({
    this.level = OptLevel.baseline,
    this.policy = OptPolicy.fixed,
    this.heuristic,
  });

  /// Preserves pre-tiering behavior exactly.
  static const baseline = CompileOptions();

  /// Enables per-function heuristic tiering.
  static const auto = CompileOptions(policy: OptPolicy.auto);
}
