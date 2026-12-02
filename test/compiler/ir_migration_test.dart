import 'package:luax/lua.dart';
import 'package:luax/src/compiler/ast/exp.dart';
import 'package:luax/src/compiler/builder/hir_builder.dart';
import 'package:luax/src/compiler/ir/ir_inst.dart';
import 'package:luax/src/compiler/ir/ir_operand.dart';
import 'package:luax/src/compiler/parser/parser.dart';
import 'package:test/test.dart';

String luaEval(String code) {
  final ls = LuaState.newState();
  ls.openLibs();
  ls.loadString(code);
  ls.call(0, 1);
  return ls.toStr(-1) ?? ls.toNumber(-1).toString();
}

void main() {
  group('IR migration regressions', () {
    test('nested numeric for loops keep their own index slots', () {
      expect(
        luaEval(r'''
          local r = ""
          for i = 1, 3 do
            for j = 1, 3 do
              r = r .. i .. "," .. j .. " "
            end
          end
          return r
        '''),
        '1,1 1,2 1,3 2,1 2,2 2,3 3,1 3,2 3,3 ',
      );
    });

    test('goto out of nested numeric for loops', () {
      expect(
        luaEval(r'''
          local result = ""
          for i = 1, 10 do
            for j = 1, 10 do
              if i == 2 and j == 3 then goto done end
              result = result .. i .. "," .. j .. " "
            end
          end
          ::done::
          return result
        '''),
        '1,1 1,2 1,3 1,4 1,5 1,6 1,7 1,8 1,9 1,10 2,1 2,2 ',
      );
    });

    test('for-in with a single-result iterator has no phantom nil body run',
        () {
      expect(
        luaEval(r'''
          local r = {}
          for a, b in string.gmatch("a,b", "(.)(.)") do
            r[#r + 1] = a
            r[#r + 1] = b
          end
          return table.concat(r, "|")
        '''),
        'a|,',
      );
    });

    test('for-in initializer fills exactly three iterator slots', () {
      expect(
        luaEval(r'''
          local t = {3, 1, 4}
          local r = ""
          for _, v in ipairs(t) do r = r .. v end
          return r
        '''),
        '314',
      );
    });

    test('method calls keep the receiver slot and align explicit args', () {
      expect(luaEval(r'return ("abc"):rep(2)'), 'abcabc');
      expect(luaEval(r'local s = "abc" return s:sub(2, 2)'), 'b');
    });

    test('method tail call inside a gsub replacement closure', () {
      expect(
        luaEval(r'''
          return string.gsub("abc", "%w", function(w)
            return w:upper()
          end)
        '''),
        'ABC',
      );
    });

    test('table constructor with multi-value tail keeps preceding fields', () {
      expect(
        luaEval(r'''
          local function f() return 7, 8 end
          local t = {1, 2, f()}
          return t[1] .. t[2] .. t[3] .. t[4]
        '''),
        '1278',
      );
    });

    test('table constructor from varargs', () {
      expect(
        luaEval(r'''
          local function pack(...)
            local t = {...}
            local r = ""
            for i = 1, #t do r = r .. t[i] end
            return r
          end
          return pack("a", "b", "c")
        '''),
        'abc',
      );
    });

    test('inline comparator closure passed to table.sort', () {
      expect(
        luaEval(r'''
          local t = {3, 1, 4, 1, 5, 9}
          table.sort(t, function(a, b)
            if a == b then goto equal end
            do return a < b end
            ::equal::
            return false
          end)
          local r = ""
          for _, v in ipairs(t) do r = r .. tostring(v) .. "," end
          return r
        '''),
        '1,1,3,4,5,9,',
      );
    });

    test('local declaration does not leak into its own initializer', () {
      expect(
        luaEval(r'''
          local x = 5
          do
            local x = x
            return x
          end
        '''),
        '5',
      );
    });

    test('captured local resolves to the shadow visible at closure creation',
        () {
      expect(
        luaEval(r'''
          local x = 1
          do
            local x = 2
            local f = function() return x end
            return f()
          end
        '''),
        '2',
      );
    });

    test('sibling closures capture different shadowed locals', () {
      expect(
        luaEval(r'''
          local x = 1
          local outer = function() return x end
          do
            local x = 2
            local inner = function() return x end
            return outer() .. "," .. inner()
          end
        '''),
        '1,2',
      );
    });

    test('integer and float constants keep distinct pool entries', () {
      expect(
        luaEval(r'''
          local a, b = 1, 1.0
          return math.type(a) .. "," .. math.type(b)
        '''),
        'integer,float',
      );
    });
  });

  group('parser folding', () {
    test('logical folding leaves a multi-value await intact', () {
      final block = Parser.parse('return false or await f()', '=await');
      expect(block.retExps!.single, isA<BinopExp>(),
          reason: 'folding to AwaitExp would turn one value into many');
    });
  });

  group('HIR structural invariants', () {
    test('same-named locals in nested scopes carry distinct slots', () {
      final hir = HirBuilder.build(
          Parser.parse('for i = 1, 2 do for i = 1, 2 do end end', 'hir'));
      final indexSlots = <int>{};
      for (final block in hir.blocks) {
        for (final inst in block.insts) {
          final base = switch (inst) {
            NumericFor() => inst.base,
            LoopBack() => inst.base,
            _ => null,
          };
          if (base is Local && base.name == '(for index)') {
            indexSlots.add(base.slot);
          }
        }
      }
      expect(indexSlots, hasLength(2));
    });

    test('local lifetimes are ordered and bounded', () {
      final hir = HirBuilder.build(Parser.parse(r'''
            local a = 1
            do
              local b = 2
              b = b + 1
            end
            a = a + 1
          ''', 'lifetimes'));
      expect(hir.locals, isNotEmpty);
      for (final local in hir.locals) {
        expect(local.startEmit, greaterThanOrEqualTo(0));
        expect(local.endEmit, greaterThan(local.startEmit));
      }
    });
  });
}
