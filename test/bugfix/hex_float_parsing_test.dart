import 'package:luax/lua.dart';
import 'package:test/test.dart';

/// Regression tests for hex-float parsing in the VM hot path.
///
/// Background: prior to the fix, `toNumberX` and `toIntegerX` used
/// `double.tryParse` / `int.tryParse` exclusively, neither of which
/// accepts hex floats (`0x1p2`) or hex integers (`0xff`).  This made
/// `for i = "0x1p2", 4 do ... end` execute five times instead of once.
void main() {
  group('tonumber parses hex floats', () {
    test('0x1p2 = 4.0', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("0x1p2")
      ''');
      ls.getGlobal('n');
      expect(ls.toNumber(-1), equals(4.0));
      ls.pop(1);
    });

    test('0x1.8p1 = 3.0 (hex float with fractional mantissa)', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("0x1.8p1")
      ''');
      ls.getGlobal('n');
      expect(ls.toNumber(-1), closeTo(3.0, 1e-12));
      ls.pop(1);
    });

    test('0x1P3 = 8.0 (uppercase P)', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("0x1P3")
      ''');
      ls.getGlobal('n');
      expect(ls.toNumber(-1), equals(8.0));
      ls.pop(1);
    });

    test('0xA = 10.0 (plain hex integer value)', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("0xA")
      ''');
      ls.getGlobal('n');
      expect(ls.toNumber(-1), equals(10.0));
      ls.pop(1);
    });
  });

  group('tointeger (hex int coercion)', () {
    test('tonumber("0xff") used as integer = 255', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = math.floor(tonumber("0xff"))
      ''');
      ls.getGlobal('n');
      expect(ls.toInteger(-1), equals(255));
      ls.pop(1);
    });
  });

  group('numeric for-loop boundaries with hex strings', () {
    test('for i = "0x1p2", 4 do — runs once', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        count = 0
        for i = "0x1p2", 4 do
          count = count + 1
        end
      ''');
      ls.getGlobal('count');
      // In Lua 5.3, "0x1p2" parses to 4.0, so the loop body
      // executes once (initial value == limit).
      expect(ls.toInteger(-1), equals(1),
          reason: 'for-loop with "0x1p2" upper bound must coerce to 4.0 '
              'and run exactly once');
      ls.pop(1);
    });

    test('for i = 1, "0x1p3" do — runs 8 times', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        count = 0
        for i = 1, "0x1p3" do
          count = count + 1
        end
      ''');
      ls.getGlobal('count');
      expect(ls.toInteger(-1), equals(8));
      ls.pop(1);
    });

    test('for i = "0x1p2", "0x1p3", 1 do — runs 5 times', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        count = 0
        for i = "0x1p2", "0x1p3", "0x0p0" + 1 do
          count = count + 1
        end
      ''');
      ls.getGlobal('count');
      expect(ls.toInteger(-1), equals(5));
      ls.pop(1);
    });
  });

  group('arith coercion of hex strings', () {
    test('"0x1p2" + 0 = 4.0', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = "0x1p2" + 0
      ''');
      ls.getGlobal('n');
      expect(ls.toNumber(-1), equals(4.0));
      ls.pop(1);
    });

    test('tonumber("0x1p2") used in string.format', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        s = string.format("%g", tonumber("0x1p2"))
      ''');
      ls.getGlobal('s');
      expect(ls.toStr(-1), equals('4'));
      ls.pop(1);
    });
  });

  group('rejected inputs still return nil', () {
    test('tonumber("abc") returns nil', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("abc")
      ''');
      ls.getGlobal('n');
      expect(ls.isNil(-1), isTrue);
      ls.pop(1);
    });

    test('tonumber("0x") returns nil', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("0x")
      ''');
      ls.getGlobal('n');
      expect(ls.isNil(-1), isTrue);
      ls.pop(1);
    });

    test('tonumber("1p2") returns nil (no 0x prefix)', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("1p2")
      ''');
      ls.getGlobal('n');
      expect(ls.isNil(-1), isTrue);
      ls.pop(1);
    });

    test('tonumber("0xZZ") returns nil (bad hex digit)', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        n = tonumber("0xZZ")
      ''');
      ls.getGlobal('n');
      expect(ls.isNil(-1), isTrue);
      ls.pop(1);
    });
  });
}
