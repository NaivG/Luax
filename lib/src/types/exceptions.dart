/// Exception thrown when a coroutine yields.
/// This is used internally to implement coroutine.yield().
class LuaYieldException implements Exception {
  /// The number of values being yielded
  final int nResults;

  LuaYieldException(this.nResults);

  @override
  String toString() => 'LuaYieldException(nResults: $nResults)';
}

/// Exception thrown out of the VM when a script is stopped by
/// `LuaState.interrupt`.
///
/// Interrupts are unconditional: unlike a regular Lua error they cannot be
/// caught by `pcall`, `xpcall` or `coroutine.resume`; the exception always
/// propagates to the Dart caller that started the execution.
class LuaInterruptException implements Exception {
  /// The value passed to `LuaState.interrupt`, if any.
  ///
  /// Use this to carry a cancellation token or a human-readable reason.
  final Object? reason;

  LuaInterruptException([this.reason]);

  @override
  String toString() => reason == null
      ? 'LuaInterruptException'
      : 'LuaInterruptException: $reason';
}
