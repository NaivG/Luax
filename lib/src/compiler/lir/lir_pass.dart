import 'lir_builder.dart';

/// A pass over a [LirFunction] after HIR lowering.
abstract class LirPass {
  String get name;

  void run(LirFunction fn);
}
