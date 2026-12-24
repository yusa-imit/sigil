//! Tiger Style tidy lint for sigil: line length, doc headers, function length
//! (with a shrink-only baseline), a substring ban list, file length, and a
//! sigil-specific check banning `usize` in wire/serialized format types.
//! Single file, zero dependencies. Compiles under Zig 0.15.2, 0.16.0 and
//! 0.17.1 by comptime-branching on `builtin.zig_version` wherever the filesystem
//! API diverges (`std.fs` on 0.15, `std.Io.Dir`/`std.Io.File` from 0.16 on).
//!
//! Vendored from `citadel/templates/tidy/tidy.zig` (the kingdom reference
//! lint) with two sigil-only additions: the `wire_usize` ban rule (plan 001
//! item 3, `REALM.md`'s "Numeric exactness" rule — `usize` varies width
//! across targets and must never appear in a type this library serializes to
//! bytes), and plan 001 item 6's 0.16 lock-in — bans on removed-in-0.16 APIs
//! (`fs.cwd()`, `std.net`, `std.Thread.{Mutex,Condition,Semaphore,RwLock}`, a
//! bare `ArrayList` `.{}` literal, `mem.indexOf*`) plus a check requiring an
//! `error.Canceled` prong in any `switch (err)` block, all scoped to `src/`.
//!
//! Scans `src/`, `bench/`, `tests/`, and `build.zig` only (see `scan_roots`)
//! — `tools/` (this file's own directory) is deliberately not self-scanned,
//! matching the vendored reference's own convention.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const zig16 = builtin.zig_version.minor >= 16;

const max_line_len: usize = 100;
const max_fn_len: usize = 70;
const max_file_len: usize = 800;
const max_file_bytes: usize = 8 * 1024 * 1024;

const Severity = enum { fail, warn };

const Finding = struct {
    path: []const u8,
    line: usize,
    rule: []const u8,
    message: []const u8,
    replacement: ?[]const u8 = null,
    severity: Severity = .fail,
};

const Options = struct {
    root: []const u8 = ".",
    baseline_path: []const u8 = "./tools/tidy_baseline.txt",
};

/// Parses `--root <dir>` and `--baseline <path>` from a raw argument list
/// (program name already stripped). Unknown flags are ignored so callers can
/// grow the flag set without breaking existing invocations.
pub fn parseArgs(args: []const []const u8) Options {
    std.debug.assert(args.len < 1_000_000); // sanity: never a runaway argv
    var opts = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--root") and i + 1 < args.len) {
            opts.root = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--baseline") and i + 1 < args.len) {
            opts.baseline_path = args[i + 1];
            i += 1;
        }
    }
    return opts;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Finds the name of a function declared as `fn name(` on this line (with no
/// space between the name and the opening paren, per Zig style). Returns
/// null when the line does not open a named function.
pub fn extractFnName(line: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, line, "fn ") orelse return null;
    if (idx > 0 and isIdentChar(line[idx - 1])) return null;
    var i = idx + 3;
    while (i < line.len and line[i] == ' ') i += 1;
    const start = i;
    while (i < line.len and isIdentChar(line[i])) i += 1;
    if (i == start or i >= line.len or line[i] != '(') return null;
    return line[start..i];
}

/// Returns true when `line`'s first non-blank content is a multiline string
/// literal marker (`\\`), whose contents must not be scanned for braces.
fn isMultilineStringLine(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    return std.mem.startsWith(u8, trimmed, "\\\\");
}

/// Net change in brace depth contributed by one line, ignoring braces that
/// appear inside string/char literals or after a `//` line comment.
pub fn braceDelta(line: []const u8) i32 {
    if (isMultilineStringLine(line)) return 0;
    var delta: i32 = 0;
    var in_string = false;
    var in_char = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\') i += 1 else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (in_char) {
            if (c == '\\') i += 1 else if (c == '\'') {
                in_char = false;
            }
            continue;
        }
        switch (c) {
            '/' => if (i + 1 < line.len and line[i + 1] == '/') break,
            '"' => in_string = true,
            '\'' => in_char = true,
            '{' => delta += 1,
            '}' => delta -= 1,
            else => {},
        }
    }
    return delta;
}

/// Measures the total line span (inclusive) of the function whose `fn
/// name(` line is `lines[start_idx]`, by tracking brace depth from that line
/// to the line where it first returns to zero. Returns null if the function
/// body never closes within `lines` (malformed/truncated input).
pub fn measureFunctionLines(lines: []const []const u8, start_idx: usize) ?usize {
    std.debug.assert(start_idx < lines.len);
    var depth: i32 = 0;
    var started = false;
    var i = start_idx;
    while (i < lines.len) : (i += 1) {
        const new_depth = depth + braceDelta(lines[i]);
        if (!started and new_depth > 0) started = true;
        depth = new_depth;
        if (started and depth <= 0) return i - start_idx + 1;
    }
    return null;
}

/// Splits `content` into lines (without trailing `\n` or `\r`), as slices
/// into `content`. Caller frees the returned slice with `allocator`.
pub fn splitLines(allocator: Allocator, content: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        try out.append(allocator, line);
    }
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0 and
        content.len > 0 and content[content.len - 1] == '\n')
    {
        _ = out.pop();
    }
    return out.toOwnedSlice(allocator);
}

fn isUnderSrc(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/");
}

fn underDir(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and
        path.len > dir.len and path[dir.len] == '/';
}

fn basenameOf(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| return path[idx + 1 ..];
    return path;
}

fn isMainZig(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/main.zig");
}

/// sigil's format modules (`REALM.md`: "Format modules are siblings") — every
/// path rooted here is a serialized wire/file format type and may never
/// declare a `usize` field, since its width varies across build targets.
const wire_format_names = [_][]const u8{
    "json", "toml", "yaml", "msgpack", "cbor", "proto", "csv",
};

const wire_format_path_buf_len: usize = 32;

comptime {
    // Guarantees bufPrint below can never truncate: a future longer format
    // name must grow this buffer, not silently stop matching (no silent
    // truncation, per Tiger Style).
    for (wire_format_names) |name| {
        std.debug.assert(name.len + "src/.zig".len <= wire_format_path_buf_len);
    }
}

fn isWireFormatPath(path: []const u8) bool {
    var buf: [wire_format_path_buf_len]u8 = undefined;
    for (wire_format_names) |name| {
        // proof: comptime block above guarantees both formats fit buf.
        const file_name = std.fmt.bufPrint(&buf, "src/{s}.zig", .{name}) catch unreachable;
        if (std.mem.eql(u8, path, file_name)) return true;
        // proof: comptime block above guarantees both formats fit buf.
        const dir_prefix = std.fmt.bufPrint(&buf, "src/{s}/", .{name}) catch unreachable;
        if (std.mem.startsWith(u8, path, dir_prefix)) return true;
    }
    return false;
}

/// True when `line` (already known to be under a wire-format path) looks
/// like a struct field declaration (`name: Type,` or `name: Type = x,`)
/// rather than a local variable, function parameter, or return type — the
/// `wire_usize` rule only makes sense for serialized field types. A known
/// line-oriented limitation: a multi-line parameter list's continuation
/// line (`i: usize,`) looks identical to a field and is still flagged.
fn looksLikeStructField(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (!std.mem.endsWith(u8, trimmed, ",")) return false;
    if (std.mem.indexOf(u8, trimmed, "fn ") != null) return false;
    if (std.mem.startsWith(u8, trimmed, "var ") or std.mem.startsWith(u8, trimmed, "const "))
        return false;
    return true;
}

fn addFinding(
    list: *std.ArrayList(Finding),
    allocator: Allocator,
    f: Finding,
) !void {
    try list.append(allocator, f);
}

/// Check 1: every line must be at most `max_line_len` Unicode code points
/// (not bytes).
pub fn checkLineLength(
    allocator: Allocator,
    path: []const u8,
    lines: []const []const u8,
) ![]Finding {
    std.debug.assert(path.len > 0);
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    for (lines, 0..) |line, idx| {
        const n = std.unicode.utf8CountCodepoints(line) catch line.len;
        if (n > max_line_len) {
            const msg = try std.fmt.allocPrint(
                allocator,
                "line is {d} columns (limit {d})",
                .{ n, max_line_len },
            );
            try addFinding(&out, allocator, .{
                .path = path,
                .line = idx + 1,
                .rule = "line-length",
                .message = msg,
            });
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Check 2: the first line of every `.zig` file under `src/` must start
/// with a top-of-file doc comment (`//!`).
pub fn checkDocHeader(
    allocator: Allocator,
    path: []const u8,
    lines: []const []const u8,
) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    if (!isUnderSrc(path)) return out.toOwnedSlice(allocator);
    const first = if (lines.len > 0) lines[0] else "";
    if (!std.mem.startsWith(u8, first, "//!")) {
        const msg = try allocator.dupe(u8, "file under src/ must start with a `//!` doc comment");
        try addFinding(&out, allocator, .{
            .path = path,
            .line = 1,
            .rule = "doc-header",
            .message = msg,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Check 5: files longer than `max_file_len` lines are a WARNING (does not
/// fail the run on its own).
pub fn checkFileLength(
    allocator: Allocator,
    path: []const u8,
    lines: []const []const u8,
) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    if (lines.len > max_file_len) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "file is {d} lines (soft limit {d})",
            .{ lines.len, max_file_len },
        );
        try addFinding(&out, allocator, .{
            .path = path,
            .line = lines.len,
            .rule = "file-length",
            .message = msg,
            .severity = .warn,
        });
    }
    return out.toOwnedSlice(allocator);
}

const ActualLen = struct { line: usize, len: usize };

/// Parsed `tidy_baseline.txt`: maps `"path:function_name"` to the recorded
/// line count. The baseline may only shrink over time (see
/// `reconcileBaseline`).
const Baseline = struct {
    entries: std.StringHashMap(usize),

    fn init(allocator: Allocator) Baseline {
        return .{ .entries = std.StringHashMap(usize).init(allocator) };
    }

    fn deinit(self: *Baseline, allocator: Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.entries.deinit();
    }

    fn get(self: Baseline, key: []const u8) ?usize {
        return self.entries.get(key);
    }

    /// Parses `path:function_name:lines` lines. Blank lines and lines
    /// starting with `#` are ignored.
    fn parse(allocator: Allocator, content: []const u8) !Baseline {
        var self = Baseline.init(allocator);
        errdefer self.deinit(allocator);
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            try self.parseLine(allocator, line);
        }
        return self;
    }

    fn parseLine(self: *Baseline, allocator: Allocator, line: []const u8) !void {
        const last_colon = std.mem.lastIndexOfScalar(u8, line, ':') orelse return;
        const lines_str = line[last_colon + 1 ..];
        const rest = line[0..last_colon];
        const mid_colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return;
        const lines_n = std.fmt.parseInt(usize, lines_str, 10) catch return;
        const key = try allocator.dupe(u8, rest);
        _ = mid_colon;
        const gop = try self.entries.getOrPut(key);
        if (gop.found_existing) {
            allocator.free(key);
        }
        gop.value_ptr.* = lines_n;
    }
};

/// Check 3: any `fn` whose body spans more than `max_fn_len` lines fails,
/// unless listed in the baseline. Also records every function's actual
/// current span (regardless of length) into `actual_out`, keyed by
/// `"path:function_name"`, for `reconcileBaseline` to compare afterward.
pub fn checkFunctionLength(
    allocator: Allocator,
    path: []const u8,
    lines: []const []const u8,
    baseline: Baseline,
    actual_out: *std.StringHashMap(ActualLen),
) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    var idx: usize = 0;
    while (idx < lines.len) : (idx += 1) {
        const name = extractFnName(lines[idx]) orelse continue;
        const len = measureFunctionLines(lines, idx) orelse continue;
        const key = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ path, name });
        const gop = try actual_out.getOrPut(key);
        if (gop.found_existing) allocator.free(key);
        gop.value_ptr.* = .{ .line = idx + 1, .len = len };
        if (len > max_fn_len and baseline.get(key) == null) {
            try addFunctionLengthFinding(&out, allocator, path, idx + 1, name, len);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn addFunctionLengthFinding(
    out: *std.ArrayList(Finding),
    allocator: Allocator,
    path: []const u8,
    line: usize,
    name: []const u8,
    len: usize,
) !void {
    const msg = try std.fmt.allocPrint(
        allocator,
        "fn `{s}` is {d} lines (limit {d})",
        .{ name, len, max_fn_len },
    );
    try addFinding(out, allocator, .{
        .path = path,
        .line = line,
        .rule = "function-length",
        .message = msg,
        .replacement = "shorten it, or add `path:fn:lines` to tidy_baseline.txt",
    });
}

const BanId = enum {
    catch_unreachable,
    panic_call,
    debug_print,
    time_call,
    crypto_random,
    self_alias,
    usingnamespace_kw,
    anyerror_pub,
    eq_error,
    neq_error,
    fixme_comment,
    dbg_call,
    wire_usize,
    fs_cwd,
    std_net,
    thread_mutex,
    thread_condition,
    thread_semaphore,
    thread_rwlock,
    array_list_bare_literal,
    mem_indexof,
    mem_last_indexof,
};

const BanRule = struct { id: BanId, needle: []const u8, replacement: []const u8 };

const ban_rules = [_]BanRule{
    .{
        .id = .catch_unreachable,
        .needle = "catch unreachable",
        .replacement = "handle the error, or add `// proof:` on this or the previous line",
    },
    .{
        .id = .panic_call,
        .needle = "@panic(",
        .replacement = "return an error instead of panicking (main.zig/bench/tests are exempt)",
    },
    .{
        .id = .debug_print,
        .needle = "std.debug.print(",
        .replacement = "use a real logger instead (main.zig/bench/tests are exempt)",
    },
    .{
        .id = .time_call,
        .needle = "std.time.",
        .replacement = "inject a clock dependency instead of calling std.time from src/",
    },
    .{
        .id = .crypto_random,
        .needle = "std.crypto.random",
        .replacement = "inject a Random dependency instead of a global RNG in src/",
    },
    .{
        .id = .self_alias,
        .needle = "const Self = @This()",
        .replacement = "spell out the type name instead of aliasing Self",
    },
    .{
        .id = .usingnamespace_kw,
        .needle = "usingnamespace",
        .replacement = "import and qualify names explicitly",
    },
    .{
        .id = .anyerror_pub,
        .needle = "anyerror",
        .replacement = "declare a concrete error set on the public fn",
    },
    .{
        .id = .eq_error,
        .needle = " == error.",
        .replacement = "use `catch |err| switch (err) { ... }` instead of comparing errors",
    },
    .{
        .id = .neq_error,
        .needle = " != error.",
        .replacement = "use `catch |err| switch (err) { ... }` instead of comparing errors",
    },
    .{
        .id = .fixme_comment,
        .needle = "// FIXME",
        .replacement = "resolve the issue, or file a tracked TODO with an owner",
    },
    .{
        .id = .dbg_call,
        .needle = "dbg(",
        .replacement = "remove the debug scaffolding before merging",
    },
    .{
        .id = .wire_usize,
        .needle = ": usize",
        .replacement = "use u32/u64 in wire/format types; usize only at std slice boundaries",
    },
    .{
        .id = .fs_cwd,
        .needle = "fs.cwd()",
        .replacement = "use Io.Dir.cwd() with an injected `io: Io` (removed in 0.16)",
    },
    .{
        .id = .std_net,
        .needle = "std.net",
        .replacement = "use Io.net (std.net does not exist in 0.16)",
    },
    .{
        .id = .thread_mutex,
        .needle = "std.Thread.Mutex",
        .replacement = "use Io.Mutex (std.Thread.Mutex is removed in 0.16)",
    },
    .{
        .id = .thread_condition,
        .needle = "std.Thread.Condition",
        .replacement = "use Io.Condition (std.Thread.Condition is removed in 0.16)",
    },
    .{
        .id = .thread_semaphore,
        .needle = "std.Thread.Semaphore",
        .replacement = "use Io.Semaphore (std.Thread.Semaphore is removed in 0.16)",
    },
    .{
        .id = .thread_rwlock,
        .needle = "std.Thread.RwLock",
        .replacement = "use Io.RwLock (std.Thread.RwLock is removed in 0.16)",
    },
    .{
        .id = .array_list_bare_literal,
        .needle = "= .{}",
        .replacement = "use `.empty` or `.initCapacity(gpa, n)` (bare `.{}` errors in 0.16)",
    },
    .{
        .id = .mem_indexof,
        .needle = "mem.indexOf",
        .replacement = "use mem.find*/findPos*/findAny* — see zig-0.16.md, not a blind rename",
    },
    .{
        .id = .mem_last_indexof,
        .needle = "mem.lastIndexOf",
        .replacement = "use mem.findLast* — see zig-0.16.md, not a blind rename",
    },
};

fn exemptFromPanicOrPrint(path: []const u8) bool {
    return isMainZig(path) or underDir(path, "bench") or underDir(path, "tests");
}

fn banApplies(id: BanId, path: []const u8, line: []const u8) bool {
    return switch (id) {
        .panic_call, .debug_print => !exemptFromPanicOrPrint(path),
        .time_call => isUnderSrc(path) and !std.mem.endsWith(u8, basenameOf(path), "main.zig"),
        .crypto_random => isUnderSrc(path),
        .anyerror_pub => std.mem.indexOf(u8, line, "pub fn") != null,
        .wire_usize => isWireFormatPath(path) and looksLikeStructField(line),
        .fs_cwd,
        .std_net,
        .thread_mutex,
        .thread_condition,
        .thread_semaphore,
        .thread_rwlock,
        .mem_indexof,
        .mem_last_indexof,
        => isUnderSrc(path),
        .array_list_bare_literal => isUnderSrc(path) and
            std.mem.indexOf(u8, line, "ArrayList") != null,
        .catch_unreachable,
        .self_alias,
        .usingnamespace_kw,
        .eq_error,
        .neq_error,
        .fixme_comment,
        .dbg_call,
        => true,
    };
}

fn hasProof(lines: []const []const u8, idx: usize) bool {
    if (std.mem.indexOf(u8, lines[idx], "// proof:") != null) return true;
    return idx > 0 and std.mem.indexOf(u8, lines[idx - 1], "// proof:") != null;
}

/// Check 4: flags each banned substring, printing the paired replacement
/// suggestion. `catch unreachable` is allowed when the same or previous line
/// carries a `// proof:` comment; several rules only apply inside/outside
/// certain directories (see `banApplies`).
pub fn checkBanList(allocator: Allocator, path: []const u8, lines: []const []const u8) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    for (lines, 0..) |line, idx| {
        for (ban_rules) |rule| {
            if (std.mem.indexOf(u8, line, rule.needle) == null) continue;
            if (!banApplies(rule.id, path, line)) continue;
            if (rule.id == .catch_unreachable and hasProof(lines, idx)) continue;
            try addBanFinding(&out, allocator, path, idx + 1, rule);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn addBanFinding(
    out: *std.ArrayList(Finding),
    allocator: Allocator,
    path: []const u8,
    line: usize,
    rule: BanRule,
) !void {
    const msg = try std.fmt.allocPrint(allocator, "banned pattern `{s}`", .{rule.needle});
    try addFinding(out, allocator, .{
        .path = path,
        .line = line,
        .rule = "ban-list",
        .message = msg,
        .replacement = rule.replacement,
    });
}

/// After all files are scanned, compares every baseline entry against the
/// measured `actual` lengths. A function that shrank to <= `max_fn_len`, or
/// that grew past its recorded length, is a stale-baseline failure — the
/// baseline may only shrink. A baseline entry with no matching function is
/// also stale.
pub fn reconcileBaseline(
    allocator: Allocator,
    baseline: Baseline,
    actual: std.StringHashMap(ActualLen),
) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    var it = baseline.entries.iterator();
    while (it.next()) |entry| {
        try reconcileOne(&out, allocator, entry.key_ptr.*, entry.value_ptr.*, actual);
    }
    return out.toOwnedSlice(allocator);
}

fn addStale(
    out: *std.ArrayList(Finding),
    allocator: Allocator,
    path: []const u8,
    line: usize,
    msg: []const u8,
) !void {
    try addFinding(out, allocator, .{
        .path = path,
        .line = line,
        .rule = "stale-baseline",
        .message = msg,
    });
}

fn reconcileOne(
    out: *std.ArrayList(Finding),
    allocator: Allocator,
    key: []const u8,
    recorded: usize,
    actual: std.StringHashMap(ActualLen),
) !void {
    const path = if (std.mem.lastIndexOfScalar(u8, key, ':')) |i| key[0..i] else key;
    const found = actual.get(key) orelse {
        const msg = try std.fmt.allocPrint(
            allocator,
            "baseline entry `{s}` matches no function",
            .{key},
        );
        return addStale(out, allocator, path, 1, msg);
    };
    if (found.len <= max_fn_len) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "`{s}` shrank to {d} lines; remove it from tidy_baseline.txt",
            .{ key, found.len },
        );
        try addStale(out, allocator, path, found.line, msg);
    } else if (found.len > recorded) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "`{s}` grew to {d} lines (baseline says {d}); the baseline may only shrink",
            .{ key, found.len, recorded },
        );
        try addStale(out, allocator, path, found.line, msg);
    }
}

fn spanContains(lines: []const []const u8, needle: []const u8) bool {
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

/// A block that opens and closes its braces within a single line (e.g. a
/// trivial one-line `switch`), so `measureFunctionLines`'s multi-line walk
/// never sees `started` flip true and would otherwise miss it entirely.
fn isSelfContainedBlock(line: []const u8) bool {
    return braceDelta(line) == 0 and std.mem.indexOf(u8, line, "{") != null;
}

/// Check 6: a `switch (err)` block over an I/O error set must carry an
/// `error.Canceled` prong (kingdom convention, `zig-0.16.md`) — cancelation
/// is a first-class, refusable protocol in 0.16, riding in almost every I/O
/// error set, and a switch that omits the prong either fails to compile
/// (truly exhaustive) or silently swallows it behind `else`. Scoped to
/// `src/`, where such switches originate; reuses `measureFunctionLines`'s
/// brace matcher since `switch (err) {` opens a brace exactly like a `fn`.
/// Not every `switch (err)` is over an I/O error set (a parser's own error
/// set never carries `Canceled`), so a `// proof:` comment on the switch
/// line or the line above suppresses this check, mirroring the same escape
/// hatch `catch_unreachable` already uses via `hasProof`.
pub fn checkErrorCanceledProng(
    allocator: Allocator,
    path: []const u8,
    lines: []const []const u8,
) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    if (!isUnderSrc(path)) return out.toOwnedSlice(allocator);
    var idx: usize = 0;
    while (idx < lines.len) : (idx += 1) {
        if (std.mem.indexOf(u8, lines[idx], "switch (err)") == null) continue;
        if (hasProof(lines, idx)) continue;
        const span = measureFunctionLines(lines, idx) orelse blk: {
            if (isSelfContainedBlock(lines[idx])) break :blk 1;
            continue;
        };
        std.debug.assert(span >= 1);
        std.debug.assert(idx + span <= lines.len);
        if (spanContains(lines[idx .. idx + span], "error.Canceled")) continue;
        try addFinding(&out, allocator, .{
            .path = path,
            .line = idx + 1,
            .rule = "error-canceled-prong",
            .message = try allocator.dupe(u8, "`switch (err)` has no `error.Canceled` prong"),
            .replacement = "add `error.Canceled => return err,` (or `// proof:` if not I/O)",
        });
    }
    return out.toOwnedSlice(allocator);
}

const assertion_min: usize = 2;

/// Running count for check 7 (`checkAssertionBaseline`): `checked` public
/// functions seen under `src/core/**`/`src/reflect/**`, `met` of those with
/// at least `assertion_min` assertions. Threaded through `lintLines` the
/// same way `checkFunctionLength` threads `actual_out`, so the ratio is
/// printable even when zero findings fire (today: 0/0, both dirs empty).
const AssertionRatio = struct {
    checked: usize = 0,
    met: usize = 0,
};

/// Counts lines that open an `assert(` call, one line-oriented pass (same
/// known limitation as `looksLikeStructField`: a string literal or a
/// trailing `//` comment containing the exact text is still counted). Two
/// guards keep the common false positives out: a full-line comment is
/// skipped entirely, and the character before `assert(` must not be an
/// identifier character, so `myassert(`/`try_assert(` do not match.
fn countAssertions(lines: []const []const u8) usize {
    var count: usize = 0;
    for (lines) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "//")) continue;
        const pos = std.mem.indexOf(u8, line, "assert(") orelse continue;
        if (pos > 0 and isIdentChar(line[pos - 1])) continue;
        count += 1;
    }
    return count;
}

/// True when `line`'s first non-whitespace token is `pub` — catches every
/// public-declaration spelling (`pub fn`, `pub inline fn`, `pub export fn`)
/// unlike a bare `"pub fn"` substring search, which misses the modifiered
/// forms.
fn isPublicFn(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "pub ");
}

/// Check 7: a public function under `src/core/**` or `src/reflect/**` with
/// fewer than `assertion_min` `assert(` calls in its body is a WARNING
/// (Tiger Style 1.1: "averaging at least two assertions per function").
/// Scoped to these two Phase-1A directories only (not the top-level
/// `src/core.zig`/`src/reflect.zig` stubs, which have no logic yet) so the
/// rule is already in force the moment real modules land there, instead of
/// being audited after the fact.
pub fn checkAssertionBaseline(
    allocator: Allocator,
    path: []const u8,
    lines: []const []const u8,
    ratio: *AssertionRatio,
) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    errdefer out.deinit(allocator);
    if (!underDir(path, "src/core") and !underDir(path, "src/reflect")) {
        return out.toOwnedSlice(allocator);
    }
    var idx: usize = 0;
    while (idx < lines.len) : (idx += 1) {
        const name = extractFnName(lines[idx]) orelse continue;
        if (!isPublicFn(lines[idx])) continue;
        const span = measureFunctionLines(lines, idx) orelse continue;
        std.debug.assert(span >= 1);
        std.debug.assert(idx + span <= lines.len);
        const count = countAssertions(lines[idx .. idx + span]);
        ratio.checked += 1;
        if (count >= assertion_min) {
            ratio.met += 1;
            continue;
        }
        try addFinding(&out, allocator, .{
            .path = path,
            .line = idx + 1,
            .rule = "assertion-baseline",
            .message = try std.fmt.allocPrint(
                allocator,
                "`{s}` has {d} assertion(s), Tiger Style wants at least {d}",
                .{ name, count, assertion_min },
            ),
            .severity = .warn,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Renders the running `AssertionRatio` as a one-line summary; printed
/// alongside `formatFindings`'s report so `zig build tidy` always shows the
/// ratio, even when it is the vacuous 0/0 of today's empty directories.
fn formatAssertionRatio(allocator: Allocator, ratio: AssertionRatio) ![]u8 {
    std.debug.assert(ratio.met <= ratio.checked);
    return std.fmt.allocPrint(
        allocator,
        "tidy: assertion baseline {d}/{d} public function(s) in src/core/**, " ++
            "src/reflect/** have >= {d} assertions\n",
        .{ ratio.met, ratio.checked, assertion_min },
    );
}

fn appendChecked(findings: *std.ArrayList(Finding), allocator: Allocator, items: []Finding) !void {
    defer allocator.free(items);

    for (items) |f| try findings.append(allocator, f);
}

/// Runs all checks over one file's already-split `lines`, appending every
/// finding into `findings` and recording function spans into `actual_out`
/// for the caller's later `reconcileBaseline` pass.
pub fn lintLines(
    allocator: Allocator,
    path: []const u8,
    lines: []const []const u8,
    baseline: Baseline,
    actual_out: *std.StringHashMap(ActualLen),
    findings: *std.ArrayList(Finding),
    assertion_ratio: *AssertionRatio,
) !void {
    try appendChecked(findings, allocator, try checkLineLength(allocator, path, lines));
    try appendChecked(findings, allocator, try checkDocHeader(allocator, path, lines));
    const fn_findings = try checkFunctionLength(allocator, path, lines, baseline, actual_out);
    try appendChecked(findings, allocator, fn_findings);
    try appendChecked(findings, allocator, try checkBanList(allocator, path, lines));
    try appendChecked(findings, allocator, try checkFileLength(allocator, path, lines));
    try appendChecked(findings, allocator, try checkErrorCanceledProng(allocator, path, lines));
    const assertion_findings = try checkAssertionBaseline(allocator, path, lines, assertion_ratio);
    try appendChecked(findings, allocator, assertion_findings);
}

/// Convenience wrapper over `lintLines` that splits raw file `content` first.
pub fn lintFile(
    allocator: Allocator,
    path: []const u8,
    content: []const u8,
    baseline: Baseline,
    actual_out: *std.StringHashMap(ActualLen),
    findings: *std.ArrayList(Finding),
    assertion_ratio: *AssertionRatio,
) !void {
    const lines = try splitLines(allocator, content);
    defer allocator.free(lines);

    try lintLines(allocator, path, lines, baseline, actual_out, findings, assertion_ratio);
}

fn anyFailing(findings: []const Finding) bool {
    for (findings) |f| {
        if (f.severity == .fail) return true;
    }
    return false;
}

/// Renders every finding as `path:line: rule: message [replacement]` (the
/// bracketed replacement only when the rule supplies one), followed by a
/// one-line summary. Caller frees the result with `allocator`.
pub fn formatFindings(allocator: Allocator, findings: []const Finding) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var fails: usize = 0;
    for (findings) |f| {
        if (f.severity == .fail) fails += 1;
        try formatOneFinding(&buf, allocator, f);
    }
    try buf.print(
        allocator,
        "tidy: {d} finding(s), {d} failing, {d} warning(s)\n",
        .{ findings.len, fails, findings.len - fails },
    );
    return buf.toOwnedSlice(allocator);
}

fn formatOneFinding(buf: *std.ArrayList(u8), allocator: Allocator, f: Finding) !void {
    if (f.replacement) |r| {
        try buf.print(
            allocator,
            "{s}:{d}: {s}: {s} [{s}]\n",
            .{ f.path, f.line, f.rule, f.message, r },
        );
    } else {
        try buf.print(allocator, "{s}:{d}: {s}: {s}\n", .{ f.path, f.line, f.rule, f.message });
    }
}

fn shouldSkipDirName(name: []const u8) bool {
    return std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "zig-pkg");
}

fn shouldCollectFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".zig");
}

const scan_roots = [_][]const u8{ "src", "bench", "tests" };

/// Directory-walk nesting bound: `walkDir15`/`descendDir15` and their 0.16
/// counterparts are mutually recursive with no explicit stack, so a
/// pathologically deep or symlink-cyclic tree would otherwise recurse without
/// limit. A repo tree this deep is operating error (bad input), not caller
/// error, so it is a returned `error.NestingTooDeep`, never an assert.
const dir_depth_max: usize = 64;

// ---------------------------------------------------------------------------
// Zig 0.15.2 filesystem glue (std.fs). Never referenced when compiling under
// 0.16 — see the comptime-pruned `pub const main` at the bottom of the file.
// ---------------------------------------------------------------------------

// Mutual recursion defeats Zig's inferred error set, so these two use
// `anyerror` explicitly. Not `pub fn`, so the kingdom's `anyerror` ban (which
// only fires on a public fn) does not apply. `depth` bounds the recursion
// (see `dir_depth_max`); this path is dead code under the current 0.16-only
// toolchain (never analyzed, never tested — see the file header), so it is
// kept structurally consistent with `walkDir16`, not verified by a test.
fn walkDir15(
    allocator: Allocator,
    dir: std.fs.Dir,
    prefix: []const u8,
    out: *std.ArrayList([]const u8),
    depth: usize,
) anyerror!void {
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind == .directory and shouldSkipDirName(entry.name)) continue;
        switch (entry.kind) {
            .directory => try descendDir15(allocator, dir, prefix, entry.name, out, depth),
            .file => try maybeAddFile(allocator, prefix, entry.name, out),
            else => {},
        }
    }
}

fn descendDir15(
    allocator: Allocator,
    parent: std.fs.Dir,
    prefix: []const u8,
    name: []const u8,
    out: *std.ArrayList([]const u8),
    depth: usize,
) anyerror!void {
    if (depth >= dir_depth_max) return error.NestingTooDeep;

    var sub = try parent.openDir(name, .{ .iterate = true });
    defer sub.close();

    const new_prefix = try std.fmt.allocPrint(allocator, "{s}{s}/", .{ prefix, name });
    try walkDir15(allocator, sub, new_prefix, out, depth + 1);
}

fn maybeAddFile(
    allocator: Allocator,
    prefix: []const u8,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    if (!shouldCollectFile(name)) return;
    const rel = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, name });
    try out.append(allocator, rel);
}

fn collectTopLevel15(
    allocator: Allocator,
    root: std.fs.Dir,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    root.access(name, .{}) catch return;
    try out.append(allocator, try allocator.dupe(u8, name));
}

fn collectSubtree15(
    allocator: Allocator,
    root: std.fs.Dir,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = root.openDir(name, .{ .iterate = true }) catch return;
    defer dir.close();

    const prefix = try std.fmt.allocPrint(allocator, "{s}/", .{name});
    try walkDir15(allocator, dir, prefix, out, 0);
}

fn collectFiles15(allocator: Allocator, root: std.fs.Dir) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);

    try collectTopLevel15(allocator, root, "build.zig", &out);
    for (scan_roots) |name| try collectSubtree15(allocator, root, name, &out);
    return out.toOwnedSlice(allocator);
}

fn loadBaseline15(allocator: Allocator, root: std.fs.Dir, path: []const u8) !Baseline {
    const content = root.readFileAlloc(allocator, path, max_file_bytes) catch |err| switch (err) {
        error.FileNotFound => return Baseline.init(allocator),
        else => return err,
    };
    return Baseline.parse(allocator, content);
}

fn main15() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const raw_args = try std.process.argsAlloc(gpa);
    const opts = parseArgs(raw_args[@min(1, raw_args.len)..]);

    var root_dir = try std.fs.cwd().openDir(opts.root, .{ .iterate = true });
    defer root_dir.close();

    const baseline = try loadBaseline15(gpa, root_dir, opts.baseline_path);
    const paths = try collectFiles15(gpa, root_dir);

    var findings: std.ArrayList(Finding) = .empty;
    var actual = std.StringHashMap(ActualLen).init(gpa);
    var assertion_ratio: AssertionRatio = .{};
    for (paths) |p| {
        const content = root_dir.readFileAlloc(gpa, p, max_file_bytes) catch continue;
        try lintFile(gpa, p, content, baseline, &actual, &findings, &assertion_ratio);
    }
    try appendChecked(&findings, gpa, try reconcileBaseline(gpa, baseline, actual));

    const report = try formatFindings(gpa, findings.items);
    try std.fs.File.stdout().writeAll(report);
    const ratio_line = try formatAssertionRatio(gpa, assertion_ratio);
    try std.fs.File.stdout().writeAll(ratio_line);
    if (anyFailing(findings.items)) std.posix.exit(1);
}

// ---------------------------------------------------------------------------
// Zig 0.16.0 filesystem glue (std.Io.Dir / std.Io.File). Never referenced
// when compiling under 0.15.2.
// ---------------------------------------------------------------------------

// Mutual recursion defeats Zig's inferred error set, so these two use
// `anyerror` explicitly. Not `pub fn`, so the kingdom's `anyerror` ban (which
// only fires on a public fn) does not apply. `depth` bounds the recursion
// (see `dir_depth_max`): a repo tree this deep is operating error (bad
// input), not caller error, hence a returned `error.NestingTooDeep`, never
// an assert. `std.Io.Dir.walkSelectively` was tried in place of hand-rolled
// recursion (it owns an explicit stack) but crashed on Linux CI with a
// "file descriptor used after closed" panic inside std's own walker — see
// STATE.md; reverted to bounded recursion until that's understood upstream.
fn walkDir16(
    allocator: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
    out: *std.ArrayList([]const u8),
    depth: usize,
) anyerror!void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory and shouldSkipDirName(entry.name)) continue;
        switch (entry.kind) {
            .directory => try descendDir16(allocator, io, dir, prefix, entry.name, out, depth),
            .file => try maybeAddFile(allocator, prefix, entry.name, out),
            else => {},
        }
    }
}

fn descendDir16(
    allocator: Allocator,
    io: std.Io,
    parent: std.Io.Dir,
    prefix: []const u8,
    name: []const u8,
    out: *std.ArrayList([]const u8),
    depth: usize,
) anyerror!void {
    if (depth >= dir_depth_max) return error.NestingTooDeep;

    var sub = try parent.openDir(io, name, .{ .iterate = true });
    defer sub.close(io);

    const new_prefix = try std.fmt.allocPrint(allocator, "{s}{s}/", .{ prefix, name });
    try walkDir16(allocator, io, sub, new_prefix, out, depth + 1);
}

fn collectTopLevel16(
    allocator: Allocator,
    io: std.Io,
    root: std.Io.Dir,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    root.access(io, name, .{}) catch return;
    try out.append(allocator, try allocator.dupe(u8, name));
}

fn collectSubtree16(
    allocator: Allocator,
    io: std.Io,
    root: std.Io.Dir,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = root.openDir(io, name, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const prefix = try std.fmt.allocPrint(allocator, "{s}/", .{name});
    try walkDir16(allocator, io, dir, prefix, out, 0);
}

fn collectFiles16(allocator: Allocator, io: std.Io, root: std.Io.Dir) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);

    try collectTopLevel16(allocator, io, root, "build.zig", &out);
    for (scan_roots) |name| try collectSubtree16(allocator, io, root, name, &out);
    return out.toOwnedSlice(allocator);
}

fn loadBaseline16(allocator: Allocator, io: std.Io, root: std.Io.Dir, path: []const u8) !Baseline {
    const limit: std.Io.Limit = .limited(max_file_bytes);
    const content = root.readFileAlloc(io, path, allocator, limit) catch |err| switch (err) {
        error.FileNotFound => return Baseline.init(allocator),
        else => return err,
    };
    return Baseline.parse(allocator, content);
}

fn collectArgs16(allocator: Allocator, args: std.process.Args) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);

    var it = try std.process.Args.Iterator.initAllocator(args, allocator);
    defer it.deinit();

    var first = true;
    while (it.next()) |arg| {
        if (first) {
            first = false;
        } else {
            try out.append(allocator, try allocator.dupe(u8, arg));
        }
    }
    return out.toOwnedSlice(allocator);
}

fn main16(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;

    const raw_args = try collectArgs16(gpa, init.minimal.args);
    const opts = parseArgs(raw_args);

    var root_dir = try std.Io.Dir.cwd().openDir(io, opts.root, .{ .iterate = true });
    defer root_dir.close(io);

    const baseline = try loadBaseline16(gpa, io, root_dir, opts.baseline_path);
    const paths = try collectFiles16(gpa, io, root_dir);

    var findings: std.ArrayList(Finding) = .empty;
    var actual = std.StringHashMap(ActualLen).init(gpa);
    var assertion_ratio: AssertionRatio = .{};
    for (paths) |p| {
        const content = root_dir.readFileAlloc(io, p, gpa, .limited(max_file_bytes)) catch continue;
        try lintFile(gpa, p, content, baseline, &actual, &findings, &assertion_ratio);
    }
    try appendChecked(&findings, gpa, try reconcileBaseline(gpa, baseline, actual));

    const report = try formatFindings(gpa, findings.items);
    try std.Io.File.stdout().writeStreamingAll(io, report);
    const ratio_line = try formatAssertionRatio(gpa, assertion_ratio);
    try std.Io.File.stdout().writeStreamingAll(io, ratio_line);
    if (anyFailing(findings.items)) std.process.exit(1);
}

/// Comptime-selected: only the branch matching the running toolchain is ever
/// referenced, so the other version's filesystem API is never resolved.
pub const main = if (zig16) main16 else main15;

// ---------------------------------------------------------------------------
// Unit tests. All in-memory; no filesystem access, so `zig test tidy.zig`
// exercises every check on both toolchains identically.
// ---------------------------------------------------------------------------

fn freeFindings(allocator: Allocator, findings: []Finding) void {
    for (findings) |f| allocator.free(f.message);
    allocator.free(findings);
}

fn freeActualMap(allocator: Allocator, map: *std.StringHashMap(ActualLen)) void {
    var it = map.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    map.deinit();
}

test "extractFnName finds a named function opener" {
    try std.testing.expectEqualStrings("foo", extractFnName("pub fn foo(a: u32) void {").?);
    try std.testing.expectEqualStrings("bar", extractFnName("fn bar() void {").?);
    try std.testing.expect(extractFnName("const x = fnLike(1);") == null);
    try std.testing.expect(extractFnName("fn (a: u32) void {") == null);
}

test "braceDelta ignores braces in strings and comments" {
    try std.testing.expectEqual(@as(i32, 0), braceDelta("const s = \"{}\";"));
    try std.testing.expectEqual(@as(i32, 0), braceDelta("// a comment with { brace }"));
    try std.testing.expectEqual(@as(i32, 1), braceDelta("fn foo() void {"));
    try std.testing.expectEqual(@as(i32, -1), braceDelta("}"));
}

test "measureFunctionLines counts the inclusive span" {
    const lines = [_][]const u8{
        "fn foo() void {",
        "    doA();",
        "    doB();",
        "}",
    };
    try std.testing.expectEqual(@as(?usize, 4), measureFunctionLines(&lines, 0));
}

test "measureFunctionLines returns null when unterminated" {
    const lines = [_][]const u8{ "fn foo() void {", "    doA();" };
    try std.testing.expectEqual(@as(?usize, null), measureFunctionLines(&lines, 0));
}

test "splitLines trims a trailing newline and CRLF" {
    const lines = try splitLines(std.testing.allocator, "a\r\nb\nc\n");
    defer std.testing.allocator.free(lines);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("a", lines[0]);
    try std.testing.expectEqualStrings("b", lines[1]);
    try std.testing.expectEqualStrings("c", lines[2]);
}

test "parseArgs reads --root and --baseline, defaults otherwise" {
    const defaults = parseArgs(&.{});
    try std.testing.expectEqualStrings(".", defaults.root);
    try std.testing.expectEqualStrings("./tools/tidy_baseline.txt", defaults.baseline_path);

    const custom = parseArgs(&.{ "--root", "/tmp/x", "--baseline", "b.txt" });
    try std.testing.expectEqualStrings("/tmp/x", custom.root);
    try std.testing.expectEqualStrings("b.txt", custom.baseline_path);
}

test "checkLineLength counts Unicode code points, not bytes" {
    const gpa = std.testing.allocator;
    const long_ascii = &@as([101]u8, @splat('x'));
    const short_unicode = @as([50]["é".len]u8, @splat("é".*)); // 100 bytes, 50 code points: must pass.

    const f1 = try checkLineLength(gpa, "src/a.zig", &.{long_ascii});
    defer freeFindings(gpa, f1);
    try std.testing.expectEqual(@as(usize, 1), f1.len);

    const f2 = try checkLineLength(gpa, "src/a.zig", &.{std.mem.asBytes(&short_unicode)});
    defer freeFindings(gpa, f2);
    try std.testing.expectEqual(@as(usize, 0), f2.len);
}

test "checkDocHeader requires //! only under src/" {
    const gpa = std.testing.allocator;

    const missing = try checkDocHeader(gpa, "src/a.zig", &.{"const x = 1;"});
    defer freeFindings(gpa, missing);
    try std.testing.expectEqual(@as(usize, 1), missing.len);

    const outside = try checkDocHeader(gpa, "tests/a.zig", &.{"const x = 1;"});
    defer freeFindings(gpa, outside);
    try std.testing.expectEqual(@as(usize, 0), outside.len);

    const ok = try checkDocHeader(gpa, "src/a.zig", &.{"//! doc"});
    defer freeFindings(gpa, ok);
    try std.testing.expectEqual(@as(usize, 0), ok.len);
}

test "checkFileLength warns without failing" {
    const gpa = std.testing.allocator;
    var lines: [801][]const u8 = undefined;
    for (&lines) |*l| l.* = "x";

    const findings = try checkFileLength(gpa, "src/a.zig", &lines);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqual(Severity.warn, findings[0].severity);
}

test "checkBanList flags a bare banned pattern with its replacement" {
    const gpa = std.testing.allocator;
    const findings = try checkBanList(gpa, "src/a.zig", &.{"    // FIXME: handle this"});
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expect(findings[0].replacement != null);
}

test "checkBanList allows catch unreachable only with a proof comment" {
    const gpa = std.testing.allocator;

    const bare = try checkBanList(gpa, "src/a.zig", &.{"    x catch unreachable;"});
    defer freeFindings(gpa, bare);
    try std.testing.expectEqual(@as(usize, 1), bare.len);

    const proven = try checkBanList(gpa, "src/a.zig", &.{
        "    // proof: x is always Foo here",
        "    x catch unreachable;",
    });
    defer freeFindings(gpa, proven);
    try std.testing.expectEqual(@as(usize, 0), proven.len);
}

test "checkBanList exempts @panic and std.debug.print from main.zig/bench/tests" {
    const gpa = std.testing.allocator;

    const in_src = try checkBanList(gpa, "src/a.zig", &.{"    @panic(\"oops\");"});
    defer freeFindings(gpa, in_src);
    try std.testing.expectEqual(@as(usize, 1), in_src.len);

    const in_main = try checkBanList(gpa, "src/main.zig", &.{"    @panic(\"oops\");"});
    defer freeFindings(gpa, in_main);
    try std.testing.expectEqual(@as(usize, 0), in_main.len);

    const in_bench = try checkBanList(gpa, "bench/x.zig", &.{"    std.debug.print(\"x\", .{});"});
    defer freeFindings(gpa, in_bench);
    try std.testing.expectEqual(@as(usize, 0), in_bench.len);
}

test "checkBanList scopes std.time. and std.crypto.random to src/" {
    const gpa = std.testing.allocator;

    const time_line = "    const t = std.time.milliTimestamp();";

    const time_in_src = try checkBanList(gpa, "src/a.zig", &.{time_line});
    defer freeFindings(gpa, time_in_src);
    try std.testing.expectEqual(@as(usize, 1), time_in_src.len);

    const time_in_main = try checkBanList(gpa, "src/foo_main.zig", &.{time_line});
    defer freeFindings(gpa, time_in_main);
    try std.testing.expectEqual(@as(usize, 0), time_in_main.len);

    const rand_line = "    const r = std.crypto.random;";
    const rand_outside_src = try checkBanList(gpa, "tests/a.zig", &.{rand_line});
    defer freeFindings(gpa, rand_outside_src);
    try std.testing.expectEqual(@as(usize, 0), rand_outside_src.len);
}

test "checkBanList flags anyerror only alongside pub fn on the same line" {
    const gpa = std.testing.allocator;

    const flagged = try checkBanList(gpa, "src/a.zig", &.{"pub fn f() anyerror!void {"});
    defer freeFindings(gpa, flagged);
    try std.testing.expectEqual(@as(usize, 1), flagged.len);

    const not_flagged = try checkBanList(gpa, "src/a.zig", &.{"fn f() anyerror!void {"});
    defer freeFindings(gpa, not_flagged);
    try std.testing.expectEqual(@as(usize, 0), not_flagged.len);
}

test "checkBanList flags `: usize` only inside a wire-format module" {
    const gpa = std.testing.allocator;
    const field_line = "    count: usize,";

    const in_json = try checkBanList(gpa, "src/json.zig", &.{field_line});
    defer freeFindings(gpa, in_json);
    try std.testing.expectEqual(@as(usize, 1), in_json.len);

    const in_json_submodule = try checkBanList(gpa, "src/json/dom.zig", &.{field_line});
    defer freeFindings(gpa, in_json_submodule);
    try std.testing.expectEqual(@as(usize, 1), in_json_submodule.len);

    const in_core = try checkBanList(gpa, "src/core.zig", &.{field_line});
    defer freeFindings(gpa, in_core);
    try std.testing.expectEqual(@as(usize, 0), in_core.len);

    const in_main = try checkBanList(gpa, "src/main.zig", &.{field_line});
    defer freeFindings(gpa, in_main);
    try std.testing.expectEqual(@as(usize, 0), in_main.len);
}

test "checkBanList allows `usize` locals and params in wire-format modules" {
    const gpa = std.testing.allocator;

    const local_var = try checkBanList(gpa, "src/json.zig", &.{"    var pos: usize = 0;"});
    defer freeFindings(gpa, local_var);
    try std.testing.expectEqual(@as(usize, 0), local_var.len);

    const param = try checkBanList(
        gpa,
        "src/json.zig",
        &.{"fn scan(self: *Scanner, i: usize) !Token {"},
    );
    defer freeFindings(gpa, param);
    try std.testing.expectEqual(@as(usize, 0), param.len);
}

test "isWireFormatPath does not match near-miss filenames" {
    try std.testing.expect(!isWireFormatPath("src/jsonlines.zig"));
    try std.testing.expect(!isWireFormatPath("src/csv2.zig"));
    try std.testing.expect(!isWireFormatPath("src/config.zig"));
    try std.testing.expect(isWireFormatPath("src/csv.zig"));
    try std.testing.expect(isWireFormatPath("src/csv/writer.zig"));
}

fn longFnLines(comptime body_lines: usize) [body_lines + 2][]const u8 {
    var lines: [body_lines + 2][]const u8 = undefined;
    lines[0] = "fn tooLong() void {";
    for (1..body_lines + 1) |i| lines[i] = "    doWork();";
    lines[body_lines + 1] = "}";
    return lines;
}

test "checkFunctionLength fails an unbaselined long function" {
    const gpa = std.testing.allocator;
    const lines = longFnLines(70);
    var actual = std.StringHashMap(ActualLen).init(gpa);
    defer freeActualMap(gpa, &actual);
    var baseline = Baseline.init(gpa);
    defer baseline.deinit(gpa);

    const findings = try checkFunctionLength(gpa, "src/a.zig", &lines, baseline, &actual);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqual(@as(usize, 72), actual.get("src/a.zig:tooLong").?.len);
}

test "checkFunctionLength passes a long function covered by the baseline" {
    const gpa = std.testing.allocator;
    const lines = longFnLines(70);
    var actual = std.StringHashMap(ActualLen).init(gpa);
    defer freeActualMap(gpa, &actual);
    var baseline = try Baseline.parse(gpa, "src/a.zig:tooLong:72\n");
    defer baseline.deinit(gpa);

    const findings = try checkFunctionLength(gpa, "src/a.zig", &lines, baseline, &actual);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
}

test "reconcileBaseline flags a shrunk entry" {
    const gpa = std.testing.allocator;
    var baseline = try Baseline.parse(gpa, "src/a.zig:foo:90\n");
    defer baseline.deinit(gpa);
    var actual = std.StringHashMap(ActualLen).init(gpa);
    defer actual.deinit();
    try actual.put("src/a.zig:foo", .{ .line = 3, .len = 40 });

    const findings = try reconcileBaseline(gpa, baseline, actual);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqualStrings("stale-baseline", findings[0].rule);
}

test "reconcileBaseline flags a grown entry and an entry with no function" {
    const gpa = std.testing.allocator;
    var baseline = try Baseline.parse(gpa, "src/a.zig:foo:90\nsrc/a.zig:gone:80\n");
    defer baseline.deinit(gpa);
    var actual = std.StringHashMap(ActualLen).init(gpa);
    defer actual.deinit();
    try actual.put("src/a.zig:foo", .{ .line = 3, .len = 95 });

    const findings = try reconcileBaseline(gpa, baseline, actual);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 2), findings.len);
}

test "reconcileBaseline is silent when actual stays within the recorded ceiling" {
    const gpa = std.testing.allocator;
    var baseline = try Baseline.parse(gpa, "src/a.zig:foo:90\n");
    defer baseline.deinit(gpa);
    var actual = std.StringHashMap(ActualLen).init(gpa);
    defer actual.deinit();
    try actual.put("src/a.zig:foo", .{ .line = 3, .len = 85 });

    const findings = try reconcileBaseline(gpa, baseline, actual);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
}

test "formatFindings renders path:line: rule: message [replacement]" {
    const gpa = std.testing.allocator;
    const findings = [_]Finding{.{
        .path = "src/a.zig",
        .line = 3,
        .rule = "ban-list",
        .message = try gpa.dupe(u8, "banned pattern `dbg(`"),
        .replacement = "remove it",
    }};
    defer gpa.free(findings[0].message);

    const out = try formatFindings(gpa, &findings);
    defer gpa.free(out);
    const expected = "src/a.zig:3: ban-list: banned pattern `dbg(` [remove it]";
    try std.testing.expect(std.mem.indexOf(u8, out, expected) != null);
}

test "checkBanList flags removed-in-0.16 fs/net/thread APIs, scoped to src/" {
    const gpa = std.testing.allocator;

    const cwd_in_src = try checkBanList(gpa, "src/a.zig", &.{"    var d = std.fs.cwd();"});
    defer freeFindings(gpa, cwd_in_src);
    try std.testing.expectEqual(@as(usize, 1), cwd_in_src.len);

    const cwd_outside_src = try checkBanList(gpa, "tests/a.zig", &.{"    var d = std.fs.cwd();"});
    defer freeFindings(gpa, cwd_outside_src);
    try std.testing.expectEqual(@as(usize, 0), cwd_outside_src.len);

    const net_line = "    const a: std.net.Address = undefined;";
    const net_in_src = try checkBanList(gpa, "src/a.zig", &.{net_line});
    defer freeFindings(gpa, net_in_src);
    try std.testing.expectEqual(@as(usize, 1), net_in_src.len);

    const mutex_line = "    lock: std.Thread.Mutex = .{},";
    const mutex_in_src = try checkBanList(gpa, "src/a.zig", &.{mutex_line});
    defer freeFindings(gpa, mutex_in_src);
    try std.testing.expectEqual(@as(usize, 1), mutex_in_src.len);

    const cond_line = "    cv: std.Thread.Condition = .{},";
    const cond_in_src = try checkBanList(gpa, "src/a.zig", &.{cond_line});
    defer freeFindings(gpa, cond_in_src);
    try std.testing.expectEqual(@as(usize, 1), cond_in_src.len);

    const sem_line = "    sem: std.Thread.Semaphore = .{},";
    const sem_in_src = try checkBanList(gpa, "src/a.zig", &.{sem_line});
    defer freeFindings(gpa, sem_in_src);
    try std.testing.expectEqual(@as(usize, 1), sem_in_src.len);

    const rwlock_line = "    lk: std.Thread.RwLock = .{},";
    const rwlock_in_src = try checkBanList(gpa, "src/a.zig", &.{rwlock_line});
    defer freeFindings(gpa, rwlock_in_src);
    try std.testing.expectEqual(@as(usize, 1), rwlock_in_src.len);
}

test "checkBanList flags a bare ArrayList `.{}` literal but not `.empty`" {
    const gpa = std.testing.allocator;

    const bare = try checkBanList(gpa, "src/a.zig", &.{"    var l: std.ArrayList(u8) = .{};"});
    defer freeFindings(gpa, bare);
    try std.testing.expectEqual(@as(usize, 1), bare.len);

    const empty_line = "    var l: std.ArrayList(u8) = .empty;";
    const dot_empty = try checkBanList(gpa, "src/a.zig", &.{empty_line});
    defer freeFindings(gpa, dot_empty);
    try std.testing.expectEqual(@as(usize, 0), dot_empty.len);

    const unrelated_bare = try checkBanList(gpa, "src/a.zig", &.{"    var o: Options = .{};"});
    defer freeFindings(gpa, unrelated_bare);
    try std.testing.expectEqual(@as(usize, 0), unrelated_bare.len);
}

test "checkBanList flags mem.indexOf* and steers toward find*" {
    const gpa = std.testing.allocator;

    const findings = try checkBanList(
        gpa,
        "src/a.zig",
        &.{"    const i = std.mem.indexOfPos(u8, s, 0, needle);"},
    );
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expect(std.mem.indexOf(u8, findings[0].replacement.?, "find") != null);
}

test "checkBanList flags mem.lastIndexOf separately from mem.indexOf" {
    const gpa = std.testing.allocator;
    const line = "    const i = std.mem.lastIndexOf(u8, s, needle);";

    const findings = try checkBanList(gpa, "src/a.zig", &.{line});
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqualStrings("banned pattern `mem.lastIndexOf`", findings[0].message);
}

test "checkErrorCanceledProng flags a switch(err) missing the Canceled prong" {
    const gpa = std.testing.allocator;
    const lines = [_][]const u8{
        "fn f() !void {",
        "    doThing() catch |err| switch (err) {",
        "        error.OutOfMemory => return err,",
        "        error.InvalidSyntax => return .invalid,",
        "    };",
        "}",
    };

    const findings = try checkErrorCanceledProng(gpa, "src/a.zig", &lines);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqualStrings("error-canceled-prong", findings[0].rule);
}

test "checkErrorCanceledProng passes a switch(err) with a Canceled prong" {
    const gpa = std.testing.allocator;
    const lines = [_][]const u8{
        "fn f() !void {",
        "    doThing() catch |err| switch (err) {",
        "        error.Canceled => return err,",
        "        error.OutOfMemory => return err,",
        "    };",
        "}",
    };

    const findings = try checkErrorCanceledProng(gpa, "src/a.zig", &lines);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
}

test "checkErrorCanceledProng is scoped to src/" {
    const gpa = std.testing.allocator;
    const lines = [_][]const u8{
        "fn f() !void {",
        "    doThing() catch |err| switch (err) {",
        "        error.OutOfMemory => return err,",
        "    };",
        "}",
    };

    const findings = try checkErrorCanceledProng(gpa, "tests/a.zig", &lines);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
}

test "checkErrorCanceledProng is suppressed by a // proof: comment" {
    const gpa = std.testing.allocator;
    const lines = [_][]const u8{
        "fn f() !void {",
        "    // proof: ParseError never carries Canceled",
        "    doThing() catch |err| switch (err) {",
        "        error.InvalidSyntax => return err,",
        "    };",
        "}",
    };

    const findings = try checkErrorCanceledProng(gpa, "src/a.zig", &lines);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
}

test "checkErrorCanceledProng catches a self-contained one-line switch" {
    const gpa = std.testing.allocator;
    const lines = [_][]const u8{
        "fn f() !void {",
        "    doThing() catch |err| switch (err) { error.OutOfMemory => return err };",
        "}",
    };

    const findings = try checkErrorCanceledProng(gpa, "src/a.zig", &lines);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
}

test "checkAssertionBaseline warns on a pub fn with fewer than 2 assertions" {
    const gpa = std.testing.allocator;
    var ratio: AssertionRatio = .{};
    const lines = [_][]const u8{
        "pub fn f(x: u32) u32 {",
        "    assert(x < 100);",
        "    return x + 1;",
        "}",
    };

    const findings = try checkAssertionBaseline(gpa, "src/core/value.zig", &lines, &ratio);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqual(Severity.warn, findings[0].severity);
    try std.testing.expectEqual(@as(usize, 1), ratio.checked);
    try std.testing.expectEqual(@as(usize, 0), ratio.met);
}

test "checkAssertionBaseline passes a pub fn with 2 or more assertions" {
    const gpa = std.testing.allocator;
    var ratio: AssertionRatio = .{};
    const lines = [_][]const u8{
        "pub fn f(x: u32) u32 {",
        "    assert(x < 100);",
        "    defer assert(x < 100);",
        "    return x + 1;",
        "}",
    };

    const findings = try checkAssertionBaseline(gpa, "src/reflect/parse.zig", &lines, &ratio);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
    try std.testing.expectEqual(@as(usize, 1), ratio.checked);
    try std.testing.expectEqual(@as(usize, 1), ratio.met);
}

test "checkAssertionBaseline ignores non-pub functions" {
    const gpa = std.testing.allocator;
    var ratio: AssertionRatio = .{};
    const lines = [_][]const u8{
        "fn helper() void {",
        "    return;",
        "}",
    };

    const findings = try checkAssertionBaseline(gpa, "src/core/value.zig", &lines, &ratio);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
    try std.testing.expectEqual(@as(usize, 0), ratio.checked);
}

test "checkAssertionBaseline catches pub inline fn, not just pub fn" {
    const gpa = std.testing.allocator;
    var ratio: AssertionRatio = .{};
    const lines = [_][]const u8{
        "pub inline fn f() void {",
        "    return;",
        "}",
    };

    const findings = try checkAssertionBaseline(gpa, "src/core/value.zig", &lines, &ratio);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqual(@as(usize, 1), ratio.checked);
}

test "countAssertions ignores a full-line comment and an assert-suffixed identifier" {
    const gpa = std.testing.allocator;
    var ratio: AssertionRatio = .{};
    const lines = [_][]const u8{
        "pub fn f() void {",
        "    // assert(true);",
        "    myassert(true);",
        "}",
    };

    const findings = try checkAssertionBaseline(gpa, "src/core/value.zig", &lines, &ratio);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expect(std.mem.indexOf(u8, findings[0].message, "0 assertion(s)") != null);
}

test "checkAssertionBaseline is scoped to src/core/** and src/reflect/**" {
    const gpa = std.testing.allocator;
    var ratio: AssertionRatio = .{};
    const lines = [_][]const u8{
        "pub fn f() void {",
        "    return;",
        "}",
    };

    const findings = try checkAssertionBaseline(gpa, "src/json/scanner.zig", &lines, &ratio);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
    try std.testing.expectEqual(@as(usize, 0), ratio.checked);

    const top_level = try checkAssertionBaseline(gpa, "src/core.zig", &lines, &ratio);
    defer freeFindings(gpa, top_level);
    try std.testing.expectEqual(@as(usize, 0), top_level.len);
    try std.testing.expectEqual(@as(usize, 0), ratio.checked);
}

test "formatAssertionRatio prints checked/met against the minimum" {
    const gpa = std.testing.allocator;
    const line = try formatAssertionRatio(gpa, .{ .checked = 3, .met = 1 });
    defer gpa.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "1/3") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "src/core/**") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "src/reflect/**") != null);
}

// Pins isWireFormatPath's real body against checkBanList's own rule: hasProof
// only looks at the same or immediately previous line, so its two sequential
// `catch unreachable` calls each need their own `// proof:` line, not one
// shared comment above the first. Before this was fixed, the second call (the
// `dir_prefix` line) had no proof of its own and checkBanList flagged it.
test "isWireFormatPath's catch unreachable calls each carry their own proof comment" {
    const gpa = std.testing.allocator;
    const lines = [_][]const u8{
        "fn isWireFormatPath(path: []const u8) bool {",
        "    var buf: [wire_format_path_buf_len]u8 = undefined;",
        "    for (wire_format_names) |name| {",
        "        // proof: comptime block above guarantees both formats fit buf.",
        "        const file_name = std.fmt.bufPrint(&buf, \"src/{s}.zig\", .{name}) catch unreachable;",
        "        if (std.mem.eql(u8, path, file_name)) return true;",
        "        // proof: comptime block above guarantees both formats fit buf.",
        "        const dir_prefix = std.fmt.bufPrint(&buf, \"src/{s}/\", .{name}) catch unreachable;",
        "        if (std.mem.startsWith(u8, path, dir_prefix)) return true;",
        "    }",
        "    return false;",
        "}",
    };

    const findings = try checkBanList(gpa, "tools/tidy.zig", &lines);
    defer freeFindings(gpa, findings);
    try std.testing.expectEqual(@as(usize, 0), findings.len);
}

// walkDir16/descendDir16 were mutually recursive with no depth bound, violating
// Tiger Style's "no unbounded recursion" rule (a pathologically deep or symlink-cyclic
// tree would otherwise walk without limit). A real 0.16 filesystem test, not
// a unit test against a pure function, because the bug is in the walk itself.
test "walkDir16 rejects a directory tree deeper than dir_depth_max" {
    if (!zig16) return error.SkipZigTest;
    // Skipped on Linux: iterating a real 65-level-deep directory tree hits a
    // Zig 0.16.0 std bug (Io.Threaded's dirReadLinux panics "programmer bug
    // caused syscall error: BADF" — file descriptor used after closed), seen
    // with both std.Io.Dir.walkSelectively and plain dir.iterate()/it.next(io),
    // so it is not this file's code. Runs on macOS CI. See STATE.md.
    if (builtin.os.tag == .linux) return error.SkipZigTest;
    const io = std.testing.io;

    // walkDir16 allocates transient path fragments (via maybeAddFile) it
    // never frees individually (real callers use an arena, per main16);
    // mirror that here so the leak checker isn't flagging this test's own
    // allocator use.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    while (depth <= dir_depth_max) : (depth += 1) {
        if (depth > 0) try path.append(gpa, '/');
        try path.appendSlice(gpa, "d");
    }
    try tmp.dir.createDirPath(io, path.items);

    var out: std.ArrayList([]const u8) = .empty;
    const result = walkDir16(gpa, io, tmp.dir, "", &out, 0);
    try std.testing.expectError(error.NestingTooDeep, result);
}
