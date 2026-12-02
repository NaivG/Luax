// ignore_for_file: avoid_print
//
// Companion to test/perf/compiler_opt_tier_runtime_perf_test.dart.
//
// Where that file times the runtime cost of each strategy's bytecode, this
// file proves the *output* of each strategy is byte-for-byte identical for
// every script in the corpus. Without this guard, "optimized is faster" is
// meaningless if it changes program semantics.
//
// The interesting twist vs test/compiler/opt_pipeline_test.dart is that we
// compile under the chosen strategy, dump the prototype, then load the
// resulting binary chunk and execute it. That exercises the full
// `Compiler → BinaryChunk.dump → load(binary) → BinaryChunk.unDump →
// Closure → VM` round-trip — the same path the runtime perf test uses —
// so any divergence between strategies after that round-trip is a real
// regression rather than an artifact of how the text path is exercised.

import 'package:luax/lua.dart';
import 'package:luax/src/binchunk/binary_chunk.dart';
import 'package:luax/src/compiler/compiler.dart';
import 'package:test/test.dart';

String _eval(String code, CompileOptions options) {
  final ls = LuaState.newState();
  ls.openLibs();
  // Source → compile (with chosen options) → dump → load as binary → run.
  // We go through `BinaryChunk.dump` so the binary chunk serializer is
  // exercised on every strategy, not only on baseline. If a pass
  // produces a prototype that fails to round-trip, this is where it
  // shows up.
  final proto = Compiler.compile(code, '=opt_tier_runtime', options: options);
  ls.load(BinaryChunk.dump(proto), '=opt_tier_runtime', 'b');
  ls.pCall(0, 1, 0);
  final out = ls.toStr(-1) ?? ls.toNumber(-1).toString();
  ls.pop(1);
  return out;
}

void main() {
  // Corpus mirrors test/perf/compiler_opt_tier_runtime_perf_test.dart so
  // any script whose runtime behaviour drifts between tiers after the
  // dump/load round-trip is caught here. We duplicate the script text
  // rather than importing to keep this test independently runnable and
  // to match the convention used by
  // test/perf/compiler_opt_calibration_test.dart.
  const corpus = <String>[
    // tiny arithmetic — exercises the no-op path of every pass.
    r'''
      local x = 1
      local y = x + 2
      return y
    ''',

    // numeric loops — heavy `LoadConst + Move` chain and constant
    // BinOp operands feed ConstPropagationPass and MoveCoalescingPass.
    r'''
      local function sum_to(n)
        local s = 0
        for i = 1, n do s = s + i end
        return s
      end

      local function fib(n)
        if n < 2 then return n end
        return fib(n - 1) + fib(n - 2)
      end

      local acc = 0
      for i = 1, 50 do
        acc = acc + i * 2
        if i % 10 == 0 then acc = acc - 1 end
      end
      return acc + sum_to(10) + fib(10)
    ''',

    // table + string concat — exercises the LoadNilFoldingPass run.
    r'''
      local function build_items(n)
        local items = {}
        for i = 1, n do
          items[#items + 1] = {
            id = i,
            name = "item-" .. tostring(i),
            done = i % 2 == 0,
          }
        end
        return items
      end

      local function summarize(items)
        local out = {}
        for _, item in ipairs(items) do
          out[#out + 1] = item.name .. (item.done and ":done" or ":todo")
        end
        return table.concat(out, ",")
      end

      return #summarize(build_items(50))
    ''',

    // goto/label — exercises constant branch rewriting in the
    // control-flow graph.
    r'''
      local function find(xs, target)
        local i = 1
        local result = nil
        ::loop::
        if i > #xs then goto done end
        if xs[i] == target then
          result = i
          goto done
        end
        i = i + 1
        goto loop
        ::done::
        return result
      end

      local xs = { 1, 2, 3, 4, 5 }
      return (find(xs, 3) or 0)
    ''',

    // closures + upvalues — exercises the closure-creation path after
    // the v1 pass set rewrites the surrounding code.
    r'''
      local function make_counter(start, step)
        local n = start or 0
        local s = step or 1
        return function()
          n = n + s
          return n
        end
      end

      local function make_adder(d)
        return function(x) return x + d end
      end

      local add = make_adder(10)
      local inc = make_counter(0, 1)

      local sum = 0
      for i = 1, 20 do
        sum = sum + inc() + add(i)
      end
      return sum
    ''',

    // bit ops — exercises constant folding of arithmetic/bitwise BinOps.
    r'''
      local function bitcount(x)
        local n = 0
        while x ~= 0 do
          n = n + (x & 1)
          x = x >> 1
        end
        return n
      end

      local total = 0
      for i = 0, 31 do
        local m = i
        local n = bitcount(m & 0xffff) + bitcount((m >> 16) & 0xffff)
        if n >= 4 then total = total + n end
      end
      return total
    ''',

    // string.format heavy — exercises string-concat paths where the
    // pass set folds user-function call arguments.
    r'''
      local function pad_right(s, w, ch)
        ch = ch or " "
        s = tostring(s)
        if #s >= w then return s end
        return s .. string.rep(ch, w - #s)
      end

      local rows = {}
      for i = 1, 16 do
        local tag = pad_right("u-" .. i, 8)
        rows[#rows + 1] = string.format("[%s] %d", tag, i * 7)
      end
      return table.concat(rows, "\n")
    ''',

    // A call can mutate a captured local through an upvalue. The optimizer
    // must not keep propagating the pre-call constant value.
    r'''
      local x = 1
      local function mutate() x = 2 end
      mutate()
      return x + 0
    ''',

    // Metamethods are user code too: indexing a table can mutate a
    // captured local before a later constant-folded expression reads it.
    r'''
      local x = 1
      local t = setmetatable({}, {
        __index = function() x = 5 return 0 end,
      })
      local _ = t.missing
      return x + 0
    ''',
  ];

  // Three tiers to compare against baseline. `none` is included so the
  // dev/debug path is also covered.
  const tiers = <String, CompileOptions>{
    'none': CompileOptions(level: OptLevel.none),
    'optimized': CompileOptions(level: OptLevel.optimized),
    'auto': CompileOptions.auto,
  };

  for (final code in corpus) {
    test(
      'tiers preserve runtime behaviour through binary chunk round-trip: '
      '${code.length > 40 ? '${code.substring(0, 40)}...' : code}',
      () {
        final expected = _eval(code, CompileOptions.baseline);
        for (final entry in tiers.entries) {
          expect(_eval(code, entry.value), expected,
              reason: 'tier=${entry.key}');
        }
      },
    );
  }
}
