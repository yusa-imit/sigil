# Changelog

All notable changes to this project are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); this project versions per
`citadel/protocol/VERSIONING.md` (MINOR may break during `0.x`).

## [Unreleased]

### Removed

- The program `sigil`, which could print the version of the library and nothing else. `zig build`
  compiles the library with its tests now, so `zig build -Dtarget=...` checks all of it for a machine
  that is not at hand.
- `sigil.msgpack` and `sigil.cbor`. They were for the messages of synod, which has a layout of its own
  (its ADR-0011), and nobody else uses them. The tag v0.7.0 has them, with their test vectors.

### Fixed

- `json.parse_value` compared each key of an object with all keys before it, so the time grew with the
  square of the number of keys. An object with 1,000 keys takes 0.3 ms and not 4.8, and one with
  80,000 keys 32 ms and not 36 seconds. A small object, with 10 keys, takes a sixth less.
- `toml.stringify` refused a struct that has a null field (`Unrepresentable`). A null field with the
  default `null` is left out now, and reads back as null. A null that would not read back is refused as
  before: that of a field with no default or another one, and one in an array, a map or a union.
- A TOML string that is not closed on its line was reported as "unescaped control character", for the
  newline. The message is "string has no closing quote on its line". The error is `ControlCharacter` as
  before.

## [0.7.0] - 2026-12-27

### Changed

- **Zig 0.17.1** is required (`minimum_zig_version`), up from 0.16.0. The public API is unchanged; a
  project still on Zig 0.16 stays on v0.6.0.

### Fixed

- `UnknownField` points at the unknown key in TOML, and at its value in JSON, CBOR and
  MessagePack. It pointed at the table or object around it, which for a misspelled key at the top
  of a file is line 1. The message is unchanged.

### Known issues

- JSONPath has no `match` and no `search`.
- `yaml`, `proto`, `csv` and `config` ship nothing yet.

## [0.6.0] - 2026-11-05

### Added

- `zig build bench` measures msgpack and CBOR decode and encode (plan 007 item 10) over the
  seeded record tree re-encoded per format (`bench/binary.zig`): msgpack decode ~303 MB/s, encode
  ~591 MB/s (PRD target > 1 GB/s not met, tuning is a later plan), CBOR decode ~144 MB/s, encode
  ~537 MB/s.
- `sigil.msgpack.decoder.Reader` (plan 007 item 2): a pull reader for MessagePack heads over one
  slice, with every format family, integers normalized to `int` below 2^63, bit-exact float
  widening, strict UTF-8 `str`, borrowed `bin`/`ext` payloads, the ADR 0006 bomb rule and
  `byte N` diagnostics (line 1, col = offset + 1).
- `sigil.msgpack.decoder.parse_value` (plan 007 item 3): builds a `Value` in one pass on an
  explicit `[nesting_max]Frame` stack, one arena allocation per container. String-only map keys
  (`NonStringKey`), `DuplicateKeyPolicy`, ext -1 timestamps in the 32/64/96-bit forms, other ext
  types `UnsupportedExt`, `TooDeep` at the head that opens level `depth_max + 1`, trailing bytes
  refused. `ParseValueError` has the 11 variants of ADR 0006.
- `sigil.msgpack.encoder` and the `sigil.msgpack` facade (plan 007 item 4): `parse_value`,
  `parse(T)`, `write_value` and `stringify(T)`. The writer takes the shortest head for every
  integer, `float 32` when exact, one quiet NaN (`ca 7fc00000`), `str`/`bin`/array/map heads at
  the 31/255/65535 boundaries and the `ext -1` timestamp forms; an offset or a local timestamp
  is `Unrepresentable`. `WriteValueError` has 5 variants. The stub `Error` is replaced.
- `sigil_options.bytes` (ADR 0006 section 10): a tuple of `[]const u8` / `?[]const u8` field
  names that map to `.bytes` instead of `.string`. Misuse is a compile error.
- `sigil.core.DuplicateKeyPolicy`: moved from `json` (still re-exported as
  `sigil.json.DuplicateKeyPolicy`).
- `sigil.cbor.decoder.Reader` (plan 007 item 5): a pull reader for CBOR heads (RFC 8949 majors
  0-7, indefinite lengths with `stop`, half/single/double floats widened exactly, per-chunk
  strict UTF-8), a bounded frame stack that decides break placement, indefinite string chunks and
  `TooDeep`, the ADR 0006 bomb rule, and `byte N` diagnostics. ADR 0006 section 5 clarified: a
  scalar adds no depth level.
- `sigil.cbor.decoder.parse_value` (plan 007 item 6, code in `cbor/tree.zig`): builds a `Value`
  in two scans of the same bytes, the first validating the grammar and counting every
  indefinite item, the second allocating each array, map and string once at its final size.
  Definite and indefinite containers and strings (an indefinite text string is a valid key),
  string-only keys (`NonStringKey`), `DuplicateKeyPolicy`, tag 0 (`instant`, offset kept), tag 1
  (integer, or float split into seconds and nanoseconds rounded half to even), tags 2 and 3 up
  to 64 significant bits (`IntegerAboveMax`, `IntegerBelowMin`), other tags `UnsupportedTag`,
  other simple values `UnsupportedSimple`, a tag is a depth level. `ParseValueError` has the 17
  variants of ADR 0006.
- `sigil.cbor.encoder` and the `sigil.cbor` facade (plan 007 item 7): `parse_value`, `parse(T)`,
  `write_value` and `stringify(T)`. The writer uses preferred serialization: the shortest head
  for every integer, the shortest of f16/f32/f64 that keeps the value bit for bit, one quiet
  NaN (`f9 7e00`), definite lengths only. `StringifyOptions.deterministic` sorts map keys
  shorter-first then bytewise (RFC 8949 4.2.1); the sorted bytes are a wire surface. A timestamp
  is tag 0 text when it has an offset, else tag 1 with an integer or an exact f64; a local kind,
  a year outside 0000-9999 and an inexact fraction are `Unrepresentable`. Reflect errors are
  located by `cbor/locate.zig` (`byte N`, indefinite items and tags included). The stub `Error`
  is replaced; `WriteValueError` has 5 variants.
- Official vectors for both binary formats (plan 007 item 8, ADR 0006 section 10), test-only:
  `tests/msgpack-test-suite/` (MIT, upstream `dist` JSON, commit e04f6ed): 15 files, 85 cases,
  233 encodings, 222 decode to the named value, 11 pinned unsupported (ext types other than -1,
  `UnsupportedExt`), 78 of 78 re-encodings are one of the listed encodings. `tests/cbor/`: the 82
  items of RFC 8949 Appendix A: 71 accepted, 11 pinned unsupported (2^64, -2^64 and -2^64-1,
  `undefined` and simple values, tags 23/24/32, integer map keys), 54 of 54 `roundtrip` items
  re-encode byte for byte. Expectations are decoded with `std.json` through
  `core/json_compare.zig`, so no format module imports `json/`.
- Round-trip property, mutation and fuzz for both binary formats (plan 007 item 9), sharing the
  test-only harness `core/binary_property.zig`: 1,000 seeded normal-form trees (every kind, the
  head-size boundaries, ext/tag timestamps) go encode -> decode -> `eql` -> encode byte for byte
  (CBOR also under `deterministic`); 3,464 msgpack and 2,256 CBOR seeded mutations of the
  vectors and of generated encodings are accepted with a fixed-point re-encoding and an arena
  under 96 bytes per input byte, or rejected with a position; one `std.testing.fuzz` entry per
  format with pinned seed verdicts.

## [0.5.0] - 2026-10-28

Plan 006 (Phase 3A): `sigil.toml` is real. A TOML 1.0 parser and writer over `Value`, passing
the full toml-test v2.2.0 TOML 1.0.0 corpus, with no recursion and no allocation after setup.

### Added

- `sigil.core.timestamp` (plan 006 item 2): proleptic Gregorian civil date <-> days and RFC 3339
  / TOML datetime `parse` and `format` for all four kinds, shared with future CBOR tag 0.
- `sigil.toml.lexer` (plan 006 item 3): a pull lexer for TOML structure, comments, keys and the
  four string forms (`Lexer.next` with `Mode` `.key`/`.value`, `decode_string`).
- `sigil.toml.scalar` (plan 006 item 4): `parse` classifies a lexer scalar run into a `Value`
  (booleans, `i64` integers incl. `0x`/`0o`/`0b`, floats, `inf`/`nan`, the four datetimes); the
  lexer now returns `date time` with one space as a single run.
- `sigil.toml.parser` and `toml/scratch.zig` (plan 006 item 5): `parse_value` for dotted keys,
  `[table]` and `[[array]]` headers and scalar values, with the ADR 0005 redefinition state
  machine (`DuplicateKey`, `TableRedefined`, `TypeConflict`, `TooDeep`) reported at line:col.
- `toml/parser.zig` arrays and inline tables (plan 006 item 6): mixed-type arrays with newlines,
  comments and a trailing comma, single-line inline tables frozen on close, on an explicit
  bounded frame stack.
- `sigil.toml` facade (plan 006 item 7): `toml.parse_value`, `toml.parse(T)` through
  `reflect.parse`, `ParseOptions`, `ParseError` (25 variants), replacing the stub
  `Error = error{NotImplemented}`. A reflect failure is re-located to the line:col of the key (or
  array element) its key path names; the message stays reflect's.
- TOML conformance (plan 006 item 8): the TOML 1.0.0 cases of toml-test v2.2.0 (MIT) vendored in
  `tests/toml-test/` and run by `toml/conformance_test.zig`. Counts: 679 cases (474 invalid, 205
  valid); 679 pass, 0 pinned divergent. Invalid cases are rejected with a line:col; valid cases
  equal their tagged-JSON expectation.
- `sigil.toml.writer` (plan 006 item 9): `toml.write_value` and `toml.stringify(T)` write a map
  order-preserving, so parse -> write -> parse is `eql`: key/value lines, then the trailing run
  of tables (`[a.b]`) and arrays of tables (`[[a]]`), every other nested map inline. Keys are
  bare or basic-quoted, floats always carry `.` or an exponent (or are `inf`/`nan`), timestamps
  print per kind. No allocation, explicit frame stacks. `WriteValueError` (6 variants):
  `.null`, `.bytes`, a `.uint` above `maxInt(i64)` and a year past 9999 are `Unrepresentable`.
- TOML round-trip property and mutation (plan 006 item 10, `toml/roundtrip_test.zig`): 1,000
  seeded `Value` trees go write -> parse -> `eql` and a second write is byte-identical; all 205
  valid corpus files go parse -> write -> parse; 1,640 seeded byte mutations of them (663
  accepted and round-tripped, 977 rejected with a line:col) and a `std.testing.fuzz` entry hold
  the same oracle: invariants on every accepted tree, a typed error with a position otherwise.

### Changed

- `core.number.format_float` (shared shortest round-trip float text) moved out of `json/writer`
  so JSON and TOML use one implementation; JSON output is unchanged.
- `core.Timestamp` gains a required `kind` field (`instant`, `local_datetime`, `local_date`,
  `local_time`) and `check_invariants` (ADR 0005 section 2). Breaking for code that builds a
  `Timestamp` literal; allowed in a foundation MINOR during 0.x.

## [0.4.0] - 2026-10-19

Plan 005 (Phase 2E): `sigil.path` is real. JSON Pointer, Merge Patch, Patch and a JSONPath
subset (everything but `match`/`search`) over `Value`, with no recursion and no allocation after
setup.

### Added

- ADR 0004, the path contract (plan 005 item 1): borrowed read results, path-copy atomic Patch
  and Merge Patch, bounded JSONPath `compile`/`select`, one error vocabulary; amends PRD §4.4.
- `sigil.path.pointer` (plan 005 item 2): RFC 6901 `parse` into a caller-supplied segment
  buffer (`segments_max` 128, byte-column diagnostics), allocation-free `resolve` returning a
  borrowed `?*const Value`, `format`, `index_of`, `segment_eql`.
- `sigil.path.merge` (plan 005 item 3): RFC 7386 `apply(tree, patch)` by path copying and one
  `tree.root` swap, explicit bounded stack, `TooDeep` at `nesting_max`; the patch is deep-copied
  into the tree (internal `path/clone.zig`), so nothing aliases it. Appendix A passes verbatim.
- `sigil.path.patch` (plan 005 item 4): RFC 6902 `apply(tree, ops, diag)` for `add`, `remove`,
  `replace`, `move`, `copy`, `test`; each op rebuilds the spine, `tree.root` is assigned once
  after the last op, so any failure leaves the tree untouched; `PatchError` as in ADR 0004
  (`op <index>: <reason>` diagnostics). `copy`/`move` deep-copy their source, so a tree never
  holds a subtree twice. Appendix A (successes and failures) and a seeded model pass.
- `sigil.path.jsonpath` (plan 005 item 5): `compile(*Program, query, diag)` parses the RFC 9535
  grammar without filters into a fixed-size `Program` (names, indices, `*`, slices, `..`,
  selector lists); limits `segments_max` 32, `selectors_max` 64, `query_len_max` 1024; typed
  `QueryError` with byte-column diagnostics. Filters follow in item 7.
- `sigil.path.jsonpath.select` (plan 005 item 6): `select(program, root, out)` evaluates a
  `Program` with an explicit `nesting_max` frame stack (no recursion, no allocation), in document
  order with duplicates kept; results are pointers into the document, `OutOfSpace` one past
  `out.len`, `TooDeep` for a container nested past `nesting_max`. RFC 9535 section 1.5, 2.3 and
  2.5.2 examples and a seeded model against a level-by-level reference pass.
- JSONPath filters (plan 005 item 7): `?expr` with `== != < <= > >=`, `&&`, `||`, `!`,
  parentheses, existence tests of `@`/`$` queries, literals and `length`, `count`, `value`;
  numbers compare by exact value across `int`/`uint`/`float`, NaN never matches. New
  `QueryError` variants `FilterTooDeep`, `FilterTooLong`, `UnsupportedFunction` (`match`,
  `search`) and `UnknownFunction`; limits `filter_depth_max` 8, `filters_max` 32, `exprs_max`
  128, `queries_max` 32; embedded queries share one pool of `segments_max` segments and
  `selectors_max` selectors. `Selector` gains a `filter` variant (exhaustive switches over it
  need an arm). Container equality ignores map key order and compares numbers by value. RFC
  9535 section 2.3.5.3 examples pass verbatim.
- JSONPath conformance (plan 005 item 8): `path/conformance_test.zig` runs the vendored
  jsonpath-standard compliance suite (`tests/jsonpath/cts.json`, commit 20ebdcc, BSD-2 license
  and notice beside it). Counts, asserted: 715 tests (249 invalid, 466 valid), 659 pass, 56
  pinned unsupported (`match`/`search`, 24 + 32 tagged), 0 divergent.
- Path benchmarks (plan 005 item 9): `zig build bench` adds `path.pointer.resolve`,
  `path.jsonpath $..*` and `path.jsonpath filter` over the seeded ~1 MiB document, printing ns per
  match beside MB/s; numbers recorded in `docs/plans/000-inherited.md` (measured, not tuned).
- TOML benchmarks (plan 006 item 11): `zig build bench` adds `toml.parse_value`, `toml.parse(T)` and
  `toml.write_value` over a seeded ~100 KB `[[records]]` document, printing ms per iteration beside
  MB/s; numbers recorded in `docs/plans/000-inherited.md` (measured, not tuned).

### Removed

- `sigil.path.Error` (`error{NotImplemented}`), the stub set: each path file declares its own.

## [0.3.0] - 2026-10-14

Plan 004 (Phase 2A-2C, JSON) and the first tag. Plans 002 and 003 (Phase 1A-1D: `core/` and
`reflect/`) are included. A `zig fetch` now gives a consumer `Value`, reflection, and a working
JSON reader and writer; every other format module is still an empty stub.

### Removed

- `sigil.config.load`, `Watcher` and their option and error types: ADR 0001 forbids
  `error.NotImplemented` in a tagged API. Their final signatures stay in
  `docs/adr/0001-io-convention.md`; Phase 5 restores them with an implementation.

### Added

- JSON benchmarks (plan 004 item 10): `zig build bench` generates one seeded ~1 MiB document and
  prints MB/s for `json.dom.parse`, `json.write.minified` and `json.parse(T)` plus arena bytes
  per input byte; CI now runs the step. Numbers are recorded in `docs/plans/000-inherited.md`.
- `json.parseFile` and `json.stringifyFile` (plan 004 item 9, ADR 0003 section 9) in
  `json/file.zig`: both take `arena` and a final `diag`; `bytes_max` gives `InputTooLarge`
  (inclusive boundary); std's file errors are collapsed by hand into `FileNotFound`,
  `AccessDenied`, `ReadFailed`, `NoSpaceLeft`, `WriteFailed` plus passed-through `Canceled` and
  `OutOfMemory`. `stringifyFile` converts before it touches the file, then writes one trailing
  newline. The `root.zig` parity test now pins 7 parameters. `json.Error` lost `NotImplemented`
  and `scratch_bytes_min` is gone.
- `json.parse(T)`, `json.stringify`, `json.parse_value` and `json.write_value` (plan 004 item 8):
  the in-memory path is the DOM then `reflect.parse`, and `reflect.stringify` then the writer.
  A `reflect` failure is upgraded from a path to the source line:col by `scanner.locate`, which
  re-scans the input along the `reflect.Path` within `depth_max`. `raw_eql`, `parse_traced`
  and `Context.trace` carry the path; `json.StringifyOptions` is now the writer's.
- `json/scanner.zig`: the pull tokenizer over one complete slice (plan 004 item 2) with
  object/array structure, literals, RFC 8259 numbers, `depth_max` nesting and line:col
  diagnostics.
- `json/scanner.zig` strings (plan 004 item 3): `.key`/`.string` tokens are validated whole
  (strict UTF-8, no raw byte below 0x20, escape syntax, surrogate pairing) with the new
  `InvalidEscape`, `LoneSurrogate`, `ControlCharacter` and `InvalidUtf8` errors, plus
  `decode_string(raw, out)`, which cannot fail on a validated token. A seed-corpus differential
  fuzz against `std.json.validate` runs in `zig build test`.
- `json/dom.zig` (plan 004 item 4): `parse(tree, input, options, diag)` builds a `Value` in a
  `ValueTree` in two scans with no recursion, copying every string, keeping `i64`/`u64`/`f64`
  distinct through `core.number`, and applying the `reject`/`last` duplicate-key policy.
  `Map.index_of` is the new core primitive behind it.
- `json/suite_test.zig` and `tests/json/` (plan 004 item 7): the MIT-licensed JSONTestSuite
  corpus (318 files) vendored with its license. Every `y_` parses, every `n_` fails with a
  nonzero line:col, and the 35 `i_` outcomes are pinned.
- `json/roundtrip_test.zig` (plan 004 item 6): 1,000 seeded canonical `Value`s and the number
  edges survive write, `dom.parse` and `core.eql` in minified, pretty and `sort_keys` output.
- `json/writer.zig` (plan 004 item 5): `write(w, value, options, diag)` emits minified or pretty
  JSON with no recursion and no allocation, orders keys by byte with `sort_keys`, writes floats
  that always re-parse as floats, and refuses `.bytes`, `.timestamp`, NaN and infinity with an
  `Unrepresentable` key-path diagnostic. `reflect.context.write_diagnostic` is the public form of
  the path message `Context.fail` already rendered.
- `core.diagnostics.Position`, `position_of` and `snippet_of`: line:col in bytes and the
  failing line, computed from an offset only on failure.
- `docs/adr/0003-json-contract.md`: the JSON scanner, position, error, DOM-sizing, strictness
  and writer contract (plan 004 item 1); amends ADR 0001's json signatures and PRD §4.2/§4.3/§5.
- `core/value.zig`: the `Value` union, `Timestamp`, an insertion-ordered `Map` over a
  caller-supplied entry buffer (`put` returns `DuplicateKey`/`OutOfSpace`), and a structural
  `eql` with an explicit bounded stack (`nesting_max` = 128). Re-exported from `sigil.core`.
- `core/tree.zig`: `ValueTree`, the arena that owns a document's strings, bytes, arrays and
  map buffers, with `dupe_string`/`dupe_bytes`/`dupe_array`/`new_map`/`dupe_key` builders.
- `core/diagnostics.zig`: `Diagnostics{line, col, message, snippet}`, the position-carrying
  parse failure report every format module fills. `DiagnosticsType(comptime limits: Limits)`
  sizes fixed inline buffers at comptime (no allocation); input over a limit is truncated to
  exactly that limit with a `truncation_marker` appended, never silently dropped.
- `core/number.zig`: decimal literal text -> `Value` (`.int`/`.uint`/`.float`), exact, no
  silent int -> float coercion. `is_decimal_literal`/`classify` gate the grammar;
  `parse_integer` prefers `.int`, widens to `.uint` only past `maxInt(i64)`, and returns a
  typed `IntegerAboveMax`/`IntegerBelowMin` error only past `maxInt(u64)`/`minInt(i64)`;
  `parse_float` returns `FloatOutOfRange` on a finite literal that rounds to infinity, never a
  silent `inf`. Re-exported from `sigil.core`.
- `core/unicode.zig`: strict UTF-8 validation (`find_invalid`) per Unicode Table 3-7, reporting
  the byte offset and reason (`overlong`, `surrogate`, `above_max`, `truncated`,
  `stray_continuation`) of the first bad sequence; input over `maxInt(u32)` bytes is
  `InputTooLarge`. Re-exported from `sigil.core`.
- `core/unicode_escape.zig`: the format-agnostic escape primitives. `encode` (codepoint ->
  UTF-8, surrogates and > U+10FFFF are `InvalidCodepoint`), `parse_hex4` (`\uXXXX` digits),
  `decode_utf16` (surrogate-pair combining; a lone surrogate is `LoneSurrogate`, never U+FFFD),
  and `write_escaped` (`"`, `\\`, control escapes, and `\uXXXX` under the `ascii_only` policy;
  invalid UTF-8 is refused before anything is written). Re-exported from `sigil.core`.
- `reflect/options.zig`: `resolve(T)` turns a type's `pub const sigil_options` (`rename`,
  `rename_all`, `deny_unknown_fields`) into a comptime table of Zig name, wire name and default
  presence; `find_wire` looks a wire name up. Every misuse is a `@compileError`, checked by
  17 fixtures under `tests/compile_errors/`. Exposed as `sigil.reflect.options`.
- `reflect/context.zig` and `reflect/parse.zig`: `sigil.reflect.parse.parse(T, tree, value, diag)`
  for scalars (`bool`, sized ints, `f32`/`f64`, `[]const u8`, exhaustive enums, `?T`,
  `Timestamp`, `Value`), the `ParseError` set, the key `Path` and `Context` (`fail`,
  `parse_child`), and `core.diagnostics.position_none` for path-only messages.
- `reflect/parse.zig`: plain structs (through the options table: defaults, `MissingField`,
  `UnknownField` under `deny_unknown_fields`), `[N]T` (`LengthMismatch`) and `[]T`/`[]const T`
  (one arena allocation of exactly `array.len`). Entering a 129th nested container is
  `TooDeep`. Packed structs, tuples, `comptime` fields and sentinel slices or arrays are
  `@compileError`s.
- `reflect/parse.zig`: externally tagged unions (a void variant is its tag string, any other
  variant a one-entry map; `UnknownEnumValue` for an unknown tag), `std.array_hash_map.String(V)`
  maps (order-preserving, one arena reservation of `map.count`, borrowed keys), and the
  `sigilParse`/`sigilStringify` hook pair (same `Context`, so path and depth continue). An
  unpaired or mistyped hook and an untagged union are `@compileError`s.
- `reflect/stringify.zig`: `sigil.reflect.stringify.stringify(T, tree, value, diag)`, the mirror
  of `parse` for every supported type, options table and hook included. Signed integers are
  `.int`, unsigned ones `.int` up to `maxInt(i64)` and `.uint` above; a `[]const u8` or map key
  that is not UTF-8 is `InvalidUtf8`, never `.bytes`. Strings, arrays, maps and `Value` fields
  are copied into the tree. `Context.stringify_child` and `Context.fail_stringify` serve
  `sigilStringify` hooks; the 129th nested container is `TooDeep`.
- `reflect/roundtrip_test.zig`: a seeded property test (1,000 seeds) over a matrix of every
  supported kind nested several containers deep: `stringify` -> `parse` must equal the
  original and a second `stringify` must be `eql` to the first. A failure logs its seed.
- `core.Error`: the union `number.Error || unicode.Error || EscapeError || {TooDeep,
  OutOfMemory}`, replacing the `NotImplemented` placeholder; a comptime test pins its members.

### Fixed

- `bench/main.zig`: ported to Zig 0.16 (`process.Init`, `Io.Clock.awake`, `std.mem.find`); the
  harness is now compiled by `zig build test`, so it can no longer rot unnoticed.
- `tools/tidy.zig`: moved `tidy_baseline.txt` from the repo root to `tools/` — the root was
  outside `citadel/protocol/DOCS.md`'s allowed file list. `--baseline`'s default now points at
  `./tools/tidy_baseline.txt`; no behavior change for `zig build tidy`.
- `tools/tidy.zig`: the directory walk (`walkDir15`/`descendDir15`, `walkDir16`/`descendDir16`)
  was unbounded mutual recursion — a pathologically deep or symlink-cyclic tree would recurse
  without limit. Threaded a `depth: usize` through all four functions; past `dir_depth_max` (64)
  they now return `error.NestingTooDeep` instead of descending further (operating error, not
  caller error, so a typed return, not an assert). `std.Io.Dir.walkSelectively` (std's own
  explicit stack) was tried in place of hand-rolled recursion for the 16-path but crashed on
  Linux CI with a "file descriptor used after closed" panic inside std's own walker — reverted
  to bounded recursion; see `STATE.md` for the follow-up note.

## [0.2.0] — 2026-09-12

Plan 001: Zig 0.16.0 migration and Tiger Style baseline. No tag or GitHub release — the
library is still all stub modules (`REALM.md`'s release quirk: `zig fetch` today would hand a
consumer an empty package), so this bump is manifest- and changelog-only.

### Added

- `zig build tidy`: a machine-enforced Tiger Style lint step (line length, function length with
  a shrinking baseline ratchet, `catch unreachable` proof-comment requirement, banned 0.15 APIs,
  missing `//!` headers, `usize` in wire-format structs) — hard-gates `zig build test`.
- The kingdom's `io: Io` convention, settled here first as the spike other realms copy:
  `comptime T` in the receiver slot, `io` immediately after; `config.load`, `json.parseFile`/
  `stringifyFile` given their final signatures (`docs/adr/0001-io-convention.md`).
- An assertion baseline on `main.zig` and `root.zig`, plus a `tidy` check enforcing the
  two-assertions-per-function average kingdom-wide as real modules land.

### Changed

- Migrated to Zig 0.16.0 end to end: `main(init: std.process.Init)`, `std.Io.File` stdout,
  `minimum_zig_version = "0.16.0"`, CI resolves the toolchain from the manifest.
- CI restored the native macOS test job (cross-compile alone no longer stood in for it).

### Fixed

- Repo hygiene left over from the kingdom restructure (stale `docs/milestones.md` references,
  CI `paths-ignore`).
- README reconciled with reality: module table marked `Planned` throughout, Zig badge to
  `0.16.x`, no `zig fetch` pointed at a tag that was never cut.
- A `catch unreachable` in `tools/tidy.zig` missing its own `// proof:` comment.
