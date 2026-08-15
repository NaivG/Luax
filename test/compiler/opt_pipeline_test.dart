import 'dart:convert';
import 'dart:typed_data';

import 'package:luax/lua.dart';
import 'package:luax/src/binchunk/binary_chunk.dart';
import 'package:luax/src/compiler/compiler.dart';
import 'package:test/test.dart';

String evalWith(String code, CompileOptions options) {
  final ls = LuaState.newState();
  ls.openLibs();
  final status = ls.load(
    Uint8List.fromList(utf8.encode(code)),
    '=opt_pipeline_test',
    't',
    compileOptions: options,
  );
  expect(status, ThreadStatus.luaOk);
  ls.call(0, 1);
  return ls.toStr(-1) ?? ls.toNumber(-1).toString();
}

void main() {
  const corpus = <String>[
    'return 1 + 2 * 3',
    'local x = 2 return x * 3 + 1',
    'local a, b, c = 1, 2, 3 return a + b * c',
    'local x = 10 repeat x = x - 1 until x == 5 return x',
    'while true do break end return "ok"',
    'local r = "" for i = 1, 3 do if i == 2 then goto done end r = r .. i end ::done:: return r',
    'local function tiny() return 4 end local s = 0 for i = 1, 3 do s = s + tiny() end return s',
    'return true and "yes" or "no"',
    'local t = {} for i = 1, 4 do t[#t + 1] = i end return table.concat(t, ",")',
    'local a, b, c return a or "a", b or "b", c or "c"',
  ];

  const tiers = <String, CompileOptions>{
    'none': CompileOptions(level: OptLevel.none),
    'optimized': CompileOptions(level: OptLevel.optimized),
    'auto': CompileOptions.auto,
  };

  for (final code in corpus) {
    test(
        'tiers preserve behavior: ${code.length > 40 ? '${code.substring(0, 40)}...' : code}',
        () {
      final expected = evalWith(code, CompileOptions.baseline);
      for (final entry in tiers.entries) {
        expect(evalWith(code, entry.value), expected,
            reason: 'tier=${entry.key} code=$code');
      }
    });
  }

  test('baseline compilation is byte-identical to the default path', () {
    const code = 'local a, b, c return a, b, c';
    final defaultProto = Compiler.compile(code, '=fixture');
    final baselineProto =
        Compiler.compile(code, '=fixture', options: CompileOptions.baseline);

    expect(defaultProto.code, baselineProto.code);
    expect(defaultProto.constants, baselineProto.constants);
    expect(defaultProto.maxStackSize, baselineProto.maxStackSize);
  });

  test('optimized tier folds consecutive LOADNILs', () {
    const code = 'local a, b, c';
    final baseline = Compiler.compile(code, '=fixture');
    final optimized = Compiler.compile(code, '=fixture',
        options: const CompileOptions(level: OptLevel.optimized));

    expect(optimized.code.length, lessThan(baseline.code.length));
  });

  // The byte-savings expectations below were calibrated against the corpus
  // in `test/perf/compiler_opt_calibration_test.dart`. They are tight
  // enough to catch regressions but loose enough to tolerate const-pool
  // re-ordering.
  test('optimized tier shrinks an if/else chain', () {
    const code = '''
      local x = 5
      if x > 0 then
        return "pos"
      else
        return "neg"
      end
    ''';
    final baseline = Compiler.compile(code, '=fixture');
    final optimized = Compiler.compile(code, '=fixture',
        options: const CompileOptions(level: OptLevel.optimized));
    final baseProtoSize = BinaryChunk.dump(baseline).length;
    final optProtoSize = BinaryChunk.dump(optimized).length;
    expect(optProtoSize, lessThan(baseProtoSize),
        reason: 'if/else chain should shrink after ConstProp + branch '
            'simplification ($baseProtoSize → $optProtoSize)');
  });

  test('optimized tier shrinks a goto/label jump', () {
    const code = '''
      local x = 0
      goto skip
      x = 1
      ::skip::
      return x
    ''';
    final baseline = Compiler.compile(code, '=fixture');
    final optimized = Compiler.compile(code, '=fixture',
        options: const CompileOptions(level: OptLevel.optimized));
    final baseProtoSize = BinaryChunk.dump(baseline).length;
    final optProtoSize = BinaryChunk.dump(optimized).length;
    expect(optProtoSize, lessThan(baseProtoSize),
        reason: 'goto/label script should shrink after the v1 pass set '
            '($baseProtoSize → $optProtoSize)');
  });

  test('auto tier matches optimized for surface-positive functions', () {
    // The `goto skip; x = 1` pattern puts 4 const-loads into the chunk
    // (x init, 0, 1, return nil) — the surface gate should let auto
    // classify the chunk as optimized.
    const code = '''
      local x = 0
      goto skip
      x = 1
      ::skip::
      return x
    ''';
    final optimized = Compiler.compile(code, '=fixture',
        options: const CompileOptions(level: OptLevel.optimized));
    final auto =
        Compiler.compile(code, '=fixture', options: CompileOptions.auto);
    expect(auto.code, optimized.code,
        reason: 'auto tier should classify this chunk as optimized');
  });
}
