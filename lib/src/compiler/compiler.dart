import '../binchunk/binary_chunk.dart';
import 'ast/block.dart';
import 'backend/lua53_backend.dart';
import 'builder/hir_builder.dart';
import 'ir/ir_function.dart';
import 'lir/lir_builder.dart';
import 'parser/parser.dart';

class Compiler {
  static Prototype compile(String chunk, String chunkName) {
    Block ast = Parser.parse(chunk, chunkName);
    IrFunction hir = HirBuilder.build(ast);
    LirFunction lir = LirBuilder.lower(hir);
    Prototype proto = Lua53Backend().emitModule(lir);
    _setSource(proto, chunkName);
    return proto;
  }

  static void _setSource(Prototype proto, String? chunkName) {
    proto.source = chunkName;
    for (Prototype? subProto in proto.protos) {
      _setSource(subProto!, chunkName);
    }
  }
}
