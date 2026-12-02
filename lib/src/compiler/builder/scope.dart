import '../ir/ir_function.dart';

/// Lexical-scope tracker for the HIR builder.
///
/// Holds:
/// - locals: name → slot mapping for the current scope (and outer scopes,
///   via the [parent] chain)
/// - capturedNames: union of every name captured as an upvalue by nested
///   functions declared in this scope or its descendants. Filled bottom-up
///   by the builder and read by `UpvalueResolver` at LIR time.
class Scope {
  final Scope? parent;
  final int scopeLv;
  final bool breakable;

  /// True for the root scope of a function: name lookup stops here and
  /// never crosses the function boundary.
  final bool isFunctionRoot;
  final Map<String, LocalSlot> locals = <String, LocalSlot>{};
  final Set<String> capturedNames = <String>{};

  /// Defining slot for every name in [capturedNames]. The capture site knows
  /// which shadowed local is visible; later resolution by name alone cannot.
  final Map<String, LocalSlot> capturedLocals = <String, LocalSlot>{};

  Scope(this.parent, this.scopeLv, this.breakable,
      {this.isFunctionRoot = false});

  Scope enter({required bool breakable}) {
    return Scope(this, scopeLv + 1, breakable);
  }

  /// Look up a local in this scope or any ancestor scope *within the same
  /// function*. Returns the slot or -1 if not found.
  int slotOf(String name) {
    final here = locals[name];
    if (here != null) return here.slot;
    if (parent != null && !isFunctionRoot) return parent!.slotOf(name);
    return -1;
  }

  /// Mark a name as captured by a descendant. Records the name in the
  /// scope where it is defined (so closeOpenUpvals can find it) and
  /// bubbles the marker up to the function root. The bubble crosses
  /// function boundaries: a name referenced from a sub-function is an
  /// upvalue of the sub-function but a plain captured local of the scope
  /// where it is defined in the enclosing function.
  LocalSlot? markCaptured(String name) {
    final here = locals[name];
    if (here != null) {
      capturedNames.add(name);
      capturedLocals[name] = here;
      return here;
    }
    final found = parent?.markCaptured(name);
    if (found != null) {
      capturedNames.add(name);
      capturedLocals[name] = found;
    }
    return found;
  }
}

/// A pending forward goto waiting for its label to be defined.
/// Resolution happens in [HirBuilder._processLabelStat].
class PendingGoto {
  final String labelName;
  final Scope scope;
  final int nActVar;
  final int line;
  final IrBlock block; // block containing the Goto instruction
  final int instIdx; // index of the Goto instruction within [block]
  PendingGoto(this.labelName, this.scope, this.nActVar, this.line, this.block,
      this.instIdx);
}

/// A defined label. [prev] chains to a shadowed label of the same name in
/// an outer scope (restored when this scope exits).
class LabelInfo {
  final Scope scope;
  final int blockId;
  final int nActVar;
  final LabelInfo? prev;
  LabelInfo(this.scope, this.blockId, this.nActVar, [this.prev]);
}
