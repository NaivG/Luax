import 'package:luax/lua.dart';
import 'package:test/test.dart';

LuaState _run(String code) {
  final state = LuaState.newState();
  state.openLibs();
  state.loadString(code);
  state.pCall(0, 1, 0);
  return state;
}

void main() {
  group('nested logical expressions', () {
    test('or with an and right operand keeps the truthy left value', () {
      final state = _run(r'''
        local a, b, c = 1, false, 2
        return a or (b and c)
      ''');
      expect(state.type(-1), LuaType.luaNumber);
      expect(state.toInteger(-1), 1);
    });

    test('or with an and right operand evaluates the right operand', () {
      final state = _run(r'''
        local a, b, c = false, true, 2
        return a or (b and c)
      ''');
      expect(state.type(-1), LuaType.luaNumber);
      expect(state.toInteger(-1), 2);
    });

    test('or with a false and right operand returns false', () {
      final state = _run(r'''
        local a, b, c = false, false, 2
        return a or (b and c)
      ''');
      expect(state.type(-1), LuaType.luaBoolean);
      expect(state.toBoolean(-1), isFalse);
    });

    test('or with a nil and right operand returns nil', () {
      final state = _run(r'''
        local a, b, c = false, nil, 2
        return a or (b and c)
      ''');
      expect(state.type(-1), LuaType.luaNil);
    });

    test('deeply nested or/and chain', () {
      final state = _run(r'''
        local a, b, c, d = false, false, true, 42
        return a or (b or (c and d))
      ''');
      expect(state.toInteger(-1), 42);
    });

    test('and with a nested or right operand', () {
      final state = _run(r'''
        local a, b, c, d = true, false, true, 42
        return a and (b or (c and d))
      ''');
      expect(state.toInteger(-1), 42);
    });

    test('nested logical expression as a table access value', () {
      final state = _run(r'''
        local t = {x = 5}
        local a, b = false, true
        return a or (b and t.x)
      ''');
      expect(state.toInteger(-1), 5);
    });

    test('right operand is not evaluated when the left side short-circuits',
        () {
      final state = _run(r'''
        local log = ""
        local function f() log = log .. "f" return false end
        local a = "L"
        local r = a or (f() and "x")
        return r .. ":" .. log
      ''');
      expect(state.toStr(-1), 'L:');
    });

    test('logical expression in a while condition', () {
      final state = _run(r'''
        local i = 0
        while i < 3 or false do i = i + 1 end
        return i
      ''');
      expect(state.toInteger(-1), 3);
    });

    test('logical expression in a repeat condition', () {
      final state = _run(r'''
        local i = 0
        repeat i = i + 1 until i >= 3 or false
        return i
      ''');
      expect(state.toInteger(-1), 3);
    });

    test('logical chain used as a call argument', () {
      final state = _run(r'''
        local b, c = false, "C"
        local function id(v) return v end
        return id(1 or (b and c))
      ''');
      expect(state.toInteger(-1), 1);
    });
  });
}
