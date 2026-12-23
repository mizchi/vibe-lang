#!/usr/bin/env node
// Functions the bootstrap compiler never runs, and the refusals that stand in
// for them (docs/internal/operations/bootstrap.md, "Functions it never runs").
//
//   bootstrap_unused.mjs apply LIST SOURCE OUT
//       Give every function of LIST a body that aborts with the function's
//       name. SOURCE is a flattened compiler: one declaration a line.
//   bootstrap_unused.mjs list SOURCE MIN_BYTES COVERAGE..
//       Print the list: the functions no COVERAGE run entered whose refusal
//       takes at least MIN_BYTES out of the source reachable from the entry.
//
// The body is an abort, not a `throw`: a `handle` in the compiler can catch a
// throw and go on with a wrong answer, and nothing catches a trap. The call to
// itself after the abort never runs; it is an expression of the right type
// whatever the function returns.
import fs from "node:fs";
import { pathToFileURL } from "node:url";

export const ENTRY = "cli_main_bootstrap";
export const REFUSAL = "the bootstrap compiler leaves out the unused function ";
const DECLARATION = /^((?:export )?)let (?:rec )?([A-Za-z_][\w:]*) = /;

// The index of the bracket that closes the one at `at`, or -1.
function closing(line, at) {
  let depth = 0;
  for (let i = at; i < line.length; i += 1) {
    const c = line[i];
    if (c === '"') {
      for (i += 1; i < line.length && line[i] !== '"'; i += 1) if (line[i] === "\\") i += 1;
    } else if ("([{".includes(c)) depth += 1;
    else if (")]}".includes(c) && (depth -= 1) === 0) return i;
  }
  return -1;
}

function splitTop(text) {
  const parts = [];
  let depth = 0;
  let from = 0;
  for (let i = 0; i < text.length; i += 1) {
    const c = text[i];
    if ("([{".includes(c)) depth += 1;
    else if (")]}".includes(c)) depth -= 1;
    else if (c === "," && depth === 0) {
      parts.push(text.slice(from, i));
      from = i + 1;
    }
  }
  if (text.slice(from).trim() !== "") parts.push(text.slice(from));
  return parts;
}

// The refusing form of a one-line declaration, or null when its shape is not
// one this can rewrite (a constant, an optional parameter, no result type).
export function refusing(line) {
  const head = DECLARATION.exec(line);
  if (!head) return null;
  const [, exported, name] = head;
  let at = head[0].length;
  if (line[at] === "[") at = closing(line, at) + 1;
  if (at === 0 || line[at] !== "(") return null;
  const end = closing(line, at);
  const result = end < 0 ? null : /^ -> ([^{]*?) \{ /.exec(line.slice(end + 1));
  if (!result) return null;
  const args = [];
  for (const parameter of splitTop(line.slice(at + 1, end))) {
    const shape = /^\s*(_ )?([A-Za-z_]\w*)\s*(:|$)/.exec(parameter);
    if (!shape) return null;
    args.push(shape[1] ? shape[2] : `${shape[2]} = ${shape[2]}`);
  }
  return `${exported}let rec ${name} = ${line.slice(head[0].length, end + 1)} -> ${result[1]} `
    + `{ abort("${REFUSAL}${name}"); ${name}(${args.join(", ")}) }`;
}

export function readList(text) {
  return text.split("\n").filter((line) => line !== "" && !line.startsWith("#"));
}

export function apply(names, source) {
  const wanted = new Set(names);
  const refused = [];
  const lines = source.split("\n");
  lines.forEach((line, i) => {
    const name = DECLARATION.exec(line)?.[2];
    // A declaration under an attribute has a property the stub would lose.
    if (!wanted.has(name) || lines[i - 1]?.startsWith("@")) return;
    const stub = refusing(line);
    if (stub === null) return;
    lines[i] = stub;
    refused.push(name);
  });
  const done = new Set(refused);
  return { source: lines.join("\n"), refused, absent: names.filter((name) => !done.has(name)) };
}

export function unusedList(source, minBytes, coverages) {
  const never = coverages
    .map((coverage) => new Set(coverage.missed_fns))
    .reduce((a, b) => new Set([...a].filter((name) => b.has(name))));
  const index = new Map();
  const bodies = [];
  const costs = [];
  const stubs = [];
  let rest = "";
  const lines = source.split("\n");
  lines.forEach((line, i) => {
    const name = DECLARATION.exec(line)?.[2];
    if (name === undefined) {
      if (!/^(import|export \{|(export )?(struct|enum|type|effect) )/.test(line)) rest += `${line}\n`;
      return;
    }
    const stub = never.has(name) && !lines[i - 1]?.startsWith("@") ? refusing(line) : null;
    index.set(name, bodies.length);
    bodies.push(line);
    costs.push(line.length);
    stubs.push(stub === null ? null : stub.length);
  });
  const references = (text) =>
    [...new Set(text.match(/[A-Za-z_][\w:]*/g) ?? [])].filter((w) => index.has(w)).map((w) => index.get(w));
  const graph = bodies.map(references);
  if (!index.has(ENTRY)) throw new Error(`the source has no ${ENTRY}`);
  const roots = [index.get(ENTRY), ...references(rest)];
  const reach = (cut) => {
    const seen = new Set(roots);
    const queue = [...seen];
    let bytes = 0;
    while (queue.length > 0) {
      const at = queue.pop();
      bytes += cut.has(at) ? stubs[at] : costs[at];
      if (cut.has(at)) continue;
      for (const next of graph[at]) if (!seen.has(next)) queue.push(seen.add(next) && next);
    }
    return { bytes, seen };
  };
  // Start from every unused function that a used one still reaches, and drop
  // the ones not worth a line until none is left to drop.
  let cut = new Set(stubs.keys());
  cut = new Set([...cut].filter((at) => stubs[at] !== null));
  const { seen } = reach(cut);
  cut = new Set([...cut].filter((at) => seen.has(at)));
  for (;;) {
    const { bytes } = reach(cut);
    const kept = [...cut].filter((at) => {
      cut.delete(at);
      const gain = reach(cut).bytes - bytes;
      cut.add(at);
      return gain >= minBytes;
    });
    if (kept.length === cut.size) break;
    cut = new Set(kept);
  }
  const names = [...index.keys()];
  return { names: [...cut].map((at) => names[at]).sort(), before: reach(new Set()).bytes, after: reach(cut).bytes };
}

function main([command, ...args]) {
  const read = (path) => fs.readFileSync(path, "utf8");
  if (command === "apply" && args.length === 3) {
    const { source, refused, absent } = apply(readList(read(args[0])), read(args[1]));
    fs.writeFileSync(args[2], source);
    console.error(`bootstrap-unused: ${refused.length} unused functions refused, ${absent.length} listed names not in the source`);
  } else if (command === "list" && args.length >= 3) {
    const { names, before, after } = unusedList(read(args[0]), Number(args[1]), args.slice(2).map((path) => JSON.parse(read(path))));
    console.log(names.join("\n"));
    console.error(`bootstrap-unused: ${names.length} functions, reachable declarations ${before} -> ${after} bytes`);
  } else {
    console.error("usage: bootstrap_unused.mjs apply LIST SOURCE OUT | list SOURCE MIN_BYTES COVERAGE..");
    process.exit(2);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(fs.realpathSync(process.argv[1])).href) main(process.argv.slice(2));
