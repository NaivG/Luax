import 'dart:io';

import 'package:luax/src/binchunk/binary_chunk.dart';
import 'package:luax/src/compiler/compiler.dart';
import 'package:test/test.dart';

/// Golden dump test for the HIR/LIR pipeline.
///
/// Each snippet is compiled through `Compiler.compile`, serialized with
/// `BinaryChunk.dump`, and hashed. The baseline is stored in
/// `golden_dump_baseline.txt`. Regenerate it when the pipeline intentionally
/// changes byte output:
///
///     RECORD_GOLDEN=1 dart test test/codegen/golden_dump_test.dart
///
/// CI must never set RECORD_GOLDEN.
final bool record = Platform.environment['RECORD_GOLDEN'] == '1';

const List<(String, String)> snippets = [
  ('empty chunk', ''),
  ('local scalar', 'local x = 42'),
  ('global assignment', 'x = 1'),
  ('arith constants', 'local x = 1 + 2 * 3 return x'),
  (
    'if chain',
    r'''
    local x = 1
    if x < 0 then return "neg" elseif x == 0 then return "zero" else return "pos" end
  '''
  ),
  (
    'while loop',
    r'''
    local i, r = 0, ""
    while i < 3 do i = i + 1 r = r .. i end
    return r
  '''
  ),
  (
    'repeat loop',
    r'''
    local i = 0
    repeat i = i + 1 until i >= 3
    return i
  '''
  ),
  (
    'numeric for',
    r'''
    local r = ""
    for i = 1, 5, 2 do r = r .. i end
    return r
  '''
  ),
  (
    'nested numeric for',
    r'''
    local r = ""
    for i = 1, 3 do for j = 1, 3 do r = r .. i .. j end end
    return r
  '''
  ),
  (
    'generic for ipairs',
    r'''
    local t = {3, 1, 4}
    local r = ""
    for _, v in ipairs(t) do r = r .. v end
    return r
  '''
  ),
  (
    'generic for gmatch',
    r'''
    local r = ""
    for a, b in string.gmatch("a1b2", "(.)(.)") do r = r .. a .. b end
    return r
  '''
  ),
  ('method call', 'local s = "abc" return s:rep(2)'),
  (
    'closure upvalue',
    r'''
    local x = 1
    return function() return x end
  '''
  ),
  (
    'closure mutation',
    r'''
    local x = 10
    local function f() x = x + 1 return x end
    f() f()
    return f()
  '''
  ),
  ('table constructor', 'local t = {1, 2, 3} return t[1] .. t[2] .. t[3]'),
  (
    'table constructor multret',
    r'''
    local function f() return 7, 8 end
    local t = {1, 2, f()}
    return t[1] .. t[2] .. t[3] .. t[4]
  '''
  ),
  (
    'table constructor vararg',
    r'''
    local function pack(...)
      local t = {...}
      local r = ""
      for i = 1, #t do r = r .. t[i] end
      return r
    end
    return pack("a", "b", "c")
  '''
  ),
  (
    'multiple assignment',
    r'''
    local a, b, c
    a, b, c = 1, 2, 3
    a, b = b, a
    return a .. b .. c
  '''
  ),
  (
    'short circuit',
    r'''
    local log = ""
    local function t(x) log = log .. x return true end
    local function f(x) log = log .. x return false end
    local r = (t("a") and "A") or (f("b") and "B")
    return r .. log
  '''
  ),
  ('comparisons', 'return (1 < 2), (2 <= 1), (3 == 3), (3 ~= 3)'),
  ('concat', 'local a, b = "x", 42 return a .. b .. a'),
  (
    'tail call',
    r'''
    local function f(a) return a + 1 end
    local function g(a) return f(a) end
    return g(41)
  '''
  ),
  (
    'goto forward',
    r'''
    local r = ""
    goto skip
    r = r .. "bad"
    ::skip::
    return r
  '''
  ),
  (
    'goto backward',
    r'''
    local i, r = 0, ""
    ::again::
    i = i + 1
    if i <= 3 then r = r .. i goto again end
    return r
  '''
  ),
  (
    'goto captured scope',
    r'''
    local f
    do
      local x = 9
      f = function() return x end
      goto out
    end
    ::out::
    return f()
  '''
  ),
  ('large table', 'local t = {1,2,3,4,5,6,7,8,9,10} return #t'),
  (
    'recursive closure',
    r'''
    local function fact(n)
      if n <= 1 then return 1 end
      return n * fact(n - 1)
    end
    return fact(5)
  '''
  ),
  (
    'vararg passthrough',
    r'''
    local function f(...) return ... end
    local a, b, c = f(1, 2, 3)
    return a + b + c
  '''
  ),
  ('async call node', 'local function f() return 1 end return f()'),
];

String _fnv1a(List<int> bytes) {
  var hash = 0x811c9dc5;
  for (final b in bytes) {
    hash ^= b;
    hash = (hash * 0x01000193) & 0xFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

void main() {
  final baseline = File('test/codegen/golden_dump_baseline.txt');

  test('golden dump hashes', () {
    final hashes = <String, String>{};
    for (final (name, src) in snippets) {
      final proto = Compiler.compile(src, '@golden/$name');
      hashes[name] = _fnv1a(BinaryChunk.dump(proto));
    }

    if (record) {
      final lines =
          hashes.entries.map((e) => '${e.value}\t${e.key}').join('\n');
      baseline.writeAsStringSync('$lines\n');
      // ignore: avoid_print
      print('recorded ${hashes.length} golden hashes');
      return;
    }

    final expected = <String, String>{};
    for (final line in baseline.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      final parts = line.split('\t');
      expected[parts[1]] = parts[0];
    }

    expect(hashes.keys.toSet(), expected.keys.toSet());
    for (final (name, src) in snippets) {
      expect(
        hashes[name],
        expected[name],
        reason: 'bytecode dump diverged for: $name\n$src',
      );
    }
  });
}
