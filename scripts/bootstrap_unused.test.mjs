import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { REFUSAL, apply, readList, refusing, unusedList } from "./bootstrap_unused.mjs";

test("a refusal keeps the signature and calls itself with the written labels", () => {
  assert.equal(
    refusing('export let pick = [T: Eq](_ xs: Array[(T, Int)], n: Int, f: (T) -> Bool) -> Option[T] with Fs { f(xs) }'),
    `export let rec pick = [T: Eq](_ xs: Array[(T, Int)], n: Int, f: (T) -> Bool) -> Option[T] with Fs { abort("${REFUSAL}pick"); pick(xs, n = n, f = f) }`,
  );
  assert.equal(refusing("let rec go = () -> Unit { go() }"), `let rec go = () -> Unit { abort("${REFUSAL}go"); go() }`);
});

test("a shape that has no safe refusal is left alone", () => {
  assert.equal(refusing("let limit = 5 + (3)"), null);
  assert.equal(refusing("let f = (x?: Int) -> Int { 1 }"), null);
  assert.equal(refusing("struct S { n: Int }"), null);
  const attributed = "@zero_alloc \nlet f = () -> Int { 1 }";
  assert.deepEqual(apply(["f"], attributed), { source: attributed, refused: [], absent: ["f"] });
});

test("apply rewrites the listed functions only and reports names that are gone", () => {
  const { source, refused, absent } = apply(readList("# note\na\ngone\n"), "let a = () -> Int { 1 }\nlet ab = () -> Int { 2 }");
  assert.deepEqual(source.split("\n"), [refusing("let a = () -> Int { 1 }"), "let ab = () -> Int { 2 }"]);
  assert.deepEqual([refused, absent], [["a"], ["gone"]]);
});

const long = (text) => `${text} + ${"1 + ".repeat(200)}1`;
const program = [
  "let cli_main_bootstrap = () -> Int { used() + small() + top() }",
  `let used = () -> Int { ${long("shared()")} }`,
  "let small = () -> Int { 1 }",
  `let top = () -> Int { ${long("below() + shared()")} }`,
  `let below = () -> Int { ${long("0")} }`,
  `let shared = () -> Int { ${long("0")} }`,
].join("\n");

test("the list has the unused functions a used one calls, not what only they call", () => {
  const missed = { missed_fns: ["small", "top", "below"] };
  const { names, before, after } = unusedList(program, 300, [missed]);
  assert.deepEqual(names, ["top"]);
  assert.ok(before - after > 1000);
});

test("one run that enters a function keeps it", () => {
  const runs = [{ missed_fns: ["top", "below"] }, { missed_fns: ["below"] }];
  assert.deepEqual(unusedList(program, 300, runs).names, ["below"]);
});

test("the command runs from a checkout whose path a URL would read as syntax", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bootstrap #1 %20 "));
  try {
    const at = (name) => path.join(dir, name);
    fs.copyFileSync(new URL("./bootstrap_unused.mjs", import.meta.url), at("tool.mjs"));
    fs.writeFileSync(at("list"), "a\n");
    fs.writeFileSync(at("source"), "let a = () -> Int { 1 }");
    const run = spawnSync(process.execPath, [at("tool.mjs"), "apply", at("list"), at("source"), at("out")], { encoding: "utf8" });
    assert.equal(run.status, 0, run.stderr);
    assert.equal(fs.readFileSync(at("out"), "utf8"), refusing("let a = () -> Int { 1 }"));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
