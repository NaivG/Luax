import 'package:luax/lua.dart';
import 'package:luax/src/binchunk/binary_chunk.dart';
import 'package:luax/src/compiler/compiler.dart';
import 'package:luax/src/vm/opcodes.dart';
import 'package:test/test.dart';

void main() {
  group('prototype structural invariants', () {
    Prototype compile(String src) => Compiler.compile(src, '@proto');

    test('code/lineInfo/maxStack invariants', () {
      final proto = compile(r'''
        local x = 1
        for i = 1, 3 do x = x + i end
        return x
      ''');
      expect(proto.code, isNotEmpty);
      expect(proto.lineInfo.length, proto.code.length);
      expect(proto.maxStackSize, greaterThanOrEqualTo(2));
      for (final inst in proto.code) {
        final opcode = inst & 0x3F;
        expect(opcode, inInclusiveRange(0, OpCodeKind.values.length - 1));
      }
    });

    test('upvalue encodings are valid', () {
      final proto = compile('x = 1 return x');
      expect(proto.upvalues, isNotEmpty);
      for (final up in proto.upvalues) {
        expect(up, isNotNull);
        expect(up!.instack, anyOf(0, 1));
        expect(up.idx, greaterThanOrEqualTo(0));
      }
    });

    test('locVars are emitted with valid PC ranges', () {
      final proto = compile(r'''
        local x = 1
        do
          local y = 2
          x = x + y
        end
        return x
      ''');
      final names =
          proto.locVars.whereType<LocVar>().map((lv) => lv.varName).toSet();
      expect(names, containsAll(['x', 'y']));
      for (final lv in proto.locVars.whereType<LocVar>()) {
        expect(lv.startPC, isNotNull);
        expect(lv.endPC, isNotNull);
        expect(lv.startPC!, greaterThanOrEqualTo(0));
        expect(lv.endPC!, greaterThan(lv.startPC!));
        expect(lv.endPC!, lessThanOrEqualTo(proto.code.length));
      }
    });

    test('binary chunk round-trips through LuaState.load', () {
      final proto = compile('local f = function() return 1 end return f');
      final dumped = BinaryChunk.dump(proto);
      final ls = LuaState.newState();
      ls.openLibs();
      expect(ls.load(dumped, '@roundtrip', 'b'), ThreadStatus.luaOk);
      ls.call(0, 1);
      expect(ls.isFunction(-1), isTrue);
    });
  });
}
