import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { fileURLToPath } from "node:url";

const baseSource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser_base.vibe", import.meta.url)), "utf8");
const exprSource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser_expr.vibe", import.meta.url)), "utf8");
const coreSource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser_expr_core.vibe", import.meta.url)), "utf8");
const dispatchSource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser_expr_dispatch.vibe", import.meta.url)), "utf8");
const primarySource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser_expr_primary.vibe", import.meta.url)), "utf8");
const expandInterpSource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/expand_interp.vibe", import.meta.url)), "utf8");
const parserSource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser.vibe", import.meta.url)), "utf8");
const binderContextSource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser_binder_context.vibe", import.meta.url)), "utf8");
const binderAuthoritySource = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/parser_binder_authority.vibe", import.meta.url)), "utf8");
const parserContract = readFileSync(fileURLToPath(new URL("../lib/@vibe/parser/index.vpkg", import.meta.url)), "utf8");
const compilerManifest = readFileSync(fileURLToPath(new URL("../lib/@vibe/compiler/compiler_sources_manifest.tsv", import.meta.url)), "utf8");

function regexEscape(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

// Extract exactly one Vibe function body. Braces inside strings and line
// comments are ignored, so an assertion cannot accidentally inspect a later
// helper and turn a local fallback into a false green.
function functionBody(source, name) {
  const pattern = new RegExp(`(?:^|\\n)(?:export\\s+)?fn\\s+${regexEscape(name)}\\s*\\(`, "gm");
  const matches = [...source.matchAll(pattern)];
  assert.equal(matches.length, 1, `${name}: expected exactly one implementation`);
  const match = matches[0];
  const open = source.indexOf("{", match.index + match[0].length);
  assert.notEqual(open, -1, `${name}: missing function body`);

  let depth = 1;
  let inString = false;
  let inLineComment = false;
  for (let i = open + 1; i < source.length; i += 1) {
    const ch = source[i];
    const next = source[i + 1];
    if (inLineComment) {
      if (ch === "\n") inLineComment = false;
    } else if (inString) {
      if (ch === "\\") i += 1;
      else if (ch === '"') inString = false;
    } else if (ch === "/" && next === "/") {
      inLineComment = true;
      i += 1;
    } else if (ch === '"') {
      inString = true;
    } else if (ch === "{") {
      depth += 1;
    } else if (ch === "}") {
      depth -= 1;
      if (depth === 0) return source.slice(open + 1, i);
    }
  }
  assert.fail(`${name}: unterminated function body`);
}

function normalize(source) {
  return source.replace(/\s+/g, " ").trim();
}

// Trivia-aware token inventory used for constructor completeness. This is a
// deliberately small Vibe lexer: comments and strings are skipped, identifiers
// are retained, and balanced delimiters determine function/call scope.
function vibeTokens(source) {
  const out = [];
  for (let i = 0; i < source.length;) {
    const ch = source[i];
    if (/\s/.test(ch)) { i += 1; continue; }
    if (ch === "/" && source[i + 1] === "/") {
      i += 2;
      while (i < source.length && source[i] !== "\n") i += 1;
      continue;
    }
    if (ch === '"') {
      i += 1;
      while (i < source.length) {
        if (source[i] === "\\") i += 2;
        else if (source[i++] === '"') break;
      }
      continue;
    }
    if (/[A-Za-z_]/.test(ch)) {
      const start = i++;
      while (i < source.length && /[A-Za-z0-9_]/.test(source[i])) i += 1;
      out.push({ text: source.slice(start, i), start });
      continue;
    }
    const pair = source.slice(i, i + 2);
    if (["=>", "->", "::"].includes(pair)) {
      out.push({ text: pair, start: i }); i += 2;
    } else {
      out.push({ text: ch, start: i }); i += 1;
    }
  }
  return out;
}

function balancedEnd(tokens, open, left, right) {
  let depth = 0;
  for (let i = open; i < tokens.length; i += 1) {
    if (tokens[i].text === left) depth += 1;
    else if (tokens[i].text === right && --depth === 0) return i;
  }
  assert.fail(`unterminated balanced ${left}${right} at token ${open}`);
}

function tokenText(source) {
  return vibeTokens(source).map((token) => token.text).join(" ");
}

// Parse only the OUTER match of one validator. Comments/strings are removed by
// vibeTokens, and commas/arrows count as arm separators only at balanced depth
// zero inside that match. Nested matches and constructor arguments stay local
// to their containing arm body/head.
function outerMatchArms(source, name) {
  const tokens = vibeTokens(functionBody(source, name));
  const matchAt = tokens.findIndex((token) => token.text === "match");
  assert.notEqual(matchAt, -1, `${name}: missing outer match`);
  const open = tokens.findIndex((token, i) => i > matchAt && token.text === "{");
  assert.notEqual(open, -1, `${name}: missing outer match body`);
  const close = balancedEnd(tokens, open, "{", "}");
  const arms = new Map();
  let i = open + 1;
  while (i < close) {
    while (i < close && tokens[i].text === ",") i += 1;
    if (i >= close) break;
    const headStart = i;
    let depth = 0;
    let arrow = -1;
    for (; i < close; i += 1) {
      const text = tokens[i].text;
      if (["(", "[", "{"].includes(text)) depth += 1;
      else if ([")", "]", "}"].includes(text)) depth -= 1;
      else if (text === "=>" && depth === 0) { arrow = i; break; }
    }
    assert.notEqual(arrow, -1, `${name}: unterminated arm head`);
    const head = tokens.slice(headStart, arrow).map((token) => token.text);
    const ctor = head[0];
    const bodyStart = arrow + 1;
    i = bodyStart;
    depth = 0;
    for (; i < close; i += 1) {
      const text = tokens[i].text;
      if (["(", "[", "{"].includes(text)) depth += 1;
      else if ([")", "]", "}"].includes(text)) depth -= 1;
      else if (text === "," && depth === 0) break;
    }
    assert.ok(!arms.has(ctor), `${name}: duplicate outer arm ${ctor}`);
    arms.set(ctor, {
      head,
      body: tokens.slice(bodyStart, i).map((token) => token.text),
    });
  }
  return arms;
}

function efnInventory(file, source) {
  const tokens = vibeTokens(source);
  const functions = [];
  for (let i = 0; i + 2 < tokens.length; i += 1) {
    if (tokens[i].text !== "fn" || !/^[A-Za-z_]/.test(tokens[i + 1].text)) continue;
    let body = i + 2;
    while (body < tokens.length && tokens[body].text !== "{") body += 1;
    assert.ok(body < tokens.length, `${file}:${tokens[i + 1].text}: missing body`);
    const end = balancedEnd(tokens, body, "{", "}");
    functions.push({ name: tokens[i + 1].text, body, end });
    i = end;
  }
  const sites = [];
  for (let i = 0; i + 1 < tokens.length; i += 1) {
    if (tokens[i].text !== "EFn" || tokens[i + 1].text !== "(") continue;
    const fn = functions.find((entry) => entry.body < i && i < entry.end);
    assert.ok(fn, `${file}: EFn site outside a function at byte ${tokens[i].start}`);
    const close = balancedEnd(tokens, i + 1, "(", ")");
    let depth = 0;
    let args = 1;
    const heads = [];
    let needHead = true;
    for (let j = i + 2; j < close; j += 1) {
      const text = tokens[j].text;
      if (needHead && !["(", "[", "{"].includes(text)) { heads.push(text); needHead = false; }
      if (["(", "[", "{"].includes(text)) depth += 1;
      else if ([")", "]", "}"].includes(text)) depth -= 1;
      else if (text === "," && depth === 0) { args += 1; needHead = true; }
    }
    assert.equal(args, 6, `${file}:${fn.name}: EFn must retain six balanced arguments`);
    sites.push({ file, fn: fn.name, shape: heads.join(",") });
    i = close;
  }
  return sites;
}

// Layout is the formatter's: a call whose labels push it past the width is
// wrapped (`starts = [\n  ]`), so a needle is compared with whitespace runs
// collapsed and an empty array closed up, on both sides.
function squash(text) {
  return text.replace(/\s+/g, " ").replace(/\[ \]/g, "[]");
}

function assertBody(source, name, required, forbidden = []) {
  const body = squash(functionBody(source, name));
  for (const needle of required) {
    assert.ok(body.includes(squash(needle)), `${name}: missing contextual call/text: ${needle}`);
  }
  for (const needle of forbidden) {
    assert.ok(!body.includes(squash(needle)), `${name}: legacy fallback is forbidden: ${needle}`);
  }
}

function assertContextual(source, name, required, forbidden = []) {
  const declaration = new RegExp(`(?:^|\\n)(?:export\\s+)?fn\\s+${regexEscape(name)}\\s*\\([^\\n]*context: Option\\[ParserBinderContext\\]`, "m");
  assert.match(source, declaration, `${name}: missing explicit untrusted context parameter`);
  assertBody(source, name, required, forbidden);
}

function assertNoneWrapper(source, name, exactDelegation) {
  const body = functionBody(source, name);
  assert.equal(normalize(body), normalize(exactDelegation), `${name}: wrapper must delegate exactly None`);
  assert.ok(!body.includes("Some(ParserBinderContext"), `${name}: compatibility wrapper must not mint context`);
}

test("balanced-token inventory classifies every production EFn site", () => {
  const files = new Map([
    ["expand_interp.vibe", expandInterpSource],
    ["parser.vibe", parserSource],
    ["parser_expr.vibe", exprSource],
    ["parser_expr_core.vibe", coreSource],
    ["parser_expr_dispatch.vibe", dispatchSource],
    ["parser_expr_primary.vibe", primarySource],
  ]);
  const expected = new Map([
    ["expand_interp.vibe:resolve_expr", [2, "slot-preserving reconstruction"]],
    ["parser.vibe:parse_impl_methods", [4, "deliberately ineligible"]],
    ["parser_expr.vibe:apply_generic_fn_annotation", [2, "slot-preserving reconstruction"]],
    ["parser_expr.vibe:apply_value_bracket_type_params", [3, "slot-preserving reconstruction"]],
    ["parser_expr.vibe:parse_fn_main_stmt", [1, "source-captured"]],
    ["parser_expr.vibe:parse_fn_wasm_body", [1, "source-captured"]],
    // ADR-0120 D3 (#3681): only pattern-reads whether a top-level `let`'s
    // initializer is a lambda, to keep its `_` slots; it rebuilds nothing.
    ["parser_expr.vibe:record_let_lambda_positional", [1, "deliberately ineligible"]],
    ["parser_expr.vibe:parse_fn_stmt_general", [1, "source-captured"]],
    ["parser_expr.vibe:lower_fn_decl_stmt_with_binder_context", [2, "slot-preserving reconstruction"]],
    // #3120: the ascription a parameter default's unwrap is spelled with. A
    // defaulted declaration marks binder capture ineligible
    // (parse_one_param_with_binder_context), so no row is captured for it.
    ["parser_expr.vibe:param_default_ascription", [1, "deliberately ineligible"]],
    ["parser_expr_core.vibe:parse_call_arg", [1, "source-captured"]],
    // ADR-0120 Phase 4: the value of a labeled argument, so `f = x -> body`
    // captures its binder from the source as an unlabeled `x -> body` does.
    ["parser_expr_core.vibe:parse_call_arg_value", [1, "source-captured"]],
    ["parser_expr_core.vibe:wrap_placeholder_arg", [1, "synthetic-captured"]],
    ["parser_expr_dispatch.vibe:ascribe_wrap", [1, "synthetic-captured"]],
    ["parser_expr_dispatch.vibe:distribute_local_fn_ann", [2, "slot-preserving reconstruction"]],
    ["parser_expr_dispatch.vibe:apply_local_let_tp", [2, "slot-preserving reconstruction"]],
    ["parser_expr_dispatch.vibe:apply_block_step", [1, "source-captured"]],
    ["parser_expr_dispatch.vibe:parse_impl_dispatch_in_source", [2, "source-captured"]],
    ["parser_expr_primary.vibe:map_expr_offsets", [2, "slot-preserving reconstruction"]],
    ["parser_expr_primary.vibe:desugar_loop_body", [1, "slot-preserving reconstruction"]],
    ["parser_expr_primary.vibe:parse_generic_fn_primary", [2, "source-captured"]],
    ["parser_expr_primary.vibe:parse_paren_lambda_primary", [9, "source-captured"]],
    // #2391 slice 2: the typed String-binop rewrite pass. tl_rewrite_expr
    // destructures and rebuilds EFn with every slot preserved (the binder
    // header is untouched; only the body is recursed into), and tl_scan_expr
    // only pattern-reads the body to decide whether a rebuild is needed.
    ["parser_expr_primary.vibe:tl_rewrite_expr", [2, "slot-preserving reconstruction"]],
    ["parser_expr_primary.vibe:tl_scan_expr", [1, "deliberately ineligible"]],
    // #3829 step 2: the read-only twin of map_expr_offsets only pattern-reads
    // the body's offsets; it builds no EFn.
    ["parser_expr_primary.vibe:collect_expr_offsets", [1, "deliberately ineligible"]],
  ]);
  const actual = new Map();
  for (const [file, source] of files) {
    for (const site of efnInventory(file, source)) {
      assert.ok(site.shape.length > 0, `${file}:${site.fn}: missing balanced argument shape`);
      const key = `${file}:${site.fn}`;
      actual.set(key, (actual.get(key) ?? 0) + 1);
    }
  }
  assert.deepEqual([...actual.keys()].sort(), [...expected.keys()].sort(), "new EFn functions require explicit classification");
  for (const [key, count] of actual) {
    const [expectedCount, classification] = expected.get(key);
    assert.equal(count, expectedCount, `${key}: constructor/pattern site inventory drift`);
    assert.ok(["source-captured", "synthetic-captured", "slot-preserving reconstruction", "deliberately ineligible"].includes(classification));
  }
});

test("ordinary parser entries retain binder capture without granting printed syntax", () => {
  assertNoneWrapper(parserSource, "parse_program", "parse_program_in_source(tokens, printed_formals = None)");
  assertNoneWrapper(parserSource, "parse_program_spans", "parse_program_spans_in_source(tokens = tokens, starts = starts, ends = ends, printed_formals = None)");
  assertNoneWrapper(parserSource, "parse_program_preserving_with_cfg", "parse_program_preserving_with_cfg_in_source(tokens, cfg_flags = cfg_flags, printed_formals = None)");
  assertNoneWrapper(parserSource, "parse_stmt_preserving_with_binder_context", "parse_stmt_preserving_in_source(tokens = tokens, starts = starts, pos = pos, context = context, printed_formals = None)");
  for (const [entry, core] of [
    ["parse_let_stmt_with_binder_context", "parse_let_stmt_in_source"],
    ["parse_fn_stmt_with_binder_context", "parse_fn_stmt_in_source"],
  ]) {
    assertNoneWrapper(exprSource, entry, `${core}(tokens = tokens, starts = starts, pos = pos, exported = exported, context = context, printed_formals = None)`);
  }
  assertNoneWrapper(dispatchSource, "parse_impl_dispatch_with_binder_context", "parse_impl_dispatch_in_source(tokens = tokens, starts = starts, pos = pos, mode = mode, parse_recur = parse_recur, context = context, printed_formals = None)");
});

test("B2 expression helper bodies carry context without private duplicate wrappers", () => {
  assertContextual(exprSource, "parse_let_type_params", [], ["parse_let_type_params_with_binder_context"]);
  assertContextual(exprSource, "parse_let_annotation", [
    "parse_let_type_params(tokens = tokens, pos = pos + 1, context = context, printed_formals = printed_formals)",
  ], ["parse_let_type_params_with_binder_context"]);
  assertContextual(exprSource, "parse_value_bracket_header", [
    "parse_let_type_params(tokens = tokens, pos = pos + 1, context = context, printed_formals = printed_formals)",
  ], ["parse_let_type_params_with_binder_context"]);
  assertContextual(exprSource, "parse_let_stmt_in_source", [
    "parse_binding_name_with_binder_context(tokens = tokens, pos = pos + 1, context = context)",
    "parse_binding_name_with_binder_context(tokens = tokens, pos = pos, context = context)",
    "parse_pattern_with_binder_context(tokens = tokens, pos = pos, context = context)",
    "parse_let_annotation(tokens = tokens, pos = name_next + 1, context = context, printed_formals = printed_formals)",
    "parse_value_bracket_header(tokens = tokens, pos = ep, context = context, printed_formals = printed_formals)",
    "parse_impl_in_source(tokens = tokens, starts = starts, pos = ep, mode = 0, context = context, printed_formals = printed_formals)",
    "parse_impl_in_source(tokens = tokens, starts = starts, pos = val_start_r, mode = 0, context = context, printed_formals = printed_formals)",
  ], [
    "parse_binding_name(tokens = tokens,",
    "parse_pattern(tokens,",
    "parse_impl(tokens = tokens,",
  ]);
  assertContextual(exprSource, "parse_fn_name", [
    "parse_binding_name_with_binder_context(tokens = tokens, pos = pos, context = context)",
  ], ["parse_binding_name(tokens = tokens,"]);
  // #3120: the `fn` parameter list (defaults included) threads the context
  // into each parameter and each default expression.
  assertContextual(exprSource, "parse_fn_param_list_with_defaults", [
    "parse_one_param_with_binder_context(tokens = tokens, pos = p, context = context)",
    "parse_impl_in_source(tokens = tokens, starts = starts, pos = pn + 1, mode = 0, context = context, printed_formals = printed_formals)",
  ], [
    "parse_param_list(tokens,",
    "parse_impl(tokens = tokens,",
  ]);
  assertContextual(exprSource, "parse_fn_signature_with_binder_context", [
    "parse_fn_name(tokens = tokens, pos = pos, context = context)",
    "parse_value_bracket_header(tokens = tokens, pos = name_next, context = context, printed_formals = printed_formals)",
    "parse_fn_param_list_with_defaults(tokens = tokens, starts = starts, pos = lp, context = context, printed_formals = printed_formals)",
    // Contract conditions get the token offsets on every parse, like the
    // body: a labeled call in a clause is placed by its offset.
    "parse_impl_in_source(tokens = tokens, starts = starts, pos = cp, mode = 0, context = context, printed_formals = printed_formals)",
  ], [
    "cond_starts",
    "parse_fn_name_with_binder_context",
    "parse_param_list(tokens,",
    "parse_impl(tokens = tokens,",
  ]);
  assertBody(exprSource, "parse_fn_signature", [
    "parse_fn_signature_with_binder_context(tokens = tokens, starts = no_starts, pos = pos, context = None, contract_rows = None, printed_formals = None)",
  ], ["Some(ParserBinderContext"]);
  assertContextual(exprSource, "parse_fn_main_stmt", [
    "parse_impl_in_source(tokens = tokens, starts = starts, pos = br, mode = mode_block, context = context, printed_formals = printed_formals)",
  ], ["parse_impl(tokens = tokens,"]);
  assertContextual(exprSource, "parse_fn_stmt_in_source", [
    "parse_fn_main_stmt(tokens = tokens, starts = starts, pos = pos, exported = exported, context = context, printed_formals = printed_formals)",
    "parse_fn_stmt_general(tokens = tokens, starts = starts, pos = pos, exported = exported, context = context, printed_formals = printed_formals)",
  ], [
    "parse_fn_main_stmt_with_binder_context",
    "parse_fn_stmt_general_with_binder_context",
  ]);
  assertContextual(exprSource, "parse_fn_stmt_general", [
    "parse_fn_signature_with_binder_context(tokens = tokens, starts = starts, pos = pos, context = context, contract_rows = contract_rows, printed_formals = printed_formals)",
    "parse_impl_in_source(tokens = tokens, starts = starts, pos = br, mode = mode_block, context = context, printed_formals = printed_formals)",
  ], [
    "parse_fn_signature(tokens = tokens,",
    "parse_impl(tokens = tokens,",
  ]);
});

test("B2 top-level helper bodies carry context and ordinary entries pass None", () => {
  assertContextual(parserSource, "parse_test_stmt", ["parse_impl_in_source(tokens = tokens, starts = starts, pos = br, mode = parser_mode_block, context = context, printed_formals = printed_formals)"], ["parse_impl(tokens = tokens,"]);
  assertContextual(parserSource, "parse_example_stmt", ["parse_impl_in_source(tokens = tokens, starts = starts, pos = br, mode = parser_mode_block, context = context, printed_formals = printed_formals)"], ["parse_impl(tokens = tokens,"]);
  assertContextual(parserSource, "parse_bench_stmt", ["parse_impl_in_source(tokens = tokens, starts = starts, pos = br, mode = parser_mode_block, context = context, printed_formals = printed_formals)"], ["parse_impl(tokens = tokens,"]);
  assertContextual(parserSource, "parse_import_items_rest", [
    "parse_import_item_with_binder_context(tokens = tokens, pos = pos + 1, context = context)",
    "parse_import_items_rest(tokens = tokens, pos = next, b = b, context = context)",
  ], ["parse_import_item(tokens,"]);
  assertContextual(parserSource, "parse_import_items", [
    "parse_import_item_with_binder_context(tokens = tokens, pos = pos, context = context)",
    "parse_import_items_rest(tokens = tokens, pos = next, b = b, context = context)",
  ], ["parse_import_item(tokens,"]);
  assertContextual(parserSource, "parse_qualified_import_tail", ["parse_import_items(tokens = tokens, pos = br, context = context)"], ["parse_import_items_with_binder_context"]);
  assertContextual(parserSource, "parse_import_path_tail", [
    "parse_qualified_import_tail(tokens = tokens, pos = bp + 2, path = path, mod_name = mod_name, context = context)",
    "parse_import_items(tokens = tokens, pos = br, context = context)",
  ], [
    "parse_qualified_import_tail_with_binder_context",
    "parse_import_items_with_binder_context",
  ]);
  assertContextual(parserSource, "parse_import_stmt", [
    "parse_import_path_tail(tokens = tokens, bp = bp, path = path, context = context)",
    "parse_import_path_tail(tokens = tokens, bp = pos + 1, path = name, context = context)",
  ], ["parse_import_path_tail_with_binder_context"]);
  assertContextual(parserSource, "parse_toplevel_struct_fields_rest", [
    "parse_struct_field_with_binder_context(tokens = tokens, pos = pos + 1, context = context)",
    "parse_toplevel_struct_fields_rest(tokens = tokens, pos = next, b = b, mb = mb, context = context)",
  ], ["parse_struct_field(tokens,"]);
  assertContextual(parserSource, "parse_toplevel_struct_fields", [
    "parse_struct_field_with_binder_context(tokens = tokens, pos = pos, context = context)",
    "parse_toplevel_struct_fields_rest(tokens = tokens, pos = next, b = b, mb = mb, context = context)",
  ], ["parse_struct_field(tokens,"]);
  assertContextual(parserSource, "parse_toplevel_struct_stmt", [
    "parse_tparam_names_in_source(tokens = tokens, pos = pos + 1, context = context, printed_formals = printed_formals)",
    "parse_toplevel_struct_fields(tokens = tokens, pos = br, context = context)",
  ], ["parse_tparam_names(tokens,"]);
  assertContextual(parserSource, "parse_effectset_stmt", ["parse_binding_name_with_binder_context(tokens = tokens, pos = pos, context = context)"], ["parse_binding_name(tokens = tokens,"]);

  // Intentional allowlist: the resource kind after ':' is a reference, not a
  // binder. Legacy parse_binding_name is allowed only at that exact call.
  assertContextual(parserSource, "parse_resource_stmt", ["let (kind, end) = parse_binding_name(tokens = tokens, pos = cp)"], ["parse_binding_name(tokens, pos)"]);

  assertContextual(parserSource, "parse_export_stmt", [
    "parse_let_stmt_in_source(tokens = tokens, starts = starts, pos = pos + 1, exported = true, context = context, printed_formals = printed_formals)",
    "parse_enum_stmt_in_source(tokens = tokens, pos = pos + 1, exported = true, context = context, printed_formals = printed_formals)",
    "parse_suberror_stmt_with_binder_context(tokens = tokens, pos = pos + 1, exported = true, context = context)",
    "parse_toplevel_struct_stmt(tokens = tokens, pos = pos + 1, exported = true, context = context, printed_formals = printed_formals)",
    "parse_fn_stmt_in_source(tokens = tokens, starts = starts, pos = pos + 1, exported = true, context = context, printed_formals = printed_formals)",
    "parse_effect_stmt_in_source(tokens = tokens, pos = pos + 1, exported = true, context = context, printed_formals = printed_formals)",
    "parse_effectset_stmt(tokens = tokens, pos = pos + 1, exported = true, context = context)",
    "parse_type_alias_stmt_in_source(tokens = tokens, pos = pos + 1, exported = true, context = context, printed_formals = printed_formals)",
    "parse_trait_stmt_in_source(tokens = tokens, pos = pos + 1, exported = true, context = context, printed_formals = printed_formals)",
    "parse_effect_stmt_owned_in_source(tokens = tokens, pos = pos + 2, exported = true, context = context, owner = HostProvided, printed_formals = printed_formals)",
    "parse_import_items(tokens = tokens, pos = br, context = None)",
  ], [
    "parse_let_stmt(tokens,",
    "parse_fn_stmt(tokens,",
    "parse_enum_stmt(tokens,",
    "parse_suberror_stmt(tokens,",
    "parse_effect_stmt(tokens,",
    "parse_type_alias_stmt(tokens,",
    "parse_trait_stmt(tokens,",
    "parse_import_items(tokens = tokens, pos = br, context = context)",
  ]);
  assert.equal((functionBody(parserSource, "parse_export_stmt").match(/parse_import_items\(tokens = tokens, pos = br, context = None\)/g) ?? []).length, 2, "both relative re-export path forms must suppress local binder capture");
  assertContextual(parserSource, "parse_percent_symbol_name", [], ["parse_percent_symbol_name_with_binder_context"]);
  assertContextual(parserSource, "parse_extern_let_stmt", ['parse_percent_symbol_name(tokens = tokens, pos = lp, label = "extern symbol name", context = context)'], ["parse_percent_symbol_name_with_binder_context"]);

  assertContextual(parserSource, "parse_stmt_preserving_in_source", [
    "TLet => parse_let_stmt_in_source",
    "_ => parse_export_stmt(tokens = tokens, starts = starts, pos = pos + 1, context = context, printed_formals = printed_formals)",
    "TImport => parse_import_stmt(tokens = tokens, pos = pos + 1, context = context)",
    "TTest => parse_test_stmt(tokens = tokens, starts = starts, pos = pos + 1, context = context, printed_formals = printed_formals)",
    "TExample => parse_example_stmt(tokens = tokens, starts = starts, pos = pos + 1, context = context, printed_formals = printed_formals)",
    "TBench => parse_bench_stmt(tokens = tokens, starts = starts, pos = pos + 1, context = context, printed_formals = printed_formals)",
    "TFn => parse_fn_stmt_in_source",
    "TEnum => parse_enum_stmt_in_source",
    "TSuberror => parse_suberror_stmt_with_binder_context",
    "TStruct => parse_toplevel_struct_stmt(tokens = tokens, pos = pos + 1, exported = false, context = context, printed_formals = printed_formals)",
    "TType => parse_type_alias_stmt_in_source",
    "TTrait => parse_trait_stmt_in_source",
    '"effect" => parse_effect_stmt_in_source',
    '"effectset" => parse_effectset_stmt(tokens = tokens, pos = pos + 1, exported = false, context = context)',
    '"resource" => parse_resource_stmt(tokens = tokens, pos = pos + 1, context = context)',
    // ADR-0124 (#2656): `extern effect` and `extern let` both keep the context.
    '"extern" => if is_extern_effect_head(tokens = tokens, pos = pos + 1) { parse_effect_stmt_owned_in_source(tokens = tokens, pos = pos + 2, exported = false, context = context, owner = HostProvided, printed_formals = printed_formals) } else { parse_extern_let_stmt(tokens = tokens, pos = pos + 1, context = context) }',
  ], [
    "parse_let_stmt(tokens,",
    "parse_export_stmt(tokens, starts, pos + 1)",
    "parse_import_stmt(tokens, pos + 1)",
    "parse_test_stmt(tokens, starts, pos + 1)",
    "parse_fn_stmt(tokens,",
    "parse_suberror_stmt(tokens,",
    "parse_type_alias_stmt(tokens,",
    "parse_trait_stmt(tokens,",
    "parse_effect_stmt(tokens,",
    "parse_impl(tokens = tokens,",
  ]);
  assertNoneWrapper(parserSource, "parse_stmt_preserving", "parse_stmt_preserving_with_binder_context(tokens = tokens, starts = starts, pos = pos, context = None)");
  assertContextual(parserSource, "parse_stmt_with_binder_context", ["parse_stmt_preserving_with_binder_context(tokens = tokens, starts = starts, pos = pos, context = context)"], ["parse_stmt_preserving(tokens = tokens,"]);

  // A method body gets the token offsets on every parse, like any other
  // body: a labeled call in it is placed by its offset.
  assertContextual(parserSource, "parse_impl_methods", [
    "let method_starts = starts",
    "parse_impl_in_source(tokens = tokens, starts = method_starts, pos = p + 1, mode = 0, context = context, printed_formals = printed_formals)",
  ], [
    "Some(_) => starts,",
    "parse_expr(tokens,",
    "parse_impl(tokens = tokens,",
  ]);
  // #2948: the located preserving parse splits its loop into two helpers --
  // the `#cfg` directive and the top-level statement -- and both are ordinary
  // entries too.
  // Each hands an impl block the offsets it parses its other statements with.
  assertBody(parserSource, "preserving_cfg_directive", ["parse_impl_methods(tokens = tokens, starts = starts, pos = hp_d, simpl = simpl_d, context = None, printed_formals = None)"], ["parse_impl_methods(tokens = tokens, starts = [], pos = hp_d", "parse_impl_methods(tokens, [], hp_d, simpl_d, context)"]);
  assertBody(parserSource, "parse_preserving_top_stmt", ["parse_impl_methods(tokens = tokens, starts = starts, pos = hp, simpl = simpl, context = None, printed_formals = None)"], ["parse_impl_methods(tokens = tokens, starts = [], pos = hp", "parse_impl_methods(tokens, [], hp, simpl, context)"]);
  assert.equal(normalize(functionBody(parserSource, "parse_program_preserving")), normalize("parse_program_preserving_with_cfg(tokens, cfg_flags = cfg_ambient_flags)"), "legacy preserving entry must delegate exactly to the flag-only core");
  // The tokens-only core has no offsets to hand anything; the recovering
  // parse has them and hands them to impl blocks as to every statement.
  assertBody(parserSource, "parse_program_preserving_with_cfg_in_source", [
    "parse_impl_methods(tokens = tokens, starts = [], pos = hp_d, simpl = simpl_d, context = None, printed_formals = printed_formals)",
    "parse_impl_methods(tokens = tokens, starts = [], pos = hp, simpl = simpl, context = None, printed_formals = printed_formals)",
  ], [
    "parse_impl_methods(tokens, [], hp_d, simpl_d, context)",
    "parse_impl_methods(tokens, [], hp, simpl, context)",
  ]);
  assert.equal(normalize(functionBody(parserSource, "parse_program_recovering")), normalize("parse_program_recovering_with_cfg(tokens = tokens, starts = starts, source = source, cfg_flags = cfg_ambient_flags)"));
  assertBody(parserSource, "parse_program_recovering_with_cfg", [
    "cfg_scan_enabled(tokens = tokens, cfg_flags = cfg_flags)",
    "parse_impl_methods(tokens = tokens, starts = starts, pos = hp_d, simpl = simpl_d, context = None, printed_formals = None)",
    "parse_impl_methods(tokens = tokens, starts = starts, pos = hp, simpl = simpl, context = None, printed_formals = None)",
  ], [
    "parse_impl_methods(tokens = tokens, starts = [], pos = hp",
    "parse_impl_methods(tokens, [], hp_d, simpl_d, context)",
    "parse_impl_methods(tokens, [], hp, simpl, context)",
  ]);
  assert.equal(normalize(functionBody(parserSource, "parse_program_preserving_located")), normalize("parse_program_preserving_impl(tokens = tokens, starts = starts, source = source, located = true, cfg_flags = cfg_ambient_flags)"));
  assert.equal(normalize(functionBody(parserSource, "parse_program_preserving_located_with_cfg")), normalize("parse_program_preserving_impl(tokens = tokens, starts = starts, source = source, located = true, cfg_flags = cfg_flags)"));
  assert.equal(normalize(functionBody(parserSource, "parse_program_with_cfg")), normalize("attach_qualified_pattern_refs(expand_top_level_pattern_lets(lower_fn_decl_stmts(parse_program_preserving_with_cfg(tokens, cfg_flags = cfg_flags))))"));

  assertContextual(parserSource, "parse_program_located_with_context_impl", [
    "parse_impl_stmt_dispatch_with_binder_context(tokens = tokens, pos = dnext + 1, context = context)",
    "parse_impl_methods(tokens = tokens, starts = starts, pos = hp_d, simpl = simpl_d, context = context, printed_formals = None)",
    "parse_impl_stmt_dispatch_with_binder_context(tokens = tokens, pos = pos + 1, context = context)",
    "parse_impl_methods(tokens = tokens, starts = starts, pos = hp, simpl = simpl, context = context, printed_formals = None)",
    "parse_stmt_with_binder_context(tokens = tokens, starts = starts, pos = dnext, context = context)",
    "parse_stmt_with_binder_context(tokens = tokens, starts = starts, pos = pos, context = context)",
  ], [
    "parse_impl_stmt_dispatch(tokens = tokens,",
    "parse_impl_methods(tokens, starts, hp_d, simpl_d)",
    "parse_impl_methods(tokens, starts, hp, simpl)",
    "parse_stmt(tokens = tokens,",
  ]);

  // #1953: explicit flags do not grant binder authority or read ambient flags.
  assertNoneWrapper(parserSource, "parse_program_located_with_cfg", "parse_program_located_with_context_impl(tokens = tokens, starts = starts, source = source, context = None, cfg_flags = cfg_flags).0");
  assertNoneWrapper(parserSource, "parse_program_located", "parse_program_located_with_context_impl(tokens = tokens, starts = starts, source = source, context = None, cfg_flags = cfg_ambient_flags).0");
  assertContextual(parserSource, "parse_program_located_with_untrusted_binder_context", ["parse_program_located_with_context_impl(tokens = tokens, starts = starts, source = source, context = context, cfg_flags = cfg_ambient_flags)"], ["ParserBinderContext::{"]);
  // Compatibility entry remains authority-free; only the source-owning entry
  // may mint a context with exact start/end tables.
  assertBody(parserSource, "parse_program_located_with_binder_context", ["parse_program_located_with_context_impl(tokens = tokens, starts = starts, source = source, context = None, cfg_flags = cfg_ambient_flags).0"], ["Some(ParserBinderContext::{", "binder_capture_context"]);
});

test("atomic binder authority is source-owned, validated, fail-closed, and bundled", () => {
  assertBody(binderAuthoritySource, "parse_source_located_with_binder_authority", [
    "lex_with_offsets(source)",
    "binder_capture_context(starts = starts, ends = ends)",
    "parse_program_located_with_untrusted_binder_context(tokens = tokens, starts = starts, source = source, context = Some(context))",
    "binder_capture_is_eligible(context)",
    "build_program_binder_authority(program = program, rows = rows, source = source)",
    "LocatedProgramBinderAuthority::{",
    "binders: rows",
    "nodes",
  ], ["tokens: Array[Token]", "context: Option[ParserBinderContext]"]);
  assertBody(binderContextSource, "binder_capture_source", [
    "Array::get(starts, at = first_token)",
    "Array::get(ends, at = last_token)",
  ]);
  assertBody(binderContextSource, "binder_capture_swap_segments", [
    "binder_capture_take_from(context = context, mark = start)",
    "Array::slice(all, start = cut, end = Array::length(all))",
    "Array::slice(all, start = 0, end = cut)",
  ]);
  assertBody(binderContextSource, "binder_capture_discard_segment", [
    "start < 0 || end < start || end > length",
    "Array::set(c.rows, at = i - removed, value = Array::get(c.rows, at = i))",
    "Array::truncate(c.rows, length = length - removed)",
    "None => ()",
  ], ["Array::slice", "SourceToken", "Synthetic"]);
  assertBody(binderAuthoritySource, "parse_source_located_with_binder_authority", [
    "binder_capture_context(starts = starts, ends = ends)",
  ]);
  assertBody(binderAuthoritySource, "validate_program_binder_rows", [
    "build_program_binder_authority(program = program, rows = rows, source = source)",
    "Some(_) => true",
    "None => false",
  ]);
  assertBody(binderAuthoritySource, "build_program_binder_authority", [
    "next == Array::length(rows)",
    "ArrayBuilder::push(nodes, value = result.0)",
  ]);
  assert.match(parserContract, /opaque type LocatedProgramBinderAuthority/);
  assert.match(parserContract, /fn parse_source_located_with_binder_authority\(_ source: String\)/);
  assert.match(compilerManifest, /parser_binder_authority\.vibe/);
  // The opt-in grep parse owns token extents but returns only syntax. It must
  // not publish binder authority, and no ordinary parse entry may acquire this
  // lexing path. The ordinary None wrappers are pinned separately above.
  assert.equal(normalize(functionBody(parserSource, "parse_source_with_ranges")), normalize("parse_source_with_ranges_for_cfg(source, cfg_flags = cfg_ambient_flags)"));
  const toolingBody = functionBody(parserSource, "parse_source_with_ranges_for_cfg");
  assert.match(parserSource, /export fn parse_source_with_ranges\(_ source: String\) -> Array\[Stmt\] with Exception/);
  assertBody(parserSource, "parse_source_with_ranges_for_cfg", [
    "lex_with_offsets(source)",
    "source_expr_context(starts = starts, ends = ends)",
    "parse_program_located_with_context_impl(tokens = tokens, starts = starts, source = source, context = Some(context), cfg_flags = cfg_flags).0",
  ], ["LocatedProgramBinderAuthority", "build_program_binder_authority", "binder_capture_is_eligible"]);
  assert.equal((toolingBody.match(/lex_with_offsets\(source\)/g) ?? []).length, 1);
  const prunerBody = functionBody(parserSource, "parse_printed_module_source");
  assertBody(parserSource, "parse_printed_module_source", [
    "let syntax = Some(PrintedModuleSyntax::{})",
    "parse_program_spans_in_source(tokens = tokens, starts = starts, ends = ends, printed_formals = syntax)",
    "parse_program_in_source(tokens, printed_formals = syntax)",
  ], ["LocatedProgramBinderAuthority", "build_program_binder_authority", "binder_capture_context"]);
  assert.equal((prunerBody.match(/lex_with_offsets\(source\)/g) ?? []).length, 1);
  assert.equal((parserSource.match(/lex_with_offsets\(source\)/g) ?? []).length, 2, "only syntax-only tooling and module pruning lex source in the ordinary parser module");
  assert.equal((binderAuthoritySource.match(/lex_with_offsets\(source\)/g) ?? []).length, 1, "only source-owning authority entry lexes source with exact offsets");
  const storedBlock = binderAuthoritySource.slice(
    binderAuthoritySource.indexOf("enum StoredBinderAuthority"),
    binderAuthoritySource.indexOf("/// Atomically produced exact-source parse result"),
  );
  const aggregateBlock = binderAuthoritySource.slice(
    binderAuthoritySource.indexOf("export struct LocatedProgramBinderAuthority"),
    binderAuthoritySource.indexOf("//# Data accessors"),
  );
  assert.ok(aggregateBlock.includes("nodes: StoredBinderAuthority"), "aggregate must retain the private persistent topology");
  assert.ok(!vibeTokens(storedBlock).some((token) => token.text === "Array"), "no mutable Array may be reachable from stored node topology");
  assertBody(binderAuthoritySource, "located_program_binder_authority_nodes", [
    "append_materialized_nodes(stored = authority.nodes, out = out)",
    "ArrayBuilder::freeze(out)",
  ], ["Array::slice"]);
  for (const leafAccessor of ["binder_authority_node_kind", "binder_authority_node_slots", "binder_authority_node_children"]) {
    assert.ok(!functionBody(binderAuthoritySource, leafAccessor).includes("materialize_authority_node"), `${leafAccessor}: forged cycles must not trigger recursive copying`);
  }
});

function authoritySpec(kind, build, roles = [], order = []) {
  return { kind, build: Array.isArray(build) ? build : [build], roles, order };
}

const authorityArmSpecs = {
  validate_pattern: {
    PBind: authoritySpec("AuthorityPatBind", "authority_node(kind = AuthorityPatBind, slots = [result.0], children = no_nodes())", ["PatternBinder"]),
    PCtor: authoritySpec("AuthorityPatCtor", "authority_node(kind = AuthorityPatCtor, slots = no_slots(), children = result.0)", [], ["validate_patterns(pats = args, rows = rows, source = source, at = at)"]),
    PTuple: authoritySpec("AuthorityPatTuple", "authority_node(kind = AuthorityPatTuple, slots = no_slots(), children = result.0)", [], ["validate_patterns(pats = args, rows = rows, source = source, at = at)"]),
    PStruct: authoritySpec("AuthorityPatStruct", "authority_node(kind = AuthorityPatStruct, slots = no_slots(), children = ArrayBuilder::freeze(children))", [], ["for field in fields", "validate_pattern(pat = field.1, rows = rows, source = source, at = next)", "ArrayBuilder::push(children, value = result.0)"]),
    PWild: authoritySpec("AuthorityPatWild", "leaf(AuthorityPatWild)"),
    PInt: authoritySpec("AuthorityPatInt", "leaf(AuthorityPatInt)"),
    PFloat: authoritySpec("AuthorityPatFloat", "leaf(AuthorityPatFloat)"),
    PString: authoritySpec("AuthorityPatString", "leaf(AuthorityPatString)"),
    PBool: authoritySpec("AuthorityPatBool", "leaf(AuthorityPatBool)"),
  },
  validate_expr: {
    ELet: authoritySpec("AuthorityExprLet", "authority_node(kind = AuthorityExprLet, slots = [slot.0], children = two_nodes(first = v.0, second = b.0))", ["ExpressionLetBinder"]),
    ELetRec: authoritySpec("AuthorityExprLetRec", "authority_node(kind = AuthorityExprLetRec, slots = [slot.0], children = two_nodes(first = v.0, second = b.0))", ["ExpressionLetRecBinder"]),
    ELetMut: authoritySpec("AuthorityExprLetMut", "authority_node(kind = AuthorityExprLetMut, slots = [slot.0], children = two_nodes(first = v.0, second = b.0))", ["ExpressionLetMutBinder"]),
    EMatch: authoritySpec("AuthorityExprMatch", "authority_node(kind = AuthorityExprMatch, slots = no_slots(), children = ArrayBuilder::freeze(children))", [], ["validate_expr(expr = scrutinee, rows = rows, source = source, at = at)", "validate_arms(arms = arms, rows = rows, source = source, at = s.1)", "ArrayBuilder::push(children, value = s.0)", "for child in a.0", "ArrayBuilder::push(children, value = child)"]),
    EHandle: authoritySpec("AuthorityExprHandle", "authority_node(kind = AuthorityExprHandle, slots = no_slots(), children = ArrayBuilder::freeze(children))", [], ["validate_expr(expr = body, rows = rows, source = source, at = at)", "validate_arms(arms = arms, rows = rows, source = source, at = b.1)", "ArrayBuilder::push(children, value = b.0)", "for child in a.0", "ArrayBuilder::push(children, value = child)"]),
    EFn: authoritySpec("AuthorityExprFn", "authority_node(kind = AuthorityExprFn, slots = ArrayBuilder::freeze(slots), children = one_node(result.0))", ["ExpressionFunctionTypeParameterBinder", "ExpressionFunctionParameterBinder"], ["for name in type_params", "for param in params", "validate_expr(expr = body, rows = rows, source = source, at = next)"]),
    EForIn: authoritySpec("AuthorityExprForIn", "authority_node(kind = AuthorityExprForIn, slots = ArrayBuilder::freeze(slots), children = two_nodes(first = i.0, second = b.0))", ["ExpressionForValueBinder", "ExpressionForIndexBinder"], ["validate_expr(expr = iter, rows = rows, source = source, at = next)", "validate_expr(expr = body, rows = rows, source = source, at = i.1)"]),
    ETuple: authoritySpec("AuthorityExprTuple", "authority_node(kind = AuthorityExprTuple, slots = no_slots(), children = result.0)", [], ["validate_exprs(exprs = items, rows = rows, source = source, at = at)"]),
    EArray: authoritySpec("AuthorityExprArray", "authority_node(kind = AuthorityExprArray, slots = no_slots(), children = result.0)", [], ["validate_exprs(exprs = items, rows = rows, source = source, at = at)"]),
    ERecord: authoritySpec("AuthorityExprRecord", "authority_node(kind = AuthorityExprRecord, slots = no_slots(), children = result.0)", [], ["validate_named_exprs(items = fields, rows = rows, source = source, at = at)"]),
    EIf: authoritySpec("AuthorityExprIf", "authority_node(kind = AuthorityExprIf, slots = no_slots(), children = [c.0, y.0, n.0])", [], ["validate_expr(expr = cond, rows = rows, source = source, at = at)", "validate_expr(expr = yes, rows = rows, source = source, at = c.1)", "validate_expr(expr = no, rows = rows, source = source, at = y.1)"]),
    EAssign: authoritySpec("AuthorityExprAssign", "authority_node(kind = AuthorityExprAssign, slots = no_slots(), children = two_nodes(first = v.0, second = b.0))"),
    EAssignOp: authoritySpec("AuthorityExprAssignOp", "authority_node(kind = AuthorityExprAssignOp, slots = no_slots(), children = two_nodes(first = v.0, second = b.0))"),
    ESeq: authoritySpec("AuthorityExprSeq", "authority_node(kind = AuthorityExprSeq, slots = no_slots(), children = two_nodes(first = f.0, second = s.0))"),
    EWhile: authoritySpec("AuthorityExprWhile", "authority_node(kind = AuthorityExprWhile, slots = no_slots(), children = two_nodes(first = c.0, second = b.0))"),
    ECall: authoritySpec("AuthorityExprCall", "authority_node(kind = AuthorityExprCall, slots = no_slots(), children = ArrayBuilder::freeze(children))", [], ["validate_expr(expr = callee, rows = rows, source = source, at = at)", "ArrayBuilder::push(children, value = c.0)", "for child in a.0", "ArrayBuilder::push(children, value = child)"]),
    EBinOp: authoritySpec("AuthorityExprBinOp", "authority_node(kind = AuthorityExprBinOp, slots = no_slots(), children = two_nodes(first = l.0, second = r.0))"),
    EUnaryOp: authoritySpec("AuthorityExprUnaryOp", "authority_node(kind = AuthorityExprUnaryOp, slots = no_slots(), children = one_node(result.0))"),
    EDot: authoritySpec("AuthorityExprDot", "authority_node(kind = AuthorityExprDot, slots = no_slots(), children = one_node(result.0))"),
    ELabeledArg: authoritySpec("AuthorityExprLabeledArg", "authority_node(kind = AuthorityExprLabeledArg, slots = no_slots(), children = one_node(result.0))"),
    EReturn: authoritySpec("AuthorityExprReturn", "authority_node(kind = AuthorityExprReturn, slots = no_slots(), children = one_node(result.0))"),
    EBreak: authoritySpec("AuthorityExprBreak", ["authority_node(kind = AuthorityExprBreak, slots = no_slots(), children = one_node(result.0))", "leaf(AuthorityExprBreak)"]),
    EContinue: authoritySpec("AuthorityExprContinue", "authority_node(kind = AuthorityExprContinue, slots = no_slots(), children = result.0)", [], ["validate_exprs(exprs = values, rows = rows, source = source, at = at)"]),
    EMap: authoritySpec("AuthorityExprMap", "authority_node(kind = AuthorityExprMap, slots = no_slots(), children = result.0)", [], ["validate_named_exprs(items = items, rows = rows, source = source, at = at)"]),
    ESpread: authoritySpec("AuthorityExprSpread", "authority_node(kind = AuthorityExprSpread, slots = no_slots(), children = one_node(result.0))"),
    EInt: authoritySpec("AuthorityExprInt", "leaf(AuthorityExprInt)"),
    EFloat: authoritySpec("AuthorityExprFloat", "leaf(AuthorityExprFloat)"),
    EString: authoritySpec("AuthorityExprString", "leaf(AuthorityExprString)"),
    EBool: authoritySpec("AuthorityExprBool", "leaf(AuthorityExprBool)"),
    EIdent: authoritySpec("AuthorityExprIdent", "leaf(AuthorityExprIdent)"),
    EStringInterp: authoritySpec("AuthorityExprStringInterp", "leaf(AuthorityExprStringInterp)"),
    EUnit: authoritySpec("AuthorityExprUnit", "leaf(AuthorityExprUnit)"),
  },
  validate_stmt: {
    SLet: authoritySpec("AuthorityStmtLet", "authority_node(kind = AuthorityStmtLet, slots = [slot.0], children = one_node(expr.0))", ["StatementLetBinder"]),
    SLetMut: authoritySpec("AuthorityStmtLetMut", "authority_node(kind = AuthorityStmtLetMut, slots = [slot.0], children = one_node(expr.0))", ["StatementLetMutBinder"]),
    SExternLet: authoritySpec("AuthorityStmtExternLet", "authority_node(kind = AuthorityStmtExternLet, slots = [slot.0], children = no_nodes())", ["StatementExternBinder"]),
    SImport: authoritySpec("AuthorityStmtImport", "authority_node(kind = AuthorityStmtImport, slots = ArrayBuilder::freeze(slots), children = no_nodes())", ["StatementImportBinder"], ["for item in items", "ArrayBuilder::push(slots, value = slot.0)"]),
    SAliasDecl: authoritySpec("AuthorityStmtAliasDecl", "authority_node(kind = AuthorityStmtAliasDecl, slots = [slot.0], children = no_nodes())", ["StatementAliasBinder"]),
    STypeAlias: authoritySpec("AuthorityStmtTypeAlias", "authority_node(kind = AuthorityStmtTypeAlias, slots = ArrayBuilder::freeze(slots), children = no_nodes())", ["StatementTypeBinder", "StatementTypeParameterBinder"], ["ArrayBuilder::push(slots, value = first.0)", "for param in params", "ArrayBuilder::push(slots, value = slot.0)"]),
    SEffectSet: authoritySpec("AuthorityStmtEffectSet", "authority_node(kind = AuthorityStmtEffectSet, slots = [slot.0], children = no_nodes())", ["StatementEffectSetBinder"]),
    SResource: authoritySpec("AuthorityStmtResource", "authority_node(kind = AuthorityStmtResource, slots = [slot.0], children = no_nodes())", ["StatementResourceBinder"]),
    STest: authoritySpec("AuthorityStmtTest", "authority_node(kind = AuthorityStmtTest, slots = no_slots(), children = one_node(expr.0))"),
    SBench: authoritySpec("AuthorityStmtBench", "authority_node(kind = AuthorityStmtBench, slots = no_slots(), children = one_node(expr.0))"),
    SExample: authoritySpec("AuthorityStmtExample", "authority_node(kind = AuthorityStmtExample, slots = no_slots(), children = one_node(expr.0))"),
    SExpr: authoritySpec("AuthorityStmtExpr", "authority_node(kind = AuthorityStmtExpr, slots = no_slots(), children = one_node(expr.0))"),
    SExport: authoritySpec("AuthorityStmtExport", "leaf(AuthorityStmtExport)"),
    SReExport: authoritySpec("AuthorityStmtReExport", "leaf(AuthorityStmtReExport)"),
    SQualifiedPatternRefs: authoritySpec("AuthorityStmtQualifiedPatternRefs", "leaf(AuthorityStmtQualifiedPatternRefs)"),
    STestEffectRows: authoritySpec("AuthorityStmtTestEffectRows", "leaf(AuthorityStmtTestEffectRows)"),
    SPositionalParams: authoritySpec("AuthorityStmtPositionalParams", "leaf(AuthorityStmtPositionalParams)"),
  },
};

const semanticRoles = tokenText(binderAuthoritySource.slice(
  binderAuthoritySource.indexOf("export enum BinderSemanticRole"),
  binderAuthoritySource.indexOf("export struct BinderAuthoritySlot"),
)).split(" ").filter((token) => token.endsWith("Binder"));

function assertAuthorityArmStructure(source) {
  const declaredKinds = vibeTokens(source.slice(
    source.indexOf("export enum BinderAuthorityNodeKind"),
    source.indexOf("export enum BinderSemanticRole"),
  )).map((token) => token.text).filter((text) => text.startsWith("Authority"));
  const expectedKinds = Object.values(authorityArmSpecs).flatMap((specs) => Object.values(specs).map((spec) => spec.kind));
  assert.deepEqual([...declaredKinds].sort(), [...expectedKinds].sort(), "closed kind enum must exactly match supported arms");

  for (const [fn, specs] of Object.entries(authorityArmSpecs)) {
    const arms = outerMatchArms(source, fn);
    const unsupported = fn === "validate_pattern" ? { POr: "None" } : fn === "validate_expr" ? { ELoop: "None" } : { _: "None" };
    assert.deepEqual([...arms.keys()].sort(), [...Object.keys(specs), ...Object.keys(unsupported)].sort(), `${fn}: outer arm inventory drift`);
    for (const [ctor, spec] of Object.entries(specs)) {
      const body = arms.get(ctor).body;
      const canonical = body.join(" ");
      const kinds = body.filter((token) => token.startsWith("Authority"));
      assert.deepEqual(kinds, Array(spec.build.length).fill(spec.kind), `${fn}:${ctor}: arm-local kind association`);
      const roles = body.filter((token) => semanticRoles.includes(token));
      assert.deepEqual(roles, spec.roles, `${fn}:${ctor}: arm-local semantic roles`);
      const constructionCalls = body.filter((token) => token === "authority_node" || token === "leaf").length;
      assert.equal(constructionCalls, spec.build.length, `${fn}:${ctor}: exact construction count`);
      for (const build of spec.build) assert.ok(canonical.includes(tokenText(build)), `${fn}:${ctor}: missing exact child/slot construction ${build}`);
      let previous = -1;
      for (const ordered of spec.order) {
        const at = canonical.indexOf(tokenText(ordered), previous + 1);
        assert.ok(at > previous, `${fn}:${ctor}: missing/out-of-order ${ordered}`);
        previous = at;
      }
    }
    for (const [ctor, exact] of Object.entries(unsupported)) assert.equal(arms.get(ctor).body.join(" "), exact, `${fn}:${ctor}: unsupported arm must be locally None`);
  }
}

test("balanced arm-local authority oracle proves exact kind, roles, and ordered children", () => {
  assertAuthorityArmStructure(binderAuthoritySource);
});

test("arm-local authority oracle rejects wrong kinds, missing children, and swapped roles", () => {
  const swappedKinds = binderAuthoritySource
    .replace("EInt(_) => Some((leaf(AuthorityExprInt)", "EInt(_) => Some((leaf(AuthorityExprFloat)")
    .replace("EFloat(_) => Some((leaf(AuthorityExprFloat)", "EFloat(_) => Some((leaf(AuthorityExprInt)");
  assert.throws(() => assertAuthorityArmStructure(swappedKinds), /validate_expr:E(Int|Float): arm-local kind association/);
  const omittedLetBody = binderAuthoritySource.replace("two_nodes(first = v.0, second = b.0)", "one_node(v.0)");
  assert.throws(() => assertAuthorityArmStructure(omittedLetBody), /validate_expr:ELet: missing exact child\/slot construction/);
  const swappedRole = binderAuthoritySource.replace("validate_slot(name = name, role = ExpressionLetBinder, rows", "validate_slot(name = name, role = ExpressionLetRecBinder, rows");
  assert.throws(() => assertAuthorityArmStructure(swappedRole), /validate_expr:ELet: arm-local semantic roles/);
});

test("malformed binder context failures use guarded poison and fixed append bounds", () => {
  assertBody(binderContextSource, "binder_capture_poison", [
    "Array::length(context.eligible) == 1",
    "Array::set(context.eligible, at = 0, value = false)",
  ]);
  assertBody(binderContextSource, "binder_capture_shape_is_valid", [
    "Array::length(context.eligible) != 1",
    "Array::length(context.ends_stack) != depth",
    "Array::length(context.bases) != depth",
    "Array::length(starts) != Array::length(ends)",
  ]);
  for (const helper of [
    "binder_capture_source",
    "binder_capture_insert_synthetic_at",
    "binder_capture_swap_segments",
    "binder_capture_discard_segment",
    "binder_capture_discard_from",
    "binder_capture_take_from",
    "binder_capture_rename_first_synthetic",
    "binder_capture_push_fragment",
    "binder_capture_pop_fragment",
    "binder_capture_mark_ineligible",
  ]) {
    assertBody(binderContextSource, helper, ["binder_capture_poison(c)"], ["Array::set(c.eligible"]);
  }
  assertBody(binderContextSource, "binder_capture_append", [
    "let input_length = Array::length(rows)",
    "while i < input_length",
  ], ["for row in rows"]);
});

test("new source EFn slots capture exact header tokens before params and bodies", () => {
  const generic = functionBody(primarySource, "parse_generic_fn_type_params_with_binder_context");
  assert.ok(generic.indexOf("binder_capture_source(context = context, name = name, first_token = p, last_token = p)") < generic.indexOf("parse_generic_type_param_bound_names(tokens = tokens, pos = p + 1)"));
  const dispatch = functionBody(dispatchSource, "parse_impl_dispatch_in_source");
  assert.ok(dispatch.indexOf("binder_capture_source(context = context, name = gname, first_token = br, last_token = br)") < dispatch.indexOf("parse_recur(tokens, arrow, 0, context)"));
  assert.ok(dispatch.indexOf("binder_capture_source(context = context, name = rname, first_token = pos, last_token = pos)") < dispatch.lastIndexOf("parse_recur(tokens, br, 20, context)"));
  assertBody(exprSource, "apply_generic_fn_annotation", ["binder_capture_discard_segment(context = context, start = retained_value_header_mark, end = retained_value_header_mark + retained_value_header_count)"]);
  assertBody(exprSource, "apply_value_bracket_type_params", [
    "binder_capture_discard_segment(context = context, start = header_mark, end = header_mark + count)",
    "header_mark, Array::length(existing_tp)",
  ]);
  assertBody(dispatchSource, "apply_local_let_tp", ["binder_capture_discard_segment(context = context, start = value_mark, end = value_mark + Array::length(existing_tps))"]);
});

test("call shorthand captures its parameter before parsing its body", () => {
  const body = functionBody(coreSource, "parse_call_arg");
  const capture = body.indexOf("binder_capture_source(context = context, name = name, first_token = pos, last_token = pos)");
  const parseBody = body.indexOf("parse_recur(tokens, pos + 2, 0, context)");
  assert.notEqual(capture, -1, "parse_call_arg: missing shorthand source capture");
  assert.notEqual(parseBody, -1, "parse_call_arg: missing shorthand body parse");
  assert.ok(capture < parseBody, "parse_call_arg: shorthand binder must precede body rows");
});

test("parser binder context crosses every immediate binder-bearing lowering and remap seam", () => {
  for (const helper of [
    "apply_fn_annotation_params",
    "apply_generic_fn_annotation",
    "apply_generic_let_annotation",
    "apply_value_bracket_type_params",
    "record_destr_marker",
    "top_level_pattern_let",
    "emit_top_level_pat_bindings",
    "emit_top_level_pat_projection",
    "parse_fn_wasm_body",
  ]) {
    assertContextual(exprSource, helper, []);
  }
  assertContextual(exprSource, "expand_top_level_pattern_lets_with_binder_context", [
    "emit_top_level_pat_bindings(out = out, pat = pat, src = tmp, context = context)",
  ], ["emit_top_level_pat_bindings(out, pat, tmp)"]);
  assertNoneWrapper(exprSource, "expand_top_level_pattern_lets", "expand_top_level_pattern_lets_with_binder_context(stmts = stmts, context = None)");
  assertContextual(exprSource, "lower_fn_decl_stmt_with_binder_context", [
    "ensures_checked_body(body = body, ensures = enss, params = params, ret = ret_opt, eff = eff_opt)",
    "SLet(exported, true, name, None, EFn",
  ]);
  assertNoneWrapper(exprSource, "lower_fn_decl_stmt", "lower_fn_decl_stmt_with_binder_context(stmt = stmt, context = None)");
  assertBody(exprSource, "lower_fn_decl_stmts", ["lower_fn_decl_stmt_with_binder_context(stmt = s, context = None)"], ["lower_fn_decl_stmt(s)"]);

  assertContextual(parserSource, "parse_stmt_with_binder_context", [
    "lower_fn_decl_stmt_with_binder_context(stmt = stmt, context = context)",
  ], ["lower_fn_decl_stmt(stmt)"]);
  assertContextual(parserSource, "parse_program_located_with_context_impl", [
    "expand_top_level_pattern_lets_with_binder_context(stmts = ArrayBuilder::freeze(b), context = context)",
    "parse_impl_methods(tokens = tokens, starts = starts, pos = hp, simpl = simpl, context = context, printed_formals = None)",
  ], ["expand_top_level_pattern_lets(ArrayBuilder::freeze(b))"]);

  assertContextual(coreSource, "wrap_placeholder_arg", ['String::concat("__ph", __to_string(pc))']);
  assertContextual(coreSource, "desugar_placeholder_args", ["wrap_placeholder_arg(arg = arg, _context = context)"], ["wrap_placeholder_arg(arg)"]);
  // #3385: the call suffix lives in `parse_postfix_call`, shared by a bare
  // callee and a parenthesized control form; `parse_postfix` hands it context.
  assertContextual(coreSource, "parse_postfix_call", ["desugar_placeholder_args(args = args, context = context)"], ["desugar_placeholder_args(args)"]);
  assertContextual(coreSource, "parse_postfix", ["parse_postfix_call(tokens = tokens, starts = starts, first = first, pos = pos, expr = expr, parse_recur = parse_recur, context = context)"]);

  for (const helper of ["map_expr_offsets", "map_exprs", "map_named_exprs", "map_arm_exprs"]) {
    assertContextual(primarySource, helper, []);
  }
  assertContextual(baseSource, "parse_bounded_type_params_with_binder_context", ["parse_trait_bound_names(tokens = tokens, pos = p + 1)"], ["parse_trait_bound_names(tokens, p + 1, context)"]);
  assertBody(baseSource, "parse_trait_bound_names", [], ["context"]);
  assertContextual(dispatchSource, "dispatch_type_params_with_binder_context", ["dispatch_tp_bound_names(tokens = tokens, pos = p + 1)"], ["dispatch_tp_bound_names(tokens, p + 1, context)"]);
  assertBody(dispatchSource, "dispatch_tp_bound_names", [], ["context"]);
  assertContextual(primarySource, "parse_generic_fn_type_params_with_binder_context", ["parse_generic_type_param_bound_names(tokens = tokens, pos = p + 1)"], ["parse_generic_type_param_bound_names(tokens, p + 1, context)"]);
  assertBody(primarySource, "parse_generic_type_param_bound_names", [], ["context"]);
  assertContextual(primarySource, "build_interp_expr", [
    "map_expr_offsets(expr = pe0, f = (o) -> remap_frag_off(off = o, outer_starts = outer_starts, frag_starts = fstarts, frag_base = frag_off), context = context)",
  ], ["map_expr_offsets(pe0, (o) -> remap_frag_off(o, outer_starts, fstarts, frag_off))"]);
  assertContextual(primarySource, "desugar_loop_body", [
    "desugar_loop_body(expr = val, param_names = param_names, context = context)",
    'String::concat("__lt", __to_string(ci2))',
  ], ["desugar_loop_body(val, param_names)"]);
  assertContextual(primarySource, "parse_loop_primary", [
    "desugar_loop_body(expr = body, param_names = pnames, context = context)",
    'ELetMut("__loop_result"',
  ], ["desugar_loop_body(body, pnames)"]);

  for (const helper of [
    "ascribe_wrap",
    "distribute_local_fn_ann",
    "apply_local_let_tp",
    "desugar_guarded",
    "apply_struct_destr",
    "apply_record_destr",
    "apply_block_step",
    "fold_block_steps",
    "push_pattern_let_step",
  ]) {
    assertContextual(dispatchSource, helper, []);
  }
  assertContextual(dispatchSource, "parse_impl_block", [
    "fold_block_steps(steps = ArrayBuilder::freeze(steps), context = context)",
    // The offset argument is required, not incidental: ascribe_wrap's synthetic
    // ECall used to carry -1, and a local `let x: T = <literal>` then produced a
    // type error with no line:col at all, because a literal has no offset of its
    // own to fall back to. Pinning `blk_offset_at(starts, ...)` here keeps the
    // binder-name anchor from silently regressing to nothing.
    "ascribe_wrap(val = val, ty = the_type, capture_mark = value_mark, context = context, binder_off = blk_offset_at(starts = starts,",
    "push_pattern_let_step(tokens = tokens, steps = steps, pat = pat, val = val, pat_off = blk_offset_at(starts = starts, p = next), next_pos = next_pos, context = context)",
  ], [
    "fold_block_steps(ArrayBuilder::freeze(steps))",
    "ascribe_wrap(val, the_type)",
    "ascribe_wrap(val, the_type, value_mark, context)",
    "push_pattern_let_step(tokens, steps, pat, val, next_pos)",
  ]);
  assertContextual(dispatchSource, "parse_impl_dispatch_in_source", [
    'desugar_guarded(arms = arms3, i = 0, scrut = EIdent(mg, 0 - 1), context = context)',
    "parse_recur(tokens, arrow, 0, context)",
    "parse_recur(tokens, br, 20, context)",
    "(gname, None)",
    "(rname, None)",
  ], [
    'desugar_guarded(arms3, 0, EIdent(mg, 0 - 1))',
  ]);
});
