import 'ir_function.dart';

/// A pass over an [IrFunction]. Passes run after HIR construction and
/// before LIR lowering; they may mutate the IR in place.
abstract class IrPass {
  String get name;
  void run(IrFunction fn);
}

class PassManager {
  final List<IrPass> passes;
  PassManager(this.passes);

  void runAll(IrFunction fn) {
    for (final p in passes) {
      p.run(fn);
    }
  }
}
