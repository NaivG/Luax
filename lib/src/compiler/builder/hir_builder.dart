import '../ast/block.dart';
import '../ast/exp.dart';
import '../ast/stat.dart';
import '../ir/ir_function.dart';
import '../ir/ir_inst.dart';
import '../ir/ir_operand.dart';
import '../lexer/token.dart';
import 'exp_helper.dart';
import 'scope.dart';

/// AST �?HIR builder.
///
/// Walks the AST depth-first (matching the byte-order semantics of the
/// original `processExp` walk) and emits HIR insts into the current
/// [IrBlock]. Sub-function declarations produce new [IrFunction] nodes
/// that are stored in [IrFunction.subFuncs].
class HirBuilder {
  static IrFunction build(Block chunk) {
    final b = HirBuilder._();
    return b._buildRoot(chunk);
  }

  HirBuilder._();

  final List<_FnState> _fns = <_FnState>[];
  _FnState get _cur => _fns.last;

  /// Build the HIR for a top-level chunk.
  ///
  /// Mirrors the legacy `CodeGen.genProto` wrapper structure: the chunk is
  /// compiled once as a vararg function whose enclosing synthetic scope
  /// provides `_ENV` as slot 0. The first global access then resolves
  /// `_ENV` as upvalue 0 (instack=1, idx=0).
  IrFunction _buildRoot(Block chunk) {
    // Synthetic parent scope: supplies `_ENV` for upvalue resolution but is
    // never itself compiled.
    final envScope = Scope(null, 0, false, isFunctionRoot: true);
    envScope.locals['_ENV'] = LocalSlot('_ENV', 0, 0);

    final fn = IrFunction(
      name: '',
      line: 0,
      lastLine: chunk.lastLine,
      numParams: 0,
      isVararg: true,
    );
    _fns.add(_FnState(
        fn, fn.newBlock(), Scope(envScope, 0, false, isFunctionRoot: true)));
    // _ENV is resolved lazily: the first global access marks it captured.
    _processBlock(chunk);
    _emit(Return(chunk.lastLine, Const(ConstRef(null, null)), 0));
    _recordCapturedThrough(fn);
    _checkUnresolvedGotos();
    _endScopeLocals(_cur.scope);
    _fns.removeLast();
    return fn;
  }

  IrFunction _buildSubFunction(String name, FuncDefExp fd) {
    final fn = IrFunction(
      name: name,
      line: fd.line,
      lastLine: fd.lastLine,
      numParams: fd.parList.length,
      isVararg: fd.isVararg,
    );
    _fns.add(_FnState(
        fn, fn.newBlock(), Scope(_cur.scope, 0, false, isFunctionRoot: true)));
    int slot = 0;
    for (final p in fd.parList) {
      _addLocal(p, slot++);
      _emit(OpenLocal(fd.line, p, slot - 1));
    }
    // Sub-functions inherit _ENV from their parent, but the upvalue entry is
    // created lazily by [_envOperand] on the first global access — mirroring
    // the legacy `indexOfUpval` behavior. Nothing to pre-mark here.
    _processBlock(fd.block);
    // Legacy processFuncDefExp always appends a terminal RETURN, even after
    // an explicit return statement.
    _emit(Return(fd.lastLine, Const(ConstRef(null, null)), 0));
    // Record the upvalues of this function: names captured by nested
    // closures that are NOT locals of this function (they belong to an
    // enclosing function). The LIR builder resolves these into prototype
    // upvalue entries even when this function's own body never references
    // them directly (the reference lives deeper, in a nested closure).
    _recordCapturedThrough(fn);
    _checkUnresolvedGotos();
    _endScopeLocals(_cur.scope);
    _fns.removeLast();
    return fn;
  }

  /// Populates [fn].capturedNames with the names captured by descendant
  /// closures that resolve to an outer function (this function's upvalues).
  ///
  /// The defining [LocalSlot] travels with each name so shadowed locals keep
  /// their identity until LIR upvalue resolution.
  void _recordCapturedThrough(IrFunction fn) {
    for (final entry in _cur.scope.capturedLocals.entries) {
      final name = entry.key;
      if (_cur.scope.slotOf(name) < 0) {
        fn.capturedNames.add(name);
        fn.capturedLocals[name] = entry.value;
      }
    }
  }

  /* ====== Statements ====== */

  void _processBlock(Block block) {
    for (final stat in block.stats) {
      _processStat(stat);
    }
    if (block.retExps != null) {
      _processRetStat(block.retExps!, block.lastLine);
    }
  }

  void _processStat(Stat node) {
    if (node is EmptyStat) {
      return;
    } else if (node is FuncCallStat) {
      _processFuncCallStat(node);
    } else if (node is BreakStat) {
      _processBreakStat(node);
    } else if (node is DoStat) {
      _processDoStat(node);
    } else if (node is WhileStat) {
      _processWhileStat(node);
    } else if (node is RepeatStat) {
      _processRepeatStat(node);
    } else if (node is IfStat) {
      _processIfStat(node);
    } else if (node is ForNumStat) {
      _processForNumStat(node);
    } else if (node is ForInStat) {
      _processForInStat(node);
    } else if (node is AssignStat) {
      _processAssignStat(node);
    } else if (node is LocalVarDeclStat) {
      _processLocalVarDeclStat(node);
    } else if (node is LocalFuncDefStat) {
      _processLocalFuncDefStat(node);
    } else if (node is LabelStat) {
      _processLabelStat(node);
    } else if (node is GotoStat) {
      _processGotoStat(node);
    }
  }

  void _processFuncCallStat(FuncCallStat node) {
    final t = Temp(_cur.nextTempId++);
    if (node.exp is AwaitExp) {
      _processAwaitExp(node.exp as AwaitExp, t, 0);
    } else {
      _processFuncCallExp(node.exp as FuncCallExp, t, 0);
    }
  }

  void _processBreakStat(BreakStat node) {
    // Find the innermost breakable scope and queue a Jump to its exit
    // block. The exit id is patched in by _exitScope when the scope
    // closes. The block is recorded too: the break may live in a nested
    // block (inside an if/do), not in the scope's current block.
    for (int i = _cur.breaks.length - 1; i >= 0; i--) {
      if (_cur.breaks[i] != null) {
        final block = _cur.currentBlock;
        final pcInBlock = block.insts.length;
        _emit(Break(node.line, pcInBlock, i));
        _cur.breaks[i]!.add(_BreakRecord(block, pcInBlock));
        return;
      }
    }
    throw Exception('<break> at line ${node.line} not inside a loop!');
  }

  void _processDoStat(DoStat node) {
    _enterScope(breakable: false);
    _processBlock(node.block);
    _closeUpvalsAtEnd(node.block.lastLine);
    _exitScope();
  }

  void _processWhileStat(WhileStat node) {
    // The condition must live in a fresh block: the loop back-edge jumps
    // to the start of this block, so it must not contain statements from
    // before the loop (otherwise they would re-execute every iteration).
    final condBlock = _newBlock();
    _cur.currentBlock = condBlock;
    final t = Temp(_cur.nextTempId++);
    _processExp(node.exp, t, 1);
    // JMP -> exit when false.
    // The false target is patched after the body scope exits. The condition
    // may span several blocks (logical expressions create their own
    // continuation blocks), so emit into the block it falls through to and
    // keep a reference to the branch.
    final branch = Branch(ExpHelper.lastLineOf(node.exp), t, -1, -1, null);
    _emit(branch);
    final bodyBlock = _newBlock();
    _cur.currentBlock = bodyBlock;
    _enterScope(breakable: true);
    _processBlock(node.block);
    _closeUpvalsAtEnd(node.block.lastLine);
    _emit(Jump(node.block.lastLine, condBlock.id, null));
    _exitScope();
    branch.falseBlockId = _cur.currentBlock.id;
  }

  void _processRepeatStat(RepeatStat node) {
    _enterScope(breakable: true);
    final bodyBlock = _newBlock();
    _cur.currentBlock = bodyBlock;
    _processBlock(node.block);
    // Close upvalues before the condition so captured locals from each
    // iteration are closed on both the re-iterate and the exit paths.
    _closeUpvalsAtEnd(ExpHelper.lastLineOf(node.exp));
    final t = Temp(_cur.nextTempId++);
    _processExp(node.exp, t, 1);
    // TEST (truthy -> fall through to exit); falsy -> jump back to body.
    _emit(Branch(ExpHelper.lastLineOf(node.exp), t, -1, bodyBlock.id, null));
    _exitScope();
  }

  void _processIfStat(IfStat node) {
    final endJumps = <_PendingEndJump>[];
    for (int i = 0; i < node.exps.length; i++) {
      final exp = node.exps[i];
      final t = Temp(_cur.nextTempId++);
      _processExp(exp, t, 1);
      final thenBlock = _newBlock();
      final branchBlock = _cur.currentBlock;
      // The true path falls through into the then block; the JMP (taken on
      // the false path) targets the block where the next condition or the
      // exit begins. That target is patched after the then scope exits.
      _emit(Branch(ExpHelper.lastLineOf(exp), t, thenBlock.id, -1, null));
      final branchIdx = branchBlock.insts.length - 1;
      _cur.currentBlock = thenBlock;
      _enterScope(breakable: false);
      _processBlock(node.blocks[i]);
      _closeUpvalsAtEnd(node.blocks[i].lastLine);
      if (i < node.exps.length - 1) {
        // End of the then branch: jump over the remaining conditions to
        // the final exit (patched once the exit block exists). The jump is
        // emitted into the block the then body falls into (which may be a
        // nested block's exit, not the then block itself).
        final endJumpBlock = _cur.currentBlock;
        _emit(Jump(node.blocks[i].lastLine, -1, null));
        endJumps
            .add(_PendingEndJump(endJumpBlock, endJumpBlock.insts.length - 1));
      }
      _exitScope();
      // The block right after the then scope is where the next condition
      // (or the exit, for the last branch) is emitted: jump there on false.
      (branchBlock.insts[branchIdx] as Branch).falseBlockId =
          _cur.currentBlock.id;
    }
    final exit = _newBlock();
    _cur.currentBlock = exit;
    for (final pj in endJumps) {
      final inst = pj.block.insts[pj.pc] as Jump;
      pj.block.insts[pj.pc] = Jump(inst.line, exit.id, inst.closeFromSlot);
    }
  }

  void _processForNumStat(ForNumStat node) {
    _enterScope(breakable: true);
    final base = _cur.fn.locals.length;
    _addLocal('(for index)', base, internal: true);
    _addLocal('(for limit)', base + 1, internal: true);
    _addLocal('(for step)', base + 2, internal: true);
    _processExp(node.initExp, _local('(for index)'), 1);
    _processExp(node.limitExp, _local('(for limit)'), 1);
    _processExp(node.stepExp, _local('(for step)'), 1);
    _addLocal(node.varName, base + 3);
    // Legacy debug PCs: the three internal slots open at FORPREP; the loop
    // variable opens at the first body instruction (right after FORPREP).
    _emit(OpenLocal(node.lineOfFor, '(for index)', base));
    _emit(OpenLocal(node.lineOfFor, '(for limit)', base + 1));
    _emit(OpenLocal(node.lineOfFor, '(for step)', base + 2));
    // Numeric for loops emit all four parts in a single block to keep
    // FORPREP and FORLOOP intra-block (their sBx offsets are relative).
    // Layout:
    //   init/limit/step into the for-locals
    //   FORPREP A sBx          ; skip body when init > limit
    //   body
    //   FORLOOP A sBx          ; jump back to FORPREP when continuing
    _emit(NumericFor(node.lineOfFor, _local('(for index)')));
    _emit(OpenLocal(node.lineOfFor, node.varName, base + 3));
    _processBlock(node.block);
    _closeUpvalsAtEnd(node.block.lastLine);
    _emit(LoopBack(node.lineOfFor, _local('(for index)')));
    _exitScope(debugDeltas: {
      base: -1,
      base + 1: -1,
      base + 2: -1,
      base + 3: -1,
    });
    _fixDebugEnd('(for index)', 1);
    _fixDebugEnd('(for limit)', 1);
    _fixDebugEnd('(for step)', 1);
    final exit = _newBlock();
    _cur.currentBlock = exit;
  }

  void _processForInStat(ForInStat node) {
    _enterScope(breakable: true);
    final base = _cur.fn.locals.length;
    _addLocal('(for generator)', base, internal: true, reserveNow: false);
    _addLocal('(for state)', base + 1, internal: true, reserveNow: false);
    _addLocal('(for control)', base + 2, internal: true, reserveNow: false);
    final slotNames = ['(for generator)', '(for state)', '(for control)'];
    final exps = node.expList;
    final nExps = exps.length;

    // Initialization mirrors legacy `processLocalVarDeclStat` for three
    // iterator slots:
    //  - exactly 3 expressions: each contributes exactly one value;
    //  - fewer than 3: the last vararg/call fills the remaining slots
    //    (CALL C = remaining+1), otherwise the rest are LOADNIL;
    //  - more than 3: extra values are evaluated and discarded.
    if (nExps >= 3) {
      for (int i = 0; i < nExps; i++) {
        final target = i < 3 ? _local(slotNames[i]) : Temp(_cur.nextTempId++);
        final isLast = i == nExps - 1;
        final n =
            (isLast && i >= 3 && ExpHelper.isVarargOrFuncCall(exps[i])) ? 0 : 1;
        _processExp(exps[i], target, n);
      }
    } else {
      bool multRet = false;
      for (int i = 0; i < nExps; i++) {
        final isLast = i == nExps - 1;
        if (isLast && ExpHelper.isVarargOrFuncCall(exps[i])) {
          multRet = true;
          _processExp(exps[i], _local(slotNames[i]), 3 - i);
        } else {
          _processExp(exps[i], _local(slotNames[i]), 1);
        }
      }
      if (!multRet) {
        for (int i = nExps; i < 3; i++) {
          _emit(LoadNil(node.line, _local(slotNames[i])));
        }
      }
    }
    // Legacy `processLocalVarDeclStat` reserves the three iterator slots
    // *after* evaluating the initializer expressions (the generator slot is
    // claimed by the CALL target, state/control follow it).
    _emit(ReserveLocal(node.lineOfDo, base));
    _emit(ReserveLocal(node.lineOfDo, base + 1));
    _emit(ReserveLocal(node.lineOfDo, base + 2));
    for (final name in node.nameList) {
      _addLocal(name, _cur.fn.locals.length);
    }
    final initBlock = _cur.currentBlock;
    // Debug PCs: iterator slots open at the initial JMP into TFORCALL; loop
    // variables open at the first body instruction.
    _emit(OpenLocal(node.lineOfDo, '(for generator)', base));
    _emit(OpenLocal(node.lineOfDo, '(for state)', base + 1));
    _emit(OpenLocal(node.lineOfDo, '(for control)', base + 2));
    // Block order matters: init -> body -> (TFORCALL, TFORLOOP->body).
    // Execution: JMP TFORCALL; body falls through into TFORCALL for the
    // next iteration; TFORLOOP runs the nil-control check before the body.
    final bodyBlock = _newBlock();
    _cur.currentBlock = bodyBlock;
    for (int i = 0; i < node.nameList.length; i++) {
      _emit(OpenLocal(node.lineOfDo, node.nameList[i], base + 3 + i));
    }
    _processBlock(node.block);
    _closeUpvalsAtEnd(node.block.lastLine);
    final tForCallBlock = _newBlock();
    initBlock.add(Jump(node.lineOfDo, tForCallBlock.id, null));
    _cur.currentBlock = tForCallBlock;
    _emit(TForCall(
        node.lineOfDo, _local('(for generator)'), node.nameList.length));
    _emit(IterFor(node.lineOfDo, _local('(for generator)'),
        node.nameList.length, bodyBlock.id));
    _exitScope(debugDeltas: {
      base: -2,
      base + 1: -2,
      base + 2: -2,
      for (int i = 0; i < node.nameList.length; i++) base + 3 + i: -2,
    });
    _fixDebugEnd('(for generator)', 2);
    _fixDebugEnd('(for state)', 2);
    _fixDebugEnd('(for control)', 2);
    final exit = _newBlock();
    _cur.currentBlock = exit;
  }

  void _processLocalVarDeclStat(LocalVarDeclStat node) {
    final exps = ExpHelper.removeTailNils(node.expList);
    final nExps = exps.length;
    final nNames = node.nameList.length;

    final startSlot = _cur.fn.locals.length;
    final targets = <IrOperand>[];
    // Reserve the register slots before evaluating the initializers (legacy
    // allocReg ordering) but keep the names out of the lexical scope until
    // after the declaration, so `local x = x` still sees the outer x.
    for (int i = 0; i < nNames; i++) {
      targets.add(Local(node.nameList[i], startSlot + i));
      _addLocal(node.nameList[i], startSlot + i, activateScope: false);
    }

    if (nExps >= nNames) {
      for (int i = 0; i < nExps; i++) {
        final tgt = i < nNames ? targets[i] : Temp(_cur.nextTempId++);
        _processExp(exps[i], tgt, 1);
      }
    } else {
      for (int i = 0; i < nExps; i++) {
        final isLast = i == nExps - 1;
        final n = isLast ? (nNames - nExps + 1) : 1;
        _processExp(exps[i], targets[i], n);
      }
      // After processing all exps, any leftover names without a value
      // need to be initialized to nil. This is only skipped if the last
      // exp is multiret (vararg or func-call), in which case it has
      // already filled all the leftover slots.
      if (nExps == 0 || !ExpHelper.isVarargOrFuncCall(exps[nExps - 1])) {
        for (int i = nExps; i < nNames; i++) {
          _emit(LoadNil(node.lastLine, targets[i]));
        }
      }
    }
    for (int i = 0; i < nNames; i++) {
      _activateLocal(node.nameList[i], startSlot + i);
      // Debug scope starts after the initializer, matching legacy addLocVar.
      _emit(OpenLocal(node.lastLine, node.nameList[i], startSlot + i));
    }
  }

  void _processAssignStat(AssignStat node) {
    final exps = ExpHelper.removeTailNils(node.expList);
    final nExps = exps.length;
    final nVars = node.varList.length;

    final tRegs = <IrOperand>[];
    final kRegs = <IrOperand>[];
    for (final exp in node.varList) {
      if (exp is TableAccessExp) {
        final t = Temp(_cur.nextTempId++);
        _processExp(exp.prefixExp, t, 1);
        tRegs.add(t);
        kRegs.add(_rkOperand(exp.keyExp));
      } else {
        final name = (exp as NameExp).name;
        final slot = _cur.scope.slotOf(name);
        if (slot >= 0) {
          kRegs.add(_local(name));
          tRegs.add(Const(ConstRef(null, null)));
        } else if (_isOuterUpval(name)) {
          kRegs.add(Local(name, 0));
          tRegs.add(Const(ConstRef(null, null)));
        } else {
          kRegs.add(Const(ConstRef(_cur.fn.internConst(name), name)));
          tRegs.add(_envOperand());
        }
      }
    }

    final vTemps = <IrOperand>[];
    for (int i = 0; i < nVars; i++) {
      vTemps.add(Temp(_cur.nextTempId++));
    }
    for (int i = 0; i < nExps; i++) {
      final isLast = i == nExps - 1;
      int n;
      List<IrOperand> resultSlots = const [];
      if (isLast && ExpHelper.isVarargOrFuncCall(exps[i])) {
        // Last exp is a vararg/function call: it fills all remaining
        // result slots (legacy semantics). When the call overflows the
        // var list (i >= nVars) the extra results are discarded.
        if (i >= nVars) {
          n = 0;
        } else {
          n = nVars - nExps + 1;
          if (i + 1 < nVars) {
            resultSlots = vTemps.sublist(i + 1, nVars);
          }
        }
      } else {
        n = 1;
      }
      _processExp(exps[i], i < nVars ? vTemps[i] : Temp(_cur.nextTempId++), n,
          resultSlots: resultSlots);
    }
    if (nVars > nExps) {
      final multRetLast =
          nExps > 0 && ExpHelper.isVarargOrFuncCall(exps[nExps - 1]);
      if (!multRetLast) {
        for (int i = nExps; i < nVars; i++) {
          _emit(LoadNil(node.lastLine, vTemps[i]));
        }
      }
    }

    for (int i = 0; i < node.varList.length; i++) {
      final exp = node.varList[i];
      final vOp = vTemps[i];
      if (exp is TableAccessExp) {
        _emit(SetTable(node.lastLine, tRegs[i], kRegs[i], vOp));
        continue;
      }
      final name = (exp as NameExp).name;
      final slot = _cur.scope.slotOf(name);
      if (slot >= 0) {
        _emit(Move(node.lastLine, _local(name), vOp));
        continue;
      }
      if (_isOuterUpval(name)) {
        _cur.scope.markCaptured(name);
        _emit(SetUpval(node.lastLine, name, vOp));
        continue;
      }
      if (_isOuterUpval('_ENV') || _cur.fn.capturedNames.contains('_ENV')) {
        _cur.fn.capturedNames.add('_ENV');
        _emit(SetTabUp(node.lastLine, Upval('_ENV'), kRegs[i], vOp));
      } else {
        _emit(SetTable(node.lastLine, _local('_ENV'), kRegs[i], vOp));
      }
    }
  }

  bool _isOuterUpval(String name) {
    var s = _cur.scope.parent;
    while (s != null) {
      if (s.locals.containsKey(name)) return true;
      if (s.capturedNames.contains(name)) return true;
      s = s.parent;
    }
    return false;
  }

  /// Operand referring to `_ENV` in the current function. Returns an
  /// [Upval] when `_ENV` is captured (sub-function of a chunk) and a
  /// [Local] when `_ENV` is a local slot (the outer chunk wrapper).
  IrOperand _envOperand() {
    if (_cur.fn.capturedNames.contains('_ENV')) {
      return Upval('_ENV');
    }
    if (_isOuterUpval('_ENV')) {
      // Mark as captured so the LIR builder emits the right upvalue
      // encoding, and bubble the marker through the scope chain so any
      // enclosing function also allocates the transitive upvalue entry.
      _cur.fn.capturedNames.add('_ENV');
      _cur.scope.markCaptured('_ENV');
      return Upval('_ENV');
    }
    return Local('_ENV', 0);
  }

  void _processLocalFuncDefStat(LocalFuncDefStat node) {
    final slot = _cur.fn.locals.length;
    _addLocal(node.name, slot);
    final sub = _buildSubFunction(node.name, node.exp);
    _cur.fn.subFuncs.add(sub);
    _emit(Closure(
        node.exp.lastLine, _local(node.name), _cur.fn.subFuncs.length - 1));
    // Legacy addLocVar(startPC = pc()+2) opens the debug range at the
    // CLOSURE instruction, not before the sub-function is built.
    _emit(OpenLocal(node.exp.line, node.name, slot));
  }

  void _processLabelStat(LabelStat node) {
    final existing = _cur.labels[node.name];
    if (existing != null && existing.scope == _cur.scope) {
      throw Exception("label '${node.name}' already defined");
    }

    // Split the block so that backward/forward jumps land exactly at the
    // label: subsequent statements go into a fresh block.
    final labelBlock =
        _cur.currentBlock.insts.isEmpty ? _cur.currentBlock : _newBlock();
    _cur.currentBlock = labelBlock;

    final entry =
        LabelInfo(_cur.scope, labelBlock.id, _activeLocalCount(), existing);
    _cur.labels[node.name] = entry;

    // Resolve pending forward gotos targeting this label.
    _cur.pendingGotos.removeWhere((g) {
      if (g.labelName != node.name) return false;
      // A label in a deeper scope than the goto isn't visible from the
      // goto; leave the goto pending (it resolves to an outer label or
      // errors at function end).
      if (entry.scope.scopeLv > g.scope.scopeLv) return false;
      // Jumping over local declarations is an error.
      if (entry.nActVar > g.nActVar) {
        throw Exception(
            "<goto ${g.labelName}> at line ${g.line} jumps into the scope "
            "of local variable");
      }
      // Jumping out of locals may require closing upvalues.
      int? closeFrom;
      if (g.nActVar > entry.nActVar) {
        closeFrom = entry.nActVar + 1;
      }
      g.block.insts[g.instIdx] =
          Goto(g.line, node.name, labelBlock.id, closeFrom);
      return true;
    });
  }

  void _processGotoStat(GotoStat node) {
    final lbl = _cur.labels[node.name];
    if (lbl != null) {
      // Backward (or same-scope) jump to an already-defined label.
      int? closeFrom;
      if (_activeLocalCount() > lbl.nActVar) {
        closeFrom = lbl.nActVar + 1;
      }
      _emit(Goto(node.line, node.name, lbl.blockId, closeFrom));
      return;
    }
    // Forward jump: record it, patch the Goto once the label appears.
    final instIdx = _cur.currentBlock.insts.length;
    _cur.pendingGotos.add(PendingGoto(node.name, _cur.scope,
        _activeLocalCount(), node.line, _cur.currentBlock, instIdx));
    _emit(Goto(node.line, node.name, -1, null));
  }

  void _checkUnresolvedGotos() {
    if (_cur.pendingGotos.isNotEmpty) {
      final g = _cur.pendingGotos.first;
      throw Exception(
          "no visible label '${g.labelName}' for <goto> at line ${g.line}");
    }
  }

  void _processRetStat(List<Exp> exps, int lastLine) {
    final nExps = exps.length;
    if (nExps == 0) {
      // Empty return: encode as RETURN 0 0 0 in the legacy style. The
      // placeholder operand is ignored by LIR when n == 0.
      _emit(Return(lastLine, Const(ConstRef(null, null)), 0));
      return;
    }
    if (nExps == 1) {
      final e = exps[0];
      if (e is NameExp) {
        final slot = _cur.scope.slotOf(e.name);
        if (slot >= 0) {
          _emit(Return(lastLine, Local(e.name, slot), 1));
          return;
        }
      }
      if (e is FuncCallExp) {
        final t = Temp(_cur.nextTempId++);
        final args = _prepFuncCall(e, t);
        // Legacy processTailCallExp uses the call expression's line for
        // TAILCALL and the block's lastLine for the following RETURN.
        _emit(TailCall(e.line, t, args.$1, args: args.$2, hasSelf: args.$3));
        _emit(Return(lastLine, t, -1));
        return;
      }
    }
    final multRet = ExpHelper.isVarargOrFuncCall(exps[nExps - 1]);
    final temps = <IrOperand>[];
    for (int i = 0; i < nExps; i++) {
      temps.add(Temp(_cur.nextTempId++));
    }
    for (int i = 0; i < nExps; i++) {
      final isLast = i == nExps - 1;
      final n = (isLast && multRet) ? -1 : 1;
      _processExp(exps[i], temps[i], n,
          resultSlots: isLast && multRet ? temps.sublist(i + 1) : const []);
    }
    _emit(Return(lastLine, temps[0], multRet ? -1 : nExps,
        resultSlots: temps.sublist(1)));
  }

  /* ====== Expressions ====== */

  void _processExp(Exp? node, IrOperand target, int nRet,
      {List<IrOperand> resultSlots = const []}) {
    if (node == null) return;
    if (node is NilExp) {
      _emit(LoadNil(node.line, target));
    } else if (node is FalseExp) {
      _emit(LoadBool(node.line, target, false));
    } else if (node is TrueExp) {
      _emit(LoadBool(node.line, target, true));
    } else if (node is IntegerExp) {
      _emit(LoadConst(node.line, target, _constRef(node.val)));
    } else if (node is FloatExp) {
      _emit(LoadConst(node.line, target, _constRef(node.val)));
    } else if (node is StringExp) {
      _emit(LoadConst(node.line, target, _constRef(node.str)));
    } else if (node is ParensExp) {
      _processExp(node.exp, target, nRet, resultSlots: resultSlots);
    } else if (node is VarargExp) {
      _emit(Vararg(node.line, target, nRet, resultSlots: resultSlots));
    } else if (node is FuncDefExp) {
      final sub = _buildSubFunction('', node);
      _cur.fn.subFuncs.add(sub);
      _emit(Closure(node.lastLine, target, _cur.fn.subFuncs.length - 1));
    } else if (node is TableConstructorExp) {
      _processTableConstructorExp(node, target);
    } else if (node is UnopExp) {
      _processUnopExp(node, target);
    } else if (node is BinopExp) {
      _processBinopExp(node, target);
    } else if (node is ConcatExp) {
      _processConcatExp(node, target);
    } else if (node is NameExp) {
      _processNameExp(node, target);
    } else if (node is TableAccessExp) {
      _processTableAccessExp(node, target);
    } else if (node is FuncCallExp) {
      _processFuncCallExp(node, target, nRet, resultSlots: resultSlots);
    } else if (node is AwaitExp) {
      _processAwaitExp(node, target, nRet, resultSlots: resultSlots);
    }
  }

  void _processTableConstructorExp(TableConstructorExp node, IrOperand target) {
    int nArr = 0;
    for (final k in node.keyExps) {
      if (k == null) nArr++;
    }
    final nExps = node.keyExps.length;
    final multRet =
        nExps > 0 && ExpHelper.isVarargOrFuncCall(node.valExps[nExps - 1]);

    _emit(NewTable(node.line, target, nArr, nExps - nArr));

    int arrIdx = 0;
    final chunkElems = <IrOperand>[];
    for (int i = 0; i < node.keyExps.length; i++) {
      final keyExp = node.keyExps[i];
      final valExp = node.valExps[i];

      if (keyExp == null) {
        arrIdx++;
        final tmp = Temp(_cur.nextTempId++);
        if (i == nExps - 1 && multRet) {
          // Multi-value tail. The call's function register is included in
          // the element list: SETLIST B=0 derives the count of *preceding*
          // array values from the marker the CALL pushed, and then copies
          // the call results from the top of the register stack. Keeping
          // every element temp live until the SETLIST makes the registers
          // contiguous (table+1 .. table+n, then the call base).
          _processExp(valExp, tmp, -1);
          chunkElems.add(tmp);
          _emit(SetList(
              ExpHelper.lastLineOf(valExp), target, 0, (arrIdx - 1) ~/ 50 + 1,
              elements: List<IrOperand>.from(chunkElems)));
          chunkElems.clear();
          continue;
        }
        _processExp(valExp, tmp, 1);
        chunkElems.add(tmp);
        if (arrIdx % 50 == 0 || arrIdx == nArr) {
          int n = arrIdx % 50;
          if (n == 0) n = 50;
          _emit(SetList(
              ExpHelper.lastLineOf(valExp), target, n, (arrIdx - 1) ~/ 50 + 1,
              elements: List<IrOperand>.from(chunkElems)));
          chunkElems.clear();
        }
        continue;
      }

      final b = Temp(_cur.nextTempId++);
      _processExp(keyExp, b, 1);
      final c = Temp(_cur.nextTempId++);
      _processExp(valExp, c, 1);
      _emit(SetTable(ExpHelper.lastLineOf(valExp), target, b, c));
    }
  }

  void _processUnopExp(UnopExp node, IrOperand target) {
    // Legacy callers pre-allocate the result register before evaluating the
    // source expression.
    _emit(Reserve(node.line, target));
    UnOpKind kind;
    switch (node.op) {
      case TokenKind.TOKEN_OP_NOT:
        kind = UnOpKind.not_;
        break;
      case TokenKind.TOKEN_OP_UNM:
        kind = UnOpKind.neg;
        break;
      case TokenKind.TOKEN_OP_BNOT:
        kind = UnOpKind.bnot;
        break;
      case TokenKind.TOKEN_OP_LEN:
        kind = UnOpKind.len;
        break;
      default:
        kind = UnOpKind.not_;
    }
    _emit(UnOp(node.line, target, kind, _regOperand(node.exp)));
  }

  void _processBinopExp(BinopExp node, IrOperand target) {
    // Legacy callers pre-allocate the result register before evaluating the
    // operands; for AND/OR the target is also the short-circuit destination.
    _emit(Reserve(node.line, target));
    if (node.op == TokenKind.TOKEN_OP_AND || node.op == TokenKind.TOKEN_OP_OR) {
      final isOr = node.op == TokenKind.TOKEN_OP_OR;
      final b = Temp(_cur.nextTempId++);
      _processExp(node.exp1, b, 1);
      // Legacy layout: TESTSET dst, src, c ; JMP over exp2 ; exp2 -> tmp ;
      // MOVE dst, tmp ; cont. The continuation block must be laid out after
      // exp2 *and* its completion MOVE.
      _emit(TestSet(node.line, target, b, isOr ? 1 : 0));
      final jumpBlock = _cur.currentBlock;
      final jumpIdx = jumpBlock.insts.length;
      _emit(Jump(node.line, -1, null));
      // Legacy ARG_REG evaluates exp2 into its own temp, then MOVEs the
      // result into the destination register.
      final exp2Tmp = Temp(_cur.nextTempId++);
      _processExp(node.exp2, exp2Tmp, 1);
      _emit(Move(node.line, target, exp2Tmp));
      final contBlock = _newBlock();
      jumpBlock.insts[jumpIdx] = Jump(node.line, contBlock.id, null);
      _cur.currentBlock = contBlock;
      return;
    }

    BinOpKind kind;
    switch (node.op) {
      case TokenKind.TOKEN_OP_ADD:
        kind = BinOpKind.add;
        break;
      case TokenKind.TOKEN_OP_SUB:
        kind = BinOpKind.sub;
        break;
      case TokenKind.TOKEN_OP_MUL:
        kind = BinOpKind.mul;
        break;
      case TokenKind.TOKEN_OP_MOD:
        kind = BinOpKind.mod;
        break;
      case TokenKind.TOKEN_OP_POW:
        kind = BinOpKind.pow;
        break;
      case TokenKind.TOKEN_OP_DIV:
        kind = BinOpKind.div;
        break;
      case TokenKind.TOKEN_OP_IDIV:
        kind = BinOpKind.idiv;
        break;
      case TokenKind.TOKEN_OP_BAND:
        kind = BinOpKind.band;
        break;
      case TokenKind.TOKEN_OP_BOR:
        kind = BinOpKind.bor;
        break;
      case TokenKind.TOKEN_OP_BXOR:
        kind = BinOpKind.bxor;
        break;
      case TokenKind.TOKEN_OP_SHL:
        kind = BinOpKind.shl;
        break;
      case TokenKind.TOKEN_OP_SHR:
        kind = BinOpKind.shr;
        break;
      case TokenKind.TOKEN_OP_EQ:
        kind = BinOpKind.eq;
        break;
      case TokenKind.TOKEN_OP_NE:
        kind = BinOpKind.ne;
        break;
      case TokenKind.TOKEN_OP_LT:
        kind = BinOpKind.lt;
        break;
      case TokenKind.TOKEN_OP_GT:
        kind = BinOpKind.gt;
        break;
      case TokenKind.TOKEN_OP_LE:
        kind = BinOpKind.le;
        break;
      case TokenKind.TOKEN_OP_GE:
        kind = BinOpKind.ge;
        break;
      default:
        kind = BinOpKind.add;
    }
    final l = _rkOperand(node.exp1);
    final r = _rkOperand(node.exp2);
    _emit(BinOp(node.line, target, kind, l, r));
  }

  void _processConcatExp(ConcatExp node, IrOperand target) {
    // Legacy callers pre-allocate the result register before evaluating the
    // concatenated expressions.
    _emit(Reserve(node.line, target));
    final temps = <IrOperand>[];
    for (final e in node.exps) {
      final t = Temp(_cur.nextTempId++);
      _processExp(e, t, 1);
      temps.add(t);
    }
    _emit(Concat(node.line, target, temps));
  }

  void _processNameExp(NameExp node, IrOperand target) {
    final slot = _cur.scope.slotOf(node.name);
    if (slot >= 0) {
      _emit(Move(node.line, target, Local(node.name, slot)));
      return;
    }
    if (_isOuterUpval(node.name)) {
      _emit(GetUpval(node.line, target, node.name));
      _cur.scope.markCaptured(node.name);
      return;
    }
    final key = Const(ConstRef(_cur.fn.internConst(node.name), node.name));
    final envOp = _envOperand();
    if (envOp is Upval) {
      _emit(GetTabUp(node.line, target, envOp, key));
    } else {
      _emit(GetTable(node.line, target, envOp, key));
    }
  }

  void _processTableAccessExp(TableAccessExp node, IrOperand target) {
    // Legacy callers pre-allocate the result register before evaluating
    // prefix and key.
    _emit(Reserve(node.line, target));
    // Mirror legacy ARG_RU: a visible local prefix is referenced in place
    // and an upvalue prefix uses GETTABUP instead of materializing a temp.
    final prefix = node.prefixExp;
    if (prefix is NameExp) {
      final slot = _cur.scope.slotOf(prefix.name);
      if (slot >= 0) {
        _emit(GetTable(node.lastLine, target, Local(prefix.name, slot),
            _rkOperand(node.keyExp)));
        return;
      }
      if (_isOuterUpval(prefix.name)) {
        _cur.scope.markCaptured(prefix.name);
        _emit(GetTabUp(node.lastLine, target, Upval(prefix.name),
            _rkOperand(node.keyExp)));
        return;
      }
    }
    final b = Temp(_cur.nextTempId++);
    _processExp(prefix, b, 1);
    _emit(GetTable(node.lastLine, target, b, _rkOperand(node.keyExp)));
  }

  void _processFuncCallExp(FuncCallExp node, IrOperand target, int nRet,
      {List<IrOperand> resultSlots = const []}) {
    final args = _prepFuncCall(node, target);
    _emit(Call(node.line, target, args.$1, nRet, CallKind.sync,
        args: args.$2, resultSlots: resultSlots, hasSelf: args.$3));
  }

  void _processAwaitExp(AwaitExp node, IrOperand target, int nRet,
      {List<IrOperand> resultSlots = const []}) {
    final args = _prepFuncCall(node.inner, target);
    _emit(Call(node.line, target, args.$1, nRet, CallKind.async,
        args: args.$2, resultSlots: resultSlots, hasSelf: args.$3));
  }

  /// Method-name operand for `obj:name()`. The legacy codegen encodes
  /// literal method names as RK constants so SELF can write `R(A+1)` without
  /// clobbering the key operand.
  IrOperand _methodKeyOperand(Exp nameExp) {
    if (nameExp is StringExp) return Const(_constRef(nameExp.str));
    if (nameExp is IntegerExp) return Const(_constRef(nameExp.val));
    if (nameExp is FloatExp) return Const(_constRef(nameExp.val));
    if (nameExp is NilExp) return Const(_constRef(null));
    if (nameExp is FalseExp) return Const(_constRef(false));
    if (nameExp is TrueExp) return Const(_constRef(true));
    final k = Temp(_cur.nextTempId++);
    _processExp(nameExp, k, 1);
    return k;
  }

  (int, List<IrOperand>, bool) _prepFuncCall(
      FuncCallExp node, IrOperand target) {
    // Reserve the call-base register up front (legacy `allocReg` ordering).
    _emit(Reserve(node.line, target));
    _processExp(node.prefixExp, target, 1);
    final hasSelf = node.nameExp != null;
    int nArgs = node.args.length;
    if (hasSelf) {
      final IrOperand k = _methodKeyOperand(node.nameExp!);
      _emit(Self(node.line, target, target, k));
    }
    final argOps = <IrOperand>[];
    for (int i = 0; i < node.args.length; i++) {
      final arg = node.args[i];
      final tmp = Temp(_cur.nextTempId++);
      argOps.add(tmp);
      final n = (i == nArgs - 1 && ExpHelper.isVarargOrFuncCall(arg)) ? -1 : 1;
      _processExp(arg, tmp, n);
    }
    if (hasSelf) nArgs++;
    if (nArgs > 0 &&
        node.args.isNotEmpty &&
        ExpHelper.isVarargOrFuncCall(node.args[node.args.length - 1])) {
      nArgs = -1;
    }
    return (nArgs, argOps, hasSelf);
  }

  /* ====== Scope / block helpers ====== */

  void _enterScope({required bool breakable}) {
    final parent = _cur.scope;
    _cur.scope = Scope(parent, parent.scopeLv + 1, breakable);
    _cur.breaks.add(breakable ? <_BreakRecord>[] : null);
  }

  /// Ends the lifetime of every local still active in [scope] (used for the
  /// function-root scope, which has no explicit [_exitScope]).
  void _endScopeLocals(Scope scope, {Map<int, int>? debugDeltas}) {
    final markers = <_DebugLocal>[];
    for (final ls in scope.locals.values.toList().reversed) {
      final marker = CloseLocal(0, ls.slot, debugDeltas?[ls.slot] ?? 0);
      _emit(marker);
      markers.add(_DebugLocal(marker, ls.name, ls.startEmit));
      ls.endEmit = _cur.emitCount;
    }
    _cur.debugLocals.addAll(markers.reversed);
    _cur.debugLocals.sort((a, b) => a.order.compareTo(b.order));
  }

  void _exitScope({Map<int, int>? debugDeltas}) {
    // Emit debug close markers in reverse declaration order (LIFO free),
    // then end the register lifetime of every local declared in this scope.
    final markers = <_DebugLocal>[];
    for (final ls in _cur.scope.locals.values.toList().reversed) {
      final marker = CloseLocal(0, ls.slot, debugDeltas?[ls.slot] ?? 0);
      _emit(marker);
      markers.add(_DebugLocal(marker, ls.name, ls.startEmit));
      ls.endEmit = _cur.emitCount;
    }
    _cur.debugLocals.addAll(markers.reversed);
    _cur.debugLocals.sort((a, b) => a.order.compareTo(b.order));
    final pending = _cur.breaks.removeLast();
    final exitBlock = _newBlock();
    if (pending != null && pending.isNotEmpty) {
      // Patch any Break instructions emitted while this scope was active.
      // Each break is patched in the block where it was actually emitted.
      for (final rec in pending) {
        final inst = rec.block.insts[rec.pcInBlock];
        if (inst is Break) {
          rec.block.insts[rec.pcInBlock] = Jump(inst.line, exitBlock.id, null);
        }
      }
    }
    // Remove labels defined in this scope; restore shadowed outer ones.
    final toRemove = <String>[];
    final toRestore = <String, LabelInfo>{};
    _cur.labels.forEach((name, info) {
      if (info.scope == _cur.scope) {
        toRemove.add(name);
        if (info.prev != null) toRestore[name] = info.prev!;
      }
    });
    for (final n in toRemove) {
      _cur.labels.remove(n);
    }
    _cur.labels.addAll(toRestore);

    _cur.scope = _cur.scope.parent!;
    _cur.currentBlock = exitBlock;
  }

  /// Emulates the legacy `FuncInfo.fixEndPC`: scan debug locals from the most
  /// recently declared backwards, add [delta] to the first local whose name
  /// does not match [name], and stop. This is how loop variables accrue the
  /// legacy +1/+2 endPC adjustments from inner *and* outer loops.
  void _fixDebugEnd(String name, int delta) {
    for (int i = _cur.debugLocals.length - 1; i >= 0; i--) {
      final dl = _cur.debugLocals[i];
      if (dl.name != name) {
        dl.marker.debugDelta += delta;
        return;
      }
    }
  }

  void _closeUpvalsAtEnd(int line) {
    int? minSlot;
    for (final name in _cur.scope.capturedNames) {
      final slot = _cur.scope.slotOf(name);
      if (slot >= 0 && (minSlot == null || slot < minSlot)) {
        minSlot = slot;
      }
    }
    if (minSlot != null) {
      _emit(CloseUpvals(line, minSlot + 1, null));
    }
  }

  void _addLocal(String name, int slot,
      {bool internal = false,
      bool activateScope = true,
      bool reserveNow = true}) {
    _cur.fn.locals.add(LocalSlot(name, slot, _cur.emitCount, owner: _cur.fn));
    if (reserveNow) {
      _emit(ReserveLocal(0, slot));
    }
    if (activateScope) {
      _cur.scope.locals[name] = _cur.fn.locals.last;
    }
  }

  void _activateLocal(String name, int slot) {
    for (int i = _cur.fn.locals.length - 1; i >= 0; i--) {
      final ls = _cur.fn.locals[i];
      if (ls.name == name && ls.slot == slot && ls.endEmit == 1 << 30) {
        _cur.scope.locals[name] = ls;
        return;
      }
    }
    throw Exception("inactive local $name@$slot not found");
  }

  /// Resolves [name] through the current lexical scope and returns a
  /// slot-carrying operand.
  Local _local(String name) {
    final slot = _cur.scope.slotOf(name);
    if (slot < 0) throw Exception("unknown local $name");
    return Local(name, slot);
  }

  /// Number of local slots still in scope at the current point: the sum of
  /// locals declared in the current scope chain up to (and including) the
  /// function root. Unlike `fn.locals.length`, this excludes locals whose
  /// block has already exited, so gotos may jump over their blocks.
  int _activeLocalCount() {
    int count = 0;
    for (Scope? s = _cur.scope; s != null; s = s.parent) {
      count += s.locals.length;
      if (s.isFunctionRoot) break;
    }
    return count;
  }

  IrBlock _newBlock() => _cur.fn.newBlock();

  void _emit(IrInst inst) {
    _cur.currentBlock.add(inst);
    _cur.emitCount++;
  }

  ConstRef _constRef(Object? value) {
    return ConstRef(_cur.fn.internConst(value), value);
  }

  /// Returns a register input, mirroring the legacy `expToOpArg(ARG_REG)`:
  /// a visible local is used in place, everything else is evaluated into a
  /// temp.
  IrOperand _regOperand(Exp exp) {
    if (exp is NameExp) {
      final slot = _cur.scope.slotOf(exp.name);
      if (slot >= 0) return Local(exp.name, slot);
    }
    final t = Temp(_cur.nextTempId++);
    _processExp(exp, t, 1);
    return t;
  }

  /// Returns an operand usable as an RK (register-or-constant) input,
  /// mirroring the legacy `expToOpArg(ARG_RK)`: literal expressions become
  /// [Const] when their pool index fits the 8-bit RK field, everything else
  /// is evaluated into a temp.
  IrOperand _rkOperand(Exp exp) {
    if (exp is NameExp) {
      final slot = _cur.scope.slotOf(exp.name);
      if (slot >= 0) return Local(exp.name, slot);
      // Upvalues are not RK-eligible in the legacy ARG_RK path; evaluate
      // into a register below.
    } else if (exp is NilExp) {
      final idx = _cur.fn.internConst(null);
      if (idx <= 0xFF) return Const(ConstRef(idx, null));
    } else if (exp is FalseExp) {
      final idx = _cur.fn.internConst(false);
      if (idx <= 0xFF) return Const(ConstRef(idx, false));
    } else if (exp is TrueExp) {
      final idx = _cur.fn.internConst(true);
      if (idx <= 0xFF) return Const(ConstRef(idx, true));
    } else if (exp is IntegerExp) {
      final idx = _cur.fn.internConst(exp.val);
      if (idx <= 0xFF) return Const(ConstRef(idx, exp.val));
    } else if (exp is FloatExp) {
      final idx = _cur.fn.internConst(exp.val);
      if (idx <= 0xFF) return Const(ConstRef(idx, exp.val));
    } else if (exp is StringExp) {
      final idx = _cur.fn.internConst(exp.str);
      if (idx <= 0xFF) return Const(ConstRef(idx, exp.str));
    }
    final t = Temp(_cur.nextTempId++);
    _processExp(exp, t, 1);
    return t;
  }
}

class _FnState {
  final IrFunction fn;
  IrBlock currentBlock;
  Scope scope;
  int nextTempId = 0;
  int emitCount = 0;
  Map<String, LabelInfo> labels = <String, LabelInfo>{};
  List<PendingGoto> pendingGotos = <PendingGoto>[];
  List<List<_BreakRecord>?> breaks = <List<_BreakRecord>?>[null];
  final List<_DebugLocal> debugLocals = <_DebugLocal>[];
  _FnState(this.fn, this.currentBlock, this.scope);
}

class _DebugLocal {
  final CloseLocal marker;
  final String name;
  final int order;
  _DebugLocal(this.marker, this.name, this.order);
}

/// A `break` statement location: the block it was emitted into and its
/// index within that block. `_exitScope` uses this to patch the Break into
/// a Jump to the loop's exit block.
class _BreakRecord {
  final IrBlock block;
  final int pcInBlock;
  _BreakRecord(this.block, this.pcInBlock);
}

class _PendingEndJump {
  final IrBlock block;
  final int pc;
  _PendingEndJump(this.block, this.pc);
}
