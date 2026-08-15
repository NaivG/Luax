import 'ir_inst.dart';

/// Metadata about a local variable's lexical scope, used for:
/// - register allocation (which slot, lifetime)
/// - upvalue capture tracking (via [IrFunction.capturedNames])
/// - debug info (startPC/endPC via [OpenLocal]/[CloseLocal] markers)
class LocalSlot {
  final String name;
  final int slot;

  /// Global HIR-instruction ordinal at which this slot becomes live for
  /// register-allocation purposes (inclusive).
  final int startEmit;

  /// Global HIR-instruction ordinal after which the slot is no longer live
  /// (exclusive). Set by the builder when the declaring scope exits.
  int endEmit;
  LocalSlot(this.name, this.slot, this.startEmit, {this.endEmit = 1 << 30});
}

class IrBlock {
  /// Monotonically increasing id within the parent [IrFunction].
  final int id;
  final List<IrInst> insts;
  IrBlock(this.id, [List<IrInst>? insts]) : insts = insts ?? <IrInst>[];

  void add(IrInst inst) => insts.add(inst);
}

/// A single Lua function in HIR form.
///
/// [capturedNames] is the set of source names from *outer* functions that
/// this function references as upvalues. It's filled by the builder and
/// consumed by `UpvalueResolver` at LIR lowering time.
class IrFunction {
  final String name;
  final int line;
  final int lastLine;
  final int numParams;
  final bool isVararg;
  final List<String> parList;

  /// Top-level blocks in textual order. Block 0 is the entry block.
  final List<IrBlock> blocks = <IrBlock>[];
  int _nextBlockId = 0;

  /// Sub-functions declared inside this one.
  final List<IrFunction> subFuncs = <IrFunction>[];

  /// Names from enclosing functions that this function captures.
  final Set<String> capturedNames = <String>{};

  /// All local-variable slots in declaration order. Each local also carries
  /// its lexical-scope metadata.
  final List<LocalSlot> locals = <LocalSlot>[];

  /// Constants referenced by this function's [LoadConst] / [BinOp] / etc.
  /// Stored as a list of values; order = insertion order.
  final List<Object?> consts = <Object?>[];
  final Map<Object?, int> _constIndex = <Object?, int>{};

  IrFunction({
    this.name = '',
    this.line = 0,
    this.lastLine = 0,
    this.numParams = 0,
    this.isVararg = false,
    this.parList = const <String>[],
  });

  IrBlock newBlock() {
    final b = IrBlock(_nextBlockId++);
    blocks.add(b);
    return b;
  }

  int internConst(Object? value) {
    final idx = _constIndex[value];
    if (idx != null) return idx;
    final newIdx = consts.length;
    consts.add(value);
    _constIndex[value] = newIdx;
    return newIdx;
  }

  /// Resolves a symbolic local name to its slot. Returns -1 if not found.
  int slotOf(String name) {
    for (int i = locals.length - 1; i >= 0; i--) {
      if (locals[i].name == name) return locals[i].slot;
    }
    return -1;
  }
}
