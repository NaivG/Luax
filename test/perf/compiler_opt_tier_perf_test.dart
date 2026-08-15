// ignore_for_file: avoid_print
//
// Benchmarks the compile-time cost of the optimization tiers:
//
//   1. baseline   vs optimized — how much the v1 pass set costs.
//   2. baseline   vs auto      — how much heuristic classification +
//                                per-function pass selection costs.
//
// A pre-flight report also prints, for each script: the auto policy's
// per-function tier distribution and the serialized prototype size under
// baseline vs optimized. That data is the input for calibrating
// `ComplexityHeuristic` thresholds.
//
// Output equality is intentionally skipped: optimized bytecode differs from
// baseline by design. Behavioural equivalence between tiers is enforced by
// test/compiler/opt_pipeline_test.dart instead.
//
// Calibration notes
// -----------------
// Compile-only workloads complete in the sub-millisecond range per script on
// a hot VM. With `benchmarkRuns = 60` the per-sample duration averaged
// ~0.2–0.95 ms, which left the coefficient of variation around 50% — the
// OS / GC jitter floor started dominating the measurement.
//
// To bring the run-to-run variance under control we:
//
//   1. Expand the corpus from 4 small snippets to 8 scripts spanning
//      tiny, arithmetic/loop-heavy, table+string work, goto control flow,
//      a real mod-style module (~100 lines), a closure-heavy script, a
//      string-format heavy script, and a bit-ops script. The two larger
//      scripts dominate the per-sample compile work, so each sample now
//      spends tens of milliseconds inside `Compiler.compile` — well above
//      the noise floor of typical CI machines.
//   2. Bump `warmupRuns` (30 → 60) and `benchmarkRuns` (60 → 200). The
//      larger sample count lets the median / std-dev settle even when a
//      handful of runs hit a major GC pause.
//
// Run:
//   dart run test/perf/compiler_opt_tier_perf_test.dart
//
// With CPU profiling:
//   dart run --enable-vm-service test/perf/compiler_opt_tier_perf_test.dart

import 'package:luax/src/binchunk/binary_chunk.dart';
import 'package:luax/src/compiler/builder/hir_builder.dart';
import 'package:luax/src/compiler/compiler.dart';
import 'package:luax/src/compiler/ir/ir_function.dart';
import 'package:luax/src/compiler/opt/compile_options.dart';
import 'package:luax/src/compiler/opt/pass_pipeline.dart';
import 'package:luax/src/compiler/parser/parser.dart';

import 'perf_tester.dart';

// ---------------------------------------------------------------------------
// Corpus — one script per shape the tier heuristic should recognise:
// tiny, arithmetic/loop-heavy, table/string work, goto control flow, a
// substantial mod-style module, closure-heavy, string-format heavy, and a
// bit-ops script. The larger scripts dominate per-sample compile work so
// timings stay well above the noise floor.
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

String _compile(String script, CompileOptions options) {
  final proto = Compiler.compile(script, 'perf', options: options);
  // Cheap deterministic result. Timing is the measurement; bytecode equality
  // between tiers is intentionally not asserted here.
  return '${proto.code.length}/${proto.maxStackSize}';
}

void _printPreflight(List<String> testScripts) {
  print('');
  print('Pre-flight: auto tier decisions and serialized prototype sizes');

  for (var i = 0; i < testScripts.length; i++) {
    final script = testScripts[i];

    final hir = HirBuilder.build(Parser.parse(script, 'perf'));
    final pipeline = PassPipeline(CompileOptions.auto);
    pipeline.runHir(hir);

    final tiers = <OptLevel, int>{};
    void walk(IrFunction fn) {
      tiers[pipeline.tierOf(fn)] = (tiers[pipeline.tierOf(fn)] ?? 0) + 1;
      for (final sub in fn.subFuncs) {
        walk(sub);
      }
    }

    walk(hir);

    final baseProto = Compiler.compile(script, 'perf');
    final optProto = Compiler.compile(script, 'perf',
        options: const CompileOptions(level: OptLevel.optimized));
    final baseBytes = BinaryChunk.dump(baseProto).length;
    final optBytes = BinaryChunk.dump(optProto).length;

    print(
      '  script $i: bytes baseline=$baseBytes optimized=$optBytes '
      '(${optBytes - baseBytes >= 0 ? '+' : ''}${optBytes - baseBytes}) | '
      'auto tiers: baseline=${tiers[OptLevel.baseline] ?? 0}, '
      'optimized=${tiers[OptLevel.optimized] ?? 0}',
    );
  }
}

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

void main() async {
  _printPreflight(scripts);

  final baselineVsOptimized = PerfTester<String, String>(
    testName: 'Compiler tiers: baseline vs optimized (compile time)',
    testCases: scripts,
    implementation1: (script) => _compile(script, CompileOptions.baseline),
    implementation2: (script) =>
        _compile(script, const CompileOptions(level: OptLevel.optimized)),
    impl1Name: 'Baseline',
    impl2Name: 'Optimized',
  );

  await baselineVsOptimized.run(
    warmupRuns: 60,
    benchmarkRuns: 200,
    skipEqualityCheck: true,
    profile: false,
  );

  final baselineVsAuto = PerfTester<String, String>(
    testName: 'Compiler tiers: baseline vs auto (compile time)',
    testCases: scripts,
    implementation1: (script) => _compile(script, CompileOptions.baseline),
    implementation2: (script) => _compile(script, CompileOptions.auto),
    impl1Name: 'Baseline',
    impl2Name: 'Auto',
  );

  await baselineVsAuto.run(
    warmupRuns: 60,
    benchmarkRuns: 200,
    skipEqualityCheck: true,
    profile: false,
  );
}
