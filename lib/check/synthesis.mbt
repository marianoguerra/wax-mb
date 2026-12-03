// Checking an instruction in EXPRESSION position.
//
// Ported from `instruction` / `type_block_construct` / `block_contents` in
// wax/src/lib-wax/typing.ml.
//
// The checker has had two positions all along -- statement and operand -- but
// only one entry point, so a block used as a value was typed exactly as a block
// used as a statement: against its DECLARED results, which for `do { .. }` are
// none. The block then produced nothing, its body's trailing value stayed on the
// stack, and both facts were reported. That is the pair the corpus kept showing:
// "This value remains on the stack" beside "An expression is expected here.
// This instruction returns 0 values."
//
// The fix is the reference's own split. A block-like construct in expression
// position is INFERRED: its result comes from what reaches its exit rather than
// from an annotation that was never written. Everything else behaves the same in
// both positions and simply falls through to `statement`.

///|
/// Check one instruction in EXPRESSION position, returning the typed node.
///
/// Expression position is where a value is wanted. The constructs that differ
/// from statement position are exactly the block-like ones, which are inferred
/// here and not there, plus the two statements that produce nothing at all and
/// so cannot stand where a value is expected.
pub fn Checker::expression(
  self : Checker,
  i : @ast.Instr[@basic.Location],
) -> @ast.Instr[@typing_env.InferredAnnotation] {
  self.note_start(i)
  match i.desc {
    // A statement that yields nothing, standing where a value is wanted.
    // Reported, then recovered with a poison value so nothing below cascades.
    Nop | Unreachable => {
      not_an_expression(self.ctx.diagnostics, i.info, 0)
      self.rebuild(i, [@infer.Cell::make(@infer.InferredType::Error)])
    }
    Block(label~, typ~, block~) => {
      // An expression-position block draws nothing from a stack, so a parameter
      // has no source. Report it and carry on: the fallback supplies the
      // declared parameters anyway, so the body does not then underflow.
      if !typ.params.is_empty() {
        parameterized_block_expression(self.ctx.diagnostics, i.info)
      }
      match self.block_inference(i, label, typ, block, loop_=false) {
        Some(n) => n
        None =>
          self.block_expression_fallback(i, label, typ, block, loop_=false)
      }
    }
    Loop(label~, typ~, block~) => {
      if !typ.params.is_empty() {
        parameterized_block_expression(self.ctx.diagnostics, i.info)
      }
      match self.block_inference(i, label, typ, block, loop_=true) {
        Some(n) => n
        None => self.block_expression_fallback(i, label, typ, block, loop_=true)
      }
    }
    If(label~, typ~, cond~, if_block~, else_block~, ..) => {
      let cond_ = self.expression(cond)
      check_subtype(
        self.ctx.type_context.subtyping_info(),
        self.ctx.diagnostics,
        cond.info,
        expression_type(self.ctx, cond_.info),
        @infer.valtype_cell(@infer.i32_valtype),
      )
      if !typ.params.is_empty() {
        parameterized_block_expression(self.ctx.diagnostics, i.info)
      }
      match self.if_inference(i, label, typ, cond_, if_block, else_block) {
        Some(n) => n
        None =>
          self.if_expression_fallback(
            i, label, typ, cond_, if_block, else_block,
          )
      }
    }
    // The try family infers exactly as the block forms do: type the body -- and,
    // for the structured forms, every handler -- against ONE shared cell, so
    // each value reaching an exit is recorded and the join decides the result. A
    // handler produces the try's value just as the body does, which is why a try
    // whose body always throws still has a type.
    //
    // Nothing here reads the record directly: the forms already check their
    // exits against the result they were given, and checking against a
    // `Collecting` cell IS the recording. Passing the cell in is the whole of
    // it -- which is why these arms hand the same node builders the statement
    // path uses, with one cell in place of the declared results.
    // An expression-position try draws nothing from a stack either, so a
    // parameter is reported as for a block. The raw table then supplies its
    // declared parameters to the body, as a block does; the legacy try types
    // its body without them, so it reports what the body is missing.
    TryTable(label~, typ~, catches~, block~) if !typ.params.is_empty() => {
      parameterized_block_expression(self.ctx.diagnostics, i.info)
      guard self.signature_of(typ) is Some((params, results)) else {
        return self.poisoned(i)
      }
      self.trytable_node(i, label, typ, catches, block, params, results)
    }
    Try(label~, typ~, block~, catches~, catch_all~) if !typ.params.is_empty() => {
      parameterized_block_expression(self.ctx.diagnostics, i.info)
      guard self.signature_of(typ) is Some((_, results)) else {
        return self.poisoned(i)
      }
      self.try_node(i, label, typ, block, catches, catch_all, [], results)
    }
    TryTable(label~, typ~, catches~, block~) =>
      match
        self.infer_synthesized(i, typ, (cs, r) => {
          ignore(cs)
          let n = self.trytable_node(i, label, typ, catches, block, [], [r])
          t => rebuilt_typ(n, t)
        }) {
        Some(n) => n
        None => self.statement(i)
      }
    Try(label~, typ~, block~, catches~, catch_all~) =>
      match
        self.infer_synthesized(i, typ, (cs, r) => {
          ignore(cs)
          let n = self.try_node(i, label, typ, block, catches, catch_all, [], [
            r,
          ])
          t => rebuilt_typ(n, t)
        }) {
        Some(n) => n
        None => self.statement(i)
      }
    TryCatch(label~, typ~, block~, arms~) =>
      match
        self.infer_synthesized(i, typ, (cs, r) => {
          ignore(cs)
          let n = self.trycatch_node(i, label, typ, block, arms, [r])
          t => rebuilt_typ(n, t)
        }) {
        Some(n) => n
        None => self.statement(i)
      }
    // A `dispatch` or `match` is checked against its LOWERING, and the position
    // decides where that lowering runs. As a statement it runs in the enclosing
    // stack, so a value its trailing arm leaves belongs to the enclosing block;
    // as an expression the construct is a value on its own, so it runs isolated
    // and anything left over is its own to answer for.
    Dispatch(..) | Match(..) =>
      with_empty_stack(self.ops, self.ctx.diagnostics, i.info, () => {
        self.statement(i)
      })
    // Everything else reads the same in both positions.
    _ => self.statement(i)
  }
}

///|
/// Infer a block's result from the values that reach its exit.
///
/// `None` when inference does not apply -- the block has parameters, or it
/// declares a result and `simplify` is not asking for the annotation to be
/// re-derived. The caller then falls back to the annotated path.
///
/// The `loop_` flag is the one difference between the two forms, and it is the
/// same one as everywhere else: a `br` to a LOOP re-enters at its top, so a
/// loop's value is only its fall-through, while a `br` to a BLOCK leaves it and
/// so delivers a value that must join with the fall-through.
fn Checker::block_inference(
  self : Checker,
  i : @ast.Instr[@basic.Location],
  label : @ast.Ident?,
  typ : @ast.FuncType,
  block : @basic.Annotated[Array[@ast.Instr[@basic.Location]], @basic.Location],
  loop_~ : Bool,
) -> @ast.Instr[@typing_env.InferredAnnotation]? {
  self.infer_synthesized(i, typ, (cs, r) => {
    let body = self.collected_body(i.info, label, cs, r, block.desc, loop_~)
    t => {
      if loop_ {
        @ast.InstrDesc::Loop(label~, typ=t, block={
          desc: body,
          info: block.info,
        })
      } else {
        @ast.InstrDesc::Block(label~, typ=t, block={
          desc: body,
          info: block.info,
        })
      }
    }
  })
}

///|
/// Infer an `if`'s result by typing BOTH branches against one shared cell.
///
/// That sharing is the whole mechanism: each branch records what reaches its own
/// exit into the same record, and the join at the end is what makes the two
/// agree. With no `else` there is nothing to join and no second exit, so
/// inference does not apply.
fn Checker::if_inference(
  self : Checker,
  i : @ast.Instr[@basic.Location],
  label : @ast.Ident?,
  typ : @ast.FuncType,
  cond : @ast.Instr[@typing_env.InferredAnnotation],
  if_block : @basic.Annotated[
    Array[@ast.Instr[@basic.Location]],
    @basic.Location,
  ],
  else_block : @basic.Annotated[
    Array[@ast.Instr[@basic.Location]],
    @basic.Location,
  ]?,
) -> @ast.Instr[@typing_env.InferredAnnotation]? {
  guard else_block is Some(eb) else { return None }
  self.infer_synthesized(i, typ, (cs, r) => {
    // Each arm at its OWN span: an output underflow lands on a block's closing
    // token, and two arms sharing the `if`'s span print one line twice.
    let then_ = self.collected_body(
      if_block.info,
      label,
      cs,
      r,
      if_block.desc,
      loop_=false,
    )
    let else_ = self.collected_body(eb.info, label, cs, r, eb.desc, loop_=false)
    t => {
      @ast.InstrDesc::If(
        label~,
        typ=t,
        cond~,
        if_block={ desc: then_, info: if_block.info, },
        else_block=Some({ desc: else_, info: eb.info, }),
        logical=logical_of(i),
      )
    }
  })
}

///|
/// Type one body against a shared `Collecting` cell and hand back the typed
/// instructions.
///
/// `collect_into` takes a `() -> Unit`, so the body comes out through a captured
/// array -- the same reason `Checker::body` does it that way.
fn Checker::collected_body(
  self : Checker,
  location : @basic.Location,
  label : @ast.Ident?,
  cs : @infer.Collecting,
  r : @infer.Cell[@infer.InferredType],
  instrs : Array[@ast.Instr[@basic.Location]],
  loop_~ : Bool,
) -> Array[@ast.Instr[@typing_env.InferredAnnotation]] {
  let out : Array[@ast.Instr[@typing_env.InferredAnnotation]] = []
  // A `br` to a loop's label re-enters at its top with the loop's parameters --
  // none, since inference only applies to a parameterless block -- so it
  // delivers nothing to the result. Every other form's label is its exit.
  let branch_target : Array[@infer.Cell[@infer.InferredType]]? = if loop_ {
    Some([])
  } else {
    None
  }
  collect_into(
    self.ctx,
    self.ops,
    location,
    label,
    cs,
    r,
    () => {
      for c in self.block_contents([r], instrs) {
        out.push(c)
      }
    },
    branch_target~,
  )
  out
}

///|
/// The shared shape of every inferred block: a fresh `Collecting` cell, the body
/// typed against it, then the join and the write-back.
///
/// `type_body` types the body -- its whole effect is on `cs` -- and returns the
/// rebuild closure, which needs the FINALIZED function type and so cannot run
/// until the join is done.
fn Checker::infer_synthesized(
  self : Checker,
  i : @ast.Instr[@basic.Location],
  typ : @ast.FuncType,
  type_body : (@infer.Collecting, @infer.Cell[@infer.InferredType]) -> (
    @ast.FuncType,
  ) -> @ast.InstrDesc[@typing_env.InferredAnnotation],
) -> @ast.Instr[@typing_env.InferredAnnotation]? {
  guard infer_block_applies(self.ctx, typ) else { return None }
  let omitted = typ.results.is_empty()
  let (cs, r) = fresh_collecting(
    declared_result(self.ctx.type_context, self.ctx.diagnostics, typ),
  )
  let rebuild = type_body(cs, r)
  // Every exit that delivered nothing, now that they have all been met -- and
  // in source order, which is the order `collect_exit` recorded them in.
  report_empty_exits(self.ctx.diagnostics, cs)
  // Snapshotted BEFORE the join, which resolves the cells it folds: the natural
  // types are what each exit would be on its own, and that is what decides
  // whether a written annotation is load-bearing.
  let natural = collected_natural(cs.collected)
  let inferred = infer_result(
    self.ctx,
    i.info,
    cs,
    inferred_lub(self.ctx.type_context, self.ctx.diagnostics),
  )
  let (results, typ_) = finalize_inferred(
    self.ctx,
    typ,
    inferred,
    needed=cs.needed,
    exacts=cs.exacts,
    natural~,
    location=Some(i.info),
  )
  // Nothing reached the exit of a construct whose result was left unwritten:
  // it never completes, which the enclosing `block_contents` reads off here.
  if omitted && cs.collected.is_empty() && cs.empty_exits.is_empty() {
    self.ctx.divergent.val = Some((i.info, cs))
  }
  Some({
    desc: fill_divergent_tails(cs, typ_, results, rebuild(typ_)),
    info: annotate(results, i.info),
    hints: i.hints,
    expected: i.expected,
  })
}

///|
/// A block with parameters, or one whose annotation inference is not re-deriving:
/// check the body against the declared shape.
///
/// Unlike the statement-position form this does NOT pop the parameters off the
/// enclosing stack -- expression position has no stack to pop them from. They
/// were reported as an error above; supplying them to the body anyway is
/// recovery, and it keeps a parameterized block from also reporting an underflow
/// for every parameter it was promised.
fn Checker::block_expression_fallback(
  self : Checker,
  i : @ast.Instr[@basic.Location],
  label : @ast.Ident?,
  typ : @ast.FuncType,
  block : @basic.Annotated[Array[@ast.Instr[@basic.Location]], @basic.Location],
  loop_~ : Bool,
) -> @ast.Instr[@typing_env.InferredAnnotation] {
  guard self.signature_of(typ) is Some((params, results)) else {
    return self.unresolved(i)
  }
  let branch_target = if loop_ { params } else { results }
  let checked = self.body(
    i.info,
    label,
    params,
    results,
    branch_target,
    block.desc,
  )
  let body : @basic.Annotated[
    Array[@ast.Instr[@typing_env.InferredAnnotation]],
    @basic.Location,
  ] = { desc: checked, info: block.info, }
  {
    desc: if loop_ {
      Loop(label~, typ~, block=body)
    } else {
      Block(label~, typ~, block=body)
    },
    info: annotate(results, i.info),
    hints: i.hints,
    expected: i.expected,
  }
}

///|
/// The annotated path for an expression-position `if`: both branches against the
/// declared results, with the condition already typed.
fn Checker::if_expression_fallback(
  self : Checker,
  i : @ast.Instr[@basic.Location],
  label : @ast.Ident?,
  typ : @ast.FuncType,
  cond : @ast.Instr[@typing_env.InferredAnnotation],
  if_block : @basic.Annotated[
    Array[@ast.Instr[@basic.Location]],
    @basic.Location,
  ],
  else_block : @basic.Annotated[
    Array[@ast.Instr[@basic.Location]],
    @basic.Location,
  ]?,
) -> @ast.Instr[@typing_env.InferredAnnotation] {
  guard self.signature_of(typ) is Some((params, results)) else {
    return self.unresolved(i)
  }
  let then_ = self.body(
    if_block.info,
    label,
    params,
    results,
    results,
    if_block.desc,
  )
  let else_ = match else_block {
    Some(b) => {
      let checked = self.body(b.info, label, params, results, results, b.desc)
      Some(
        (
          { desc: checked, info: b.info, } :
          @basic.Annotated[
            Array[@ast.Instr[@typing_env.InferredAnnotation]],
            @basic.Location,
          ]),
      )
    }
    None => {
      if !missing_else_ok(
          self.ctx.type_context.subtyping_info(),
          params,
          results,
        ) {
        if_without_else(self.ctx.diagnostics, i.info)
      }
      None
    }
  }
  {
    desc: If(
      label~,
      typ~,
      cond~,
      if_block={ desc: then_, info: if_block.info, },
      else_block=else_,
      logical=logical_of(i),
    ),
    info: annotate(results, i.info),
    hints: i.hints,
    expected: i.expected,
  }
}

///|
/// Whether a trailing instruction should be routed through the block's result
/// rather than typed as a plain statement.
///
/// Two different answers, and they are not the same question. A CONSTRUCTION
/// needs the surrounding type to pin its own -- an unnamed struct, an array, a
/// string, a `null` cast -- so it must be checked against the result. A NESTED
/// BLOCK resolves its own type, so it is synthesized instead, and its natural
/// type is what joins. Anything else -- a plain statement, a parameterized
/// block, a scalar `?:` -- is neither, and stays on the statement path.
fn classify_trailing(
  ctx : @typing_env.ModuleContext,
  desc : @ast.InstrDesc[@basic.Location],
) -> (Bool, Bool) {
  match desc {
    Struct(_, fields) =>
      match infer_struct_by_fields(ctx, fields.map(f => f.0)) {
        Some(_) => (false, true)
        None => (true, false)
      }
    // A descriptor construction takes its type from the descriptor, not from
    // the context, and carries no droppable type name -- so it resolves itself
    // whether or not its fields are unique, unlike the plain struct above.
    StructDesc(_, _) | StructDefaultDesc(_) => (false, true)
    StructDefault(_)
    | Array(_, _, _)
    | ArrayDefault(_, _)
    | ArrayFixed(_, _)
    | ArraySegment(_, _, _, _)
    | Str(_, _) => (true, false)
    If(typ~, ..)
    | Block(typ~, ..)
    | Loop(typ~, ..)
    | TryTable(typ~, ..)
    | Try(typ~, ..)
    | TryCatch(typ~, ..) =>
      if typ.params.is_empty() {
        (false, true)
      } else {
        (false, false)
      }
    Cast(e, _) => (is_null_initializer(e), false)
    // A select needs the context exactly when a branch does; it is not itself a
    // self-resolving nested block.
    Select(_, a, b) =>
      (
        classify_trailing(ctx, a.desc).0 || classify_trailing(ctx, b.desc).0,
        false,
      )
    _ => (false, false)
  }
}

///|
/// Whether an instruction is a bare `null`, however many casts are wrapped
/// around it.
fn is_null_initializer(i : @ast.Instr[@basic.Location]) -> Bool {
  match i.desc {
    Null => true
    Cast(e, _) => is_null_initializer(e)
    _ => false
  }
}

///|
/// Check a run of instructions as a BLOCK BODY, routing the trailing one that
/// produces the block's value.
///
/// The difference from `statements` is the last instruction, and only when the
/// block has a single result that is still being inferred and nothing has yet
/// reached the stack. Then that instruction IS the block's value, and it is
/// typed in expression position so it can resolve its own type -- a nested block
/// runs its own inference rather than being typed as a void statement and losing
/// what it produced.
///
/// When the result is CONCRETE the trailing instruction is checked against it
/// instead, so a construction there can take the block's declared result as its
/// type. What then goes on the stack is the RESULT, not the value's own type:
/// `check` has already compared the two and reported any mismatch, and pushing
/// the value's type would have the block's own output check report it a second
/// time.
///
/// When the stack already carries something, an earlier instruction produced the
/// value and the trailing one is an ordinary statement.
fn Checker::block_contents(
  self : Checker,
  results : Array[@infer.Cell[@infer.InferredType]],
  instrs : Array[@ast.Instr[@basic.Location]],
) -> Array[@ast.Instr[@typing_env.InferredAnnotation]] {
  // In a run, the selected side of each `#[if]` is typed in line, on this
  // stack, as if written here -- its last instruction is this list's last
  // when the `#[if]` is.
  match self.select {
    Some(sel) if instrs
      .iter()
      .any(i => i.desc is IfAnnotation(..) && sel.contains(if_key(i.info))) => {
      let flat = []
      let shapes = inline_selected(sel, instrs, flat)
      let typed = self.block_contents_flat(results, flat)
      self.regroup_selected(shapes, typed, Ref(0))
    }
    _ => self.block_contents_flat(results, instrs)
  }
}

///|
/// `block_contents`, for a list with no `#[if]` to lay out in line.
fn Checker::block_contents_flat(
  self : Checker,
  results : Array[@infer.Cell[@infer.InferredType]],
  instrs : Array[@ast.Instr[@basic.Location]],
) -> Array[@ast.Instr[@typing_env.InferredAnnotation]] {
  let out : Array[@ast.Instr[@typing_env.InferredAnnotation]] = []
  let n = instrs.length()
  for k in 0..<n {
    let s = instrs[k]
    // Dead code: the stack was REACHABLE before this instruction, typing it
    // left the stack polymorphic -- so it was a `br`, a `return`, an
    // `unreachable` or the like -- and something still follows. Reported once,
    // at the point control is lost, because everything after it is then typed
    // on the unreachable stack and would repeat the same complaint.
    let reachable_before = self.ops.stack is (Empty | Cons(_, _, _))
    let routed = k == n - 1 &&
      results.length() == 1 &&
      self.ops.stack is Empty &&
      (match classify_trailing(self.ctx, s.desc) {
        (false, false) => false
        _ => true
      })
    // Read BEFORE the results go on: what says control was lost is the stack
    // this instruction CONSUMED down to, not the one its own value then sits
    // on. A `br` inside dead code leaves the polymorphic stack exposed only
    // until the next value is pushed onto it.
    let mut lost_control = false
    // Each statement is one hole run: its holes draw from the stack as it
    // stands HERE, and they are counted together. See `Checker::with_holes`.
    if routed && is_inferring(results[0]) {
      self.ctx.divergent.val = None
      let c = self.with_holes(s, () => self.expression(s))
      lost_control = self.ops.stack is Unreachable
      match (self.ctx.divergent.val, results[0].get()) {
        // A nested construct that never completes, its value going to an
        // enclosing label: it delivers nothing here, and takes the block's
        // result once that is known (`fill_divergent_tails`), as it would
        // from a concrete context.
        (Some((loc, inner)), Collecting(cs)) if loc == c.info.1 => {
          cs.divergent_tails.push((loc, inner))
          if self.ops.stack is Empty {
            self.ops.stack = Unreachable
          }
        }
        _ => self.ops.push_results(s.info, c.info.0)
      }
      out.push(c)
    } else if routed {
      let c = self.with_holes(s, () => self.check(results[0], s))
      lost_control = self.ops.stack is Unreachable
      self.ops.push_results(s.info, results)
      out.push(c)
    } else {
      let c = self.with_holes(s, () => self.statement(s))
      lost_control = self.ops.stack is Unreachable
      // Only a value a later statement can take needs the check: a trailing
      // one meets its consumer (the block's result, or the function's).
      self.ops.push_results(
        s.info,
        if k == n - 1 {
          c.info.0
        } else {
          self.statement_results(s, c)
        },
      )
      out.push(c)
    }
    if self.ctx.warn_unused && reachable_before && lost_control && k + 1 < n {
      dead_code(
        self.ctx.diagnostics,
        instrs[k + 1].info,
        diverging_statement(instrs, k),
      )
    }
    // What the list re-infers to (see `Reinfer`): a trailing statement CHECKED
    // against the result reports its own; otherwise the value it left, read
    // before the caller pops it against the result.
    if k == n - 1 && !routed {
      self.reinfer = match self.ops.stack {
        Cons(_, tv, _) => reinfer_of_cell(tv)
        _ => Diverges
      }
    }
  }
  if n == 0 {
    self.reinfer = Diverges
  }
  out
}

///|
/// Replace a typed try node's function type with the finalized one.
///
/// The result was inferred after the body was typed, so the annotation written
/// back cannot be known until then -- but the node itself is already built.
fn rebuilt_typ(
  n : @ast.Instr[@typing_env.InferredAnnotation],
  typ : @ast.FuncType,
) -> @ast.InstrDesc[@typing_env.InferredAnnotation] {
  match n.desc {
    TryTable(label~, catches~, block~, ..) =>
      TryTable(label~, typ~, catches~, block~)
    Try(label~, block~, catches~, catch_all~, ..) =>
      Try(label~, typ~, block~, catches~, catch_all~)
    TryCatch(label~, block~, arms~, ..) => TryCatch(label~, typ~, block~, arms~)
    d => d
  }
}

///|
/// Where control was lost at `instrs[k]`, as the source has it.
///
/// In a specialized configuration a statement-position `#[if]` has been
/// spliced away, leaving a `Nop` at its span ahead of the branch it selected
/// (see `Configuring::instr`). The statement that diverged is then one inside
/// that branch, and a different one in each configuration. The conditional
/// statement is what diverges in all of them, so it is reported: the outermost
/// one holding `instrs[k]` but not the dead code after it, which is what the
/// reference's typer, keeping the conditional in place, points at.
fn diverging_statement(
  instrs : Array[@ast.Instr[@basic.Location]],
  k : Int32,
) -> @basic.Location {
  let at = instrs[k].info
  let dead = instrs[k + 1].info
  let within = (outer : @basic.Location, inner : @basic.Location) => {
    outer.start.cnum <= inner.start.cnum && inner.end.cnum <= outer.end.cnum
  }
  // Markers come before what they wrap, the outermost first.
  for j in 0..<k {
    let m = instrs[j]
    if m.desc is Nop && within(m.info, at) && !within(m.info, dead) {
      return m.info
    }
  }
  at
}

///|
/// The `&&` / `||` marker of an `if`, carried through typing untouched: only
/// the printer reads it.
fn[I] logical_of(i : @ast.Instr[I]) -> @ast.Logical? {
  match i.desc {
    If(logical~, ..) => logical
    _ => None
  }
}

///|
/// The results a non-trailing statement leaves on the stack, with a narrow
/// read (`m.load8(p);`, left for a later hole to take) reported: like a bound
/// one, it must say whether it is signed where it is made, since the stack
/// carries no `i8`/`i16` value. It is replaced by an `Error` poison so the
/// hole that takes it does not report it again.
fn Checker::statement_results(
  self : Checker,
  source : @ast.Instr[@basic.Location],
  typed : @ast.Instr[@typing_env.InferredAnnotation],
) -> Array[@infer.Cell[@infer.InferredType]] {
  typed.info.0.map(ty => {
    match ty.get() {
      Int8 | Int16 => {
        narrow_read_needs_signedness(
          self.ctx.diagnostics,
          typed.info.1,
          is_atomic=atomic_narrow_load_width(self.ctx, source) is Some(_),
        )
        @infer.Cell::make(@infer.InferredType::Error)
      }
      _ => ty
    }
  })
}
