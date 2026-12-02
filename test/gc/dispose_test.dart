import 'package:luax/lua.dart';
import 'package:luax/src/gc/garbage_collector.dart';
import 'package:luax/src/state/lua_state_impl.dart';
import 'package:test/test.dart';

void main() {
  group('LuaState.dispose', () {
    test('releases all tracked heap objects', () {
      final ls = LuaState.newState() as LuaStateImpl;
      ls.openLibs();
      expect(ls.gc.objectCount, greaterThan(0));

      ls.dispose();

      expect(ls.isDisposed, isTrue);
      expect(ls.gc.isDisposed, isTrue);
      expect(ls.gc.objectCount, 0);
      expect(ls.gc.totalBytes, 0);
      expect(ls.gc.phase, GcPhase.pause);
      expect(ls.gc.isRunning, isFalse);
    });

    test('is idempotent', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString('return 1');

      ls.dispose();
      expect(() => ls.dispose(), returnsNormally);
      expect(ls.isDisposed, isTrue);
    });

    test('runs __gc for reachable objects in LIFO order', () {
      final ls = LuaState.newState();
      ls.openLibs();

      final finalized = <String>[];
      ls.pushDartFunction((LuaState s) {
        finalized.add(s.toStr(1) ?? '?');
        return 0;
      });
      ls.setGlobal('on_gc');

      ls.doString(r'''
        -- Keep both objects reachable from a global: dispose must still
        -- finalize them, just like lua_close.
        held = {}
        for _, name in ipairs({"first", "second"}) do
          local t = {name = name}
          setmetatable(t, {__gc = function(self) on_gc(self.name) end})
          held[#held + 1] = t
        end
      ''');

      ls.dispose();

      expect(finalized, equals(['second', 'first']));
    });

    test('errors in __gc do not prevent disposal', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        held = setmetatable({}, {
          __gc = function() error("expected finalizer failure") end
        })
      ''');

      expect(() => ls.dispose(), returnsNormally);
      expect(ls.isDisposed, isTrue);
    });

    test('objects created by __gc do not leak into the collector', () {
      final ls = LuaState.newState() as LuaStateImpl;
      ls.openLibs();

      var calls = 0;
      ls.pushDartFunction((LuaState s) {
        calls++;
        return 0;
      });
      ls.setGlobal('on_gc');

      ls.doString(r'''
        held = setmetatable({}, {
          __gc = function()
            local t = {1, 2, 3}
            local f = function() return t end
            on_gc()
          end
        })
      ''');

      expect(() => ls.dispose(), returnsNormally);
      expect(calls, 1);
      expect(ls.gc.objectCount, 0);
    });

    test('dispose from inside __gc is safe', () {
      final ls = LuaState.newState() as LuaStateImpl;
      ls.openLibs();

      var calls = 0;
      ls.pushDartFunction((LuaState s) {
        calls++;
        ls.dispose(); // re-entrant
        return 0;
      });
      ls.setGlobal('try_dispose');

      ls.doString(r'''
        held = setmetatable({}, {
          __gc = function() try_dispose() end
        })
      ''');

      expect(() => ls.dispose(), returnsNormally);
      expect(calls, 1);
      expect(ls.isDisposed, isTrue);
    });

    test('clears event listeners', () {
      final ls = LuaState.newState() as LuaStateImpl;
      ls.openLibs();

      ls.on('dart-event', (_) {});
      ls.doString('event.on("lua-event", function() end)');
      expect(ls.eventBus.eventNames, isNotEmpty);

      ls.dispose();

      expect(ls.eventBus.eventNames, isEmpty);
    });

    test('shuts down coroutines sharing the registry', () {
      final ls = LuaState.newState() as LuaStateImpl;
      ls.openLibs();

      final co = ls.newThread();
      expect(co.isDisposed, isFalse);

      ls.dispose();

      expect(co.isDisposed, isTrue);
    });

    test('does not affect independent states', () {
      final a = LuaState.newState() as LuaStateImpl;
      final b = LuaState.newState() as LuaStateImpl;
      b.openLibs();

      a.dispose();

      expect(b.isDisposed, isFalse);
      expect(b.doString('result = 1 + 1'), isTrue);
      expect(identical(LuaGarbageCollector.current, b.gc), isTrue);

      b.dispose();
      expect(LuaGarbageCollector.current, isNull);
    });

    test('threads inherit the parent collector', () {
      final a = LuaState.newState() as LuaStateImpl;
      // Creating b makes b's collector the globally current one. A
      // coroutine created from a must still belong to a's heap.
      final b = LuaState.newState() as LuaStateImpl;

      final co = a.newThread();
      a.dispose();

      expect(co.isDisposed, isTrue);
      expect(b.isDisposed, isFalse);

      b.dispose();
    });

    test('guards public entry points after disposal', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.dispose();

      expect(() => ls.getGlobal('x'), throwsStateError);
      expect(() => ls.newThread(), throwsStateError);
      expect(() => ls.on('x', (_) {}), throwsStateError);
    });
  });
}
