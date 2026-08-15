// ignore_for_file: avoid_print
//
// Calibration harness for the v1 pass set and the auto-policy heuristic.
//
// Runs every script in the corpus through baseline vs optimized tiering and
// reports, for each function in each script:
//
//   - FunctionMetrics (the six baseline metrics + the two gate counters:
//     constLoads and moves).
//   - Bytes baseline vs optimized (sum of BinaryChunk.dump for the
//     matched sub-prototype).
//   - Instruction count baseline vs optimized.
//
// It then prints three reports:
//
//   1. Per-script summary: total bytes/instructions saved and total
//      functions optimized.
//   2. Per-function table: function name, metrics, byte delta, instruction
//      delta. The tuning reads this table to find the threshold that
//      maximizes saved bytes per second of compile time.
//   3. Calibration sweep: for each candidate threshold, total bytes saved
//      and total functions that would be optimized under `auto`. The sweep
//      mirrors the production `ComplexityHeuristic.choose` rule (no
//      re-parsing).
//
// Output is intended to be read by a human tuning the heuristic; no
// assertions fail the test. The harness is run via:
//
//   dart run test/perf/compiler_opt_calibration_test.dart
//
// Behavioural equivalence between tiers is enforced by
// test/compiler/opt_pipeline_test.dart; calibration is purely about
// size/cost.

import 'package:luax/src/binchunk/binary_chunk.dart';
import 'package:luax/src/compiler/builder/hir_builder.dart';
import 'package:luax/src/compiler/compiler.dart';
import 'package:luax/src/compiler/ir/ir_function.dart';
import 'package:luax/src/compiler/opt/compile_options.dart';
import 'package:luax/src/compiler/opt/tier_heuristic.dart';
import 'package:luax/src/compiler/parser/parser.dart';

// ---------------------------------------------------------------------------
// Corpus — a richer set of real Lua snippets drawn from the project's own
// test files. Each script is intentionally self-contained and exercises one
// or two language features the heuristic should recognise.
// ---------------------------------------------------------------------------

const _corpus = <String>[
  // Tiny arithmetic
  r'''
    local x = 1
    local y = x + 2
    return y
  ''',

  // Numeric loop
  r'''
    local s = 0
    for i = 1, 100 do
      s = s + i
    end
    return s
  ''',

  // Table builder
  r'''
    local t = {}
    for i = 1, 10 do
      t[i] = i * 2
    end
    return t
  ''',

  // String concatenation loop
  r'''
    local s = ""
    for i = 1, 10 do
      s = s .. "x"
    end
    return s
  ''',

  // if/else
  r'''
    local x = 5
    if x > 0 then
      return "pos"
    else
      return "neg"
    end
  ''',

  // Closure with upvalue
  r'''
    local function make_counter()
      local n = 0
      return function()
        n = n + 1
        return n
      end
    end
    local c = make_counter()
    c(); c(); c()
    return c()
  ''',

  // goto/label
  r'''
    local x = 0
    goto skip
    x = 1
    ::skip::
    return x
  ''',

  // while + break
  r'''
    local i = 0
    while true do
      i = i + 1
      if i >= 5 then break end
    end
    return i
  ''',

  // numeric-for with closure
  r'''
    local fs = {}
    for i = 1, 5 do
      fs[i] = function() return i end
    end
    local s = 0
    for _, f in ipairs(fs) do s = s + f() end
    return s
  ''',

  // multiple returns
  r'''
    local function mr() return 1, 2, 3 end
    local a, b, c = mr()
    return a + b + c
  ''',

  // boolean short-circuit
  r'''
    local x = false
    local y = x and 1 or 2
    return y
  ''',

  // bit ops
  r'''
    local x = 0xff
    local y = x >> 4
    return y
  ''',

  // nested loops with branch
  r'''
    local s = 0
    for i = 1, 10 do
      for j = 1, 10 do
        if (i + j) % 2 == 0 then
          s = s + 1
        end
      end
    end
    return s
  ''',

  // call-heavy
  r'''
    local s = 0
    for i = 1, 10 do
      s = s + math.sin(i) + math.cos(i)
    end
    return s
  ''',

  // big literal table
  r'''
    local t = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }
    local s = 0
    for i = 1, #t do
      s = s + t[i]
    end
    return s
  ''',

  // String.format-ish (concat)
  r'''
    local function fmt(name, age)
      return name .. " is " .. tostring(age) .. " years old"
    end
    return fmt("alice", 30)
  ''',
];

// ---------------------------------------------------------------------------
// Per-function profiling
// ---------------------------------------------------------------------------

class _FnReport {
  _FnReport(
    this.scriptIdx,
    this.name, {
    required this.metrics,
    required this.baseBytes,
    required this.optBytes,
    required this.baseInsts,
    required this.optInsts,
  });

  final int scriptIdx;
  final String name;
  final FunctionMetrics metrics;
  final int baseBytes;
  final int optBytes;
  final int baseInsts;
  final int optInsts;

  int get byteDelta => optBytes - baseBytes;
  int get instDelta => optInsts - baseInsts;
}

int _instCount(Prototype proto) {
  var n = proto.code.length;
  for (final sub in proto.protos) {
    n += _instCount(sub!);
  }
  return n;
}

int _bytesOf(Prototype proto) {
  return BinaryChunk.dump(proto).length;
}

// ---------------------------------------------------------------------------
// Reports
// ---------------------------------------------------------------------------

void _printPerScriptSummary(
  List<String> scripts,
  List<_FnReport> reports,
) {
  print('');
  print('Per-script summary');
  print('  script | fns | opt fns | base bytes | opt bytes | bytes saved | '
      'base insts | opt insts | insts saved');
  for (var i = 0; i < scripts.length; i++) {
    final subset = reports.where((r) => r.scriptIdx == i).toList();
    final optFns =
        subset.where((r) => r.byteDelta < 0 || r.instDelta < 0).length;
    final baseBytes = subset.fold<int>(0, (acc, r) => acc + r.baseBytes);
    final optBytes = subset.fold<int>(0, (acc, r) => acc + r.optBytes);
    final baseInsts = subset.fold<int>(0, (acc, r) => acc + r.baseInsts);
    final optInsts = subset.fold<int>(0, (acc, r) => acc + r.optInsts);
    print(
      '  ${i.toString().padLeft(6)} '
      '| ${subset.length.toString().padLeft(3)} '
      '| ${optFns.toString().padLeft(7)} '
      '| ${baseBytes.toString().padLeft(10)} '
      '| ${optBytes.toString().padLeft(9)} '
      '| ${(baseBytes - optBytes).toString().padLeft(11)} '
      '| ${baseInsts.toString().padLeft(10)} '
      '| ${optInsts.toString().padLeft(9)} '
      '| ${(baseInsts - optInsts).toString().padLeft(10)}',
    );
  }
}

void _printPerFunctionTable(List<_FnReport> reports) {
  print('');
  print('Per-function table (sorted by script, then score)');
  print('  script | name                          | instrs | blocks | backE '
      '| calls | br   | arith | moves | constL | bytesΔ | instΔ | score');
  final sorted = [...reports]..sort((a, b) {
      final byScript = a.scriptIdx.compareTo(b.scriptIdx);
      if (byScript != 0) return byScript;
      return b.metrics
          .score(const HeuristicWeights())
          .compareTo(a.metrics.score(const HeuristicWeights()));
    });
  for (final r in sorted) {
    final m = r.metrics;
    print(
      '  ${r.scriptIdx.toString().padLeft(6)} '
      '| ${r.name.padRight(30).substring(0, 30)} '
      '| ${m.instructions.toString().padLeft(6)} '
      '| ${m.blocks.toString().padLeft(6)} '
      '| ${m.backEdges.toString().padLeft(5)} '
      '| ${m.calls.toString().padLeft(5)} '
      '| ${m.branches.toString().padLeft(5)} '
      '| ${m.arithBitwise.toString().padLeft(6)} '
      '| ${m.moves.toString().padLeft(5)} '
      '| ${m.constLoads.toString().padLeft(6)} '
      '| ${r.byteDelta.toString().padLeft(7)} '
      '| ${r.instDelta.toString().padLeft(5)} '
      '| ${m.score(const HeuristicWeights()).toString().padLeft(5)}',
    );
  }
}

void _printCalibrationSweep(List<_FnReport> reports) {
  print('');
  print('Threshold sweep (no gate)');
  print('  threshold | opt fns | bytes saved | insts saved | '
      'avg bytes/fn | zero-savings');
  for (final t in [0, 8, 16, 24, 32, 48, 64, 96]) {
    _printSweepRow(reports, t, applySurfaceGate: false);
  }
  print('');
  print('Threshold sweep (with hasOptimizationSurface gate)');
  print('  threshold | opt fns | bytes saved | insts saved | '
      'avg bytes/fn | zero-savings');
  for (final t in [0, 8, 16, 24, 32, 48, 64, 96]) {
    _printSweepRow(reports, t, applySurfaceGate: true);
  }
  print('');
  print(
      'Recommended: gate + threshold=${ComplexityHeuristic.defaultOptimizeThreshold}');
}

void _printSweepRow(
  List<_FnReport> reports,
  int t, {
  required bool applySurfaceGate,
}) {
  var optFns = 0;
  var bytesSaved = 0;
  var instsSaved = 0;
  var zeroSavings = 0;
  for (final r in reports) {
    if (_wouldOptimize(r.metrics, t, applySurfaceGate: applySurfaceGate)) {
      optFns++;
      bytesSaved += -r.byteDelta;
      instsSaved += -r.instDelta;
      if (r.byteDelta >= 0) zeroSavings++;
    }
  }
  print(
    '  ${t.toString().padLeft(9)} '
    '| ${optFns.toString().padLeft(7)} '
    '| ${bytesSaved.toString().padLeft(11)} '
    '| ${instsSaved.toString().padLeft(11)} '
    '| ${optFns == 0 ? '0' : (bytesSaved / optFns).toStringAsFixed(1).padLeft(11)} '
    '| $zeroSavings',
  );
}

/// Mirrors the production `ComplexityHeuristic.choose` rule so the
/// calibration sweep can evaluate candidate thresholds without re-parsing
/// each script.
bool _wouldOptimize(FunctionMetrics m, int threshold,
    {bool applySurfaceGate = false}) {
  if (m.instructions < 8) return false;
  if (applySurfaceGate && !m.hasOptimizationSurface) return false;
  if (m.backEdges > 0 && m.instructions >= 16) return true;
  return m.score(const HeuristicWeights()) >= threshold;
}

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

void main() async {
  final reports = <_FnReport>[];

  for (var i = 0; i < _corpus.length; i++) {
    final script = _corpus[i];
    final hir = HirBuilder.build(Parser.parse(script, '=calib'));
    final baselineProto = Compiler.compile(script, '=calib');
    final optimizedProto = Compiler.compile(script, '=calib',
        options: const CompileOptions(level: OptLevel.optimized));

    void walk(IrFunction ir, Prototype base, Prototype opt) {
      reports.add(
        _FnReport(
          i,
          ir.name,
          metrics: FunctionMetrics.collect(ir),
          baseBytes: _bytesOf(base),
          optBytes: _bytesOf(opt),
          baseInsts: _instCount(base),
          optInsts: _instCount(opt),
        ),
      );
      // sub-prototypes are positional under base.protos / opt.protos.
      for (var k = 0; k < ir.subFuncs.length; k++) {
        if (k < base.protos.length && k < opt.protos.length) {
          walk(ir.subFuncs[k], base.protos[k]!, opt.protos[k]!);
        }
      }
    }

    walk(hir, baselineProto, optimizedProto);
  }

  _printPerScriptSummary(_corpus, reports);
  _printPerFunctionTable(reports);
  _printCalibrationSweep(reports);
}
