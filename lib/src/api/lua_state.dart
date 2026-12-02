import 'lua_aux_lib.dart';
import 'lua_basic_api.dart';
import 'lua_coroutine.dart';
import 'lua_debug.dart';
import 'lua_event_api.dart';
import '../state/lua_state_impl.dart';

const luaMinStack = 20;
const luaMaxStack = 1000000;
const luaRegistryIndex = -luaMaxStack - 1000;
const luaMultret = -1;
const luaRidxGlobals = 2;

const luaMaxInteger = (1 << 63) - 1;
const luaMinInteger = -1 << 63;

/// Returns the pseudo-index for an upvalue at the given index (1-based).
/// Use this in Dart closures to access upvalues pushed before the closure.
int luaUpvalueIndex(int i) => luaRegistryIndex - i;

/// Abstract base class for Lua state operations.
/// Combines basic API, auxiliary library, coroutine support, and debug features.
abstract class LuaState extends LuaBasicAPI
    implements LuaAuxLib, LuaCoroutineLib, LuaDebug, LuaEventAPI {
  static LuaState newState() {
    return LuaStateImpl();
  }

  /// Permanently shuts down this Lua state and releases its entire heap.
  ///
  /// Every `__gc` finalizer in the heap is run first (newest object first), then
  /// all references to the registry/global table, call stacks, event
  /// listeners, debug hooks, and GC-tracked objects are dropped so the Dart
  /// garbage collector can reclaim them.
  ///
  /// All threads (coroutines) sharing the same registry are shut down as
  /// well. Other, independently created states are unaffected.
  ///
  /// After this call [isDisposed] is `true` and the state must not be used
  /// again. Calling [dispose] more than once is a no-op.
  void dispose();

  /// Whether [dispose] has been called on this state.
  bool get isDisposed;
}
