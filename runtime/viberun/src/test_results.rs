//! Replay a passing `test` block instead of running it (#4291).
//!
//! `vibe test` names a directory in `VIBE_TEST_RESULT_CACHE`. A block that
//! passed leaves a file there, named by a digest of everything the block can
//! reach in the FINISHED module: its own code, every function it can call or
//! take as a value, the strings those embed, the types they check. While the
//! digest holds, the block is not run again.
//!
//! What makes a replay honest:
//!
//! - The digest is taken from the module that would run, so nothing between
//!   the source and the code has to be tracked -- an import, a compiler flag
//!   or a new compiler changes the digest exactly when it changes the code.
//! - Indices and addresses are compared by what they name. A function counts
//!   as "the third one this block reaches", a string as its text, so an edit
//!   elsewhere in the file moves neither.
//! - A block that can reach a host import other than printing is never
//!   replayed, and neither is one that printed something.
//! - Blocks that can reach the same mutable module-level value are one unit:
//!   all replayed or all run, in their order.
//! - What this file does not understand -- an instruction, a section, a
//!   reference -- has no digest, and a block without a digest always runs.
//!
//! `viberun --test-keys <wasm>` prints the digests.

use super::*;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::hash::{Hash, Hasher};
use std::path::Path;
use wasmparser::{
    BinaryReader, BlockType, Catch, CompositeInnerType, DataKind, ElementItems, ElementKind,
    ExternalKind, FuncType, FunctionBody, HeapType, Operator, Parser, Payload, RefType, TypeRef,
    ValType,
};

/// Part of every digest: raise it when a digest or a file under one changes
/// meaning.
const FORMAT: &str = "vibe-test-result-1";
/// `test_state_format` in codegen/wasi/linked_test_refs.vibe.
const STATE_FORMAT: u32 = 1;

// The row kinds of `vibe.testrefs`: `blind_kind_*` in codegen/reloc, and
// `test_ref_*` in codegen/wasi/linked_test_refs.vibe.
const REF_FN_VALUE: u32 = 101;
const REF_TABLE_SLOT: u32 = 102;
const REF_STR: u32 = 103;
const REF_STR_FAT: u32 = 104;
const REF_GENERATED: u32 = 200;
const REF_INLINE_WASM: u32 = 201;

/// The host imports a replayed block may reach: they print, and a block that
/// did print is not recorded (`HostState::guest_output`).
const PRINTING: [(&str, &str); 6] = [
    ("spectest", "print_char"),
    ("wasi_snapshot_preview1", "fd_write"),
    ("vibe", "stdout_write_stream"),
    ("vibe", "stdout_write_char"),
    ("vibe", "stderr_write_stream"),
    ("vibe", "stderr_write_char"),
];

/// Why something has no digest, in words `--test-keys` can print.
type Refusal = String;

/// A value a function refers to by an index that other code can move.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Ref {
    Function(u32),
    Memo(u32),
}

/// One defined function with its references taken out: `digest` covers the
/// rest of its code, `refs` lists what was taken out, in code order.
struct Code {
    digest: [u8; 32],
    refs: Vec<Ref>,
    /// Host imports this function calls that a replay cannot stand in for.
    host: Option<String>,
}

struct TestModule<'a> {
    wasm: &'a [u8],
    types: Vec<Option<FuncType>>,
    /// (module, name, type index) per imported function.
    imports: Vec<(&'a str, &'a str, u32)>,
    /// Type index per defined function.
    functions: Vec<u32>,
    bodies: Vec<FunctionBody<'a>>,
    memories: Vec<wasmparser::MemoryType>,
    /// Each global's type and its initializer's bytes.
    globals: Vec<(wasmparser::GlobalType, &'a [u8])>,
    tags: Vec<u32>,
    exports: HashMap<&'a str, u32>,
    has_benches: bool,
    /// Function index per table slot, for the slots that hold one.
    slots: HashMap<u32, u32>,
    /// Static data by its first address.
    data: BTreeMap<u32, &'a [u8]>,
    /// (offset in the code entry, kind) per function, from `vibe.testrefs`.
    rows: HashMap<u32, Vec<(u32, u32)>>,
    layout: Vec<u32>,
    first_memo: u32,
    independent: Vec<bool>,
    /// The program itself writes a text that reads like a failed assert's
    /// report, so no such text can be told from one it can look at.
    own_report_text: bool,
    tests: Vec<(String, bool)>,
    /// The runtime helpers no call of which returns (`always_traps`).
    trapping: std::collections::HashSet<u32>,
    code: Vec<Option<std::result::Result<Code, Refusal>>>,
}

/// One `test` block of a module, in the order `_start` runs them.
pub(super) struct Block {
    pub(super) export: String,
    /// The first block of the group this one is replayed or run with.
    pub(super) group: usize,
    /// The group's digest, or why its blocks always run.
    pub(super) key: std::result::Result<String, Refusal>,
}

fn malformed(e: impl std::fmt::Display) -> Refusal {
    format!("the module does not parse: {e}")
}

fn put_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn put_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    put_u32(out, bytes.len() as u32);
    out.extend_from_slice(bytes);
}

fn put_ref_type(out: &mut Vec<u8>, ty: RefType) -> std::result::Result<(), Refusal> {
    put_heap_type(out, ty.heap_type())?;
    out.push(ty.is_nullable() as u8);
    Ok(())
}

fn put_heap_type(out: &mut Vec<u8>, ty: HeapType) -> std::result::Result<(), Refusal> {
    match ty {
        // An abstract type's name is its whole meaning.
        HeapType::Abstract { .. } => {
            put_bytes(out, format!("{ty:?}").as_bytes());
            Ok(())
        }
        _ => Err("it uses a declared reference type".to_string()),
    }
}

fn put_value_type(out: &mut Vec<u8>, ty: ValType) -> std::result::Result<(), Refusal> {
    match ty {
        ValType::I32 => out.push(0x7f),
        ValType::I64 => out.push(0x7e),
        ValType::F32 => out.push(0x7d),
        ValType::F64 => out.push(0x7c),
        ValType::V128 => out.push(0x7b),
        ValType::Ref(r) => {
            out.push(0x64);
            put_ref_type(out, r)?;
        }
    }
    Ok(())
}

/// The byte offset in the head of a failed assert's report, `assert_eq
/// failed\n  at off=N\n  expected: ` (`lower_assert_eq`).
fn assert_offset(text: &[u8]) -> Option<i64> {
    let digits = text
        .strip_prefix(b"assert_eq failed\n  at off=")?
        .strip_suffix(b"\n  expected: ")?;
    if digits.is_empty() || !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    std::str::from_utf8(digits).ok()?.parse().ok()
}

/// Do the bytes of an instruction with this opcode say everything about it?
/// The list is of the ones that do: they hold no index into the module, or
/// only into the memory every block shares. Everything else is either spelled
/// out in `TestModule::analyze` or refused there.
fn is_self_contained(bytes: &[u8]) -> bool {
    match bytes[0] {
        // unreachable nop else rethrow throw_ref end br br_if br_table return
        0x00 | 0x01 | 0x05 | 0x09 | 0x0a | 0x0b | 0x0c | 0x0d | 0x0e | 0x0f => true,
        // delegate catch_all drop select
        0x18 | 0x19 | 0x1a | 0x1b => true,
        // locals
        0x20..=0x22 => true,
        // loads, stores, memory.size, memory.grow
        0x28..=0x40 => true,
        // f32.const f64.const, then every plain numeric instruction
        0x43..=0xc4 => true,
        // ref.is_null ref.eq ref.as_non_null br_on_null br_on_non_null
        0xd1 | 0xd3..=0xd6 => true,
        // saturating conversions, memory.copy, memory.fill
        0xfc => matches!(bytes[1], 0..=7 | 10 | 11),
        // SIMD
        0xfd => true,
        _ => false,
    }
}

/// Does every call of this function end the run? It does when the body falls
/// into an `unreachable` that nothing jumps past.
fn always_traps(body: &FunctionBody<'_>) -> wasmparser::Result<bool> {
    let mut last = [None, None];
    let mut reader = body.get_operators_reader()?;
    while !reader.eof() {
        let op = reader.read()?;
        let falls_through = matches!(
            op,
            Operator::Block { .. }
                | Operator::Loop { .. }
                | Operator::If { .. }
                | Operator::Else
                | Operator::End
                | Operator::Unreachable
                | Operator::Drop
                | Operator::Select
                | Operator::Call { .. }
                | Operator::LocalGet { .. }
                | Operator::LocalSet { .. }
                | Operator::LocalTee { .. }
                | Operator::I32Const { .. }
                | Operator::I64Const { .. }
                | Operator::I32Eqz
                | Operator::I64Eqz
                | Operator::I64And
                | Operator::I64ShrU
                | Operator::I64ShrS
                | Operator::I32WrapI64
        );
        if !falls_through {
            return Ok(false);
        }
        last = [last[1].take(), Some(op)];
    }
    Ok(matches!(
        last,
        [Some(Operator::Unreachable), Some(Operator::End)]
    ))
}

impl<'a> TestModule<'a> {
    fn parse(wasm: &'a [u8]) -> std::result::Result<Self, Refusal> {
        let mut m = TestModule {
            wasm,
            types: Vec::new(),
            imports: Vec::new(),
            functions: Vec::new(),
            bodies: Vec::new(),
            memories: Vec::new(),
            globals: Vec::new(),
            tags: Vec::new(),
            exports: HashMap::new(),
            has_benches: false,
            slots: HashMap::new(),
            data: BTreeMap::new(),
            rows: HashMap::new(),
            layout: Vec::new(),
            first_memo: 0,
            independent: Vec::new(),
            own_report_text: false,
            tests: Vec::new(),
            trapping: Default::default(),
            code: Vec::new(),
        };
        let mut have_rows = false;
        let mut have_state = false;
        let mut have_tests = false;
        for payload in Parser::new(0).parse_all(wasm) {
            match payload.map_err(malformed)? {
                Payload::TypeSection(section) => {
                    for group in section {
                        for ty in group.map_err(malformed)?.into_types() {
                            m.types.push(match ty.composite_type.inner {
                                CompositeInnerType::Func(f) if !ty.composite_type.shared => Some(f),
                                _ => None,
                            });
                        }
                    }
                }
                Payload::ImportSection(section) => {
                    for import in section.into_imports() {
                        let import = import.map_err(malformed)?;
                        match import.ty {
                            TypeRef::Func(ty) => m.imports.push((import.module, import.name, ty)),
                            _ => return Err("it imports something other than a function".into()),
                        }
                    }
                }
                Payload::FunctionSection(section) => {
                    for ty in section {
                        m.functions.push(ty.map_err(malformed)?);
                    }
                }
                Payload::MemorySection(section) => {
                    for memory in section {
                        m.memories.push(memory.map_err(malformed)?);
                    }
                }
                Payload::TagSection(section) => {
                    for tag in section {
                        m.tags.push(tag.map_err(malformed)?.func_type_idx);
                    }
                }
                Payload::GlobalSection(section) => {
                    for global in section {
                        let global = global.map_err(malformed)?;
                        let mut init = global.init_expr.get_binary_reader();
                        let len = init.bytes_remaining();
                        m.globals
                            .push((global.ty, init.read_bytes(len).map_err(malformed)?));
                    }
                }
                Payload::ExportSection(section) => {
                    for export in section {
                        let export = export.map_err(malformed)?;
                        if matches!(export.kind, ExternalKind::Func) {
                            m.has_benches |= export.name.starts_with("__bench_");
                            m.exports.insert(export.name, export.index);
                        }
                    }
                }
                Payload::StartSection { .. } => {
                    return Err("it runs code when it is instantiated".into());
                }
                Payload::ElementSection(section) => {
                    for element in section {
                        m.read_element(element.map_err(malformed)?)?;
                    }
                }
                Payload::DataSection(section) => {
                    for data in section {
                        let data = data.map_err(malformed)?;
                        let DataKind::Active {
                            memory_index: 0,
                            offset_expr,
                        } = data.kind
                        else {
                            return Err("it holds data outside the static layout".into());
                        };
                        m.data.insert(constant_address(offset_expr)?, data.data);
                    }
                }
                Payload::CodeSectionEntry(body) => m.bodies.push(body),
                Payload::CustomSection(section) => match section.name() {
                    "vibe.testrefs" => {
                        have_rows = section.data().starts_with(LINEMAP_MAGIC);
                        for (function, rows) in parse_linemap(section.data()) {
                            let rows = rows.into_iter().map(|(at, kind, _)| (at, kind)).collect();
                            m.rows.insert(function, rows);
                        }
                    }
                    "vibe.teststate" => {
                        m.read_state(section.data())?;
                        have_state = true;
                    }
                    "vibe_tests" => have_tests = true,
                    _ => {}
                },
                _ => {}
            }
        }
        if !have_rows || !have_state || !have_tests {
            return Err("the compiler that built it recorded no test references".into());
        }
        m.tests = test_each::declared_tests(wasm).ok_or("its test list does not parse")?;
        // Every memo global starts out as "not computed", so a reference to one
        // says all there is to know about it.
        let memos = m.globals.get(m.first_memo as usize..);
        if memos.map(<[_]>::len) != Some(m.independent.len() * 2)
            || memos.into_iter().flatten().any(|(ty, init)| {
                ty.content_type != ValType::I64 || !ty.mutable || *init != [0x42, 0, 0x0b]
            })
        {
            return Err("its module-level values are not laid out as recorded".into());
        }
        if m.functions.len() != m.bodies.len() {
            return Err("it declares a function without a body".into());
        }
        for (function, rows) in &m.rows {
            let body = (*function as usize)
                .checked_sub(m.imports.len())
                .and_then(|defined| m.bodies.get(defined));
            if let (Some(&(0, REF_GENERATED)), Some(body)) = (rows.first(), body) {
                if always_traps(body).unwrap_or(false) {
                    m.trapping.insert(*function);
                }
            }
        }
        m.code.resize_with(m.bodies.len(), || None);
        Ok(m)
    }

    fn read_element(
        &mut self,
        element: wasmparser::Element<'a>,
    ) -> std::result::Result<(), Refusal> {
        let ElementKind::Active {
            table_index: None | Some(0),
            offset_expr,
        } = element.kind
        else {
            return Err("it fills a table while it runs".into());
        };
        let ElementItems::Functions(functions) = element.items else {
            return Err("it fills a table with something other than functions".into());
        };
        let mut slot = constant_address(offset_expr)?;
        for function in functions {
            self.slots.insert(slot, function.map_err(malformed)?);
            slot += 1;
        }
        Ok(())
    }

    fn read_state(&mut self, section: &[u8]) -> std::result::Result<(), Refusal> {
        let mut r = BinaryReader::new(section, 0);
        if r.read_var_u32().map_err(malformed)? != STATE_FORMAT {
            return Err("it was built by a compiler with another format number".into());
        }
        for _ in 0..r.read_var_u32().map_err(malformed)? {
            self.layout.push(r.read_var_u32().map_err(malformed)?);
        }
        self.first_memo = r.read_var_u32().map_err(malformed)?;
        for _ in 0..r.read_var_u32().map_err(malformed)? {
            self.independent.push(r.read_u8().map_err(malformed)? == 1);
        }
        self.own_report_text = r.read_u8().map_err(malformed)? != 0;
        if !r.eof() || self.layout.is_empty() {
            return Err("its static layout does not parse".into());
        }
        Ok(())
    }

    /// The static bytes `[address, address + len)`, when one piece of static
    /// data holds them all.
    fn static_bytes(&self, address: u64, len: u64) -> Option<&'a [u8]> {
        let address = u32::try_from(address).ok()?;
        let (start, bytes) = self.data.range(..=address).next_back()?;
        let from = (address - start) as usize;
        bytes.get(from..from.checked_add(usize::try_from(len).ok()?)?)
    }

    /// The text of a `(address << 32) | length` string constant.
    fn static_string(&self, value: i64) -> Option<&'a [u8]> {
        self.static_bytes((value as u64) >> 32, (value as u64) & 0xffff_ffff)
    }

    fn put_function_type(&self, out: &mut Vec<u8>, index: u32) -> std::result::Result<(), Refusal> {
        let ty = match self.types.get(index as usize) {
            Some(Some(ty)) => ty,
            _ => return Err("it uses a type that is not a function's".to_string()),
        };
        put_u32(out, ty.params().len() as u32);
        for param in ty.params() {
            put_value_type(out, *param)?;
        }
        put_u32(out, ty.results().len() as u32);
        for result in ty.results() {
            put_value_type(out, *result)?;
        }
        Ok(())
    }

    fn put_block_type(&self, out: &mut Vec<u8>, ty: BlockType) -> std::result::Result<(), Refusal> {
        match ty {
            BlockType::Empty => out.push(0),
            BlockType::Type(ty) => {
                out.push(1);
                put_value_type(out, ty)?;
            }
            BlockType::FuncType(index) => {
                out.push(2);
                self.put_function_type(out, index)?;
            }
        }
        Ok(())
    }

    fn put_tag(&self, out: &mut Vec<u8>, tag: u32) -> std::result::Result<(), Refusal> {
        // The tags are the compiler's own, numbered the same in every module,
        // so the number is part of the meaning.
        put_u32(out, tag);
        match self.tags.get(tag as usize) {
            Some(ty) => self.put_function_type(out, *ty),
            None => Err("it throws an unknown tag".to_string()),
        }
    }

    /// A base global: the heap pointer and the other registers of the runtime.
    /// They are numbered the same in every module of a lane.
    fn put_base_global(&self, out: &mut Vec<u8>, index: u32) -> std::result::Result<(), Refusal> {
        let (ty, init) = self
            .globals
            .get(index as usize)
            .ok_or("a global is missing")?;
        put_u32(out, index);
        put_value_type(out, ty.content_type)?;
        out.push(ty.mutable as u8);
        let mut reader = BinaryReader::new(init, 0);
        match reader.read_u8().map_err(malformed)? {
            0x41 => {
                let value = reader.read_var_i32().map_err(malformed)?;
                self.put_layout_i32(out, value);
                if reader.read_u8().map_err(malformed)? != 0x0b || !reader.eof() {
                    return Err("a global has an unexpected initializer".to_string());
                }
            }
            _ => {
                out.push(0);
                put_bytes(out, init);
            }
        }
        Ok(())
    }

    /// An `i32` that the runtime may use as an address of the static layout:
    /// one that is such an address counts as its place in the list.
    fn put_layout_i32(&self, out: &mut Vec<u8>, value: i32) {
        match self.layout.iter().position(|a| *a == value as u32) {
            Some(place) => {
                out.push(1);
                put_u32(out, place as u32);
            }
            None => {
                out.push(2);
                out.extend_from_slice(&value.to_le_bytes());
            }
        }
    }

    /// A string of the program's code. An assert's report says where the assert
    /// is, so an edit above it would change every block below. It counts as its
    /// distance from the first one in the function (`first`), and moving the
    /// function changes nothing.
    fn put_text(&self, out: &mut Vec<u8>, text: &[u8], first: &mut Option<i64>) {
        match assert_offset(text).filter(|_| !self.own_report_text) {
            Some(offset) => {
                out.push(1);
                out.extend_from_slice(&(offset - *first.get_or_insert(offset)).to_le_bytes());
            }
            None => {
                out.push(0);
                put_bytes(out, text);
            }
        }
    }

    /// The digest and the references of one defined function.
    fn analyze(&self, defined: usize) -> std::result::Result<Code, Refusal> {
        let body = &self.bodies[defined];
        let entry = body.range().start;
        let index = (self.imports.len() + defined) as u32;
        let mut rows = self.rows.get(&index).cloned().unwrap_or_default();
        if rows.first() == Some(&(0, REF_INLINE_WASM)) {
            return Err("it runs inline wasm, which can read any address".to_string());
        }
        let generated = rows.first() == Some(&(0, REF_GENERATED));
        if generated {
            rows.remove(0);
            if !rows.is_empty() {
                return Err("a runtime helper lists references".to_string());
            }
        }
        let mut out = Vec::with_capacity(body.range().len());
        let mut refs = Vec::new();
        let mut host: Option<String> = None;
        out.push(generated as u8);
        self.put_function_type(&mut out, self.functions[defined])?;
        let locals = body.get_locals_reader().map_err(malformed)?;
        put_u32(&mut out, locals.get_count());
        for local in locals {
            let (count, ty) = local.map_err(malformed)?;
            put_u32(&mut out, count);
            put_value_type(&mut out, ty)?;
        }

        // Decode first: a string reference spans five instructions.
        let mut ops: Vec<(Operator<'a>, usize)> = Vec::new();
        let mut reader = body.get_operators_reader().map_err(malformed)?;
        while !reader.eof() {
            let at = reader.original_position();
            ops.push((reader.read().map_err(malformed)?, at));
        }
        let end = body.range().end;
        let mut next_row = 0;
        let mut first_assert: Option<i64> = None;
        let mut length_at: Option<usize> = None;
        // The function a reference names: a host import becomes part of the
        // digest, a defined one a reference to follow.
        let function = |out: &mut Vec<u8>,
                        refs: &mut Vec<Ref>,
                        host: &mut Option<String>,
                        target: u32|
         -> std::result::Result<(), Refusal> {
            match self.imports.get(target as usize) {
                Some((module, name, ty)) => {
                    out.push(1);
                    put_bytes(out, module.as_bytes());
                    put_bytes(out, name.as_bytes());
                    self.put_function_type(out, *ty)?;
                    if !PRINTING.contains(&(*module, *name)) && host.is_none() {
                        *host = Some(format!("it can reach the host: {module}.{name}"));
                    }
                }
                None => {
                    out.push(2);
                    refs.push(Ref::Function(target));
                }
            }
            Ok(())
        };
        for (i, (op, at)) in ops.iter().enumerate() {
            let next = ops.get(i + 1).map_or(end, |(_, at)| *at);
            let bytes = &self.wasm[*at..next];
            // Every instruction starts with its opcode, so what follows it in
            // `out` has one reading.
            out.push(bytes[0]);
            let row = match rows.get(next_row) {
                Some((offset, kind)) if entry + *offset as usize == *at => {
                    next_row += 1;
                    Some(*kind)
                }
                Some((offset, _)) if entry + (*offset as usize) < *at => {
                    return Err("a recorded reference is not at an instruction".to_string());
                }
                _ => None,
            };
            if let Some(kind) = row {
                match (kind, op) {
                    (REF_FN_VALUE, Operator::I64Const { value }) if value & 3 == 2 => {
                        out.push(3);
                        let slot = u32::try_from(value >> 2).map_err(malformed)?;
                        let target = self.slots.get(&slot).ok_or("a function value is empty")?;
                        function(&mut out, &mut refs, &mut host, *target)?;
                    }
                    (REF_TABLE_SLOT, Operator::I32Const { value }) => {
                        out.push(4);
                        let target = self
                            .slots
                            .get(&(*value as u32))
                            .ok_or("a function value is empty")?;
                        function(&mut out, &mut refs, &mut host, *target)?;
                    }
                    (REF_STR, Operator::I64Const { value }) => {
                        out.push(5);
                        let text = self
                            .spread_string(&ops[i..], *value)
                            .ok_or("a string reference is not in the static data")?;
                        self.put_text(&mut out, text, &mut first_assert);
                        length_at = Some(i + 3);
                    }
                    (REF_STR_FAT, Operator::I64Const { value }) => {
                        out.push(6);
                        let text = self
                            .static_string(*value)
                            .ok_or("a string reference is not in the static data")?;
                        self.put_text(&mut out, text, &mut first_assert);
                    }
                    _ => return Err(format!("a recorded reference is not of kind {kind}")),
                }
                continue;
            }
            if length_at == Some(i) {
                // The length of the string three instructions back, which
                // counted as its text.
                continue;
            }
            match op {
                Operator::Call { function_index }
                | Operator::ReturnCall { function_index }
                | Operator::RefFunc { function_index } => {
                    function(&mut out, &mut refs, &mut host, *function_index)?;
                }
                Operator::CallIndirect {
                    type_index,
                    table_index: 0,
                }
                | Operator::ReturnCallIndirect {
                    type_index,
                    table_index: 0,
                }
                | Operator::CallRef { type_index }
                | Operator::ReturnCallRef { type_index } => {
                    self.put_function_type(&mut out, *type_index)?;
                }
                Operator::GlobalGet { global_index } | Operator::GlobalSet { global_index } => {
                    if *global_index < self.first_memo {
                        out.push(1);
                        self.put_base_global(&mut out, *global_index)?;
                    } else {
                        out.push(2);
                        refs.push(Ref::Memo(*global_index - self.first_memo));
                    }
                }
                Operator::Block { blockty }
                | Operator::Loop { blockty }
                | Operator::If { blockty }
                | Operator::Try { blockty } => self.put_block_type(&mut out, *blockty)?,
                Operator::TryTable { try_table } => {
                    self.put_block_type(&mut out, try_table.ty)?;
                    put_u32(&mut out, try_table.catches.len() as u32);
                    for catch in &try_table.catches {
                        let (kind, tag, label) = match *catch {
                            Catch::One { tag, label } => (0, Some(tag), label),
                            Catch::OneRef { tag, label } => (1, Some(tag), label),
                            Catch::All { label } => (2, None, label),
                            Catch::AllRef { label } => (3, None, label),
                        };
                        out.push(kind);
                        put_u32(&mut out, label);
                        if let Some(tag) = tag {
                            self.put_tag(&mut out, tag)?;
                        }
                    }
                }
                Operator::Throw { tag_index } | Operator::Catch { tag_index } => {
                    self.put_tag(&mut out, *tag_index)?;
                }
                Operator::RefNull { hty } => put_heap_type(&mut out, *hty)?,
                Operator::TypedSelect { ty } => put_value_type(&mut out, *ty)?,
                Operator::I32Const { value } => {
                    if generated {
                        self.put_layout_i32(&mut out, *value);
                    } else {
                        out.push(0);
                        out.extend_from_slice(&value.to_le_bytes());
                    }
                }
                Operator::I64Const { .. }
                    if matches!(ops.get(i + 1), Some((Operator::Call { function_index }, _))
                        if self.trapping.contains(function_index)) =>
                {
                    // The line and column a division by zero reports
                    // (`emit_int_div_zero_guard`), which an edit above moves.
                    // A block that passed never made this call.
                    out.push(3);
                }
                Operator::I64Const { value } => {
                    // A helper's code is the compiler's text, so a constant
                    // in it that spells a static string is one.
                    let text = self.static_string(*value).or_else(|| {
                        if generated {
                            self.spread_string(&ops[i..], *value)
                        } else {
                            None
                        }
                    });
                    match text {
                        // No text to tell it from a number such as 1 << 40,
                        // which would drop out of the digest: keep both below.
                        Some(text) if generated && !text.is_empty() => {
                            out.push(1);
                            put_bytes(&mut out, text);
                        }
                        // In the program's own code it may be a number: keep
                        // both readings.
                        Some(text) => {
                            out.push(2);
                            out.extend_from_slice(&value.to_le_bytes());
                            put_bytes(&mut out, text);
                        }
                        None => {
                            out.push(0);
                            out.extend_from_slice(&value.to_le_bytes());
                        }
                    }
                }
                _ if is_self_contained(bytes) => out.extend_from_slice(&bytes[1..]),
                _ => {
                    let name = format!("{op:?}");
                    let name = name.split([' ', '{']).next().unwrap_or("");
                    return Err(format!("it uses the instruction {name}"));
                }
            }
        }
        if next_row != rows.len() {
            return Err("a recorded reference is not at an instruction".to_string());
        }
        Ok(Code {
            digest: Sha256::digest(&out).into(),
            refs,
            host,
        })
    }

    /// The text of a string written as `i64.const address; i64.const 32;
    /// i64.shl; i64.const length; i64.or`, starting at `ops[0]`.
    fn spread_string(&self, ops: &[(Operator<'a>, usize)], address: i64) -> Option<&'a [u8]> {
        match ops.get(1..5)? {
            [(Operator::I64Const { value: 32 }, _), (Operator::I64Shl, _), (Operator::I64Const { value: len }, _), (Operator::I64Or, _)] => {
                self.static_bytes(u64::try_from(address).ok()?, u64::try_from(*len).ok()?)
            }
            _ => None,
        }
    }

    /// Everything the blocks at `roots` reach: one digest for all of them, and
    /// the memo globals they can touch.
    ///
    /// Functions and memo globals are numbered in the order the walk meets
    /// them, across all roots. So two builds have one digest exactly when
    /// their blocks reach the same code in the same shape -- including WHICH
    /// of them share a value -- whatever else the modules hold.
    fn reach(&mut self, roots: &[u32], salt: &[u8], seen: &mut Seen) -> Reached {
        seen.round += 1;
        let mut order: Vec<u32> = Vec::new();
        let mut memos: Vec<u32> = Vec::new();
        let mut refused: Option<Refusal> = None;
        let mut unknown = false;
        let mut stream: Vec<u8> = Vec::new();
        let mut hash = Sha256::new();
        hash.update(salt);
        put_u32(&mut stream, roots.len() as u32);
        for root in roots {
            put_u32(&mut stream, seen.function(*root, &mut order));
        }
        hash.update(&stream);
        let mut at = 0;
        // Go on after a refusal: the memo globals behind it still decide
        // which blocks belong together.
        while at < order.len() {
            let defined = order[at] as usize - self.imports.len();
            at += 1;
            if self.code[defined].is_none() {
                self.code[defined] = Some(self.analyze(defined));
            }
            let code = match self.code[defined].as_ref().unwrap() {
                Ok(code) => code,
                Err(why) => {
                    unknown = true;
                    refused.get_or_insert_with(|| why.clone());
                    continue;
                }
            };
            if let Some(host) = &code.host {
                refused.get_or_insert_with(|| host.clone());
            }
            stream.clear();
            stream.extend_from_slice(&code.digest);
            put_u32(&mut stream, code.refs.len() as u32);
            for r in &code.refs {
                match *r {
                    Ref::Function(f) => {
                        stream.push(1);
                        put_u32(&mut stream, seen.function(f, &mut order));
                    }
                    Ref::Memo(g) => {
                        stream.push(2);
                        put_u32(&mut stream, seen.memo(g, &mut memos));
                    }
                }
            }
            hash.update(&stream);
        }
        Reached {
            key: match refused {
                Some(why) => Err(why),
                None => Ok(format!("{:x}", hash.finalize())),
            },
            memos,
            unknown,
        }
    }
}

struct Reached {
    key: std::result::Result<String, Refusal>,
    memos: Vec<u32>,
    /// Some function on the way could not be read, so `memos` may miss any.
    unknown: bool,
}

/// Which functions and memo globals the current walk has met, and as which
/// number. Reused between walks: a mark counts only in its own round.
struct Seen {
    round: u32,
    functions: Vec<(u32, u32)>,
    memos: Vec<(u32, u32)>,
}

impl Seen {
    fn function(&mut self, index: u32, order: &mut Vec<u32>) -> u32 {
        Self::number(self.round, &mut self.functions, index, order)
    }

    fn memo(&mut self, index: u32, order: &mut Vec<u32>) -> u32 {
        Self::number(self.round, &mut self.memos, index, order)
    }

    fn number(round: u32, marks: &mut [(u32, u32)], index: u32, order: &mut Vec<u32>) -> u32 {
        let mark = &mut marks[index as usize];
        if mark.0 != round {
            *mark = (round, order.len() as u32);
            order.push(index);
        }
        mark.1
    }
}

/// Disjoint sets of block numbers; a set's name is its first block.
struct Groups(Vec<usize>);

impl Groups {
    fn find(&mut self, mut i: usize) -> usize {
        while self.0[i] != i {
            self.0[i] = self.0[self.0[i]];
            i = self.0[i];
        }
        i
    }

    fn join(&mut self, a: usize, b: usize) {
        let (a, b) = (self.find(a), self.find(b));
        self.0[a.max(b)] = a.min(b);
    }
}

fn constant_address(expr: wasmparser::ConstExpr<'_>) -> std::result::Result<u32, Refusal> {
    let mut ops = expr.get_operators_reader();
    match (ops.read(), ops.read()) {
        (Ok(Operator::I32Const { value }), Ok(Operator::End)) => Ok(value as u32),
        _ => Err("it places static data at a computed address".to_string()),
    }
}

/// The blocks of a test module, or why none of them can be replayed. `salt`
/// is what the result depends on beside the module: the runner and its limits.
pub(super) fn blocks(wasm: &[u8], salt: &[u8]) -> std::result::Result<Vec<Block>, Refusal> {
    let mut m = TestModule::parse(wasm)?;
    if m.has_benches {
        return Err("it runs its bench blocks too".into());
    }
    if m.tests.is_empty() {
        return Err("it has no blocks".into());
    }
    // Two blocks with one title, or a function that took a block's export
    // name: the export does not say which code it is.
    let mut names = std::collections::HashSet::new();
    if m.tests
        .iter()
        .any(|(name, callable)| !callable || !names.insert(name.clone()))
    {
        return Err("two of its blocks share a name".into());
    }
    let mut module_salt = Vec::new();
    put_bytes(&mut module_salt, salt);
    for memory in &m.memories {
        // How much memory it STARTS with follows the static data.
        put_bytes(
            &mut module_salt,
            format!(
                "{} {} {:?} {:?}",
                memory.memory64, memory.shared, memory.maximum, memory.page_size_log2
            )
            .as_bytes(),
        );
    }
    let mut seen = Seen {
        round: 0,
        functions: vec![(0, 0); m.imports.len() + m.bodies.len()],
        memos: vec![(0, 0); m.independent.len() * 2],
    };
    let mut roots = Vec::new();
    for (name, _) in &m.tests {
        match m.exports.get(name.as_str()) {
            Some(root) if *root as usize >= m.imports.len() => roots.push(*root),
            _ => return Err(format!("it does not export {name}")),
        }
    }
    // Blocks that can reach one mutable module-level value belong together. A
    // block that reaches something unreadable may touch any of them.
    let mut groups = Groups((0..roots.len()).collect());
    let mut owner: HashMap<u32, usize> = HashMap::new();
    let mut keys = Vec::new();
    let mut unknown: Option<usize> = None;
    for (block, root) in roots.iter().enumerate() {
        let reached = m.reach(&[*root], &module_salt, &mut seen);
        for memo in reached.memos {
            // Two globals per value: the value, and whether it is computed.
            let value = memo / 2;
            if !m.independent[value as usize] {
                groups.join(*owner.entry(value).or_insert(block), block);
            }
        }
        if reached.unknown {
            groups.join(*unknown.get_or_insert(block), block);
        }
        keys.push(reached.key);
    }
    if let Some(unknown) = unknown {
        for block in owner.into_values() {
            groups.join(unknown, block);
        }
    }
    let mut members: BTreeMap<usize, Vec<usize>> = BTreeMap::new();
    for block in 0..roots.len() {
        members.entry(groups.find(block)).or_default().push(block);
    }
    for blocks in members.values().filter(|blocks| blocks.len() > 1) {
        let group_roots: Vec<u32> = blocks.iter().map(|b| roots[*b]).collect();
        let key = m.reach(&group_roots, &module_salt, &mut seen).key;
        for block in blocks {
            keys[*block] = key.clone();
        }
    }
    let names = std::mem::take(&mut m.tests);
    Ok(names
        .into_iter()
        .zip(keys)
        .enumerate()
        .map(|(block, ((export, _), key))| Block {
            export,
            group: groups.find(block),
            key,
        })
        .collect())
}

/// Feeds a `Hash` value to SHA-256.
struct ShaHasher(Sha256);

impl Hasher for ShaHasher {
    fn finish(&self) -> u64 {
        0
    }
    fn write(&mut self, bytes: &[u8]) {
        self.0.update(bytes);
    }
}

/// What a verdict depends on beside the module: this runner, the code
/// generator under it, and the limits a deep recursion or a big heap meets.
pub(super) fn environment_salt(engine: &Engine) -> Vec<u8> {
    let mut hasher = ShaHasher(Sha256::new());
    engine.precompile_compatibility_hash().hash(&mut hasher);
    let memory = std::env::var("MOONRUN_WT_MEMORY_MB").unwrap_or_default();
    let mut salt = Vec::new();
    put_bytes(&mut salt, FORMAT.as_bytes());
    put_bytes(&mut salt, env!("CARGO_PKG_VERSION").as_bytes());
    put_bytes(&mut salt, &hasher.0.finalize());
    put_bytes(&mut salt, memory.as_bytes());
    put_bytes(&mut salt, &(wasm_stack_bytes() as u64).to_le_bytes());
    salt
}

/// Where the launcher asked for results to be kept, and where it wants the
/// count of replayed blocks. Read once, before any guest runs, and removed
/// from the environment: a test may start `vibe` or `viberun` itself, and
/// that process must not answer into this run's report.
#[derive(Clone)]
pub(super) struct Request {
    directory: PathBuf,
    report: Option<PathBuf>,
}

impl Request {
    pub(super) fn take_from_environment() -> Option<Request> {
        let take = |name: &str| {
            let value = std::env::var_os(name).filter(|v| !v.is_empty());
            std::env::remove_var(name);
            value.map(PathBuf::from)
        };
        let directory = take("VIBE_TEST_RESULT_CACHE");
        let report = take("VIBE_TEST_RESULT_REPORT");
        directory.map(|directory| Request { directory, report })
    }
}

/// One run of a test module: which blocks are replayed and which are called.
pub(super) struct Run {
    request: Request,
    /// In module order: the export, its group, and whether a result stands in.
    blocks: Vec<(String, usize, bool)>,
    /// The file a group's pass is kept under, for the groups that run and may
    /// be recorded.
    record: HashMap<usize, PathBuf>,
}

impl Run {
    /// None when the module's blocks cannot be told apart; the caller then
    /// runs the module as it is.
    pub(super) fn plan(request: &Request, wasm_path: &str, engine: &Engine) -> Option<Run> {
        let wasm = fs::read(wasm_path).ok()?;
        let blocks = blocks(&wasm, &environment_salt(engine)).ok()?;
        let mut record = HashMap::new();
        for block in &blocks {
            if let Ok(key) = &block.key {
                let path = request.directory.join(format!("{key}.block"));
                record.insert(block.group, path);
            }
        }
        let mut replayed = std::collections::HashSet::new();
        record.retain(|group, path| {
            let known = path.is_file();
            if known {
                replayed.insert(*group);
            }
            !known
        });
        Some(Run {
            request: request.clone(),
            blocks: blocks
                .into_iter()
                .map(|b| {
                    let cached = replayed.contains(&b.group);
                    (b.export, b.group, cached)
                })
                .collect(),
            record,
        })
    }

    pub(super) fn all_replayed(&self) -> bool {
        self.blocks.iter().all(|(_, _, cached)| *cached)
    }

    /// Tell the launcher `<replayed> <blocks>`.
    pub(super) fn report(&self) {
        if let Some(path) = &self.request.report {
            let cached = self.blocks.iter().filter(|(_, _, cached)| *cached).count();
            let _ = fs::write(path, format!("{cached} {}\n", self.blocks.len()));
        }
    }

    /// Run the blocks no result stands in for, in the module's order and in
    /// one instance, as `_start` does. A failing block ends the run, and what
    /// passed before it is kept.
    pub(super) fn call_blocks(
        &mut self,
        instance: &wasmtime::Instance,
        store: &mut Store<HostState>,
    ) -> Result<()> {
        let mut last: HashMap<usize, usize> = HashMap::new();
        for (i, (_, group, _)) in self.blocks.iter().enumerate() {
            last.insert(*group, i);
        }
        for (i, (export, group, cached)) in self.blocks.iter().enumerate() {
            if *cached {
                continue;
            }
            let block: TypedFunc<i64, i64> = instance.get_typed_func(&mut *store, export)?;
            store.data_mut().guest_output = false;
            block.call(&mut *store, 0)?;
            if store.data().guest_output {
                self.record.remove(group);
            }
            if last[group] == i {
                if let Some(path) = self.record.remove(group) {
                    keep(&path);
                }
            }
        }
        Ok(())
    }
}

/// The file's existence is the result. A cache that cannot be written costs
/// the next run its replay and nothing else.
fn keep(path: &Path) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    // Empty on purpose: it costs an inode and no block, and a home collects one
    // for every version of every block.
    let _ = fs::File::create(path);
}

/// `viberun --test-keys <wasm>`: one line per block,
///   vibe::test-key<TAB><name><TAB><digest or -><TAB><group><TAB><why not>
/// or the reason the module has none, on stderr with exit status 1.
pub(super) fn print_keys(args: &[String]) -> Result<i32> {
    let [wasm_path] = args else {
        bail!("--test-keys: expected exactly one <wasm> argument");
    };
    let engine = Engine::new(&engine_config())?;
    let wasm = fs::read(wasm_path)?;
    let blocks = match blocks(&wasm, &environment_salt(&engine)) {
        Ok(blocks) => blocks,
        Err(why) => {
            eprintln!("viberun: {wasm_path}: every block always runs: {why}");
            return Ok(1);
        }
    };
    let mut out = io::stdout().lock();
    for block in blocks {
        let name = test_each::escape_field(
            block
                .export
                .strip_prefix("__test_")
                .unwrap_or(&block.export),
        );
        let (key, why) = match &block.key {
            Ok(key) => (key.as_str(), ""),
            Err(why) => ("-", why.as_str()),
        };
        writeln!(out, "vibe::test-key\t{name}\t{key}\t{}\t{why}", block.group)?;
    }
    Ok(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn leb(out: &mut Vec<u8>, mut value: u32) {
        while value >= 0x80 {
            out.push(value as u8 | 0x80);
            value >>= 7;
        }
        out.push(value as u8);
    }

    fn custom(wasm: &mut Vec<u8>, name: &str, payload: &[u8]) {
        let mut content = Vec::new();
        leb(&mut content, name.len() as u32);
        content.extend_from_slice(name.as_bytes());
        content.extend_from_slice(payload);
        wasm.push(0);
        leb(wasm, content.len() as u32);
        wasm.extend_from_slice(&content);
    }

    /// An offset no function of these modules has.
    const BEHIND_THE_END: usize = 9999;

    /// What the compiler says about a module written as text.
    #[derive(Default)]
    struct Built<'a> {
        /// (function, how many instructions precede it, kind)
        rows: Vec<(u32, usize, u32)>,
        layout: Vec<u32>,
        independent: Vec<u8>,
        own_report_text: bool,
        tests: Vec<&'a str>,
    }

    fn build(text: &str, built: &Built) -> Vec<u8> {
        let mut wasm = wat::parse_str(text).unwrap();
        let mut offsets: HashMap<(u32, usize), u32> = HashMap::new();
        let mut imported = 0;
        let mut defined = 0;
        for payload in Parser::new(0).parse_all(&wasm) {
            match payload.unwrap() {
                Payload::ImportSection(section) => imported = section.into_imports().count() as u32,
                Payload::CodeSectionEntry(body) => {
                    let mut ops = body.get_operators_reader().unwrap();
                    let mut i = 0;
                    while !ops.eof() {
                        let at = ops.original_position() - body.range().start;
                        offsets.insert((imported + defined, i), at as u32);
                        ops.read().unwrap();
                        i += 1;
                    }
                    defined += 1;
                }
                _ => {}
            }
        }
        let mut rows = built.rows.clone();
        rows.sort();
        let mut section = LINEMAP_MAGIC.to_vec();
        let mut last: Option<(u32, u32)> = None;
        for (function, op, kind) in rows {
            let offset = if kind == REF_GENERATED || kind == REF_INLINE_WASM {
                0
            } else {
                // BEHIND_THE_END is no instruction, and an offset past them.
                offsets.get(&(function, op)).copied().unwrap_or(op as u32)
            };
            let (f, o) = match last {
                Some((f, o)) if f == function => (0, offset - o),
                Some((f, _)) => (function - f, offset),
                None => (function, offset),
            };
            for value in [f, o, kind, 0] {
                leb(&mut section, value);
            }
            last = Some((function, offset));
        }
        custom(&mut wasm, "vibe.testrefs", &section);
        let mut state = Vec::new();
        leb(&mut state, STATE_FORMAT);
        leb(&mut state, built.layout.len() as u32);
        for address in &built.layout {
            leb(&mut state, *address);
        }
        leb(&mut state, 1);
        leb(&mut state, built.independent.len() as u32);
        state.extend_from_slice(&built.independent);
        state.push(built.own_report_text as u8);
        custom(&mut wasm, "vibe.teststate", &state);
        let mut tests = Vec::new();
        for name in &built.tests {
            leb(&mut tests, name.len() as u32);
            tests.extend_from_slice(name.as_bytes());
            tests.push(1);
        }
        custom(&mut wasm, "vibe_tests", &tests);
        wasm
    }

    /// One block, `t`, that calls `$helper`; `extra` is put in front of both.
    fn module(extra: &str, helper: &str) -> String {
        format!(
            "(module {extra} (memory (export \"memory\") 1) (global (mut i32) (i32.const 4096))
               (func $helper (result i64) {helper})
               (func (export \"__test_t\") (param i64) (result i64) call $helper))"
        )
    }

    fn one<'a>(rows: Vec<(u32, usize, u32)>) -> Built<'a> {
        Built {
            rows,
            layout: vec![4096],
            tests: vec!["__test_t"],
            ..Built::default()
        }
    }

    fn answers(text: &str, built: &Built) -> Vec<(usize, std::result::Result<String, Refusal>)> {
        blocks(&build(text, built), b"salt")
            .unwrap()
            .into_iter()
            .map(|b| (b.group, b.key))
            .collect()
    }

    fn key(text: &str, built: &Built) -> String {
        answers(text, built).remove(0).1.unwrap()
    }

    fn refusal(text: &str, built: &Built) -> String {
        answers(text, built).remove(0).1.unwrap_err()
    }

    const UNUSED: &str = "(func (result f64) f64.const 1)";

    #[test]
    fn a_digest_follows_the_code_a_block_reaches_and_nothing_else() {
        let base = key(&module("", "i64.const 1"), &one(vec![]));
        // A function in front moves every index.
        assert_eq!(base, key(&module(UNUSED, "i64.const 1"), &one(vec![])));
        assert_ne!(base, key(&module("", "i64.const 2"), &one(vec![])));
        assert_ne!(
            base,
            key(&module("", "i64.const 1 i64.const 0 i64.add"), &one(vec![]))
        );
        // Each pair is one body with one thing changed.
        let differ = |a: &str, b: &str| {
            assert_ne!(
                key(&module("", a), &one(vec![])),
                key(&module("", b), &one(vec![])),
                "{a} / {b}"
            );
        };
        differ("(local i32) i64.const 1", "(local f32) i64.const 1");
        differ("(local i32) i64.const 1", "(local i32 i32) i64.const 1");
        differ("(local i64 i64) local.get 0", "(local i64 i64) local.get 1");
        differ(
            "i32.const 0 i64.load offset=8",
            "i32.const 0 i64.load offset=16",
        );
        differ(
            "i64.const 1 i64.const 2 i64.add",
            "i64.const 1 i64.const 2 i64.sub",
        );
        differ(
            "i32.const 1 drop i64.const 1",
            "i32.const 2 drop i64.const 1",
        );
        differ(
            "(block (result i32) unreachable) unreachable",
            "(block (result f32) unreachable) unreachable",
        );
    }

    #[test]
    fn a_signature_a_tag_and_a_register_count() {
        let differ = |extra: [&str; 2], helper: &str| {
            assert_ne!(
                key(&module(extra[0], helper), &one(vec![])),
                key(&module(extra[1], helper), &one(vec![])),
                "{extra:?}"
            );
        };
        // The code of `$f` and of its caller are the same bytes.
        differ(
            [
                "(func $f (param i32) i64.const 0 drop)",
                "(func $f (param f32) i64.const 0 drop)",
            ],
            "unreachable call $f i64.const 1",
        );
        differ(
            [
                "(table 1 funcref) (type $t (func (param i32)))",
                "(table 1 funcref) (type $t (func (param f32)))",
            ],
            "unreachable call_indirect (type $t) i64.const 1",
        );
        differ(
            ["(tag (param i32))", "(tag (param f32))"],
            "unreachable throw 0",
        );
        let tags = "(tag (param i32)) (tag (param i32))";
        assert_ne!(
            key(&module(tags, "unreachable throw 0"), &one(vec![])),
            key(&module(tags, "unreachable throw 1"), &one(vec![]))
        );
        // The register of the runtime a module declares, by what it starts as.
        let read = module("", "global.get 0 i64.extend_i32_u");
        assert_ne!(
            key(&read, &one(vec![])),
            key(&read.replace("4096", "4100"), &one(vec![]))
        );
    }

    #[test]
    fn what_the_result_depends_on_beside_the_module_is_in_the_digest() {
        let wasm = build(&module("", "i64.const 1"), &one(vec![]));
        let with = |salt: &[u8]| blocks(&wasm, salt).unwrap().remove(0).key.unwrap();
        assert_ne!(with(b"one runner"), with(b"another"));
        let limited = module("", "i64.const 1").replace("\"memory\") 1)", "\"memory\") 1 2)");
        assert_ne!(
            key(&module("", "i64.const 1"), &one(vec![])),
            key(&limited, &one(vec![]))
        );
    }

    #[test]
    fn a_string_counts_as_its_text_wherever_it_lies() {
        let spread = |at: u32, len: u32, data: &str| {
            module(
                &format!("(data (i32.const {at}) \"{data}\")"),
                &format!("i64.const {at} i64.const 32 i64.shl i64.const {len} i64.or"),
            )
        };
        let rows = || one(vec![(0, 0, REF_STR)]);
        let base = key(&spread(64, 3, "abc"), &rows());
        assert_eq!(base, key(&spread(80, 3, "abc"), &rows()));
        assert_ne!(base, key(&spread(64, 3, "abd"), &rows()));
        assert_ne!(base, key(&spread(64, 2, "abc"), &rows()));

        let fat = |at: u64, data: &str| {
            module(
                &format!("(data (i32.const {at}) \"{data}\")"),
                &format!("i64.const {}", (at << 32) | 3),
            )
        };
        let rows = || one(vec![(0, 0, REF_STR_FAT)]);
        let base = key(&fat(64, "abc"), &rows());
        assert_eq!(base, key(&fat(80, "abc"), &rows()));
        assert_ne!(base, key(&fat(64, "abd"), &rows()));
        // In a runtime helper no row is needed, and a number that reads as an
        // empty text stays the number.
        let helper = || one(vec![(0, 0, REF_GENERATED)]);
        assert_eq!(
            key(&fat(64, "abc"), &helper()),
            key(&fat(80, "abc"), &helper())
        );
        assert_ne!(
            key(&fat(64, "abc"), &helper()),
            key(&fat(64, "abd"), &helper())
        );
        let number = |n: u64| module("(data (i32.const 256) \"abc\")", &format!("i64.const {n}"));
        assert_ne!(
            key(&number(256 << 32), &helper()),
            key(&number(257 << 32), &helper())
        );
        // The same bytes with no row: the text still counts, and so does the
        // number.
        let bare = key(&fat(64, "abc"), &one(vec![]));
        assert_ne!(bare, key(&fat(64, "abd"), &one(vec![])));
        assert_ne!(bare, key(&fat(80, "abc"), &one(vec![])));
        assert!(refusal(&fat(64, "ab"), &rows()).contains("not in the static data"));
    }

    #[test]
    fn an_assert_counts_as_its_distance_from_the_first_in_its_function() {
        let asserts = |offsets: [u32; 2]| {
            let text = |n: u32| format!("assert_eq failed\\0a  at off={n}\\0a  expected: ");
            let len = |n: u32| text(n).replace("\\0a", "\n").len() as u64;
            let value = |at: u64, n: u32| (at << 32) | len(n);
            module(
                &format!(
                    "(data (i32.const 64) \"{}\") (data (i32.const 256) \"{}\")",
                    text(offsets[0]),
                    text(offsets[1])
                ),
                &format!(
                    "i64.const {} drop i64.const {}",
                    value(64, offsets[0]),
                    value(256, offsets[1])
                ),
            )
        };
        let rows = || one(vec![(0, 0, REF_STR_FAT), (0, 2, REF_STR_FAT)]);
        let base = key(&asserts([5, 25]), &rows());
        assert_eq!(base, key(&asserts([95, 115]), &rows()));
        assert_ne!(base, key(&asserts([5, 26]), &rows()));
        // Not in a program that writes such a text itself: which of the two
        // this one is cannot be told, and the program may look at its own.
        let own = || Built {
            own_report_text: true,
            ..rows()
        };
        assert_ne!(
            key(&asserts([5, 25]), &own()),
            key(&asserts([95, 115]), &own())
        );
        assert_eq!(
            assert_offset(b"assert_eq failed\n  at off=7\n  expected: "),
            Some(7)
        );
        assert_eq!(
            assert_offset(b"assert_eq failed\n  at off=\n  expected: "),
            None
        );
        assert_eq!(
            assert_offset(b"assert_eq failed\n  at off=7\n  expected: 1"),
            None
        );
        assert_eq!(
            assert_offset(b"assert_eq failed\n  at off=7x\n  expected: "),
            None
        );
    }

    #[test]
    fn what_a_trap_reports_does_not_count() {
        let guard = |trap: &str, at: u32| {
            module(
                &format!("(func $trap (param i64 i64) {trap})"),
                &format!("i64.const 7 i64.const {at} call $trap i64.const 1"),
            )
        };
        let rows = || one(vec![(0, 0, REF_GENERATED)]);
        let same =
            |trap: &str, rows: &Built| key(&guard(trap, 5), rows) == key(&guard(trap, 6), rows);
        assert!(same("local.get 1 drop unreachable", &rows()));
        assert!(same(
            "local.get 1 i64.eqz if unreachable end unreachable",
            &rows()
        ));
        // Only the last constant is known to be the place.
        let other = guard("unreachable", 5).replace("i64.const 7", "i64.const 8");
        assert_ne!(key(&guard("unreachable", 5), &rows()), key(&other, &rows()));
        // A helper that can return, and a function of the program.
        assert!(!same("local.get 1 i64.eqz if unreachable end", &rows()));
        assert!(!same(
            "local.get 1 i64.eqz if return end unreachable",
            &rows()
        ));
        assert!(!same("local.get 1 i64.eqz br_if 0 unreachable", &rows()));
        assert!(!same("unreachable", &one(vec![])));
    }

    #[test]
    fn a_function_value_counts_as_the_function() {
        let held = |slot: u32, other: &str, target: &str| {
            module(
                &format!(
                    "(table 8 funcref) (func $a (result i64) {target}) (func $b (result i64) {other})
                     (elem (i32.const {slot}) $a $b)"
                ),
                &format!("i64.const {}", slot * 4 + 2),
            )
        };
        let rows = || one(vec![(2, 0, REF_FN_VALUE)]);
        let base = key(&held(1, "i64.const 8", "i64.const 9"), &rows());
        assert_eq!(base, key(&held(3, "i64.const 8", "i64.const 9"), &rows()));
        assert_eq!(base, key(&held(1, "i64.const 7", "i64.const 9"), &rows()));
        assert_ne!(base, key(&held(1, "i64.const 8", "i64.const 10"), &rows()));
        let slot = |target: &str| {
            held(1, "i64.const 8", target).replace("i64.const 6)", "i32.const 1 i64.extend_i32_u)")
        };
        let rows = || one(vec![(2, 0, REF_TABLE_SLOT)]);
        assert_ne!(
            key(&slot("i64.const 9"), &rows()),
            key(&slot("i64.const 10"), &rows())
        );
    }

    #[test]
    fn a_checked_type_does_not_count_as_its_index() {
        let call = |before: &str| {
            module(
                &format!("(table 1 funcref) {before} (type $t (func))"),
                "i32.const 0 call_indirect (type $t) i64.const 1",
            )
        };
        assert_eq!(
            key(&call(""), &one(vec![])),
            key(&call("(type (func (param f32)))"), &one(vec![]))
        );
    }

    #[test]
    fn a_layout_address_counts_as_its_place_in_a_helper_only() {
        let at = |address: u32| {
            module("", &format!("i32.const {address} i64.extend_i32_u"))
                .replace("4096", &address.to_string())
        };
        let built = |address: u32, rows| Built {
            layout: vec![address],
            ..one(rows)
        };
        let helper = || vec![(0, 0, REF_GENERATED)];
        assert_eq!(
            key(&at(4096), &built(4096, helper())),
            key(&at(4104), &built(4104, helper()))
        );
        assert_ne!(
            key(&at(4096), &built(4096, vec![])),
            key(&at(4104), &built(4104, vec![]))
        );
    }

    /// Two memo pairs (`$x`, `$y`) and one function that reads each.
    fn sharing(blocks: &[&str]) -> (String, Vec<&'static str>) {
        const NAMES: [&str; 3] = ["__test_a", "__test_b", "__test_c"];
        let mut text = String::from(
            "(module (memory (export \"memory\") 1) (global (mut i32) (i32.const 4096))
               (global $x (mut i64) (i64.const 0)) (global $xd (mut i64) (i64.const 0))
               (global $y (mut i64) (i64.const 0)) (global $yd (mut i64) (i64.const 0))
               (func $x (result i64) global.get $x) (func $y (result i64) global.get $y)",
        );
        for (name, calls) in NAMES.iter().zip(blocks) {
            let calls: String = calls
                .split_whitespace()
                .map(|c| format!("call ${c} drop "))
                .collect();
            text.push_str(&format!(
                "(func (export \"{name}\") (param i64) (result i64) {calls} i64.const 0)"
            ));
        }
        text.push(')');
        (text, NAMES[..blocks.len()].to_vec())
    }

    fn shared(
        blocks: &[&str],
        independent: [u8; 2],
    ) -> Vec<(usize, std::result::Result<String, Refusal>)> {
        let (text, tests) = sharing(blocks);
        answers(
            &text,
            &Built {
                layout: vec![4096],
                independent: independent.to_vec(),
                tests,
                ..Built::default()
            },
        )
    }

    #[test]
    fn blocks_that_share_a_mutable_value_are_one_unit() {
        let groups =
            |answers: Vec<(usize, _)>| answers.into_iter().map(|a| a.0).collect::<Vec<_>>();
        assert_eq!(groups(shared(&["x", "y", "x"], [0, 0])), [0, 1, 0]);
        assert_eq!(groups(shared(&["x", "x y", "y"], [0, 0])), [0, 0, 0]);
        // A value nothing can change links nobody.
        assert_eq!(groups(shared(&["x", "y", "x"], [1, 0])), [0, 1, 2]);
        // One value read twice, or two values.
        let reads = |second: &str| {
            let (text, tests) = sharing(&["x"]);
            let body = "(func $x (result i64) global.get $x";
            assert!(text.contains(body));
            let text = text.replace(body, &format!("{body} drop global.get ${second}"));
            let built = Built {
                layout: vec![4096],
                independent: vec![0, 0],
                tests,
                ..Built::default()
            };
            key(&text, &built)
        };
        assert_ne!(reads("x"), reads("y"));
        let answers = shared(&["x", "y", "x"], [0, 0]);
        assert_eq!(answers[0].1, answers[2].1);
        assert_ne!(answers[0].1, answers[1].1);
    }

    #[test]
    fn a_units_digest_says_which_of_its_blocks_share_what() {
        // `c` links the two values, so both programs are one unit of three
        // blocks, and each block on its own reaches the same shape in both:
        // the difference is whether `b` reads the value `a` changes.
        let together = shared(&["x", "x", "x y"], [0, 0]);
        let apart = shared(&["x", "y", "x y"], [0, 0]);
        assert_eq!(together.iter().map(|a| a.0).max(), Some(0));
        assert_eq!(apart.iter().map(|a| a.0).max(), Some(0));
        assert_ne!(together[0].1, apart[0].1);
    }

    #[test]
    fn a_block_that_runs_inline_wasm_has_no_digest() {
        // `memory.grow` in one block shows in `memory.size` in the next, and
        // both depend on how much memory the module starts with.
        let text = module("", "memory.size i64.extend_i32_u");
        assert!(refusal(&text, &one(vec![(0, 0, REF_INLINE_WASM)])).contains("inline wasm"));
        key(&text, &one(vec![]));
    }

    #[test]
    fn a_block_that_can_reach_the_host_has_no_digest() {
        let host = |module_name: &str, name: &str| {
            module(
                &format!("(import \"{module_name}\" \"{name}\" (func $host (result i64)))"),
                "call $host",
            )
        };
        let why = refusal(&host("vibe", "read_file"), &one(vec![]));
        assert_eq!(why, "it can reach the host: vibe.read_file");
        key(&host("spectest", "print_char"), &one(vec![]));
        // One such block keeps its whole unit running.
        let (text, tests) = sharing(&["x h", "x", "y"]);
        let text = text.replace(
            "(module",
            "(module (import \"vibe\" \"now\" (func $h (result i64)))",
        );
        let answers = answers(
            &text,
            &Built {
                layout: vec![4096],
                independent: vec![0, 0],
                tests,
                ..Built::default()
            },
        );
        assert!(answers[0].1.is_err() && answers[1].1.is_err() && answers[2].1.is_ok());
    }

    #[test]
    fn what_cannot_be_read_has_no_digest() {
        let why = refusal(
            &module(
                "(table 1 funcref)",
                "i32.const 0 table.get 0 drop i64.const 1",
            ),
            &one(vec![]),
        );
        assert_eq!(why, "it uses the instruction TableGet");
        // A row that is not at the reference it names.
        let wrong = one(vec![(0, 0, REF_FN_VALUE)]);
        assert!(
            refusal(&module("", "i32.const 1 drop i64.const 1"), &wrong).contains("not of kind")
        );
        let behind = one(vec![(0, BEHIND_THE_END, REF_STR_FAT)]);
        assert!(refusal(&module("", "i64.const 1"), &behind).contains("not at an instruction"));

        let good = module("", "i64.const 1");
        let whole = |wasm: &[u8]| blocks(wasm, b"").err().unwrap();
        assert!(whole(&wat::parse_str(&good).unwrap()).contains("recorded no test references"));
        let benches = good.replace("(func $helper", "(func $helper (export \"__bench_b\")");
        assert!(whole(&build(&benches, &one(vec![]))).contains("bench"));
        let mut twice = one(vec![]);
        twice.tests = vec!["__test_t", "__test_t"];
        assert!(whole(&build(&good, &twice)).contains("share a name"));
        let mut none = one(vec![]);
        none.tests = vec![];
        assert!(whole(&build(&good, &none)).contains("no blocks"));
        let mut values = one(vec![]);
        values.independent = vec![0];
        assert!(whole(&build(&good, &values)).contains("not laid out"));
    }

    #[test]
    fn a_block_behind_something_unreadable_joins_every_shared_value() {
        let (text, tests) = sharing(&["x", "y", "odd"]);
        let text = text.replace(
            "(func $x ",
            "(table 1 funcref) (func $odd (result i64) i32.const 0 table.get 0 drop i64.const 1) (func $x ",
        );
        let answers = answers(
            &text,
            &Built {
                layout: vec![4096],
                independent: vec![0, 0],
                tests,
                ..Built::default()
            },
        );
        assert!(answers
            .iter()
            .all(|(group, key)| *group == 0 && key.is_err()));
    }
}
