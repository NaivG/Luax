import 'package:luax/lua.dart';

/// Demonstrates the compile-time optimization tiers.
///
/// The compiler exposes three [OptLevel]s (`none`, `baseline`, `optimized`)
/// and two [OptPolicy]s (`fixed`, `auto`). Tiering is a *compile-time*
/// decision — there is no runtime JIT, profiling, or deoptimization.
///
/// Run with: `dart run example/compiler_optimization_tiers_example.dart`
void main() {
  // The same Lua script, compiled under each tier. Behavioural output is
  // identical; bytecode size and compile time differ.
  const script = r'''
    local function make_counter()
      local n = 0
      return function()
        n = n + 1
        return n
      end
    end
    local c = make_counter()
    local total = 0
    for _ = 1, 100 do total = total + c() end
    return total
  ''';

  // 1. Baseline: byte-for-byte identical to the pre-tiering compiler.
  //    The default. Pick this when you want predictable compile output
  //    (for example, golden bytecode tests).
  final baseline = _eval(script, CompileOptions.baseline);

  // 2. Optimized: runs the v1 HIR pass set (ConstPropagation +
  //    MoveCoalescing + BranchSimplification) and the LIR LOADNIL peephole.
  //    Use this when the chunk is recompiled often (e.g. in REPL or
  //    hot-reload scenarios) and the per-function size saving matters.
  final optimized = _eval(
    script,
    const CompileOptions(level: OptLevel.optimized),
  );

  // 3. Auto: a per-function heuristic picks `baseline` or `optimized` for
  //    each `IrFunction` in the chunk. Surface-positive functions (those
  //    with const-loads, Move candidates, or arithmetic operands) go to
  //    `optimized`; everything else stays at `baseline`. This is the
  //    recommended default for production.
  final auto = _eval(script, CompileOptions.auto);

  print('baseline: $baseline');
  print('optimized: $optimized');
  print('auto:      $auto');
  assert(baseline == optimized && optimized == auto,
      'all tiers must produce the same observable value');
  print('all tiers agree ✓');
}

Object? _eval(String script, CompileOptions options) {
  final lua = LuaState.newState();
  lua.openLibs();
  final status = lua.loadStringX(script, compileOptions: options);
  if (status != ThreadStatus.luaOk) {
    throw StateError('load failed: ${lua.toStr(-1)}');
  }
  lua.pCall(0, 1, 0);
  return lua.toInteger(-1);
}
