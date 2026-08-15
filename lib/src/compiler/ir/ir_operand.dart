/// Sealed family of HIR/LIR operands.
///
/// Operands are *symbolic* — concrete register/upvalue/const-pool indices
/// are not assigned until the LIR register-allocation pass runs.
sealed class IrOperand {}

/// A local variable in the current function.
///
/// Carries the concrete slot assigned at HIR-build time. Names alone are
/// ambiguous (nested scopes reuse `(for index)` and shadow user names), so
/// LIR never re-resolves a local by name.
class Local extends IrOperand {
  final String name;
  final int slot;
  Local(this.name, this.slot);
  @override
  String toString() => 'Local($name@$slot)';
}

/// An upvalue (closure-captured variable, by source name).
class Upval extends IrOperand {
  final String name;
  Upval(this.name);
  @override
  String toString() => 'Upval($name)';
}

/// Reference to a constant in the function's constant pool.
///
/// At HIR level, `Const(ConstRef(value))` is symbolic. The pool index is
/// resolved at LIR lowering time, sharing the same dedup-by-equality
/// semantics as the legacy compiler constant pool.
class Const extends IrOperand {
  final ConstRef ref;
  Const(this.ref);
  @override
  String toString() => 'Const(${ref.value})';
}

/// A short-lived temporary slot. Used internally during lowering to model
/// subexpressions that don't have a local-variable home.
class Temp extends IrOperand {
  final int id;
  Temp(this.id);
  @override
  String toString() => 'Temp($id)';
}

/// A reference to another basic block in this function.
class BlockRef extends IrOperand {
  final int id;
  BlockRef(this.id);
  @override
  String toString() => 'BlockRef($id)';
}

/// A reference to a named label (used by Goto before resolution).
class LabelRef extends IrOperand {
  final String name;
  LabelRef(this.name);
  @override
  String toString() => 'LabelRef($name)';
}

class ConstRef {
  /// Pool index once interned; null before lowering.
  final int? poolIdx;
  final Object? value;
  ConstRef(this.poolIdx, this.value);
}
