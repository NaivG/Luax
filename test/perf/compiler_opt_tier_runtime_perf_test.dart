// ignore_for_file: avoid_print
//
// Runtime counterpart to test/perf/compiler_opt_tier_perf_test.dart.
//
// Where that file measures compile-only cost, this one measures the
// downstream cost of *executing* the bytecode each strategy produces.
//
// Two PerfTester variants:
//
//   1. Pre-compiled — compile once (outside timing), then time
//                     `load(binary) + pCall` each iteration. Reveals how
//                     much faster the optimized bytecode actually runs in
//                     the VM, including the `BinaryChunk.unDump` cost that
//                     the production binary-load path pays every call.
//   2. End-to-end   — time `compile + load + pCall`. Reveals the net
//                     trade-off users see per script run. Compile cost
//                     dominates here, so this variant mostly echoes the
//                     compile-time perf test from the runtime angle.
//
// A pre-flight report prints, for each script: the serialized prototype
// size under baseline / optimized / auto. That data is the input for
// calibrating the auto policy.
//
// Output equality is intentionally skipped (the bytecode differs by
// design). Behavioural equivalence across strategies is enforced by
// test/compiler/compiler_opt_tier_runtime_correctness_test.dart.
//
// Run:
//   dart run test/perf/compiler_opt_tier_runtime_perf_test.dart
//
// With CPU profiling:
//   dart run --enable-vm-service test/perf/compiler_opt_tier_runtime_perf_test.dart

import 'dart:convert';
import 'dart:typed_data';

import 'package:luax/lua.dart';
import 'package:luax/src/binchunk/binary_chunk.dart';
import 'package:luax/src/compiler/compiler.dart';

import 'perf_tester.dart';

// ---------------------------------------------------------------------------
// Corpus — duplicated from test/perf/compiler_opt_tier_perf_test.dart so
// this file stays independently runnable, matching the convention already
// used by test/perf/compiler_opt_calibration_test.dart.
// ---------------------------------------------------------------------------

const _tiny = r'''
local x = 1
local y = x + 2
return y
''';

const _numericLoops = r'''
local function sum_to(n)
  local s = 0
  for i = 1, n do s = s + i end
  return s
end

local function fib(n)
  if n < 2 then return n end
  return fib(n - 1) + fib(n - 2)
end

local function weighted_avg(xs, ws)
  local total = 0
  local weight_sum = 0
  for i, x in ipairs(xs) do
    total = total + x * ws[i]
    weight_sum = weight_sum + ws[i]
  end
  return total / weight_sum
end

local acc = 0
for i = 1, 100 do
  acc = acc + i * 2
  if i % 10 == 0 then acc = acc - 1 end
end
return acc + sum_to(10) + fib(10)
''';

const _tableString = r'''
local function build_items(n)
  local items = {}
  for i = 1, n do
    items[#items + 1] = {
      id = i,
      name = "item-" .. tostring(i),
      tags = { "a", "b", "c" },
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

local items = build_items(50)
local summary = summarize(items)
return #summary
''';

const _gotoStyle = r'''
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

local function first_even(xs)
  for _, x in ipairs(xs) do
    if x % 2 == 0 then return x end
  end
  return nil
end

local xs = { 1, 2, 3, 4, 5 }
return (find(xs, 3) or 0) + (first_even(xs) or 0)
''';

const _bigMod = r'''
local M = {}
local state
local counters = { renders = 0, events = 0 }

local function deep_copy(v)
  if type(v) ~= "table" then return v end
  local c = {}
  for k, val in pairs(v) do c[k] = deep_copy(val) end
  return c
end

local function is_blank(s)
  if s == nil then return true end
  return tostring(s):gsub("%s", "") == ""
end

function M.init()
  state = {
    items = {},
    next_id = 1,
    screen = "home",
    editor = nil,
    settings = { theme = "light", font_size = 14, notifications = true },
  }
  return state
end

local handlers = {}

function handlers.add_item(s, args)
  local t = {
    id = tostring(s.next_id),
    name = args.name or "",
    tags = deep_copy(args.tags or {}),
    done = false,
    created_at = os.time(),
  }
  table.insert(s.items, t)
  s.next_id = s.next_id + 1
end

function handlers.toggle_item(s, args)
  for _, item in ipairs(s.items) do
    if item.id == args.id then
      item.done = not item.done
      break
    end
  end
end

function handlers.delete_item(s, args)
  for i = #s.items, 1, -1 do
    if s.items[i].id == args.id then
      table.remove(s.items, i)
      break
    end
  end
end

function handlers.rename_item(s, args)
  for _, item in ipairs(s.items) do
    if item.id == args.id then
      item.name = args.value or item.name
      break
    end
  end
end

function handlers.open_editor(s, args)
  s.screen = "editor"
  s.editor = { id = args.id, draft = "", pristine = true }
end

function handlers.update_draft(s, args)
  if s.editor then
    s.editor.draft = args.value or ""
    s.editor.pristine = false
  end
end

function handlers.save_editor(s, args)
  if s.editor and not s.editor.pristine then
    for _, item in ipairs(s.items) do
      if item.id == s.editor.id then
        item.name = s.editor.draft
        break
      end
    end
  end
  s.editor = nil
  s.screen = "home"
end

function handlers.cancel_editor(s, args)
  s.editor = nil
  s.screen = "home"
end

function M.on_event(s, name, args)
  counters.events = counters.events + 1
  args = args or {}
  local h = handlers[name]
  if h then h(s, args) end
  return s
end

local function render_item(item)
  return {
    type = "ListTile",
    title = item.name,
    subtitle = item.done and "done" or "pending",
    event = { name = "toggle_item", arguments = { id = item.id } },
    menuItems = {
      { content = "Rename",  icon = "edit",   event = { name = "open_editor",  arguments = { id = item.id } } },
      { content = "Delete",  icon = "delete", event = { name = "delete_item",  arguments = { id = item.id } } },
    },
  }
end

local function render_home(s)
  local children = {}
  for _, item in ipairs(s.items or {}) do
    table.insert(children, render_item(item))
  end
  if #children == 0 then
    table.insert(children, { type = "Text", content = "No items yet." })
  end
  return { type = "Column", children = children }
end

local function render_editor(s)
  local e = s.editor or {}
  return {
    type = "Column",
    children = {
      { type = "Text", content = "Editing " .. (e.id or "?"), style = "headlineSmall" },
      { type = "TextInput", value = e.draft or "", event = { name = "update_draft" } },
      { type = "Row", children = {
        { type = "Button", content = "Save",   event = { name = "save_editor"   } },
        { type = "Button", content = "Cancel", event = { name = "cancel_editor" } },
      }},
    },
  }
end

function M.render(s)
  counters.renders = counters.renders + 1
  if s.screen == "editor" then
    return render_editor(s)
  end
  return render_home(s)
end

return M
''';

const _closures = r'''
local function make_counter(start, step)
  local n = start or 0
  local s = step or 1
  return function()
    n = n + s
    return n
  end
end

local function make_adder(d)
  return function(x)
    return x + d
  end
end

local function make_pair(a, b)
  return {
    first  = function() return a end,
    second = function() return b end,
    swap   = function() return make_pair(b, a) end,
    apply  = function(f) return f(a, b) end,
  }
end

local function curry2(f)
  return function(x)
    return function(y)
      return f(x, y)
    end
  end
end

local add       = make_adder(10)
local inc       = make_counter()
local p         = make_pair(1, 2)
local cadd      = curry2(function(a, b) return a + b end)

local sum = 0
for i = 1, 20 do
  sum = sum + inc() + add(i) + cadd(i)(i + 1)
  local swapped = p.swap().first() + p.second() + p.apply(function(a, b) return a * b end)
  sum = sum + swapped
end

return sum + p.first() + p.second()
''';

const _stringHeavy = r'''
local function build_greeting(name, age, role)
  return name .. " (" .. role .. ") is " .. tostring(age) .. " years old"
end

local function slugify(s)
  s = tostring(s):lower()
  s = s:gsub("%s+", "-"):gsub("%-%-+", "-")
  s = s:gsub("[^%w%-_]", "")
  return s
end

local function truncate(s, n)
  if #s <= n then return s end
  return s:sub(1, n - 1) .. "\u{2026}"
end

local function pad_left(s, w, ch)
  ch = ch or " "
  s = tostring(s)
  if #s >= w then return s end
  return string.rep(ch, w - #s) .. s
end

local function pad_right(s, w, ch)
  ch = ch or " "
  s = tostring(s)
  if #s >= w then return s end
  return s .. string.rep(ch, w - #s)
end

local function format_row(name, age, role)
  local slug = slugify(name)
  local tag  = truncate(pad_right(name, 16), 16)
  local num  = pad_left(tostring(age), 4, "0")
  local out  = string.format("%s | %s | %s | %s", tag, num, role, slug)
  return out
end

local rows = {}
for i = 1, 64 do
  local name = "user-" .. i
  local role = (i % 3 == 0) and "admin" or ((i % 3 == 1) and "editor" or "viewer")
  rows[#rows + 1] = format_row(name, 18 + (i % 50), role)
end

local joined = table.concat(rows, "\n")
return #joined .. ":" .. #joined
''';

const _bitOps = r'''
local function bitcount(x)
  local n = 0
  while x ~= 0 do
    n = n + (x & 1)
    x = x >> 1
  end
  return n
end

local function mask_of(bits)
  local m = 0
  for i = 0, bits - 1 do
    m = m | (1 << i)
  end
  return m
end

local function popcount_table()
  local t = {}
  for i = 0, 255 do t[i] = bitcount(i) end
  return t
end

local pop8 = popcount_table()

local function popcount16(x)
  local lo = x & 0xff
  local hi = (x >> 8) & 0xff
  return (pop8[lo] or 0) + (pop8[hi] or 0)
end

local function mask32(bits)
  if bits >= 32 then return 0xffffffff end
  return mask_of(bits)
end

local total = 0
for i = 0, 31 do
  local m = mask32(i)
  local n = popcount16(m & 0xffff) + popcount16((m >> 16) & 0xffff)
  if n >= 4 then
    total = total + n
  end
end

local xor_acc = 0
for i = 1, 64 do
  xor_acc = xor_acc ~ (i * 0x9e3779b1)
end

return total + bitcount(xor_acc & 0xffff) + bitcount((xor_acc >> 16) & 0xffff)
''';

const scripts = <String>[
  _tiny,
  _numericLoops,
  _tableString,
  _gotoStyle,
  _bigMod,
  _closures,
  _stringHeavy,
  _bitOps,
];

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Run a pre-compiled binary chunk in a fresh `LuaState` and return the
/// top-of-stack result. The result is normalised the same way
/// `test/compiler/opt_pipeline_test.dart` does so cross-tier equality can
/// be checked verbatim if needed.
String _runBinary(Uint8List bytes) {
  final ls = LuaState.newState();
  ls.openLibs();
  ls.load(bytes, 'perf', 'b');
  ls.pCall(0, 1, 0);
  final out = ls.toStr(-1) ?? ls.toNumber(-1).toString();
  ls.pop(1);
  return out;
}

/// End-to-end run: text source → compile (with the supplied options
/// inline in `load`) → execute. Models the user-facing "I have Lua
/// source and I want to run it" path.
String _runEndToEnd(String script, CompileOptions options) {
  final ls = LuaState.newState();
  ls.openLibs();
  ls.load(Uint8List.fromList(utf8.encode(script)), 'perf', 't',
      compileOptions: options);
  ls.pCall(0, 1, 0);
  final out = ls.toStr(-1) ?? ls.toNumber(-1).toString();
  ls.pop(1);
  return out;
}

void _printPreflight(
  List<String> testScripts,
  Map<String, Uint8List> baselineBytes,
  Map<String, Uint8List> optimizedBytes,
  Map<String, Uint8List> autoBytes,
) {
  print('');
  print('Pre-flight: bytecode sizes per strategy');

  for (var i = 0; i < testScripts.length; i++) {
    final s = testScripts[i];
    final base = baselineBytes[s]!.length;
    final opt = optimizedBytes[s]!.length;
    final auto = autoBytes[s]!.length;

    String delta(int v) => v >= base ? '+${v - base}' : (v - base).toString();
    print(
      '  script $i: bytes baseline=$base optimized=$opt (${delta(opt)}) | '
      'auto=$auto (${delta(auto)})',
    );
  }
}

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

void main() async {
  // Pre-compile all strategies once, *outside* any timing. The
  // pre-compiled variants reuse these byte buffers across every
  // iteration; the end-to-end variants ignore them and recompile per
  // call (that cost is the whole point of that measurement).
  final baselineBytes = <String, Uint8List>{
    for (final s in scripts) s: BinaryChunk.dump(Compiler.compile(s, 'perf')),
  };
  final optimizedBytes = <String, Uint8List>{
    for (final s in scripts)
      s: BinaryChunk.dump(Compiler.compile(s, 'perf',
          options: const CompileOptions(level: OptLevel.optimized))),
  };
  final autoBytes = <String, Uint8List>{
    for (final s in scripts)
      s: BinaryChunk.dump(
          Compiler.compile(s, 'perf', options: CompileOptions.auto)),
  };

  _printPreflight(scripts, baselineBytes, optimizedBytes, autoBytes);

  // 1. Pre-compiled runtime: baseline vs optimized.
  final precompBaselineVsOptimized = PerfTester<String, String>(
    testName:
        'Pre-compiled runtime (load binary + pCall): baseline vs optimized',
    testCases: scripts,
    implementation1: (s) => _runBinary(baselineBytes[s]!),
    implementation2: (s) => _runBinary(optimizedBytes[s]!),
    impl1Name: 'Baseline bytecode',
    impl2Name: 'Optimized bytecode',
  );
  await precompBaselineVsOptimized.run(
    warmupRuns: 30,
    benchmarkRuns: 100,
    skipEqualityCheck: true,
    profile: false,
  );

  // 2. Pre-compiled runtime: baseline vs auto.
  final precompBaselineVsAuto = PerfTester<String, String>(
    testName: 'Pre-compiled runtime (load binary + pCall): baseline vs auto',
    testCases: scripts,
    implementation1: (s) => _runBinary(baselineBytes[s]!),
    implementation2: (s) => _runBinary(autoBytes[s]!),
    impl1Name: 'Baseline bytecode',
    impl2Name: 'Auto bytecode',
  );
  await precompBaselineVsAuto.run(
    warmupRuns: 30,
    benchmarkRuns: 100,
    skipEqualityCheck: true,
    profile: false,
  );

  // 3. End-to-end: baseline vs optimized.
  final e2eBaselineVsOptimized = PerfTester<String, String>(
    testName: 'End-to-end (compile + load + pCall): baseline vs optimized',
    testCases: scripts,
    implementation1: (s) => _runEndToEnd(s, CompileOptions.baseline),
    implementation2: (s) =>
        _runEndToEnd(s, const CompileOptions(level: OptLevel.optimized)),
    impl1Name: 'Baseline',
    impl2Name: 'Optimized',
  );
  await e2eBaselineVsOptimized.run(
    warmupRuns: 30,
    benchmarkRuns: 100,
    skipEqualityCheck: true,
    profile: false,
  );

  // 4. End-to-end: baseline vs auto.
  final e2eBaselineVsAuto = PerfTester<String, String>(
    testName: 'End-to-end (compile + load + pCall): baseline vs auto',
    testCases: scripts,
    implementation1: (s) => _runEndToEnd(s, CompileOptions.baseline),
    implementation2: (s) => _runEndToEnd(s, CompileOptions.auto),
    impl1Name: 'Baseline',
    impl2Name: 'Auto',
  );
  await e2eBaselineVsAuto.run(
    warmupRuns: 30,
    benchmarkRuns: 100,
    skipEqualityCheck: true,
    profile: false,
  );
}
