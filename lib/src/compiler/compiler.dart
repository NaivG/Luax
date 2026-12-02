import '../binchunk/binary_chunk.dart';
import 'ast/block.dart';
import 'backend/lua53_backend.dart';
import 'builder/hir_builder.dart';
import 'ir/ir_function.dart';
import 'lir/lir_builder.dart';
import 'opt/compile_options.dart';
import 'opt/pass_pipeline.dart';
import 'parser/parser.dart';

class Compiler {
  static Prototype compile(String chunk, String chunkName,
      {CompileOptions options = CompileOptions.baseline}) {
    Block ast = Parser.parse(chunk, chunkName);
    IrFunction hir = HirBuilder.build(ast);
    // `none`/`baseline` under the fixed policy have no passes at all; skip
    // building and walking the pipeline for the default compile path.
    final needsPipeline =
        options.policy == OptPolicy.auto || options.level == OptLevel.optimized;
    final pipeline = needsPipeline ? PassPipeline(options) : null;
    pipeline?.runHir(hir);
    LirFunction lir = LirBuilder.lower(hir);
    pipeline?.runLir(lir);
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
