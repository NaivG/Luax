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

  /// Requests that the VM stop executing Lua code as soon as possible.
  ///
  /// The request is observed before the next bytecode instruction, including
  /// inside nested Lua calls, loops, metamethods and coroutines that share
  /// this state's registry. When it fires, a [LuaInterruptException] carrying
  /// [reason] is thrown and unwinds all the way to the Dart caller that
  /// started the execution — Lua-level `pcall`, `xpcall` and
  /// `coroutine.resume` cannot catch it.
  ///
  /// The pending request is consumed when the exception is thrown, so the
  /// state stays usable afterwards; use [clearInterrupt] to cancel a pending
  /// request before it fires, and [isInterrupted] to test for one.
  ///
  /// On a synchronous [LuaState.call], [interrupt] can only run when control
  /// is inside Dart code (for example a host function invoked by the script),
  /// because Dart is single-threaded. With the async entry points
  /// ([LuaState.callAsync], `doStringAsync`, `pCallAsync`, …) the request is
  /// also delivered right after an awaited host future completes.
  ///
  /// Host functions that are already executing (e.g. a long `string.rep`)
  /// are not preempted; the interrupt fires right after they return.
  void interrupt([Object? reason]);

  /// Whether an interrupt requested by [interrupt] has not fired yet.
  bool get isInterrupted;

  /// Cancels a pending [interrupt] request without throwing.
  ///
  /// Does nothing if no interrupt is pending. Has no effect on an
  /// interrupt that has already been delivered.
  void clearInterrupt();
}
