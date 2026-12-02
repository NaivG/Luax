import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'lua_userdata.dart';
import '../stdlib/os_lib.dart';
import '../gc/garbage_collector.dart';
import '../gc/gc_constants.dart';
import '../gc/gc_object.dart';
import '../platform/platform.dart';
import '../event/event_bus.dart';
import '../stdlib/event_lib.dart';

import '../stdlib/math_lib.dart';
import '../stdlib/package_lib.dart';
import '../stdlib/string_lib.dart';
import '../stdlib/table_lib.dart';
import '../stdlib/coroutine_lib.dart';
import '../stdlib/utf8_lib.dart';
import 'package:dart_sprintf/sprintf.dart';

import '../number/lua_number.dart';
import '../stdlib/basic_lib.dart';
import '../api/lua_state.dart';
import '../api/lua_type.dart';
import '../api/lua_vm.dart';
import '../api/lua_debug.dart';
import '../binchunk/binary_chunk.dart';
import '../compiler/compiler.dart';
import '../compiler/opt/compile_options.dart';
import '../types/exceptions.dart';
import '../vm/instruction.dart';
import '../vm/instructions.dart';
import '../vm/opcodes.dart';
import 'arithmetic.dart';
import 'comparison.dart';
import 'lua_stack.dart';
import 'lua_table.dart';
import 'lua_value.dart';
import 'closure.dart';
import 'lua_error.dart';
import 'upvalue_holder.dart';

/// Global thread ID counter
int _threadIdCounter = 0;

/// Generates a new unique thread ID
int _genThreadId() => ++_threadIdCounter;

/// Mutable interrupt request shared by all threads that share a registry.
///
/// Stored in the registry (like the [EventBus]) so that
/// `coroutine.resume` on a sibling thread observes an interrupt requested on
/// the parent state.
class _InterruptState {
  bool requested = false;
  Object? reason;

  void request(Object? value) {
    requested = true;
    reason = value;
  }

  void clear() {
    requested = false;
    reason = null;
  }
}

class LuaStateImpl with GCObject implements LuaState, LuaVM {
  /// Controls the bytecode dispatch strategy.
  ///
  /// When `false` (default), uses the original indirect-function dispatch
  /// via [OpCode.action]. When `true`, uses a switch on the raw opcode
  /// integer, which compiles to a jump table and avoids the [OpCode]
  /// lookup, the `Function.call()` indirection, and the `name == "RETURN"`
  /// string comparison on every instruction.
  ///
  /// Toggle this from performance benchmarks; it is **not** checked per
  /// instruction — only once per [_runLuaClosure] invocation.
  static bool useSwitchDispatch = false;

  /// Controls the stack representation.
  ///
  /// When `true` (default), [LuaStack] uses a fixed-capacity array with an
  /// explicit top pointer — `push` is a single indexed write, `pop` a single
  /// read + null, and `popN` produces one list instead of three.
  /// When `false`, the original growable-list behaviour is used (benchmark
  /// baseline).
  static bool useFixedStack = true;

  /// Creates a [LuaStack] respecting the current [useFixedStack] flag.
  static LuaStack _newStack([int capacity = 40]) {
    return useFixedStack ? LuaStack(capacity) : LuaStack.growable();
  }

  LuaStack? _stack = _newStack();

  /// Set once [dispose] has released this state's heap.
  bool _disposed = false;

  /// Guards re-entrant [dispose] calls (for example from a `__gc` finalizer).
  bool _disposing = false;

  /// Registry table
  ///
  /// Initialized in the constructors, after the owning collector is known.
  /// (A field initializer would register a throwaway table with whichever
  /// collector happened to be current.)
  LuaTable? registry;

  /// Thread status for coroutines
  ThreadStatus status = ThreadStatus.luaOk;

  /// Whether we are currently executing inside [resumeAsync].
  ///
  /// When true, plain CALL to an async Dart closure transparently awaits
  /// instead of pushing a `(nil, error)` tuple — the [resumeAsync] call
  /// itself provides the suspension point in lieu of the `await` keyword.
  bool _insideResumeAsync = false;

  /// Debug hook list
  final List<HookContext> hookList = [];

  /// Event bus for bidirectional Dart ↔ Lua event notifications.
  ///
  /// All Lua threads (coroutines) that share a [registry] also share a
  /// single [EventBus], so listeners registered from one thread are
  /// visible to `emit` calls on any other thread. The bus is stored inside
  /// the registry table using [_eventBusRegistryKey] as a sentinel key.
  late final EventBus _eventBus;

  /// Public accessor for the event bus (used by [EventLib]).
  EventBus get eventBus => _eventBus;

  /// Dart-internal sentinel key for storing the [EventBus] inside the
  /// shared [registry] table.  Never exposed to Lua.
  static final Object _eventBusRegistryKey = Object();

  /// Resolve the shared [EventBus] from the [registry], creating one if
  /// this is the first thread for the registry like lazy initialization.
  EventBus _resolveEventBus() {
    final existing = registry!.get(_eventBusRegistryKey);
    if (existing is EventBus) return existing;
    final bus = EventBus();
    registry!.put(_eventBusRegistryKey, bus);
    return bus;
  }

  /// Shared interrupt request for every thread that shares this registry.
  late final _InterruptState _interrupt;

  /// Dart-internal sentinel key for storing the [_InterruptState] inside the
  /// shared [registry] table.  Never exposed to Lua.
  static final Object _interruptRegistryKey = Object();

  /// Resolve the shared interrupt state from the [registry], creating one if
  /// this is the first thread for the registry.
  _InterruptState _resolveInterruptState() {
    final existing = registry!.get(_interruptRegistryKey);
    if (existing is _InterruptState) return existing;
    final state = _InterruptState();
    registry!.put(_interruptRegistryKey, state);
    return state;
  }

  /// Unique thread ID
  int id = 0;

  /// Garbage collector (owned by the main thread; shared threads reference
  /// the same instance via [registry]).
  late final LuaGarbageCollector _gc;

  /// Public accessor for the GC.
  LuaGarbageCollector get gc => _gc;

  LuaStateImpl() {
    // Set this GC as current BEFORE creating any LuaTable objects so they
    // auto-register via their constructors.
    _gc = LuaGarbageCollector(this);
    LuaGarbageCollector.current = _gc;

    // Re-create registry & globals now that GC is active.
    registry = LuaTable(0, 0);
    registry!.put(luaRidxGlobals, LuaTable(0, 0));

    LuaStack stack = _newStack();
    stack.state = this;
    _pushLuaStack(stack);
    id = _genThreadId();

    // Register this thread itself as a GC object.
    _gc.register(this);

    // Initialise (or reuse) the shared event bus for this registry.
    _eventBus = _resolveEventBus();

    // Initialise (or reuse) the shared interrupt state for this registry.
    _interrupt = _resolveInterruptState();
  }

  /// Constructor for creating a new thread (coroutine) that shares the registry.
  ///
  /// [gc] should be the collector of the parent state. When omitted, the
  /// currently active collector is used as a fallback.
  LuaStateImpl.newThread(LuaTable registry, {LuaGarbageCollector? gc}) {
    this.registry = registry;

    // Inherit the parent's collector. Do not rely solely on
    // LuaGarbageCollector.current: another independent state may have been
    // created since the parent and made its collector current.
    _gc = gc ?? LuaGarbageCollector.current ?? LuaGarbageCollector(this);

    LuaStack stack = _newStack();
    stack.state = this;
    _pushLuaStack(stack);
    id = _genThreadId();

    _gc.register(this);

    // Reuse the parent thread's event bus (stored in the shared registry).
    _eventBus = _resolveEventBus();

    // Reuse the parent thread's interrupt state (shared registry).
    _interrupt = _resolveInterruptState();
  }

  /// 压入调用栈帧
  void _pushLuaStack(LuaStack newTop) {
    newTop.prev = _stack;
    _stack = newTop;
  }

  void _popLuaStack() {
    LuaStack top = _stack!;
    _stack = top.prev;
    top.prev = null;
  }

  @override
  bool get isDisposed => _disposed;

  @override
  void interrupt([Object? reason]) {
    _ensureAlive();
    _interrupt.request(reason);
  }

  @override
  bool get isInterrupted => !_disposed && _interrupt.requested;

  @override
  void clearInterrupt() {
    _interrupt.clear();
  }

  /// Throws [LuaInterruptException] if [interrupt] was requested.
  ///
  /// The request is consumed first so that the state stays usable for later
  /// calls once the embedder has handled the exception.
  void _checkInterrupt([_InterruptState? state]) {
    final interrupt = state ?? _interrupt;
    if (!interrupt.requested) return;
    final reason = interrupt.reason;
    interrupt.clear();
    throw LuaInterruptException(reason);
  }

  @override
  void dispose() {
    if (_disposed || _disposing) return;

    _disposing = true;
    try {
      _gc.dispose();
    } finally {
      _disposing = false;
      // The collector normally releases every thread, including this one.
      // Cover states that were not registered with it (defensive only).
      if (!_disposed && !_gc.isDisposing) {
        releaseHeapResources();
      }
    }
  }

  /// Drops every heap reference owned by this thread.
  ///
  /// Called by [LuaGarbageCollector.dispose] for each thread sharing the
  /// registry. Use [dispose] instead of calling this directly.
  void releaseHeapResources() {
    if (_disposed) return;

    LuaStack? frame = _stack;
    while (frame != null) {
      final prev = frame.prev;
      frame.release();
      frame.prev = null;
      frame = prev;
    }
    _stack = null;

    registry?.release();
    registry = null;

    hookList.clear();
    _eventBus.removeAllListeners();
    status = ThreadStatus.luaDead;
    _insideResumeAsync = false;
    _disposed = true;
  }

  void _ensureAlive() {
    if (_disposed) {
      throw StateError('LuaState has been disposed');
    }
  }

  /* metatable */
  LuaTable? _getMetatable(Object? val) {
    if (val is LuaTable) {
      return val.metatable;
    }
    // Fix #36: Support per-instance metatable for Userdata
    if (val is Userdata) {
      return val.metatable;
    }
    String key = "_MT${LuaValue.typeOf(val)}";
    Object? mt = registry!.get(key);
    return mt != null ? (mt as LuaTable) : null;
  }

  void _setMetatable(Object? val, LuaTable? mt) {
    if (val is LuaTable) {
      val.metatable = mt;

      // Detect __mode for weak table support.
      // Lua 5.3 captures the weak mode at setmetatable time; subsequent
      // changes to the metatable's __mode field do not affect the table.
      if (mt != null) {
        final mode = mt.getMode();
        if (mode is String) {
          _gc.registerWeakTable(val, mode);
        } else {
          // New metatable has no __mode: clear any previous weak status.
          if (val.weakMode != null) {
            _gc.unregisterWeakTable(val);
          }
        }
      } else {
        // Metatable removed: clear weak status.
        if (val.weakMode != null) {
          _gc.unregisterWeakTable(val);
        }
      }

      return;
    }
    // Fix #36: Support per-instance metatable for Userdata
    if (val is Userdata) {
      val.metatable = mt;
      return;
    }
    String key = "_MT${LuaValue.typeOf(val)}";
    registry!.put(key, mt);
  }

  Object? _getMetafield(Object? val, String fieldName) {
    LuaTable? mt = _getMetatable(val);
    return mt?.get(fieldName);
  }

  Object? getMetamethod(Object? a, Object? b, String mmName) {
    Object? mm = _getMetafield(a, mmName);
    // if metamethod is not found, try the other operand
    mm ??= _getMetafield(b, mmName);
    return mm;
  }

  Object? callMetamethod(Object? a, Object? b, Object mm) {
    _stack!.push(mm);
    _stack!.push(a);
    _stack!.push(b);
    call(2, 1);
    return _stack!.pop();
  }

  //**************************************************
  //******************* LuaState *********************
  //**************************************************

  /// Get the raw Dart object at [idx] on the Lua stack.
  /// Used internally by stdlib for operations that need the underlying value.
  Object? getRawValue(int idx) {
    return _stack!.get(idx);
  }

  @override
  int absIndex(int idx) {
    return _stack!.absIndex(idx);
  }

  @override
  bool checkStack(int n) {
    return true; // TODO
  }

  @override
  void copy(int fromIdx, int toIdx) {
    _stack!.set(toIdx, _stack!.get(fromIdx));
  }

  @override
  int getTop() {
    return _stack!.top();
  }

  @override
  void insert(int idx) {
    rotate(idx, 1);
  }

  @override
  bool isFunction(int idx) {
    return type(idx) == LuaType.luaFunction;
  }

  @override
  bool isInteger(int idx) {
    return _stack!.get(idx) is int;
  }

  @override
  bool isNil(int idx) {
    return type(idx) == LuaType.luaNil;
  }

  @override
  bool isNone(int idx) {
    return type(idx) == LuaType.luaNone;
  }

  @override
  bool isNoneOrNil(int idx) {
    LuaType t = type(idx);
    return t == LuaType.luaNone || t == LuaType.luaNil;
  }

  @override
  bool isNumber(int idx) {
    return toNumberX(idx) != null;
  }

  @override
  bool isString(int idx) {
    LuaType t = type(idx);
    return t == LuaType.luaString || t == LuaType.luaNumber;
  }

  @override
  bool isTable(int idx) {
    return type(idx) == LuaType.luaTable;
  }

  @override
  bool isThread(int idx) {
    return type(idx) == LuaType.luaThread;
  }

  @override
  bool isBoolean(int idx) {
    return type(idx) == LuaType.luaBoolean;
  }

  @override
  bool isUserdata(int idx) {
    return type(idx) == LuaType.luaUserdata;
  }

  @override
  void pop(int n) {
    _stack!.popDiscard(n);
  }

  @override
  void pushInteger(int? n) {
    _stack!.push(n);
  }

  @override
  void pushNil() {
    _stack!.push(null);
  }

  @override
  void pushNumber(double n) {
    _stack!.push(n);
  }

  @override
  void pushString(String? s) {
    _stack!.push(s);
  }

  @override
  void pushValue(int idx) {
    _stack!.push(_stack!.get(idx));
  }

  @override
  void pushBoolean(bool b) {
    _stack!.push(b);
  }

  @override
  void remove(int idx) {
    rotate(idx, -1);
    pop(1);
  }

  @override
  void replace(int idx) {
    _stack!.set(idx, _stack!.pop());
  }

  @override
  void rotate(int idx, int n) {
    int t = _stack!.top() - 1; /* end of stack segment being rotated */
    int p = _stack!.absIndex(idx) - 1; /* start of segment */
    int m = n >= 0 ? t - n : p - n - 1; /* end of prefix */

    _stack!.reverse(p, m); /* reverse the prefix with length 'n' */
    _stack!.reverse(m + 1, t); /* reverse the suffix */
    _stack!.reverse(p, t); /* reverse the entire segment */
  }

  @override
  void setTop(int idx) {
    int newTop = _stack!.absIndex(idx);
    if (newTop < 0) {
      // Fix #33: Include line number in error message
      throw Exception(_stack!.formatError("stack underflow!"));
    }
    _stack!.setTopDirect(newTop);
  }

  @override
  int toInteger(int idx) {
    int? i = toIntegerX(idx);
    return i ?? 0;
  }

  @override
  int? toIntegerX(int idx) {
    Object? val = _stack!.get(idx);
    if (val is int) return val;
    if (val is double) {
      if (val == val.toInt().toDouble()) return val.toInt();
      return null;
    }
    if (val is String) {
      // Use the canonical parser which handles hex literals (0xff) and
      // hex floats (0x1.8p1).  Dart's int.tryParse / double.tryParse
      // alone reject both forms.
      var i = LuaNumber.parseInteger(val);
      if (i != null) return i;
      var d = LuaNumber.parseFloat(val);
      if (d != null && d == d.toInt().toDouble()) return d.toInt();
      return null;
    }
    return null;
  }

  @override
  double toNumber(int idx) {
    double? n = toNumberX(idx);
    return n ?? 0;
  }

  @override
  double? toNumberX(int idx) {
    Object? val = _stack!.get(idx);
    if (val is num) {
      return val.toDouble();
    } else if (val is String) {
      // Lua 5.3: lua_tonumberx coerces strings to numbers.
      // Use the canonical parser which supports hex floats (0x1p2)
      // and decimal ints; dart's built-in double.tryParse / int.tryParse
      // alone reject hex floats, breaking for-loop boundaries and
      // arith coercion.
      return LuaNumber.parseFloat(val) ??
          LuaNumber.parseInteger(val)?.toDouble();
    } else {
      return null;
    }
  }

  @override
  Userdata? toUserdata<T>(int idx) {
    Object? val = _stack!.get(idx);
    return val is Userdata ? val : null;
  }

  @override
  bool toBoolean(int idx) {
    return LuaValue.toBoolean(_stack!.get(idx));
  }

  @override
  LuaType type(int idx) {
    return _stack!.isValid(idx)
        ? LuaValue.typeOf(_stack!.get(idx))
        : LuaType.luaNone;
  }

  @override
  String typeName(LuaType tp) {
    switch (tp) {
      case LuaType.luaNone:
        return "no value";
      case LuaType.luaNil:
        return "nil";
      case LuaType.luaBoolean:
        return "boolean";
      case LuaType.luaNumber:
        return "number";
      case LuaType.luaString:
        return "string";
      case LuaType.luaTable:
        return "table";
      case LuaType.luaFunction:
        return "function";
      case LuaType.luaThread:
        return "thread";
      default:
        return "userdata";
    }
  }

  @override
  String? toStr(int idx) {
    Object? val = _stack!.get(idx);
    if (val is String) {
      return val;
    } else if (val is num) {
      return val.toString();
    } else {
      return null;
    }
  }

  @override
  void arith(ArithOp op) {
    Object? b = _stack!.pop();
    Object? a =
        op != ArithOp.luaOpUnm && op != ArithOp.luaOpBnot ? _stack!.pop() : b;
    Object? result = Arithmetic.arith(a, b, op, this);
    if (result != null) {
      _stack!.push(result);
    } else {
      // Fix #33: Include line number in error message
      throw Exception(_stack!
          .formatError("attempt to perform arithmetic on a non-number value"));
    }
  }

  @override
  bool compare(int idx1, int idx2, CmpOp op) {
    if (!_stack!.isValid(idx1) || !_stack!.isValid(idx2)) {
      return false;
    }

    Object? a = _stack!.get(idx1);
    Object? b = _stack!.get(idx2);
    switch (op) {
      case CmpOp.luaOpEq:
        return Comparison.eq(a, b, this);
      case CmpOp.luaOpLt:
        return Comparison.lt(a, b, this);
      case CmpOp.luaOpLe:
        return Comparison.le(a, b, this);
    }
  }

  @override
  void concat(int n) {
    if (n == 0) {
      _stack!.push("");
    } else if (n >= 2) {
      for (int i = 1; i < n; i++) {
        if (isString(-1) && isString(-2)) {
          String s2 = toStr(-1)!;
          String s1 = toStr(-2)!;
          pop(2);
          pushString(s1 + s2);
          continue;
        }

        Object? b = _stack!.pop();
        Object? a = _stack!.pop();
        Object? mm = getMetamethod(a, b, "__concat");
        if (mm != null) {
          _stack!.push(callMetamethod(a, b, mm));
          continue;
        }

        // Fix #33: Include line number in error message
        throw Exception(
            _stack!.formatError("attempt to concatenate non-string values"));
      }
    }
    // n == 1, do nothing
  }

  @override
  void len(int idx) {
    Object? val = _stack!.get(idx);
    if (val is String) {
      pushInteger(val.length);
      return;
    }

    Object? mm = getMetamethod(val, val, "__len");
    if (mm != null) {
      _stack!.push(callMetamethod(val, val, mm));
      return;
    }

    if (val is LuaTable) {
      pushInteger(val.length());
    } else {
      // Fix #33: Include line number in error message
      throw Exception(_stack!.formatError(
          "attempt to get length of a ${LuaValue.typeName(val)} value"));
    }
  }

  @override
  void createTable(int nArr, int nRec) {
    _stack!.push(LuaTable(nArr, nRec));
  }

  @override
  LuaType getField(int idx, String? k) {
    Object? t = _stack!.get(idx);
    return _getTable(t, k, false);
  }

  @override
  LuaType getI(int idx, int i) {
    Object? t = _stack!.get(idx);
    return _getTable(t, i, false);
  }

  @override
  LuaType getTable(int idx) {
    Object? t = _stack!.get(idx);
    Object? k = _stack!.pop();
    return _getTable(t, k, false);
  }

  /// [raw] 是否忽略元方法
  /// _setTable 同
  LuaType _getTable(Object? t, Object? k, bool raw) {
    if (t is LuaTable) {
      LuaTable tbl = t;
      Object? v = t.get(k);

      if (raw || v != null || !tbl.hasMetafield("__index")) {
        _stack!.push(v);
        return LuaValue.typeOf(v);
      }
    }

    if (!raw) {
      Object? mf = _getMetafield(t, "__index");
      if (mf != null) {
        if (mf is LuaTable) {
          return _getTable(mf, k, false);
        } else if (mf is Closure) {
          Object? v = callMetamethod(t, k, mf);
          _stack!.push(v);
          return LuaValue.typeOf(v);
        }
      }
    }
    // Fix #33: Include line number in error message
    throw Exception(_stack!
        .formatError("attempt to index a ${LuaValue.typeName(t)} value"));
  }

  @override
  void newTable() {
    createTable(0, 0);
  }

  @override
  Userdata newUserdata<T>() {
    var r = Userdata<T>();
    _stack!.push(r);
    return r;
  }

  @override
  void setField(int idx, String? k) {
    Object? t = _stack!.get(idx);
    Object? v = _stack!.pop();
    _setTable(t, k, v, false);
  }

  @override
  void setTable(int idx) {
    Object? t = _stack!.get(idx);
    Object? v = _stack!.pop();
    Object? k = _stack!.pop();
    _setTable(t, k, v, false);
  }

  @override
  void setI(int idx, int? i) {
    Object? t = _stack!.get(idx);
    Object? v = _stack!.pop();
    _setTable(t, i, v, false);
  }

  void _setTable(Object? t, Object? k, Object? v, bool raw) {
    if (t is LuaTable) {
      LuaTable tbl = t;
      if (raw || tbl.get(k) != null || !tbl.hasMetafield("__newindex")) {
        tbl.put(k, v);
        return;
      }
    }

    if (!raw) {
      Object? mf = _getMetafield(t, "__newindex");
      if (mf != null) {
        if (mf is LuaTable) {
          _setTable(mf, k, v, false);
          return;
        }
        if (mf is Closure) {
          _stack!.push(mf);
          _stack!.push(t);
          _stack!.push(k);
          _stack!.push(v);
          call(3, 0);
          return;
        }
      }
    }
    // Fix #33: Include line number in error message
    throw Exception(_stack!
        .formatError("attempt to index a ${LuaValue.typeName(t)} value"));
  }

  @override
  void call(int nArgs, int nResults) {
    Object? val = _stack!.get(-(nArgs + 1));
    Object? f = val is Closure ? val : null;

    if (f == null) {
      Object? mf = _getMetafield(val, "__call");
      if (mf != null && mf is Closure) {
        _stack!.push(f);
        insert(-(nArgs + 2));
        nArgs += 1;
        f = mf;
      }
    }

    if (f != null) {
      Closure c = f as Closure;
      if (c.proto != null) {
        _callLuaClosure(nArgs, nResults, c);
      } else if (c.isAsync) {
        // Host-registered async function called without `await`.
        // Surface the result as the standard error tuple so Lua scripts can
        // branch on it; the surrounding CALL/ACALL instruction then places
        // the tuple into the result registers via [Instructions.popResults].
        _pushAsyncNotAwaitedError(nArgs, nResults, c.name);
      } else {
        _callDartClosure(nArgs, nResults, c);
      }
    } else {
      // Fix #33: Include line number in error message
      throw Exception(
          _stack!.formatError("attempt to call a non-function value"));
    }
  }

  void _callLuaClosure(int nArgs, int nResults, Closure c) {
    int nRegs = c.proto!.maxStackSize;
    int nParams = c.proto!.numParams!;
    bool isVararg = c.proto!.isVararg == 1;

    // create new lua stack
    LuaStack newStack = _newStack(nRegs + 20);
    newStack.state = this;
    newStack.closure = c;

    // pass args, pop func
    List<Object?> funcAndArgs = _stack!.popN(nArgs + 1);
    newStack.pushN(funcAndArgs.sublist(1, funcAndArgs.length), nParams);
    if (nArgs > nParams && isVararg) {
      newStack.varargs = funcAndArgs.sublist(nParams + 1, funcAndArgs.length);
    }

    // run closure
    _pushLuaStack(newStack);
    setTop(nRegs);
    newStack.gcTop = nRegs;
    try {
      _runLuaClosure();
    } on LuaInterruptException {
      // Drop this frame so an interrupted state can be used again. Regular
      // Lua errors keep their frames for traceStack().
      _popLuaStack();
      rethrow;
    }
    _popLuaStack();

    // return results
    if (nResults != 0) {
      List<Object?> results = newStack.popN(newStack.top() - nRegs);
      //stack.check(results.size())
      _stack!.pushN(results, nResults);
    }
  }

  /// Async version of [_callLuaClosure].
  /// Used by [callAsync] so that the entire call chain supports awaiting
  /// async Dart functions invoked from within Lua code.
  Future<void> _callLuaClosureAsync(int nArgs, int nResults, Closure c) async {
    int nRegs = c.proto!.maxStackSize;
    int nParams = c.proto!.numParams!;
    bool isVararg = c.proto!.isVararg == 1;

    // create new lua stack
    LuaStack newStack = _newStack(nRegs + 20);
    newStack.state = this;
    newStack.closure = c;

    // pass args, pop func
    List<Object?> funcAndArgs = _stack!.popN(nArgs + 1);
    newStack.pushN(funcAndArgs.sublist(1, funcAndArgs.length), nParams);
    if (nArgs > nParams && isVararg) {
      newStack.varargs = funcAndArgs.sublist(nParams + 1, funcAndArgs.length);
    }

    // run closure (async-aware instruction loop)
    _pushLuaStack(newStack);
    setTop(nRegs);
    newStack.gcTop = nRegs;
    try {
      await _runLuaClosureAsync();
    } on LuaInterruptException {
      _popLuaStack();
      rethrow;
    }
    _popLuaStack();

    // return results
    if (nResults != 0) {
      List<Object?> results = newStack.popN(newStack.top() - nRegs);
      _stack!.pushN(results, nResults);
    }
  }

  // ── GC scope helpers ────────────────────────────────────────────────
  //
  // Save/restore the static [LuaGarbageCollector.current] pointer so that
  // objects allocated during VM execution (or inside Dart callbacks) are
  // tracked by *this* state's collector.  The async variant correctly
  // handles re-entrant await points between interleaved coroutine states.

  T _withGcScope<T>(T Function() body) {
    final prevGc = LuaGarbageCollector.current;
    LuaGarbageCollector.current = _gc;
    try {
      return body();
    } finally {
      LuaGarbageCollector.current = prevGc;
    }
  }

  Future<T> _withGcScopeAsync<T>(Future<T> Function() body) async {
    final prevGc = LuaGarbageCollector.current;
    LuaGarbageCollector.current = _gc;
    try {
      return await body();
    } finally {
      LuaGarbageCollector.current = prevGc;
    }
  }

  void _callDartClosure(int nArgs, int nResults, Closure c) {
    // create new lua stack
    LuaStack newStack = _newStack();
    newStack.state = this;
    newStack.closure = c;

    // pass args, pop func
    if (nArgs > 0) {
      newStack.pushN(_stack!.popN(nArgs), nArgs);
    }
    _stack!.pop();

    // run closure (with GC scope guard so objects created inside the
    // Dart callback are tracked)
    _withGcScope(() {
      _pushLuaStack(newStack);
      int r;
      try {
        r = c.dartFunc!.call(this);
      } on LuaInterruptException {
        // Drop only this frame: coroutine.yield relies on its frame being
        // kept for popStackFrame(), so other exceptions must unwind as before.
        _popLuaStack();
        rethrow;
      }
      _popLuaStack();

      // return results
      if (nResults != 0) {
        List<Object?> results = newStack.popN(r);
        //stack.check(results.size())
        _stack!.pushN(results, nResults);
      }
    });
  }

  void _runLuaClosure() {
    // Set GC scope so objects created during VM execution are tracked.
    _withGcScope(() {
      int gcCounter = 0;
      // Hoisted so the per-instruction interrupt test is a single field
      // load plus branch.
      final _InterruptState interrupt = _interrupt;
      // Optimised dispatch loop that replaces the original triple overhead
      // (array lookup → indirect Function.call → string comparison) with a
      // single `switch` on the raw 6-bit opcode. ~10% perf win.
      for (;;) {
        if (interrupt.requested) _checkInterrupt(interrupt);
        final int inst = fetch();
        switch (inst & 0x3F) {
          case 0:
            Instructions.move(inst, this);
            break;
          case 1:
            Instructions.loadK(inst, this);
            break;
          case 2:
            Instructions.loadKx(inst, this);
            break;
          case 3:
            Instructions.loadBool(inst, this);
            break;
          case 4:
            Instructions.loadNil(inst, this);
            break;
          case 5:
            Instructions.getUpval(inst, this);
            break;
          case 6:
            Instructions.getTabUp(inst, this);
            break;
          case 7:
            Instructions.getTable(inst, this);
            break;
          case 8:
            Instructions.setTabUp(inst, this);
            break;
          case 9:
            Instructions.setUpval(inst, this);
            break;
          case 10:
            Instructions.setTable(inst, this);
            break;
          case 11:
            Instructions.newTable(inst, this);
            break;
          case 12:
            Instructions.self(inst, this);
            break;
          case 13:
            Instructions.add(inst, this);
            break;
          case 14:
            Instructions.sub(inst, this);
            break;
          case 15:
            Instructions.mul(inst, this);
            break;
          case 16:
            Instructions.mod(inst, this);
            break;
          case 17:
            Instructions.pow(inst, this);
            break;
          case 18:
            Instructions.div(inst, this);
            break;
          case 19:
            Instructions.idiv(inst, this);
            break;
          case 20:
            Instructions.band(inst, this);
            break;
          case 21:
            Instructions.bor(inst, this);
            break;
          case 22:
            Instructions.bxor(inst, this);
            break;
          case 23:
            Instructions.shl(inst, this);
            break;
          case 24:
            Instructions.shr(inst, this);
            break;
          case 25:
            Instructions.unm(inst, this);
            break;
          case 26:
            Instructions.bnot(inst, this);
            break;
          case 27:
            Instructions.not(inst, this);
            break;
          case 28:
            Instructions.length(inst, this);
            break;
          case 29:
            Instructions.concat(inst, this);
            break;
          case 30:
            Instructions.jmp(inst, this);
            break;
          case 31:
            Instructions.eq(inst, this);
            break;
          case 32:
            Instructions.lt(inst, this);
            break;
          case 33:
            Instructions.le(inst, this);
            break;
          case 34:
            Instructions.test(inst, this);
            break;
          case 35:
            Instructions.testSet(inst, this);
            break;
          case 36:
            Instructions.call(inst, this);
            break;
          case 37:
            Instructions.tailCall(inst, this);
            break;
          case 38:
            Instructions.return_(inst, this);
            return;
          case 39:
            Instructions.forLoop(inst, this);
            break;
          case 40:
            Instructions.forPrep(inst, this);
            break;
          case 41:
            Instructions.tForCall(inst, this);
            break;
          case 42:
            Instructions.tForLoop(inst, this);
            break;
          case 43:
            Instructions.setList(inst, this);
            break;
          case 44:
            Instructions.closure(inst, this);
            break;
          case 45:
            Instructions.vararg(inst, this);
            break;
          case 46:
            break; // EXTRAARG — consumed by preceding instruction
          case 47:
            Instructions.aCall(inst, this);
            break;
        }
        // Periodically check GC debt.
        if (++gcCounter >= GcConstants.instructionInterval) {
          gcCounter = 0;
          _gc.checkDebt();
        }
      }
    });
  }

  /// Async-aware instruction loop.
  ///
  /// Identical to [_runLuaClosure] except that CALL, TAILCALL and TFORCALL
  /// inline the target resolution and, when the callee is an async Dart
  /// closure, `await` the call through [callAsync] instead of going through
  /// the synchronous [call] path (which would crash on `dartFunc!`).
  Future<void> _runLuaClosureAsync() async {
    await _withGcScopeAsync(() async {
      int gcCounter = 0;
      // Hoisted so the per-instruction interrupt test is a single field
      // load plus branch.
      final _InterruptState interrupt = _interrupt;
      for (;;) {
        if (interrupt.requested) _checkInterrupt(interrupt);
        final int inst = fetch();
        switch (inst & 0x3F) {
          // ── sync-only opcodes (unchanged) ──────────────────────────────
          case 0:
            Instructions.move(inst, this);
            break;
          case 1:
            Instructions.loadK(inst, this);
            break;
          case 2:
            Instructions.loadKx(inst, this);
            break;
          case 3:
            Instructions.loadBool(inst, this);
            break;
          case 4:
            Instructions.loadNil(inst, this);
            break;
          case 5:
            Instructions.getUpval(inst, this);
            break;
          case 6:
            Instructions.getTabUp(inst, this);
            break;
          case 7:
            Instructions.getTable(inst, this);
            break;
          case 8:
            Instructions.setTabUp(inst, this);
            break;
          case 9:
            Instructions.setUpval(inst, this);
            break;
          case 10:
            Instructions.setTable(inst, this);
            break;
          case 11:
            Instructions.newTable(inst, this);
            break;
          case 12:
            Instructions.self(inst, this);
            break;
          case 13:
            Instructions.add(inst, this);
            break;
          case 14:
            Instructions.sub(inst, this);
            break;
          case 15:
            Instructions.mul(inst, this);
            break;
          case 16:
            Instructions.mod(inst, this);
            break;
          case 17:
            Instructions.pow(inst, this);
            break;
          case 18:
            Instructions.div(inst, this);
            break;
          case 19:
            Instructions.idiv(inst, this);
            break;
          case 20:
            Instructions.band(inst, this);
            break;
          case 21:
            Instructions.bor(inst, this);
            break;
          case 22:
            Instructions.bxor(inst, this);
            break;
          case 23:
            Instructions.shl(inst, this);
            break;
          case 24:
            Instructions.shr(inst, this);
            break;
          case 25:
            Instructions.unm(inst, this);
            break;
          case 26:
            Instructions.bnot(inst, this);
            break;
          case 27:
            Instructions.not(inst, this);
            break;
          case 28:
            Instructions.length(inst, this);
            break;
          case 29:
            Instructions.concat(inst, this);
            break;
          case 30:
            Instructions.jmp(inst, this);
            break;
          case 31:
            Instructions.eq(inst, this);
            break;
          case 32:
            Instructions.lt(inst, this);
            break;
          case 33:
            Instructions.le(inst, this);
            break;
          case 34:
            Instructions.test(inst, this);
            break;
          case 35:
            Instructions.testSet(inst, this);
            break;

          // ── CALL: R(A),...,R(A+C-2) := R(A)(R(A+1),...,R(A+B-1)) ──────
          case 36:
            await _execCallAsync(inst);
            break;

          // ── ACALL: await-aware variant of CALL; never errors on async ─
          case 47:
            await _execCallAsync(inst, alwaysAwait: true);
            break;

          // ── TAILCALL: return R(A)(R(A+1),...,R(A+B-1)) ────────────────
          case 37:
            await _execTailCallAsync(inst);
            break;

          // ── RETURN ─────────────────────────────────────────────────────
          case 38:
            Instructions.return_(inst, this);
            return;

          case 39:
            Instructions.forLoop(inst, this);
            break;
          case 40:
            Instructions.forPrep(inst, this);
            break;

          // ── TFORCALL: R(A+3),...,R(A+2+C) := R(A)(R(A+1),R(A+2)) ─────
          case 41:
            await _execTForCallAsync(inst);
            break;

          case 42:
            Instructions.tForLoop(inst, this);
            break;
          case 43:
            Instructions.setList(inst, this);
            break;
          case 44:
            Instructions.closure(inst, this);
            break;
          case 45:
            Instructions.vararg(inst, this);
            break;
          case 46:
            break; // EXTRAARG
        }
        // Periodically check GC debt.
        if (++gcCounter >= GcConstants.instructionInterval) {
          gcCounter = 0;
          _gc.checkDebt();
        }
      }
    });
  }

  // ---------------------------------------------------------------------------
  //  Async-aware helpers for CALL / TAILCALL / TFORCALL
  // ---------------------------------------------------------------------------

  /// CALL/ACALL handler. [alwaysAwait] is true for the ACALL opcode
  /// (the `await` keyword in source) and false for the plain CALL opcode.
  /// Resolves the callee; if it is an async Dart closure the call is
  /// dispatched through [callAsync] so the Future can be awaited.
  Future<void> _execCallAsync(int inst, {bool alwaysAwait = false}) async {
    final int a = Instruction.getA(inst) + 1;
    final int b = Instruction.getB(inst);
    final int c = Instruction.getC(inst);
    final int nArgs = Instructions.pushFuncAndArgs(a, b, this);
    await _callTargetAsync(nArgs, c - 1, alwaysAwait: alwaysAwait);
    Instructions.popResults(a, c, this);
  }

  /// Async version of [Instructions.tailCall].
  Future<void> _execTailCallAsync(int inst) async {
    final int a = Instruction.getA(inst) + 1;
    final int b = Instruction.getB(inst);
    // todo: optimize tail call!
    const int c = 0;
    final int nArgs = Instructions.pushFuncAndArgs(a, b, this);
    await _callTargetAsync(nArgs, c - 1);
    Instructions.popResults(a, c, this);
  }

  /// Async version of [Instructions.tForCall].
  Future<void> _execTForCallAsync(int inst) async {
    final int a = Instruction.getA(inst) + 1;
    final int c = Instruction.getC(inst);
    Instructions.pushFuncAndArgs(a, 3, this);
    await _callTargetAsync(2, c);
    Instructions.popResults(a + 3, c + 1, this);
  }

  /// Core async dispatch: like [call] but awaits async Dart closures and
  /// recursively enters [_runLuaClosureAsync] for Lua closures.
  ///
  /// When [alwaysAwait] is false (the default, used by the plain CALL
  /// opcode) and the target is an async Dart closure, the main-thread
  /// path surfaces a `(nil, error)` tuple via [_pushAsyncNotAwaitedError];
  /// coroutine bodies await the closure directly because the suspension
  /// point is the surrounding `coroutine.resumeAsync` call. When
  /// [alwaysAwait] is true (used by the ACALL opcode, i.e. the `await`
  /// keyword, and by the public [callAsync] entry point) the closure is
  /// always awaited.
  Future<void> _callTargetAsync(int nArgs, int nResults,
      {bool alwaysAwait = false}) async {
    Object? val = _stack!.get(-(nArgs + 1));
    Object? f = val is Closure ? val : null;

    if (f == null) {
      Object? mf = _getMetafield(val, '__call');
      if (mf != null && mf is Closure) {
        _stack!.push(f);
        insert(-(nArgs + 2));
        nArgs += 1;
        f = mf;
      }
    }

    if (f != null) {
      Closure c = f as Closure;
      if (c.proto != null) {
        await _callLuaClosureAsync(nArgs, nResults, c);
      } else if (c.isAsync) {
        if (alwaysAwait || _insideResumeAsync) {
          // `await` is explicit, or we are inside a coroutine body whose
          // resume call provides the suspension point.
          await _callDartClosureAsync(nArgs, nResults, c);
        } else {
          // Direct call to a host async function without `await` on the
          // main thread — surface the (nil, error) tuple so the script
          // can branch.
          _pushAsyncNotAwaitedError(nArgs, nResults, c.name);
        }
      } else {
        _callDartClosure(nArgs, nResults, c);
      }
    } else {
      throw Exception(
          _stack!.formatError('attempt to call a non-function value'));
    }
  }

  /// Asynchronously call a function.
  /// This handles both sync and async Dart functions as well as Lua closures.
  /// Always awaits async Dart closures — see [_callTargetAsync].
  @override
  Future<void> callAsync(int nArgs, int nResults) =>
      _callTargetAsync(nArgs, nResults, alwaysAwait: true);

  /// Async call for the first invocation of a coroutine.
  ///
  /// Like [callAsync] but sets [_insideResumeAsync] so that host async
  /// functions called via plain CALL (without `await`) inside the coroutine
  /// body are transparently awaited in the same way as [resumeAsync].
  /// The nResults is fixed to [`luaMultret`] (-1) to obtain all return
  /// values from the coroutine, matching the behaviour of [resumeAsync].
  @override
  Future<void> callCoroutineAsync(int nArgs) async {
    _insideResumeAsync = true;
    try {
      await callAsync(nArgs, -1);
    } finally {
      _insideResumeAsync = false;
    }
  }

  /// Push the "attempt to call async function `name` without
  /// await or in non-async context" error tuple onto the stack
  /// in place of an un-awaited call to a host async closure.
  ///
  /// `nArgs` function+argument values have already been pushed onto the
  /// stack by [Instructions.pushFuncAndArgs] and are popped here. The error
  /// tuple `(nil, "<message>")` is then pushed, padded with `nil`s so that
  /// exactly [nResults] values are available for [Instructions.popResults]
  /// to copy into the call-result registers.
  ///
  /// - `nResults == 0`  : statement call; nothing is placed in registers.
  /// - `nResults == -1` : multret (c == 0); the two values are left on the
  ///   stack and [Instructions.popResults] will push the result-register
  ///   index, signalling the caller to read from the stack.
  /// - `nResults > 0`   : exactly [nResults] values are pushed.
  void _pushAsyncNotAwaitedError(int nArgs, int nResults, String? name) {
    // Discard function + args already pushed by pushFuncAndArgs.
    _stack!.popN(nArgs + 1);

    if (nResults == 0) {
      // Statement call — caller discards all return values. Match Lua
      // semantics: nothing placed in registers, error is lost.
      return;
    }

    final fallback = '<host async function>';
    final msg =
        'attempt to call async function `${name ?? fallback}` without await or in non-async context';

    // nResults < 0 is multret — push exactly two values (nil + error).
    // Caller uses popResults' "leave on stack" branch.
    final int total = nResults < 0 ? 2 : nResults;
    for (int i = 0; i < total; i++) {
      if (i == 1) {
        _stack!.push(msg);
      } else {
        _stack!.push(null); // nil
      }
    }
  }

  /// Asynchronously call an async Dart closure.
  Future<void> _callDartClosureAsync(int nArgs, int nResults, Closure c) async {
    // create new lua stack
    LuaStack newStack = _newStack();
    newStack.state = this;
    newStack.closure = c;

    // pass args, pop func
    if (nArgs > 0) {
      newStack.pushN(_stack!.popN(nArgs), nArgs);
    }
    _stack!.pop();

    // run closure (with GC scope guard)
    await _withGcScopeAsync(() async {
      _pushLuaStack(newStack);
      int r;
      try {
        r = await c.dartFuncAsync!.call(this);
      } on LuaInterruptException {
        // Drop only this frame: coroutine.yield relies on its frame being
        // kept for popStackFrame(), so other exceptions must unwind as before.
        _popLuaStack();
        rethrow;
      }
      _popLuaStack();

      // return results
      if (nResults != 0) {
        List<Object?> results = newStack.popN(r);
        _stack!.pushN(results, nResults);
      }
    });
  }

  /// Asynchronously call a function in protected mode.
  @override
  Future<ThreadStatus> pCallAsync(int nArgs, int nResults, int msgh) async {
    LuaStack? caller = _stack;
    try {
      await callAsync(nArgs, nResults);
      return ThreadStatus.luaOk;
    } catch (e) {
      // Interrupts are not Lua errors: never let pcall swallow them.
      if (e is LuaInterruptException) rethrow;
      if (msgh != 0) {
        rethrow;
      }
      while (_stack != caller) {
        _popLuaStack();
      }
      if (e is LuaError) {
        _stack!.push(e.value);
      } else {
        _stack!.push("$e");
      }
      return ThreadStatus.luaErrRun;
    }
  }

  @override
  ThreadStatus load(Uint8List chunk, String chunkName, String? mode,
      {CompileOptions compileOptions = CompileOptions.baseline}) {
    Prototype proto = BinaryChunk.isBinaryChunk(chunk)
        ? BinaryChunk.unDump(chunk)
        : Compiler.compile(utf8.decode(chunk), chunkName,
            options: compileOptions);
    Closure closure = Closure(proto);
    _stack!.push(closure);
    if (proto.upvalues.isNotEmpty) {
      Object? env = registry!.get(luaRidxGlobals);
      closure.upvals[0] = UpvalueHolder.value(env); // todo
    }
    return ThreadStatus.luaOk;
  }

  @override
  bool isDartFunction(int idx) {
    Object? val = _stack!.get(idx);
    return val is Closure && val.dartFunc != null;
  }

  @override
  void pushDartFunction(f) {
    _stack!.push(Closure.DartFunc(f, 0));
  }

  @override
  toDartFunction(int idx) {
    Object? val = _stack!.get(idx);
    return val is Closure ? val.dartFunc : null;
  }

  @override
  LuaType getGlobal(String name) {
    _ensureAlive();
    Object? t = registry!.get(luaRidxGlobals);
    return _getTable(t, name, false);
  }

  @override
  void pushGlobalTable() {
    _ensureAlive();
    _stack!.push(registry!.get(luaRidxGlobals));
  }

  @override
  void pushDartClosure(DartFunction? f, int n) {
    Closure closure = Closure.DartFunc(f, n);
    for (int i = n; i > 0; i--) {
      Object? val = _stack!.pop();
      closure.upvals[i - 1] = UpvalueHolder.value(val);
    }
    _stack!.push(closure);
  }

  @override
  void pushDartFunctionAsync(DartFunctionAsync f, [String? name]) {
    _stack!.push(Closure.DartFuncAsync(name, f, 0));
  }

  @override
  void pushDartClosureAsync(DartFunctionAsync f, int n, [String? name]) {
    Closure closure = Closure.DartFuncAsync(name, f, n);
    for (int i = n; i > 0; i--) {
      Object? val = _stack!.pop();
      closure.upvals[i - 1] = UpvalueHolder.value(val);
    }
    _stack!.push(closure);
  }

  @override
  void register(String name, f) {
    pushDartFunction(f);
    setGlobal(name);
  }

  @override
  void registerAsync(String name, DartFunctionAsync f) {
    pushDartFunctionAsync(f, name);
    setGlobal(name);
  }

  @override
  void setGlobal(String name) {
    _ensureAlive();
    Object? t = registry!.get(luaRidxGlobals);
    Object? v = _stack!.pop();
    _setTable(t, name, v, false);
  }

  @override
  bool getMetatable(int idx) {
    Object? val = _stack!.get(idx);
    Object? mt = _getMetatable(val);
    if (mt != null) {
      _stack!.push(mt);
      return true;
    } else {
      return false;
    }
  }

  @override
  bool rawEqual(int idx1, int idx2) {
    if (!_stack!.isValid(idx1) || !_stack!.isValid(idx2)) {
      return false;
    }

    Object? a = _stack!.get(idx1);
    Object? b = _stack!.get(idx2);
    return Comparison.eq(a, b, null);
  }

  @override
  LuaType rawGet(int idx) {
    Object? t = _stack!.get(idx);
    Object? k = _stack!.pop();
    return _getTable(t, k, true);
  }

  @override
  LuaType rawGetI(int idx, int i) {
    Object? t = _stack!.get(idx);
    return _getTable(t, i, true);
  }

  @override
  int rawLen(int idx) {
    Object? val = _stack!.get(idx);
    if (val is String) {
      return val.length;
    } else if (val is LuaTable) {
      return val.length();
    } else {
      return 0;
    }
  }

  @override
  void rawSet(int idx) {
    Object? t = _stack!.get(idx);
    Object? v = _stack!.pop();
    Object? k = _stack!.pop();
    _setTable(t, k, v, true);
  }

  @override
  void rawSetI(int idx, int i) {
    Object? t = _stack!.get(idx);
    Object? v = _stack!.pop();
    _setTable(t, i, v, true);
  }

  @override
  void setMetatable(int idx) {
    Object? val = _stack!.get(idx);
    Object? mtVal = _stack!.pop();

    if (mtVal == null) {
      _setMetatable(val, null);
    } else if (mtVal is LuaTable) {
      _setMetatable(val, mtVal);
    } else {
      // Fix #33: Include line number in error message
      throw Exception(_stack!.formatError("table expected for metatable"));
    }
  }

  @override
  bool next(int idx) {
    Object? val = _stack!.get(idx);
    if (val is LuaTable) {
      LuaTable t = val;
      Object? key = _stack!.pop();
      Object? nextKey = t.nextKey(key);
      if (nextKey != null) {
        _stack!.push(nextKey);
        _stack!.push(t.get(nextKey));
        return true;
      }
      return false;
    }
    // Fix #33: Include line number in error message
    throw Exception(_stack!.formatError("table expected for iteration"));
  }

  @override
  int error() {
    Object? err = _stack!.pop();
    if (err is String) {
      // String errors get line info appended (Fix #33).
      throw LuaError(_stack!.formatError(err));
    }
    // Non-string errors (tables, numbers, etc.) are preserved as-is.
    throw LuaError(err);
  }

  /// Fix #33: Public method to format error messages with line numbers
  /// This is used by external classes like Comparison and Arithmetic
  String formatError(String message) {
    return _stack!.formatError(message);
  }

  @override
  ThreadStatus pCall(int nArgs, int nResults, int msgh) {
    LuaStack? caller = _stack;
    try {
      call(nArgs, nResults);
      return ThreadStatus.luaOk;
    } catch (e) {
      // Interrupts are not Lua errors: never let pcall swallow them.
      if (e is LuaInterruptException) rethrow;
      if (msgh != 0) {
        throw e;
      }
      while (_stack != caller) {
        _popLuaStack();
      }
      // Preserve raw Lua error values (tables, numbers, etc.)
      if (e is LuaError) {
        _stack!.push(e.value);
      } else {
        _stack!.push("$e");
      }
      return ThreadStatus.luaErrRun;
    }
  }

  //**************************************************
  //******************* LuaAuxLib ********************
  //**************************************************
  @override
  void argCheck(bool? cond, int arg, String extraMsg) {
    if (!cond!) {
      argError(arg, extraMsg);
    }
  }

  @override
  int argError(int arg, String extraMsg) {
    return error2("bad argument #%d (%s)", [arg, extraMsg]); // todo
  }

  @override
  bool callMeta(int obj, String e) {
    obj = absIndex(obj);
    if (getMetafield(obj, e) == LuaType.luaNil) {
      /* no metafield? */
      return false;
    }

    pushValue(obj);
    call(1, 1);
    return true;
  }

  @override
  void checkAny(int arg) {
    if (type(arg) == LuaType.luaNone) {
      argError(arg, "value expected");
    }
  }

  @override
  int? checkInteger(int arg) {
    int? i = toIntegerX(arg);
    if (i == null) {
      intError(arg);
    }
    return i;
  }

  void intError(int arg) {
    if (isNumber(arg)) {
      argError(arg, "number has no integer representation");
    } else {
      tagError(arg, LuaType.luaNumber);
    }
  }

  void tagError(int arg, LuaType tag) {
    typeError(arg, typeName(tag));
  }

  void typeError(int arg, String tname) {
    String? typeArg; /* name for the type of the actual argument */
    if (getMetafield(arg, "__name") == LuaType.luaString) {
      typeArg = toStr(-1); /* use the given type name */
    } else if (type(arg) == LuaType.luaLightUserdata) {
      typeArg = "light userdata"; /* special name for messages */
    } else {
      typeArg = typeName2(arg); /* standard name */
    }
    String msg = "$tname expected, got ${typeArg!}";
    pushString(msg);
    argError(arg, msg);
  }

  @override
  double? checkNumber(int arg) {
    double? f = toNumberX(arg);
    if (f == null) {
      tagError(arg, LuaType.luaNumber);
    }
    return f;
  }

  @override
  void checkStack2(int sz, String msg) {
    if (!checkStack(sz)) {
      if (msg != "") {
        error2("stack overflow (%s)", [msg]);
      } else {
        error2("stack overflow");
      }
    }
  }

  @override
  String? checkString(int arg) {
    String? s = toStr(arg);
    if (s == null) {
      tagError(arg, LuaType.luaString);
    }
    return s;
  }

  @override
  void checkType(int arg, LuaType t) {
    if (type(arg) != t) {
      tagError(arg, t);
    }
  }

  @override
  bool doFile(String filename) {
    return loadFile(filename) == ThreadStatus.luaOk &&
        pCall(0, luaMultret, 0) == ThreadStatus.luaOk;
  }

  @override
  bool doString(String str) {
    return loadString(str) == ThreadStatus.luaOk &&
        pCall(0, luaMultret, 0) == ThreadStatus.luaOk;
  }

  @override
  Future<bool> doFileAsync(String filename) async {
    try {
      if (loadFile(filename) != ThreadStatus.luaOk) {
        return false;
      }
      return await pCallAsync(0, luaMultret, 0) == ThreadStatus.luaOk;
    } on LuaInterruptException {
      rethrow;
    } catch (e) {
      _stack!.push("$e");
      return false;
    }
  }

  @override
  Future<bool> doStringAsync(String str) async {
    try {
      if (loadString(str) != ThreadStatus.luaOk) {
        return false;
      }
      return await pCallAsync(0, luaMultret, 0) == ThreadStatus.luaOk;
    } on LuaInterruptException {
      rethrow;
    } catch (e) {
      _stack!.push("$e");
      return false;
    }
  }

  @override
  int error2(String fmt, [List<Object?>? a]) {
    pushFString(fmt, a);
    return error();
  }

  @override
  LuaType getMetafield(int obj, String e) {
    if (!getMetatable(obj)) {
      /* no metatable? */
      return LuaType.luaNil;
    }

    pushString(e);
    LuaType tt = rawGet(-2);
    if (tt == LuaType.luaNil) {
      /* is metafield nil? */
      pop(2); /* remove metatable and metafield */
    } else {
      remove(-2); /* remove only metatable */
    }
    return tt; /* return metafield type */
  }

  @override
  LuaType getMetatableAux(String tname) {
    return getField(luaRegistryIndex, tname);
  }

  @override
  bool getSubTable(int idx, String fname) {
    if (getField(idx, fname) == LuaType.luaTable) {
      return true; /* table already there */
    }
    pop(1); /* remove previous result */
    idx = _stack!.absIndex(idx);
    newTable();
    pushValue(-1); /* copy to be left at top */
    setField(idx, fname); /* assign new table to field */
    return false; /* false, because did not find table there */
  }

  @override
  int? len2(int idx) {
    len(idx);
    int? i = toIntegerX(-1);
    if (i == null) {
      error2("object length is not an integer");
    }
    pop(1);
    return i;
  }

  @override
  ThreadStatus loadFile(String? filename) {
    return loadFileX(filename, "bt");
  }

  @override
  ThreadStatus loadFileX(String? filename, String? mode) {
    if (!PlatformServices.instance.supportsFileSystem) {
      return ThreadStatus.luaErrFile;
    }

    try {
      final bytes = PlatformServices.instance.readFileAsBytes(filename!);
      if (bytes == null) {
        return ThreadStatus.luaErrFile;
      }
      return load(bytes, "@$filename", mode);
    } catch (e, s) {
      // ignore: avoid_print
      print(e);
      // ignore: avoid_print
      print(s);
      return ThreadStatus.luaErrFile;
    }
  }

  @override
  ThreadStatus loadString(String s) {
    return load(Uint8List.fromList(utf8.encode(s)), s, "bt");
  }

  @override
  ThreadStatus loadStringX(String s,
      {CompileOptions compileOptions = CompileOptions.baseline}) {
    return load(Uint8List.fromList(utf8.encode(s)), s, "bt",
        compileOptions: compileOptions);
  }

  @override
  void newLib(Map l) {
    newLibTable(l);
    setFuncs(l as Map<String, int Function(LuaState)?>, 0);
  }

  @override
  void newLibTable(Map l) {
    createTable(0, l.length);
  }

  @override
  void openLibs() {
    Map<String, DartFunction> libs = <String, DartFunction>{
      "_G": BasicLib.openBaseLib,
      "package": PackageLib.openPackageLib,
      "table": TableLib.openTableLib,
      "string": StringLib.openStringLib,
      "math": MathLib.openMathLib,
      "os": OSLib.openOSLib,
      "coroutine": CoroutineLib.openCoroutineLib,
      "utf8": Utf8Lib.openUtf8Lib,
      "event": EventLib.openEventLib,
    };

    libs.forEach((name, fun) {
      requireF(name, fun, true);
      pop(1);
    });
  }

  @override
  int? optInteger(int arg, int? dft) {
    return isNoneOrNil(arg) ? dft : checkInteger(arg);
  }

  @override
  double? optNumber(int arg, double d) {
    return isNoneOrNil(arg) ? d : checkNumber(arg);
  }

  @override
  String? optString(int arg, String d) {
    return isNoneOrNil(arg) ? d : checkString(arg);
  }

  @override
  void pushFString(String fmt, [List<Object?>? a]) {
    String? str = a == null ? fmt : sprintf(fmt, a);
    pushString(str);
  }

  @override
  void requireF(String modname, openf, bool glb) {
    getSubTable(luaRegistryIndex, "_LOADED");
    getField(-1, modname); /* LOADED[modname] */
    if (!toBoolean(-1)) {
      /* package not already loaded? */
      pop(1); /* remove field */
      pushDartFunction(openf);
      pushString(modname); /* argument to open function */
      call(1, 1); /* call 'openf' to open module */
      pushValue(-1); /* make copy of module (call result) */
      setField(-3, modname); /* _LOADED[modname] = module */
    }
    remove(-2); /* remove _LOADED table */
    if (glb) {
      pushValue(-1); /* copy of module */
      setGlobal(modname); /* _G[modname] = module */
    }
  }

  @override
  void setMetatableAux(String tname) {
    getMetatableAux(tname);
    setMetatable(-2);
  }

  @override
  void setFuncs(Map<String, DartFunction?> l, int nup) {
    checkStack2(nup, "too many upvalues");
    l.forEach((name, fun) {
      /* fill the table with given functions */
      for (int i = 0; i < nup; i++) {
        /* copy upvalues to the top */
        pushValue(-nup);
      }
      // r[-(nup+2)][name]=fun
      pushDartClosure(fun, nup); /* closure with those upvalues */
      setField(-(nup + 2), name);
    });
    pop(nup); /* remove upvalues */
  }

  @override
  bool stringToNumber(String s) {
    int? i = LuaNumber.parseInteger(s);
    if (i != null) {
      pushInteger(i);
      return true;
    }
    double? f = LuaNumber.parseFloat(s);
    if (f != null) {
      pushNumber(f);
      return true;
    }
    return false;
  }

  @override
  Object? toPointer(int idx) {
    return _stack!.get(idx); // todo
  }

  @override
  String? toString2(int idx) {
    if (callMeta(idx, "__tostring")) {
      /* metafield? */
      if (!isString(-1)) {
        error2("'__tostring' must return a string");
      }
    } else {
      switch (type(idx)) {
        case LuaType.luaNumber:
          if (isInteger(idx)) {
            pushString("${toInteger(idx)}"); // todo
          } else {
            pushString(sprintf("%g", [toNumber(idx)]));
          }
          break;
        case LuaType.luaString:
          pushValue(idx);
          break;
        case LuaType.luaBoolean:
          pushString(toBoolean(idx) ? "true" : "false");
          break;
        case LuaType.luaNil:
          pushString("nil");
          break;
        default:
          LuaType tt = getMetafield(idx, "__name");
          /* try name */
          String? kind =
              tt == LuaType.luaString ? checkString(-1) : typeName2(idx);
          pushString("$kind: ${toPointer(idx).hashCode}");
          if (tt != LuaType.luaNil) {
            remove(-2); /* remove '__name' */
          }
          break;
      }
    }
    return checkString(-1);
  }

  @override
  String typeName2(int idx) {
    return typeName(type(idx));
  }

  @override
  bool newMetatable(String tname) {
    if (getMetatableAux(tname) != LuaType.luaNil) {
      /* name already in use? */
      return false; /* leave previous value on top, but return false */
    }

    pop(1);
    createTable(0, 2); /* create metatable */
    pushString(tname);
    setField(-2, "__name"); /* metatable.__name = tname */
    pushValue(-1);
    setField(luaRegistryIndex, tname); /* registry.name = metatable */
    return true;
  }

  int ref(int t) {
    int _ref;
    if (isNil(-1)) {
      pop(1); /* remove from stack */
      return -1; /* 'nil' has a unique fixed reference */
    }
    t = absIndex(t);
    rawGetI(t, 0); /* get first free element */
    _ref = toInteger(-1); /* ref = t[freelist] */
    pop(1); /* remove it from stack */
    if (_ref != 0) {
      /* any free element? */
      rawGetI(t, _ref); /* remove it from list */
      rawSetI(t, 0); /* (t[freelist] = t[ref]) */
    } else {
      /* no free elements */
      _ref = rawLen(t) + 1;
    }
    /* get a new reference */

    rawSetI(t, _ref);
    return _ref;
  }

  void unRef(int t, int ref) {
    if (ref >= 0) {
      t = absIndex(t);
      rawGetI(t, 0);
      rawSetI(t, ref); /* t[ref] = t[freelist] */
      pushInteger(ref);
      rawSetI(t, 0); /* t[freelist] = ref */
    }
  }

  //**************************************************
  //******************** LuaVM ***********************
  //**************************************************
  @override
  void addPC(int n) {
    _stack!.pc += n;
  }

  @override
  int fetch() {
    return _stack!.closure!.proto!.code[_stack!.pc++];
  }

  @override
  void getConst(int idx) {
    _stack!.push(_stack!.closure!.proto!.constants[idx]);
  }

  @override
  int getPC() {
    return _stack!.pc;
  }

  @override
  void getRK(int rk) {
    if (rk > 0xFF) {
      // constant
      getConst(rk & 0xFF);
    } else {
      // register
      pushValue(rk + 1);
    }
  }

  @override
  void loadProto(int idx) {
    Prototype proto = _stack!.closure!.proto!.protos[idx]!;
    Closure closure = Closure(proto);
    _stack!.push(closure);

    for (int i = 0; i < proto.upvalues.length; i++) {
      Upvalue uvInfo = proto.upvalues[i]!;
      int? uvIdx = uvInfo.idx;
      if (uvInfo.instack == 1) {
        if (_stack!.openuvs == null) {
          _stack!.openuvs = <int?, UpvalueHolder?>{};
        }
        if (_stack!.openuvs!.containsKey(uvIdx)) {
          closure.upvals[i] = _stack!.openuvs![uvIdx];
        } else {
          closure.upvals[i] = UpvalueHolder(_stack, uvIdx);
          _stack!.openuvs![uvIdx] = closure.upvals[i];
        }
      } else {
        closure.upvals[i] = _stack!.closure!.upvals[uvIdx!];
      }
    }
  }

  @override
  void loadVararg(int n) {
    // use empty object if varargs in stack is null
    List<Object?>? varargs = _stack!.varargs ?? const <Object>[];
    if (n < 0) {
      n = varargs.length;
    }

    //stack.check(n)
    _stack!.pushN(varargs, n);
  }

  @override
  int registerCount() {
    return _stack!.closure!.proto!.maxStackSize;
  }

  @override
  void closeUpvalues(int a) {
    if (_stack!.openuvs != null) {
      _stack!.openuvs!.removeWhere((k, v) {
        if (v!.index! >= a - 1) {
          v.migrate();
          return true;
        } else {
          return false;
        }
      });
    }
  }

//**************************************************
//************** LuaCoroutineLib *******************
//**************************************************

  @override
  LuaState? toThread(int idx) {
    Object? val = _stack!.get(idx);
    return val is LuaState ? val : null;
  }

  @override
  void pushThread(LuaState L) {
    _stack!.push(L);
  }

  @override
  void xmove(LuaState from, int n) {
    if (n <= 0) return;
    LuaStateImpl fromImpl = from as LuaStateImpl;
    List<Object?> vals = fromImpl._stack!.popN(n);
    _stack!.pushN(vals, n);
  }

  @override
  Object? popObject() {
    return _stack!.pop();
  }

  @override
  LuaState newThread() {
    _ensureAlive();
    // Create new thread that shares the registry (global environment)
    // Note: Does NOT push to stack - caller is responsible for that
    LuaStateImpl newState = LuaStateImpl.newThread(registry!, gc: _gc);
    return newState;
  }

  @override
  String debugThread() {
    return 'Thread[id=$id, status=$status]';
  }

  @override
  void clearThreadWeakRef() {
    // Clear weak references to dead threads in registry
    // This is a no-op for now since Dart handles GC automatically
  }

  @override
  void setStatus(ThreadStatus newStatus) {
    status = newStatus;
  }

  @override
  ThreadStatus getStatus() {
    return status;
  }

  /// Places resume arguments into the interrupted CALL's result slots.
  /// Shared by [resume] and [resumeAsync].
  void _placeResumeArgs(int nArgs) {
    if (_stack!.closure!.proto != null && _stack!.pc > 0) {
      final prevInstr = _stack!.closure!.proto!.code[_stack!.pc - 1];
      final opCode = Instruction.getOpCode(prevInstr);
      if (opCode.name == "CALL" ||
          opCode.name == "TAILCALL" ||
          opCode.name == "ACALL") {
        final a = Instruction.getA(prevInstr) + 1;
        final c = Instruction.getC(prevInstr);
        if (c == 1) {
          // No results expected — discard the resume args.
          for (var i = 0; i < nArgs; i++) {
            pop(1);
          }
        } else if (c > 1) {
          // Exactly c-1 results expected.
          final nExpected = c - 1;
          final vals = _stack!.popN(nArgs);
          _stack!.pushN(vals, nExpected);
          for (int j = a + nExpected - 1; j >= a; j--) {
            replace(j);
          }
        } else {
          // Variable results (c == 0) — leave on stack.
          checkStack(1);
          pushInteger(a);
        }
      }
    }
  }

  /// Unwinds one completed Lua frame: pops its results, advances to the
  /// parent frame, and propagates results into the parent's CALL registers.
  /// Shared by [resume] and [resumeAsync]; the caller must invoke the
  /// appropriate variant of _runLuaClosure* after this returns.
  void _unwindAndPropagate() {
    final innerStack = _stack!;
    final nRegs = innerStack.closure?.proto?.maxStackSize ?? 0;
    final results = innerStack.popN(innerStack.top() - nRegs);

    _popLuaStack();

    // The outer frame's PC is past the CALL instruction that invoked
    // the inner function (fetch() advanced it before executing CALL).
    final callInstr = _stack!.closure!.proto!.code[_stack!.pc - 1];
    final a = Instruction.getA(callInstr) + 1;
    final c = Instruction.getC(callInstr);

    // Place results into the correct registers, mirroring popResults.
    if (c == 1) {
      // No results expected.
    } else if (c > 1) {
      final nResults = c - 1;
      _stack!.pushN(results, nResults);
      for (int j = a + nResults - 1; j >= a; j--) {
        replace(j);
      }
    } else {
      // c == 0: variable results — leave on stack.
      _stack!.pushN(results, results.length);
      checkStack(1);
      pushInteger(a);
    }
  }

  /// Pops the coroutine body frame and transfers only the return values
  /// onto the root frame so that _coResume's co.getTop() sees results.
  /// Shared by [resume] and [resumeAsync].
  void _popBodyFrame() {
    if (_stack!.prev != null && _stack!.closure?.proto != null) {
      final bodyStack = _stack!;
      final nRegs = bodyStack.closure!.proto!.maxStackSize;
      final results = bodyStack.popN(bodyStack.top() - nRegs);
      _popLuaStack();
      _stack!.pushN(results, results.length);
    }
  }

  @override
  void resume(int nArgs) {
    if (_stack!.closure == null) {
      throw Exception('No closure to resume');
    }
    _placeResumeArgs(nArgs);
    _runLuaClosure();

    while (_stack!.prev != null && _stack!.prev!.closure?.proto != null) {
      _unwindAndPropagate();
      _runLuaClosure();
    }

    _popBodyFrame();
  }

  @override
  Future<void> resumeAsync(int nArgs) async {
    if (_stack!.closure == null) {
      throw Exception('No closure to resume');
    }
    _insideResumeAsync = true;
    try {
      _placeResumeArgs(nArgs);
      await _runLuaClosureAsync();

      while (_stack!.prev != null && _stack!.prev!.closure?.proto != null) {
        _unwindAndPropagate();
        await _runLuaClosureAsync();
      }

      _popBodyFrame();
    } finally {
      _insideResumeAsync = false;
    }
  }

  @override
  int runningId() {
    return id;
  }

  @override
  int getCurrentNResults() {
    // Get the expected number of results from the calling context
    if (_stack!.prev != null && _stack!.prev!.closure != null) {
      return _stack!.prev!.closure!.nResults;
    }
    return 0;
  }

  @override
  void resetTopClosureNResults(int nResults) {
    if (_stack!.closure != null) {
      _stack!.closure!.nResults = nResults;
    }
  }

  @override
  String traceStack() {
    StringBuffer sb = StringBuffer();
    sb.writeln('Stack trace:');
    LuaStack? stack = _stack;
    int level = 0;
    while (stack != null) {
      if (stack.closure != null) {
        final rawSource = stack.closure!.proto?.source;
        // Apply luaO_chunkid-style truncation so frame labels don't embed
        // the entire script source (e.g. for chunks loaded via loadString).
        final funcName =
            rawSource == null ? '<dart function>' : LuaStack.chunkid(rawSource);
        int line = stack.pc > 0 && stack.closure!.proto != null
            ? (stack.closure!.proto!.lineInfo.isNotEmpty
                ? stack.closure!.proto!.lineInfo[stack.pc - 1]
                : 0)
            : 0;
        sb.writeln('  [$level] $funcName:$line');
      }
      stack = stack.prev;
      level++;
    }
    return sb.toString();
  }

  @override
  void popStackFrame() {
    // Pop the top stack frame (used after catching yield exception)
    if (_stack != null && _stack!.prev != null) {
      _popLuaStack();
    }
  }

//**************************************************
//****************** LuaDebug **********************
//**************************************************

  @override
  void setHook(HookContext context) {
    hookList.add(context);
  }

//**************************************************
//****************** GC Support ********************
//**************************************************

  /// Push an arbitrary object onto the stack (used by the GC to invoke
  /// __gc metamethods). Not part of the public API.
  void pushObjectRaw(Object? obj) {
    _stack!.push(obj);
  }

//**************************************************
//**************************************************
//**************************************************

//**************************************************
//****************** GCObject **********************
//**************************************************

  @override
  int get estimatedSize {
    // Base overhead for the thread object itself.
    // The call-stack chain is accounted for by the Closure and LuaTable
    // objects that live on each stack frame.
    return 96;
  }

  @override
  void traceReferences(void Function(GCObject obj) visit) {
    // Walk the entire call-stack chain of this thread.
    LuaStack? s = _stack;
    while (s != null) {
      if (s.closure != null) visit(s.closure!);

      // Stack slots — use gcTop when available (Lua closure frames) so
      // that the GC sees all compiler-allocated registers, even when the
      // push/pop calling convention has temporarily reduced _top below
      // maxStackSize.  For Dart closure and API frames gcTop is -1 and
      // we fall back to the operational top.
      final traceTop = s.gcTop >= 0 ? s.gcTop : s.top();
      for (int i = 0; i < traceTop; i++) {
        final v = s.slots[i];
        if (v is GCObject) visit(v);
      }

      // Varargs.
      if (s.varargs != null) {
        for (final v in s.varargs!) {
          if (v is GCObject) visit(v);
        }
      }

      // Open upvalues.
      if (s.openuvs != null) {
        for (final uv in s.openuvs!.values) {
          if (uv != null) {
            final v = uv.get();
            if (v is GCObject) visit(v);
          }
        }
      }

      s = s.prev;
    }
  }

  // ==============================================================
  // Event API implementation (LuaEventAPI)
  // ==============================================================

  @override
  int on(String event, EventCallback callback) {
    _ensureAlive();
    return _eventBus.addDartListener(event, callback, ownerId: id);
  }

  @override
  int onAsync(String event, EventCallbackAsync callback) {
    _ensureAlive();
    return _eventBus.addDartListenerAsync(event, callback, ownerId: id);
  }

  @override
  int once(String event, EventCallback callback) {
    _ensureAlive();
    return _eventBus.addDartListener(event, callback, ownerId: id, once: true);
  }

  @override
  void off(String event,
      {EventCallback? callback,
      EventCallbackAsync? asyncCallback,
      int? listenerId}) {
    if (listenerId != null) {
      offById(listenerId);
    } else if (callback != null) {
      _eventBus.removeDartListener(event, callback);
    } else if (asyncCallback != null) {
      _eventBus.removeDartListenerAsync(event, asyncCallback);
    }
  }

  @override
  void offById(int listenerId) {
    final entry = findEntryById(listenerId);
    if (entry != null) {
      _releaseEntry(entry);
    }
  }

  @override
  void emit(String event, [List<dynamic> args = const []]) {
    _ensureAlive();
    emitSyncInternal(event, args);
  }

  @override
  Future<void> emitAsync(String event, [List<dynamic> args = const []]) {
    _ensureAlive();
    return emitAsyncInternal(event, args);
  }

  @override
  void removeAllListeners([String? event]) {
    final removedRefs = _eventBus.removeAllListeners(event);
    for (final ref in removedRefs) {
      unRef(luaRegistryIndex, ref);
    }
    // Clean the fn-map so a later event.off(name, fn) won't find a
    // stale ref that has already been released (double-unref).
    _cleanFnMap(event);
  }

  /// Nil out the fn-map entry for [event], or the entire fn-map if [event] is null.
  void _cleanFnMap(String? event) {
    getField(luaRegistryIndex, EventLib.fnMapKey);
    if (isNil(-1)) {
      pop(1);
      return;
    }
    if (event != null) {
      pushString(event);
      pushNil();
      setTable(-3); // fnMap[event] = nil
    } else {
      pushNil();
      setField(luaRegistryIndex, EventLib.fnMapKey); // registry[fnMapKey] = nil
    }
    pop(1); // fnMap
  }

  // ------------------------------------------------------------------
  // Internal dispatch helpers (called from EventLib and from emit/emitAsync)
  // ------------------------------------------------------------------

  /// Synchronous event dispatch — fires all listeners for [event].
  void emitSyncInternal(String event, List<dynamic> args) {
    final listeners = _eventBus.getListeners(event);
    for (final entry in listeners) {
      var invoked = false;
      if (entry.isLua) {
        _fireLuaListenerSync(entry, args);
        invoked = true;
      } else if (entry.dartCallback != null) {
        try {
          entry.dartCallback!(args);
        } catch (e) {
          print('event error (Dart listener for "$event"): $e');
        }
        invoked = true;
      }
      // Async Dart listeners are skipped in sync emit.
      if (invoked && entry.once) {
        _releaseEntry(entry);
      }
    }
  }

  /// Asynchronous event dispatch — fires and awaits all listeners.
  Future<void> emitAsyncInternal(String event, List<dynamic> args) async {
    final listeners = _eventBus.getListeners(event);
    for (final entry in listeners) {
      var invoked = false;
      if (entry.isLua) {
        await _fireLuaListenerAsync(entry, args);
        invoked = true;
      } else if (entry.dartCallbackAsync != null) {
        try {
          await entry.dartCallbackAsync!(args);
        } catch (e) {
          print('event error (async Dart listener for "$event"): $e');
        }
        invoked = true;
      } else if (entry.dartCallback != null) {
        try {
          entry.dartCallback!(args);
        } catch (e) {
          print('event error (Dart listener for "$event"): $e');
        }
        invoked = true;
      }
      if (invoked && entry.once) {
        _releaseEntry(entry);
      }
    }
  }

  /// Fire a single Lua listener synchronously via pCall.
  void _fireLuaListenerSync(ListenerEntry entry, List<dynamic> args) {
    rawGetI(luaRegistryIndex, entry.luaRef!);
    for (final arg in args) {
      _pushDartValue(arg);
    }
    final status = pCall(args.length, 0, 0);
    if (status != ThreadStatus.luaOk) {
      // Error message is on the stack; pop it.
      final errMsg = type(-1) == LuaType.luaString ? toStr(-1) : '?';
      pop(1);
      print('event error (Lua listener): $errMsg');
    }
  }

  /// Fire a single Lua listener asynchronously via pCallAsync.
  Future<void> _fireLuaListenerAsync(
      ListenerEntry entry, List<dynamic> args) async {
    rawGetI(luaRegistryIndex, entry.luaRef!);
    for (final arg in args) {
      _pushDartValue(arg);
    }
    final status = await pCallAsync(args.length, 0, 0);
    if (status != ThreadStatus.luaOk) {
      final errMsg = type(-1) == LuaType.luaString ? toStr(-1) : '?';
      pop(1);
      print('event error (Lua listener): $errMsg');
    }
  }

  /// Remove a listener entry from the bus and release its Lua ref/fn-map
  /// mapping if applicable.
  ///
  /// Returns `true` when the entry was still in the bus (i.e. this call
  /// actually removed it), `false` when the entry had already been removed
  /// by an earlier `off`, `offById`, or `removeAllListeners`.  The `false`
  /// case skips `unRef` and fn-map cleanup, preventing double-release of
  /// the registry ref.
  bool _releaseEntry(ListenerEntry entry) {
    final removed = _eventBus.removeById(entry.id);
    if (removed && entry.isLua && entry.luaRef != null) {
      unRef(luaRegistryIndex, entry.luaRef!);
      EventLib.removeFnMapEntryByRef(this, entry.event, entry.luaRef!);
    }
    return removed;
  }

  /// Find an entry by id across all events.
  ListenerEntry? findEntryById(int id) {
    // Iterate through all events to find the entry.
    // This is O(n) but only used by offById which is infrequent.
    for (final event in _eventBus.eventNames) {
      for (final entry in _eventBus.getListeners(event)) {
        if (entry.id == id) return entry;
      }
    }
    return null;
  }

  /// Push a Dart value onto the Lua stack.
  void _pushDartValue(Object? val) {
    if (val == null) {
      pushNil();
    } else if (val is bool) {
      pushBoolean(val);
    } else if (val is int) {
      pushInteger(val);
    } else if (val is double) {
      pushNumber(val);
    } else if (val is String) {
      pushString(val);
    } else {
      pushString(val.toString());
    }
  }

//**************************************************
//**************************************************
//**************************************************
}
