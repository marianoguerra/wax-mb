// The lints about how control and evaluation flow, read from the source shape.
//
// Ported from wax/src/lib-wax/typing_lint.ml: `arm-fallthrough`,
// `loop-runs-once`, `call-order`, `bitwise-condition` and `nullable-access`.

///|
/// An arm of a `match` or `try` that can finish, and so runs on into the code
/// of the next arm. `location` is the arm's closing brace, `next` the next
/// arm's body.
fn arm_fallthrough(
  ctx : @diagnostic.Context,
  location : @basic.Location,
  next : @basic.Location,
  in_match~ : Bool,
) -> Unit {
  ctx.report(
    location,
    Warning,
    @message.text("This arm can finish, and then runs on into the next arm."),
    warning=Some(ArmFallthrough),
    universal=true,
    related=[
      { loc: next, message: @message.text("This next arm then runs too."), },
    ],
    hint=Some(
      @message.text(
        if in_match {
          "To leave the 'match' instead, end the arm with 'return', or put the 'match' in a labelled 'do' block and end the arm with a branch to that label."
        } else {
          "To leave the 'try' instead, end the arm with 'return', or give the 'try' a label and end the arm with a branch to it."
        },
      ),
    ),
  )
}

///|
/// A condition `a & b` whose operand `value` can be any number while the other
/// is a test (0 or 1): only the lowest bit of `value` counts. `location` is the
/// `&`.
fn bitwise_condition(
  ctx : @diagnostic.Context,
  location : @basic.Location,
  value : @basic.Location,
  value_text : String?,
) -> Unit {
  ctx.report(
    location,
    Warning,
    @message.text(
      "This '&' combines a test, which is 0 or 1, with a value that can be any number, so only the lowest bit of that value counts.",
    ),
    warning=Some(BitwiseCondition),
    universal=true,
    related=[
      { loc: value, message: @message.text("This value can be any number."), },
    ],
    hint=Some(
      @message.text("Compare the value with 0, so that both sides are tests:")
      .sep(@message.code("(" + value_text.unwrap_or("x") + " != 0)"))
      .seq(@message.text(". Or write").sep(@message.code("&&")))
      .seq(
        @message.text(
          ", which takes any non-zero value as true, and evaluates its right side only when the left side is true.",
        ),
      ),
    ),
  )
}

///|
/// A field or array access through a nullable reference.
fn nullable_access(
  ctx : @diagnostic.Context,
  location : @basic.Location,
) -> Unit {
  ctx.report(
    location,
    Warning,
    @message.text("This access traps if the reference is null."),
    warning=Some(NullableAccess),
    universal=true,
    hint=Some(
      @message.text("Write")
      .sep(@message.code("r!"))
      .sep(
        @message.text(
          "to make the check explicit, or get a non-nullable reference first, with a",
        ),
      )
      .sep(@message.code("match"))
      .sep(@message.text("or"))
      .sep(@message.code("br_on_null"))
      .seq(@message.text(".")),
    ),
  )
}

///|
/// A call whose late operand (the function reference, table index or
/// continuation, evaluated after the arguments) has a side effect, while an
/// argument has one too or may trap. `location` is the late operand, `arg`
/// that argument.
fn call_order(
  ctx : @diagnostic.Context,
  location : @basic.Location,
  arg : @basic.Location,
) -> Unit {
  ctx.report(
    location,
    Warning,
    @message.text(
      "This expression is evaluated after the call's arguments, although it is written before them.",
    ),
    warning=Some(CallOrder),
    universal=true,
    related=[
      { loc: arg, message: @message.text("This argument is evaluated first."), },
    ],
    hint=Some(
      @message.text(
        "If the order matters, compute this expression first and bind it with 'let'.",
      ),
    ),
  )
}

///|
/// A `loop` that no branch targets: it runs its body once.
fn loop_runs_once(
  ctx : @diagnostic.Context,
  location : @basic.Location,
  labelled~ : Bool,
) -> Unit {
  ctx.report(
    location,
    Warning,
    @message.text(
      "This loop runs only once: nothing branches back to its start.",
    ),
    warning=Some(LoopRunsOnce),
    universal=true,
    hint=Some(
      @message.text(
        if labelled {
          "To repeat it, branch to its label from the body. For a block that runs once, write 'do'."
        } else {
          "To repeat it, give it a label and branch to that label from the body. For a block that runs once, write 'do'."
        },
      ),
    ),
  )
}

///|
/// Whether a statement sequence can finish normally, read from its shape. Only
/// `Finishes` and `NeverFinishes` are certain; anything that depends on branches
/// the shape does not settle (a loop, a labelled block, a nested `match`) is
/// `MayFinish`, and the fall-through lint then stays quiet.
priv enum Completion {
  Finishes
  NeverFinishes
  MayFinish
}

///|
fn[I] sequence_completion(l : Array[@ast.Instr[I]]) -> Completion {
  let n = l.length()
  for k, i in l {
    if k == n - 1 {
      return statement_completion(i)
    }
    if statement_completion(i) is NeverFinishes {
      return NeverFinishes
    }
  }
  Finishes
}

///|
fn[I] statement_completion(i : @ast.Instr[I]) -> Completion {
  match i.desc {
    Unreachable
    | Br(_)
    | BrTable(_)
    | Return(_)
    | TailCall(_)
    | Throw(_)
    | ThrowRef(_) => NeverFinishes
    If(else_block=None, ..) => Finishes
    If(if_block~, else_block=Some(else_block), ..) =>
      match
        (
          sequence_completion(if_block.desc),
          sequence_completion(else_block.desc),
        ) {
        (NeverFinishes, NeverFinishes) => NeverFinishes
        (Finishes, _) | (_, Finishes) => Finishes
        _ => MayFinish
      }
    Block(label=None, block~, ..) => sequence_completion(block.desc)
    Sequence(l) => sequence_completion(l)
    Block(label=Some(_), block~, ..) =>
      match sequence_completion(block.desc) {
        Finishes => Finishes
        NeverFinishes | MayFinish => MayFinish
      }
    Loop(..)
    | While(..)
    | Match(..)
    | Dispatch(..)
    | TryCatch(..)
    | Try(..)
    | TryTable(..)
    | Labelled(_)
    | IfAnnotation(..) => MayFinish
    _ => Finishes
  }
}

///|
/// Whether `e` calls something or assigns, so that running it earlier or later
/// can be observed. A method that only computes or reads (`x.clz()`,
/// `m.load8(p)`, `a.length()`) and a qualified intrinsic do not count.
fn has_side_effect(e : @ast.Instr[@basic.Location]) -> Bool {
  let found = Ref(false)
  fn reads_only(m : String) -> Bool {
    is_pure_unary_method(m) ||
    is_pure_binary_method(m) ||
    m == "length" ||
    m == "size" ||
    m.has_prefix("load") ||
    m.has_prefix("atomic_load")
  }

  e.iter_instr(x => {
    match x.desc {
      Call({ desc: StructGet(_, meth), .. }, _) if reads_only(meth.name) => ()
      // A qualified intrinsic (`k::new(f)`, `v128::splat(x)`, `i64::add128`)
      // only computes or allocates.
      Call({ desc: Path(_), .. }, _) => ()
      Call(_)
      | TailCall(_)
      | Set(_)
      | Tee(_)
      | StructSet(_)
      | ArraySet(_)
      | Throw(_)
      | ThrowRef(_) => found.val = true
      _ => ()
    }
  })
  found.val
}

///|
/// A call whose `late` operand is evaluated after its `args` although written
/// before them (a function reference, a table index, a continuation): report
/// it when `late` has a side effect and an argument has one or may trap, the
/// case where the order can be observed.
fn lint_call_order(
  ctx : @typing_env.ModuleContext,
  late : @ast.Instr[@basic.Location],
  args : Array[@ast.Instr[@basic.Location]],
) -> Unit {
  guard ctx.warn_unused && has_side_effect(late) else { return }
  for a in args {
    if !is_effectless(a, unalias=t => ctx.type_context.unalias(t)) {
      call_order(ctx.diagnostics, late.info, a.info)
      return
    }
  }
}

///|
/// `a & b` as a condition, with a test on one side and, on the other, a value
/// that is neither a test nor a constant: a constant is a mask (`flags & 4`),
/// which tests that bit as intended. Two plain values (`flags & mask`) cannot
/// be told from a mask test, so are left alone.
fn lint_bitwise_condition(
  ctx : @typing_env.ModuleContext,
  cond : @ast.Instr[@basic.Location],
) -> Unit {
  fn is_test(e : @ast.Instr[@basic.Location]) -> Bool {
    match e.desc {
      BinOpI({ desc: Eq | Ne | Lt(_) | Gt(_) | Le(_) | Ge(_), .. }, _, _)
      | UnOpI({ desc: Not, .. }, _)
      | Test(_) => true
      BinOpI({ desc: And | Or, .. }, a, b) => is_test(a) && is_test(b)
      _ => false
    }
  }

  guard cond.desc is BinOpI({ desc: And, info, }, a, b) else { return }
  fn plain(e : @ast.Instr[@basic.Location]) -> Bool {
    !is_test(e) && int_operand_value(e) is None
  }

  // The operand as written, for the hint, when it is short.
  fn text(e : @ast.Instr[@basic.Location]) -> String? {
    match source_between(ctx, e.info.start.cnum, e.info.end.cnum) {
      Some(s) if s.length() <= 30 && !s.contains("\n") => Some(s)
      _ => None
    }
  }

  if is_test(a) && plain(b) {
    bitwise_condition(ctx.diagnostics, info, b.info, text(b))
  } else if is_test(b) && plain(a) {
    bitwise_condition(ctx.diagnostics, info, a.info, text(a))
  }
}

///|
/// With no `else` and no branch hint, `if a && b { e }` compiles to
/// `if a { if b { e } }`, and so does the `if` a `while` lowers to: the right
/// operand of each `&&` is then an `if` condition too, as the Wasm validator
/// sees it. The left one is the condition of the `&&` itself, linted as such.
fn lint_and_operands(
  ctx : @typing_env.ModuleContext,
  cond : @ast.Instr[@basic.Location],
) -> Unit {
  fn shape(
    c : @ast.Instr[@basic.Location],
  ) -> (@ast.Instr[@basic.Location], @ast.Instr[@basic.Location])? {
    match c.desc {
      If(logical=Some(LogicalAnd), ..) => @ast.logical_shape(LogicalAnd, c)
      _ => None
    }
  }

  guard shape(cond) is Some((a, b)) else { return }
  lint_and_operands(ctx, a)
  if shape(b) is Some(_) {
    lint_and_operands(ctx, b)
  } else {
    lint_condition(ctx, b)
  }
}

///|
/// The closing brace of an arm's body, where the fall-through warning points.
fn closing_brace(
  body : @basic.Annotated[Array[@ast.Instr[@basic.Location]], @basic.Location],
) -> @basic.Location {
  let e = body.info.end
  { start: { ..e, cnum: e.cnum - 1, }, end: e, }
}

///|
/// A non-empty arm that certainly finishes runs on into the next arm. An empty
/// arm is how two cases share one body, so it is left alone.
fn arm_falls_through(
  body : @basic.Annotated[Array[@ast.Instr[@basic.Location]], @basic.Location],
) -> Bool {
  !body.desc.is_empty() && sequence_completion(body.desc) is Finishes
}

///|
/// Each `match` arm but the default runs on into the next arm, or into the
/// default after the last one.
fn lint_match_arms(
  ctx : @typing_env.ModuleContext,
  arms : Array[
    @basic.Annotated[Array[@ast.Instr[@basic.Location]], @basic.Location],
  ],
  default : @basic.Annotated[
    Array[@ast.Instr[@basic.Location]],
    @basic.Location,
  ],
) -> Unit {
  for k, body in arms {
    let next = if k + 1 < arms.length() {
      arms[k + 1].info
    } else {
      default.info
    }
    if arm_falls_through(body) {
      arm_fallthrough(ctx.diagnostics, closing_brace(body), next, in_match=true)
    }
  }
}

///|
/// A `try` arm that finishes falls into the next arm, which is the intended
/// "normalize, then handle" idiom when it passes on that arm's payload. Only a
/// fall-through into an arm that takes nothing (a tag with no payload, or a
/// catch-all, without `&`) is reported. The tag is read from the table
/// directly, so that this check does not mark it used.
fn lint_try_arms(
  ctx : @typing_env.ModuleContext,
  arms : Array[@ast.TryCatchArm[@basic.Location]],
) -> Unit {
  fn takes_nothing(a : @ast.TryCatchArm[@basic.Location]) -> Bool {
    !a.arm_ref &&
    (match a.arm_tag {
      None => true
      Some(tag) =>
        match ctx.tags.find_no_mark(tag.name) {
          Some(ft) => ft.params.is_empty()
          None => false
        }
    })
  }

  for k in 0..<(arms.length() - 1) {
    let a = arms[k]
    let next = arms[k + 1]
    if arm_falls_through(a.arm_body) && takes_nothing(next) {
      arm_fallthrough(
        ctx.diagnostics,
        closing_brace(a.arm_body),
        next.arm_body.info,
        in_match=false,
      )
    }
  }
}

///|
/// The operand of a call through `callee` that is evaluated after the
/// arguments.
fn late_operand(
  ctx : @typing_env.ModuleContext,
  callee : @ast.Instr[@basic.Location],
) -> @ast.Instr[@basic.Location] {
  match callee.desc {
    Cast(e, _) | NonNull(e) => late_operand(ctx, e)
    ArrayGet({ desc: Get(t), .. }, idx) if table_receiver(ctx, t) => idx
    _ => callee
  }
}

///|
priv enum AccessKind {
  StructAccess
  ArrayAccess
  AnyArrayAccess
}

///|
/// `nullable-access`: in a typed function body, every field or array access
/// through a nullable reference, which traps if the reference is null. The
/// accesses are those that compile to `struct.get`/`set`, `array.get`/`set`,
/// `array.len` and the `fill`/`copy`/`init` array instructions, so the report
/// matches the Wasm validator's, one per instruction.
fn lint_nullable_access(
  ctx : @typing_env.ModuleContext,
  body : Array[@ast.Instr[@typing_env.InferredAnnotation]],
) -> Unit {
  // The null type `&?none` counts as a struct or an array type, so a
  // `length()` call on it is reported once, at the inner access.
  fn nullable(
    kind : AccessKind,
    e : @ast.Instr[@typing_env.InferredAnnotation],
  ) -> Bool {
    guard @typing_env.expression_type_opt(e.info).map(c => c.get())
      is Some(Valtype({ typ, .. })) else {
      return false
    }
    match ctx.type_context.unalias(typ) {
      Ref({ nullable: true, typ: None_, }) => !(kind is AnyArrayAccess)
      Ref({ nullable: true, typ: Array, }) => kind is AnyArrayAccess
      Ref({ nullable: true, typ: Type(t) | Exact(t), }) =>
        // A plain lookup: this is no reference to the type.
        match ctx.type_context.types.find_no_mark(t.name) {
          Some((_, def)) =>
            match (def.typ, kind) {
              (Struct(_), StructAccess)
              | (Array(_), ArrayAccess | AnyArrayAccess) => true
              _ => false
            }
          None => false
        }
      _ => false
    }
  }

  for s in body {
    s.iter_instr(i => {
      match i.desc {
        Call({ desc: StructGet(r, m), .. }, args) if m.name
          is ("length" | "fill" | "copy" | "init") &&
          (
            nullable(AnyArrayAccess, r) ||
            (
              m.name == "copy" &&
              args.length() == 4 &&
              nullable(ArrayAccess, args[1])
            )
          ) => nullable_access(ctx.diagnostics, i.info.1)
        StructGet(r, _) | StructSet(r, _, _) if nullable(StructAccess, r) =>
          nullable_access(ctx.diagnostics, i.info.1)
        ArrayGet(r, _) | ArraySet(r, _, _) if nullable(ArrayAccess, r) =>
          nullable_access(ctx.diagnostics, i.info.1)
        _ => ()
      }
    })
  }
}
