import 'package:luax/src/compiler/builder/hir_builder.dart';
import 'package:luax/src/compiler/ir/ir_function.dart';
import 'package:luax/src/compiler/ir/ir_inst.dart';
import 'package:luax/src/compiler/ir/ir_operand.dart';
import 'package:luax/src/compiler/lir/lir_builder.dart';
import 'package:luax/src/compiler/opt/hir_passes/const_propagation_pass.dart';
import 'package:luax/src/compiler/opt/hir_passes/move_coalescing_pass.dart';
import 'package:luax/src/compiler/opt/ir_verifier.dart';
import 'package:luax/src/compiler/opt/lir_passes/load_nil_folding_pass.dart';
import 'package:luax/src/compiler/parser/parser.dart';
import 'package:test/test.dart';

ConstRef intern(IrFunction fn, Object? value) {
  return ConstRef(fn.internConst(value), value);
}

void main() {
  group('ConstPropagationPass', () {
    test('replaces tracked operands and folds arithmetic', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(LoadConst(0, Temp(0), intern(fn, 1)));
      block.add(LoadConst(0, Temp(1), intern(fn, 2)));
      block.add(BinOp(0, Temp(2), BinOpKind.add, Temp(0), Temp(1)));

      const ConstPropagationPass().run(fn);

      final last = block.insts.last;
      expect(last, isA<LoadConst>());
      expect((last as LoadConst).ref.value, 3);
      expect(IrVerifier.verify(fn), isEmpty);
    });

    test('a redefinition kills the tracked fact', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(LoadConst(0, Temp(0), intern(fn, 1)));
      block.add(LoadConst(0, Temp(1), intern(fn, 2)));
      block.add(Move(0, Temp(0), Temp(1)));
      block.add(
          BinOp(0, Temp(2), BinOpKind.add, Temp(0), Const(intern(fn, 10))));

      const ConstPropagationPass().run(fn);

      final last = block.insts.last as BinOp;
      expect(last.left, isA<Temp>());
      expect(last.right, isA<Const>());
    });

    test('removes a branch whose tracked condition is true', () {
      final fn = IrFunction(name: 'fixture');
      final block0 = fn.newBlock();
      final block1 = fn.newBlock();
      block0.add(LoadBool(0, Temp(0), true));
      block0.add(Branch(0, Temp(0), block1.id, block1.id, null));

      const ConstPropagationPass().run(fn);

      expect(block0.insts.whereType<Branch>(), isEmpty);
      expect(block0.insts, hasLength(1));
      expect(IrVerifier.verify(fn), isEmpty);
    });

    test('a false tracked condition keeps closeFromSlot on the jump', () {
      final fn = IrFunction(name: 'fixture');
      final block0 = fn.newBlock();
      final block1 = fn.newBlock();
      block0.add(LoadBool(0, Temp(0), false));
      block0.add(Branch(0, Temp(0), -1, block1.id, 3));

      const ConstPropagationPass().run(fn);

      final jump = block0.insts.last as Jump;
      expect(jump.targetBlockId, block1.id);
      expect(jump.closeFromSlot, 3);
    });

    test('removes a branch on a literal true const with fall-through', () {
      final fn = IrFunction(name: 'fixture');
      final block0 = fn.newBlock();
      final block1 = fn.newBlock();
      block0
          .add(Branch(0, Const(intern(fn, true)), block1.id, block1.id, null));

      const ConstPropagationPass().run(fn);

      expect(block0.insts, isEmpty);
    });

    test('rewrites a literal false const condition into a jump', () {
      final fn = IrFunction(name: 'fixture');
      final block0 = fn.newBlock();
      final block1 = fn.newBlock();
      block0.add(Branch(0, Const(intern(fn, false)), -1, block1.id, 9));

      const ConstPropagationPass().run(fn);

      final jump = block0.insts.single as Jump;
      expect(jump.targetBlockId, block1.id);
      expect(jump.closeFromSlot, 9);
    });

    test('calls invalidate tracked local facts but keep temp facts', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(LoadConst(0, Local('x', 0), intern(fn, 1)));
      block.add(LoadConst(0, Temp(0), intern(fn, 2)));
      block.add(Call(0, Temp(1), 0, 0, CallKind.sync));
      block.add(BinOp(0, Temp(2), BinOpKind.add, Local('x', 0), Temp(0)));

      const ConstPropagationPass().run(fn);

      final folded = block.insts.last as BinOp;
      expect(folded.left, isA<Local>());
      expect(folded.right, isA<Const>());
    });
  });

  group('MoveCoalescingPass', () {
    test('coalesces an adjacent LoadConst + Move with a reserved dst', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(Reserve(0, Temp(1)));
      block.add(LoadConst(0, Temp(0), intern(fn, 7)));
      block.add(Move(0, Temp(1), Temp(0)));

      const MoveCoalescingPass().run(fn);

      expect(block.insts, hasLength(2));
      final load = block.insts[1] as LoadConst;
      expect((load.dst as Temp).id, 1);
      expect(load.ref.value, 7);
    });

    test('removes self moves', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(Move(0, Temp(0), Temp(0)));
      block.add(LoadConst(0, Temp(0), intern(fn, 1)));

      const MoveCoalescingPass().run(fn);

      expect(block.insts, hasLength(1));
      expect(block.insts.single, isA<LoadConst>());
    });

    test('leaves a non-reserved dst alone', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(LoadConst(0, Temp(0), intern(fn, 7)));
      block.add(Move(0, Temp(1), Temp(0)));

      const MoveCoalescingPass().run(fn);

      expect(block.insts, hasLength(2));
      expect(block.insts.last, isA<Move>());
    });

    test('leaves the load when the source is used again later', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(Reserve(0, Temp(1)));
      block.add(LoadConst(0, Temp(0), intern(fn, 7)));
      block.add(Move(0, Temp(1), Temp(0)));
      block
          .add(BinOp(0, Temp(2), BinOpKind.add, Temp(0), Const(intern(fn, 1))));

      const MoveCoalescingPass().run(fn);

      expect(block.insts, hasLength(4));
      expect(block.insts[1], isA<LoadConst>());
      expect(block.insts[2], isA<Move>());
    });
  });

  group('LoadNilFoldingPass', () {
    test('folds consecutive single-register LOADNILs', () {
      final hir = HirBuilder.build(Parser.parse('local a, b, c', '=fixture'));
      final lir = LirBuilder.lower(hir);

      const LoadNilFoldingPass().run(lir);

      final nils = <LirLoadNil>[
        for (final block in lir.blocks) ...block.insts.whereType<LirLoadNil>(),
      ];
      expect(nils, hasLength(1));
      expect(nils.single.b, 2);
    });

    test('does not fold across an intervening instruction', () {
      final fn = IrFunction(name: 'fixture');
      final block = fn.newBlock();
      block.add(LoadNil(0, Local('a', 0)));
      block.add(LoadNil(0, Local('b', 1)));
      block.add(LoadNil(0, Local('c', 2)));
      fn.locals.add(LocalSlot('a', 0, 0));
      fn.locals.add(LocalSlot('b', 1, 0));
      fn.locals.add(LocalSlot('c', 2, 0));
      final lir = LirBuilder.lower(fn);
      // Inject a marker between the first two LIR nils.
      final targetBlock = lir.blocks.first;
      targetBlock.insts.insert(1, LirMove(0, 9, 9));

      const LoadNilFoldingPass().run(lir);

      final nils = <LirLoadNil>[
        for (final block in lir.blocks) ...block.insts.whereType<LirLoadNil>(),
      ];
      // The last two merge; the first one stays separate.
      expect(nils, hasLength(2));
      expect(nils.last.b, 1);
    });
  });

  group('IrVerifier', () {
    test('optimized passes keep compiled snippets valid', () {
      const passes = [
        ConstPropagationPass(),
        MoveCoalescingPass(),
      ];
      const snippets = [
        'return 1 + 2',
        'local x = 2 return x * 3 + 1',
        'local a, b, c = 1, 2, 3 return a + b + c',
        'while true do break end',
        'local r = "" for i = 1, 3 do if i == 2 then goto done end r = r .. i end ::done:: return r',
      ];
      for (final code in snippets) {
        final fn = HirBuilder.build(Parser.parse(code, '=verify'));
        for (final pass in passes) {
          pass.run(fn);
        }
        expect(IrVerifier.verify(fn), isEmpty, reason: code);
      }
    });
  });
}
