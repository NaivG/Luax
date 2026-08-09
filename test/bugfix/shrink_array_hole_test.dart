import 'package:luax/lua.dart';
import 'package:test/test.dart';

/// Regression tests for `LuaTable.shrinkArray` preserving interior nulls.
///
/// Background: prior to the fix, `shrinkArray` removed ALL null entries
/// from the array, which shifted later elements left and broke index
/// mapping (Lua index i must remain at arr[i-1]).
void main() {
  group('shrinkArray preserves interior nulls', () {
    test('t[2]=nil; t[4]=nil on t={1,2,3,4}', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        t = {1,2,3,4}
        t[2] = nil
        t[4] = nil
      ''');
      ls.getGlobal('t');
      // t[1] = 1 — use getI for int-indexed array access.
      ls.getI(-1, 1);
      expect(ls.toInteger(-1), equals(1));
      ls.pop(1);
      // t[2] must be nil (was the bug: it returned 3 because t[2]
      // was removed and elements shifted left).
      ls.getI(-1, 2);
      expect(ls.isNil(-1), isTrue,
          reason: 't[2] should be nil after explicit assignment to nil');
      ls.pop(1);
      // t[3] must still be 3 (was the bug: nil).
      ls.getI(-1, 3);
      expect(ls.toInteger(-1), equals(3),
          reason: 't[3] must remain 3; shrinkArray must not shift '
              'elements left past interior nulls');
      ls.pop(2);
    });

    test('trailing null is still removed', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        t = {1, 2, 3}
        t[3] = nil
        n = #t
      ''');
      ls.getGlobal('n');
      expect(ls.toInteger(-1), equals(2),
          reason: 'trailing nulls must still be shrunk away');
      ls.pop(1);
    });

    test('mixed array/hash interior null preserved', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        t = {}
        t[5] = 'a'
        t[3] = nil
        v1 = t[5]
        v3 = t[3]
      ''');
      ls.getGlobal('v1');
      expect(ls.toStr(-1), equals('a'));
      ls.pop(1);
      ls.getGlobal('v3');
      expect(ls.isNil(-1), isTrue);
      ls.pop(1);
    });

    test('ipairs iteration respects interior nulls', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        t = {10, 20, 30, 40}
        t[2] = nil
        t[4] = nil
        collected = {}
        for i, v in ipairs(t) do
          collected[#collected + 1] = i
          collected[#collected + 1] = v
        end
        -- ipairs stops at the first interior nil
      ''');
      ls.getGlobal('collected');
      // ipairs stops at index 2 (the interior nil). So collected
      // should contain only the (1, 10) pair.
      expect(ls.rawLen(-1), equals(2));
      ls.pop(1);
    });

    test('next() walks past interior nulls', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        t = {10, 20, 30, 40}
        t[2] = nil
        keys_seen = {}
        local k = nil
        while true do
          k = next(t, k)
          if k == nil then break end
          keys_seen[#keys_seen + 1] = k
        end
        table.sort(keys_seen)
      ''');
      ls.getGlobal('keys_seen');
      expect(ls.rawLen(-1), equals(3),
          reason: 'next() must enumerate indices 1, 3, 4 (skipping 2)');
      ls.pop(1);
    });
  });
}
