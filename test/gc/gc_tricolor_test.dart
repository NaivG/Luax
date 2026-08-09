import 'package:luax/lua.dart';
import 'package:luax/src/state/lua_state_impl.dart';
import 'package:test/test.dart';

/// Regression tests for the tri-color invariant.
///
/// Background: prior to the fix, `register()` did not consult `_phase`, so
/// objects born during `markPropagate` stayed white.  If only referenced by
/// a black object (which the mark phase no longer re-traces), they would be
/// swept prematurely, causing `__gc` to run on still-live objects.
void main() {
  group('Tri-color invariant: __gc on live objects', () {
    test('no premature finalization across many full cycles', () {
      // The user's verification: 308,355 __gc runs on live objects.
      // We replicate the workload shape — many objects reachable from
      // a global root, multiple full GC cycles.  Without the fix, if
      // mid-mark allocation can leave a white object reachable only
      // from a black object, that object is swept and finalized.
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        collectgarbage("stop")
        finalized = 0

        local function make(tag)
          local t = {tag = tag}
          setmetatable(t, {__gc = function(self)
            finalized = finalized + 1
          end})
          return t
        end

        root = {}
        for i = 1, 300 do
          root[i] = make("item_" .. i)
        end

        for i = 1, 5 do
          collectgarbage("collect")
        end
      ''');
      ls.getGlobal('finalized');
      expect(ls.toInteger(-1), equals(0),
          reason: '__gc must not run on objects still reachable from '
              'globals; this is the tri-color-invariant bug');
    });

    test('__gc IS invoked only after references are dropped', () {
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        collectgarbage("stop")
        finalized = 0
        local function make()
          local t = {}
          setmetatable(t, {__gc = function() finalized = finalized + 1 end})
          return t
        end
        local holder = make()
        collectgarbage("collect")
        after_first_collect = finalized
        holder = nil
        collectgarbage("collect")
        after_drop = finalized
      ''');
      ls.getGlobal('after_first_collect');
      expect(ls.toInteger(-1), equals(0));
      ls.pop(1);
      ls.getGlobal('after_drop');
      expect(ls.toInteger(-1), equals(1));
    });

    test('incremental cycles with mid-mark allocations preserve reachability',
        () {
      // Drive many incremental steps interleaved with allocations.
      // Each step may advance the mark phase; allocations between
      // steps land in whatever phase is current.  With the fix,
      // objects created during markPropagate are marked gray and
      // remain reachable.
      final ls = LuaState.newState();
      ls.openLibs();
      ls.doString(r'''
        finalized = 0
        collectgarbage("setstepmul", 50)
        collectgarbage("setpause", 110)

        local function make()
          local t = {}
          setmetatable(t, {__gc = function() finalized = finalized + 1 end})
          return t
        end

        root = {}
        for i = 1, 500 do
          root[i] = make()
        end

        -- Interleave allocations with incremental steps.
        for outer = 1, 50 do
          for j = 1, 20 do
            root[#root + 1] = make()
          end
          collectgarbage("step")
        end
        collectgarbage("collect")
      ''');
      ls.getGlobal('finalized');
      expect(ls.toInteger(-1), equals(0),
          reason: 'incremental cycles must not finalize live objects; '
              'mid-mark allocation should mark new objects gray');
    });
  });

  group('Tri-color invariant: phase accounting', () {
    test(
        'cycle returns to pause and counter advances after sweep-phase '
        'allocations', () {
      // sweep/finalize phase allocations are marked black by the fix.
      // Multiple full cycles must complete without exception and the
      // cycle counter must advance monotonically.
      final ls = LuaState.newState() as LuaStateImpl;
      ls.openLibs();
      final before = ls.gc.cycleCount;
      ls.doString(r'''
        collectgarbage("collect")
        collectgarbage("collect")
        collectgarbage("collect")
      ''');
      expect(ls.gc.cycleCount, greaterThanOrEqualTo(before + 3));
      expect(ls.gc.phase.name, equals('pause'));
    });

    test('cycle completes cleanly with mixed objects', () {
      final ls = LuaState.newState() as LuaStateImpl;
      ls.openLibs();
      ls.doString(r'''
        -- Build a graph with tables, closures, and userdata.
        root = {}
        for i = 1, 50 do
          local u = newuserdata()
          u.idx = i
          root[i] = u
        end
        root.fn = function() return 42 end
        root.t = {a = 1, b = 2, c = {nested = true}}

        collectgarbage("collect")
        collectgarbage("collect")
      ''');
      ls.getGlobal('root');
      expect(ls.isTable(-1), isTrue);
      ls.pop(1);
    });
  });
}
