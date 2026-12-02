import 'dart:async';

import 'package:luax/lua.dart';
import 'package:test/test.dart';

void main() {
  late LuaState lua;

  setUp(() {
    lua = LuaState.newState();
    lua.openLibs();
  });

  tearDown(() {
    if (!lua.isDisposed) lua.dispose();
  });

  /// Registers a host function named [name] that requests an interrupt the
  /// first time it is called.
  void registerInterrupter([Object? reason = 'interrupted']) {
    lua.register('interrupt_now', (LuaState ls) {
      ls.interrupt(reason);
      return 0;
    });
  }

  group('LuaState.interrupt', () {
    test('stops a running Lua loop and carries the reason', () {
      registerInterrupter('budget exhausted');

      expect(
        () => lua.doString('''
          for i = 1, 100000 do
            interrupt_now()
          end
        '''),
        throwsA(isA<LuaInterruptException>()
            .having((e) => e.reason, 'reason', 'budget exhausted')),
      );
    });

    test('consumes the request and leaves the state usable', () {
      lua.interrupt('pending');

      expect(lua.isInterrupted, isTrue);
      expect(
        () => lua.doString('for i = 1, 100000 do end'),
        throwsA(isA<LuaInterruptException>()),
      );
      expect(lua.isInterrupted, isFalse);

      // The VM stack was unwound; the state accepts new work.
      expect(lua.doString('return 1 + 1'), isTrue);
      expect(lua.toInteger(-1), 2);
      expect(lua.doString('return 2 + 2'), isTrue);
      expect(lua.toInteger(-1), 4);
    });

    test('clearInterrupt cancels a pending request', () {
      lua.interrupt();
      expect(lua.isInterrupted, isTrue);

      lua.clearInterrupt();
      expect(lua.isInterrupted, isFalse);

      expect(lua.doString('return 7'), isTrue);
      expect(lua.toInteger(-1), 7);
    });

    test('supports arbitrary reason objects', () {
      final token = Object();
      lua.register('interrupt_now', (LuaState ls) {
        ls.interrupt(token);
        return 0;
      });

      expect(
        () => lua.doString('''
          for i = 1, 100000 do interrupt_now() end
        '''),
        throwsA(isA<LuaInterruptException>()
            .having((e) => e.reason, 'reason', same(token))),
      );
    });

    test('unwinds deeply nested Lua calls', () {
      registerInterrupter();

      expect(
        () => lua.doString('''
          local function deep(n)
            if n == 0 then
              interrupt_now()
            else
              deep(n - 1)
            end
          end
          deep(64)
        '''),
        throwsA(isA<LuaInterruptException>()),
      );

      expect(lua.doString('return "still alive"'), isTrue);
      expect(lua.toStr(-1), 'still alive');
    });

    test('pcall cannot swallow an interrupt', () {
      registerInterrupter();

      expect(
        () => lua.doString('''
          caught = pcall(function() interrupt_now() end)
        '''),
        throwsA(isA<LuaInterruptException>()),
      );
      expect(lua.getGlobal('caught'), equals(LuaType.luaNil));
    });

    test('xpcall cannot swallow an interrupt', () {
      registerInterrupter();

      expect(
        () => lua.doString('''
          handled = nil
          xpcall(function() interrupt_now() end, function(e)
            handled = true
            return e
          end)
        '''),
        throwsA(isA<LuaInterruptException>()),
      );
      expect(lua.getGlobal('handled'), equals(LuaType.luaNil));
    });

    test('Dart-side pCall does not swallow interrupts', () {
      registerInterrupter();

      lua.doString('function stop_me() interrupt_now() end');
      lua.getGlobal('stop_me');

      expect(
        () => lua.pCall(0, 1, 0),
        throwsA(isA<LuaInterruptException>()),
      );

      // Recover and reuse the state.
      lua.setTop(0);
      expect(lua.doString('return 42'), isTrue);
      expect(lua.toInteger(-1), 42);
    });

    test('coroutine.resume propagates the interrupt', () {
      registerInterrupter('from coroutine');

      expect(
        () => lua.doString('''
          local co = coroutine.create(function() interrupt_now() end)
          local ok = coroutine.resume(co)
          resumed = ok
        '''),
        throwsA(isA<LuaInterruptException>()
            .having((e) => e.reason, 'reason', 'from coroutine')),
      );
      expect(lua.getGlobal('resumed'), equals(LuaType.luaNil));

      expect(lua.doString('return 5'), isTrue);
      expect(lua.toInteger(-1), 5);
    });

    test('an interrupted coroutine is marked dead', () {
      registerInterrupter();

      expect(
        () => lua.doString('''
          co = coroutine.create(function() interrupt_now() end)
          coroutine.resume(co)
        '''),
        throwsA(isA<LuaInterruptException>()),
      );

      lua.setTop(0);
      expect(lua.doString('return coroutine.status(co)'), isTrue);
      expect(lua.toStr(-1), 'dead');
    });

    test('coroutine.wrap propagates the interrupt', () {
      registerInterrupter();

      expect(
        () => lua.doString('''
          local f = coroutine.wrap(function() interrupt_now() end)
          f()
        '''),
        throwsA(isA<LuaInterruptException>()),
      );
    });

    test('a request on the parent is seen by a coroutine thread', () {
      // `interrupt_now` runs inside the coroutine, but requests the
      // interrupt on the parent state: the flag is shared by the registry.
      lua.register('interrupt_now', (LuaState _) {
        lua.interrupt('shared registry');
        return 0;
      });

      expect(
        () => lua.doString('''
          local co = coroutine.create(function() interrupt_now() end)
          coroutine.resume(co)
        '''),
        throwsA(isA<LuaInterruptException>()
            .having((e) => e.reason, 'reason', 'shared registry')),
      );
    });

    test('destroyed state rejects interrupt', () {
      lua.dispose();
      expect(() => lua.interrupt(), throwsStateError);
    });
  });

  group('LuaState.interrupt (async)', () {
    test('fires after an awaited host function', () async {
      lua.registerAsync('interrupt_later', (LuaState ls) async {
        await Future<void>.delayed(Duration.zero);
        ls.interrupt('async stop');
        return 0;
      });

      await expectLater(
        lua.doStringAsync('''
          for i = 1, 10000 do
            await interrupt_later()
          end
        '''),
        throwsA(isA<LuaInterruptException>()
            .having((e) => e.reason, 'reason', 'async stop')),
      );
    });

    test('doStringAsync propagates instead of returning false', () async {
      lua.interrupt('pre-cancelled');

      await expectLater(
        lua.doStringAsync('return 1'),
        throwsA(isA<LuaInterruptException>()),
      );

      // The state is still usable after the exception was handled.
      final ok = await lua.doStringAsync('return 9');
      expect(ok, isTrue);
      expect(lua.toInteger(-1), 9);
    });

    test('pCallAsync does not swallow interrupts', () async {
      registerInterrupter();

      lua.doString('function stop_me() interrupt_now() end');
      lua.getGlobal('stop_me');

      await expectLater(
        lua.pCallAsync(0, 1, 0),
        throwsA(isA<LuaInterruptException>()),
      );

      lua.setTop(0);
      expect(await lua.doStringAsync('return 11'), isTrue);
      expect(lua.toInteger(-1), 11);
    });

    test('coroutine.resumeAsync propagates the interrupt', () async {
      registerInterrupter('async coroutine');

      await expectLater(
        lua.doStringAsync('''
          local co = coroutine.create(function()
            await interrupt_now()
          end)
          local ok = await coroutine.resumeAsync(co)
          resumed = ok
        '''),
        throwsA(isA<LuaInterruptException>()
            .having((e) => e.reason, 'reason', 'async coroutine')),
      );
      expect(lua.getGlobal('resumed'), equals(LuaType.luaNil));
    });
  });
}
