import 'package:luax/src/compiler/builder/hir_builder.dart';
import 'package:luax/src/compiler/ir/ir_function.dart';
import 'package:luax/src/compiler/ir/ir_inst.dart';
import 'package:luax/src/compiler/ir/ir_operand.dart';
import 'package:luax/src/compiler/opt/compile_options.dart';
import 'package:luax/src/compiler/opt/pass_pipeline.dart';
import 'package:luax/src/compiler/opt/tier_heuristic.dart';
import 'package:luax/src/compiler/parser/parser.dart';
import 'package:test/test.dart';

IrFunction buildHir(String code) {
  return HirBuilder.build(Parser.parse(code, '=opt_tier_test'));
}

void main() {
  group('FunctionMetrics', () {
    test('counts instructions, blocks, and numeric-for back edges', () {
      final metrics = FunctionMetrics.collect(
        buildHir(r'''
          local s = 0
          for i = 1, 10 do
            s = s + i
            string.rep("x", i)
          end
          return s
        '''),
      );

      expect(metrics.instructions, greaterThan(0));
      expect(metrics.backEdges, 1);
      expect(metrics.calls, 1);
      expect(metrics.arithBitwise, greaterThan(0));
    });

    test('counts hand-built jumps as back edges', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      for (int i = 0; i < 10; i++) {
        block.add(LoadConst(0, Temp(i), ConstRef(fn.internConst(i), i)));
      }
      block.add(Jump(0, block.id, null));

      final metrics = FunctionMetrics.collect(fn);
      expect(metrics.instructions, 11);
      expect(metrics.backEdges, 1);
      expect(metrics.blocks, 1);
    });

    test('counts constLoads and moves (gate metrics)', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(Reserve(0, Temp(1)));
      block.add(LoadConst(0, Temp(0), ConstRef(fn.internConst(1), 1)));
      block.add(Move(0, Temp(1), Temp(0)));
      block.add(LoadBool(0, Temp(2), true));
      block.add(LoadNil(0, Temp(3)));

      final metrics = FunctionMetrics.collect(fn);
      expect(metrics.constLoads, 3);
      expect(metrics.moves, 1);
      expect(metrics.hasOptimizationSurface, isTrue);
    });

    test('hasOptimizationSurface is false for trivial functions', () {
      final metrics =
          FunctionMetrics.collect(buildHir('local x = 1; return x + 2'));
      expect(metrics.constLoads, 1);
      expect(metrics.moves, 0);
      expect(metrics.arithBitwise, 1);
      expect(metrics.hasOptimizationSurface, isFalse);
    });
  });

  group('ComplexityHeuristic', () {
    const heuristic = ComplexityHeuristic();

    test('keeps tiny functions at baseline', () {
      expect(heuristic.choose(buildHir('return 1')), OptLevel.baseline);
    });

    test('optimizes loop-heavy functions', () {
      expect(
        heuristic.choose(buildHir(r'''
          local s = 0
          for i = 1, 10 do s = s + i end
          return s
        ''')),
        OptLevel.optimized,
      );
    });

    test('never selects none', () {
      for (final code in ['return 1', 'for i = 1, 10 do print(i) end']) {
        final tier = heuristic.choose(buildHir(code));
        expect(tier, isNot(OptLevel.none), reason: code);
      }
    });

    test('gate skips functions with no optimization surface', () {
      // Calibration against the v1 corpus showed that one-shot wrappers
      // without const-loads, Move candidates, or arithmetic operands
      // regress by ~9 bytes when forced through the v1 pass set. The gate
      // filters them out under the auto policy.
      const heuristic = ComplexityHeuristic();
      final tier = heuristic.choose(buildHir(r'''
        local x = 1
        local y = x + 2
        return y
      '''));
      expect(tier, OptLevel.baseline,
          reason: 'no surface (1 arith, 0 constLoads, 0 moves) → baseline; '
              'forcing optimized here regresses by 9 bytes');
    });

    test('gate keeps score-positive functions optimized', () {
      // Same shape as the gate-skip case, but with a const-load count
      // above the floor — the gate should let it through.
      const heuristic = ComplexityHeuristic();
      final tier = heuristic.choose(buildHir(r'''
        local x, y, z = 1, 2, 3
        return x + y + z
      '''));
      expect(tier, OptLevel.optimized);
    });

    test('defaultOptimizeThreshold is the calibrated value', () {
      // The constant is the calibration output. Changing it should be a
      // conscious decision documented in the calibration harness.
      expect(ComplexityHeuristic.defaultOptimizeThreshold, 8);
    });
  });

  group('PassPipeline auto classification', () {
    test('chooses per function and records tiers before passes', () {
      final hir = buildHir(r'''
        local function tiny() return 1 end
        local s = 0
        for i = 1, 10 do s = s + tiny() end
        return s
      ''');

      final pipeline = PassPipeline(CompileOptions.auto);
      pipeline.runHir(hir);

      expect(pipeline.tierOf(hir), OptLevel.optimized);
      expect(pipeline.tierOf(hir.subFuncs.single), OptLevel.baseline);
    });

    test('fixed policy applies one level to the whole tree', () {
      final hir = buildHir(r'''
        local function tiny() return 1 end
        local s = 0
        for i = 1, 10 do s = s + tiny() end
        return s
      ''');

      final pipeline = PassPipeline(CompileOptions(level: OptLevel.none));
      pipeline.runHir(hir);

      expect(pipeline.tierOf(hir), OptLevel.none);
      expect(pipeline.tierOf(hir.subFuncs.single), OptLevel.none);
    });
  });
}
