//! Merges the interfaces of Steamworks SDK archives into the interface lookup: for each
//! interface version, the vtable ordinal of each virtual function, read from the SDK headers.

const std = @import("std");
const Io = std.Io;

const sdk_archive = @import("sdk_archive.zig");

const usage = "usage: interface-lookup <lookup json> <work directory> <steamworks_sdk.zip>...";

const max_file_bytes = 64 * 1024 * 1024;

pub const Function = struct { name: []const u8, ordinal: u32 };

pub const Interface = struct {
    version: []const u8,
    functions: []const Function,
};

/// What `parseHeader` found in one header.
pub const Header = struct {
    interfaces: []const Interface,
    /// Overloaded function names, which the lookup leaves out. MSVC and GCC put the members
    /// of an overload group in different orders, so one ordinal per name cannot fit both.
    overloads: []const []const u8,
    /// Interfaces left out because their ordinals differ between the ABIs: a virtual
    /// destructor takes one vtable slot under MSVC and two under GCC.
    skipped: []const []const u8,
};

pub const ParseError = error{ UnknownMacro, BadDirective, UnclosedClass, OutOfMemory };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4 * 1024]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    const args = try std.process.Args.toSlice(init.minimal.args, arena);
    if (args.len < 4) return fail(out, "{s}\n", .{usage});
    const lookup_path = args[1];
    const work_path = args[2];

    var found: std.array_hash_map.String(Found) = .empty;
    var conflicts: usize = 0;
    for (args[3..]) |zip_path| {
        const sdk = std.Io.Dir.path.stem(zip_path);
        const headers = try sdk_archive.extract(arena, io, zip_path, work_path, isHeader, max_file_bytes);
        var count: usize = 0;
        var skipped: std.array_hash_map.String(void) = .empty;
        for (headers) |file| {
            const header = parseHeader(arena, file.bytes) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => return fail(out, "{s}: {s}: {t}\n", .{ sdk, file.path, e }),
            };
            for (header.skipped) |name| try skipped.put(arena, name, {});
            interfaces: for (header.interfaces) |interface| {
                count += 1;
                const entry = try found.getOrPut(arena, interface.version);
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{ .interface = interface, .sdk = sdk };
                    continue :interfaces;
                }
                const combined = try combine(arena, entry.value_ptr.interface.functions, interface.functions);
                if (combined.conflict) |name| {
                    conflicts += 1;
                    try out.print("conflict {s}: {s} has other ordinals in {s} and {s}\n", .{ interface.version, name, entry.value_ptr.sdk, sdk });
                }
                entry.value_ptr.interface.functions = combined.functions;
            }
        }
        try out.print("read     {s}: {d} interfaces", .{ sdk, count });
        for (skipped.keys()) |name| try out.print(", skipped {s} (virtual destructor)", .{name});
        try out.print("\n", .{});
    }
    if (conflicts != 0) return fail(out, "\n{d} version(s) differ between SDKs; the lookup is unchanged\n", .{conflicts});

    const cwd = Io.Dir.cwd();
    const existing = try cwd.readFileAlloc(io, lookup_path, arena, .limited(max_file_bytes));
    var parsed: std.ArrayList(Interface) = .empty;
    for (found.values()) |f| try parsed.append(arena, f.interface);
    const merged = try merge(arena, existing, parsed.items);
    for (merged.conflicts) |version| try out.print("conflict {s}: a name has another ordinal in the lookup\n", .{version});
    if (merged.conflicts.len != 0) return fail(out, "\nthe lookup is unchanged\n", .{});
    try cwd.writeFile(io, .{ .sub_path = lookup_path, .data = merged.text });

    for (merged.added) |version| try out.print("added    {s}\n", .{version});
    for (merged.changed) |version| try out.print("extended {s}\n", .{version});
    try out.print("\n{d} added, {d} extended, {d} in the lookup\n", .{ merged.added.len, merged.changed.len, merged.count });
}

const Found = struct { interface: Interface, sdk: []const u8 };

/// Whether the archive entry at `path` is an API header.
fn isHeader(path: []const u8) bool {
    const dir = "public/steam/";
    const at = std.mem.find(u8, path, dir) orelse return false;
    const name = path[at + dir.len ..];
    return std.mem.endsWith(u8, name, ".h") and std.mem.findScalar(u8, name, '/') == null;
}

const Combined = struct { functions: []const Function, conflict: ?[]const u8 };

/// The functions of one version in two SDKs, together. Valve appends functions to a class
/// and renames a function without a new version string, and neither moves an ordinal, so
/// the union holds every name. A name at two ordinals is a conflict.
fn combine(arena: std.mem.Allocator, a: []const Function, b: []const Function) !Combined {
    var out: std.ArrayList(Function) = .empty;
    try out.appendSlice(arena, a);
    var conflict: ?[]const u8 = null;
    next: for (b) |f| {
        others: for (a) |g| {
            if (!std.mem.eql(u8, f.name, g.name)) continue :others;
            if (f.ordinal != g.ordinal) conflict = f.name;
            continue :next;
        }
        try out.append(arena, f);
    }
    std.mem.sort(Function, out.items, {}, byOrdinalThenName);
    return .{ .functions = out.items, .conflict = conflict };
}

fn sameFunctions(a: []const Function, b: []const Function) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.ordinal != y.ordinal or !std.mem.eql(u8, x.name, y.name)) return false;
    }
    return true;
}

// ─── header parsing ─────────────────────────────────────────────────────────

/// The interfaces that one SDK header declares. Each `class ISteam…` pairs with the
/// `#define STEAM…_INTERFACE_VERSION "…"` of the same name, and its virtual functions get
/// ordinals in declaration order. Inside a class, `#if` blocks follow the PC build.
pub fn parseHeader(arena: std.mem.Allocator, source: []const u8) ParseError!Header {
    const text = try expandPrivateApi(arena, try stripComments(arena, source));

    var versions: std.ArrayList(Define) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (versionDefine(line)) |define| try versions.append(arena, define);
    }

    var interfaces: std.ArrayList(Interface) = .empty;
    var overloads: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    classes: while (nextClass(text, at)) |class| {
        const body_end = matchingBrace(text, class.body_start) orelse return error.UnclosedClass;
        at = body_end;
        const define = for (versions.items) |d| {
            if (sameKey(class.name, d.name)) break d;
        } else continue :classes;

        const virtuals = try classVirtuals(arena, text[class.body_start..body_end]);
        if (virtuals.destructor) {
            try skipped.append(arena, class.name);
            continue :classes;
        }
        var functions: std.ArrayList(Function) = .empty;
        names: for (virtuals.names, 0..) |name, ordinal| {
            if (occurrences(virtuals.names, name) > 1) {
                if (ordinal == firstIndex(virtuals.names, name)) try overloads.append(arena, name);
                continue :names;
            }
            try functions.append(arena, .{ .name = name, .ordinal = @intCast(ordinal) });
        }
        try interfaces.append(arena, .{ .version = define.version, .functions = functions.items });
    }
    return .{ .interfaces = interfaces.items, .overloads = overloads.items, .skipped = skipped.items };
}

const Define = struct { name: []const u8, version: []const u8 };

/// The name and value of a line `#define …INTERFACE_VERSION "…"`.
fn versionDefine(line: []const u8) ?Define {
    var tokens = std.mem.tokenizeAny(u8, directive(line) orelse return null, " \t\r");
    if (!std.mem.eql(u8, tokens.next() orelse return null, "define")) return null;
    const name = tokens.next() orelse return null;
    if (!std.mem.endsWith(u8, name, "INTERFACE_VERSION")) return null;
    const value = std.mem.trim(u8, tokens.rest(), " \t\r");
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return null;
    return .{ .name = name, .version = value[1 .. value.len - 1] };
}

/// The text after `#` of a preprocessor line, or null for any other line.
fn directive(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0 or trimmed[0] != '#') return null;
    return std.mem.trim(u8, trimmed[1..], " \t\r");
}

/// Whether class `ISteamGameServerStats` and define `STEAMGAMESERVERSTATS_INTERFACE_VERSION`
/// name the same interface: the letters match, without case, the leading `I`, and `_`.
fn sameKey(class_name: []const u8, define_name: []const u8) bool {
    const class_key = class_name[1..];
    const define_key = define_name[0 .. define_name.len - "_INTERFACE_VERSION".len];
    var i: usize = 0;
    for (define_key) |c| {
        if (c == '_') continue;
        if (i >= class_key.len or std.ascii.toLower(c) != std.ascii.toLower(class_key[i])) return false;
        i += 1;
    }
    return i == class_key.len;
}

const Class = struct { name: []const u8, body_start: usize };

/// The next class definition `class ISteam… [: bases] {` at or after `from`. A forward
/// declaration, which ends with `;`, is skipped.
fn nextClass(text: []const u8, from: usize) ?Class {
    var at = from;
    while (std.mem.findPos(u8, text, at, "class")) |start| {
        at = start + "class".len;
        if (start > 0 and isIdent(text[start - 1])) continue;
        var i = skipSpace(text, at);
        const name_start = i;
        while (i < text.len and isIdent(text[i])) i += 1;
        const name = text[name_start..i];
        if (!std.mem.startsWith(u8, name, "ISteam")) continue;
        while (i < text.len and text[i] != '{' and text[i] != ';') i += 1;
        if (i == text.len or text[i] == ';') continue;
        return .{ .name = name, .body_start = i + 1 };
    }
    return null;
}

/// The index of the `}` that closes the block opened just before `start`.
fn matchingBrace(text: []const u8, start: usize) ?usize {
    var depth: usize = 1;
    for (text[start..], start..) |c, i| {
        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

const Virtuals = struct { names: []const []const u8, destructor: bool };

/// The names of the virtual functions of a class body, in declaration order, with the lines
/// that the PC build leaves out removed.
fn classVirtuals(arena: std.mem.Allocator, body: []const u8) ParseError!Virtuals {
    const active = try activeText(arena, body);
    var names: std.ArrayList([]const u8) = .empty;
    var destructor = false;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < active.len) : (i += 1) {
        switch (active[i]) {
            '{' => depth += 1,
            '}' => depth -|= 1,
            'v' => if (depth == 0 and startsWord(active, i, "virtual")) {
                const paren = std.mem.findScalarPos(u8, active, i, '(') orelse break;
                var end = paren;
                while (end > i and !isIdent(active[end - 1])) end -= 1;
                var start = end;
                while (start > i and isIdent(active[start - 1])) start -= 1;
                if (start > 0 and active[start - 1] == '~') destructor = true else try names.append(arena, active[start..end]);
                i = paren;
            },
            else => {},
        }
    }
    return .{ .names = names.items, .destructor = destructor };
}

/// `body` without the lines of `#if` blocks that a PC build of the SDK leaves out.
fn activeText(arena: std.mem.Allocator, body: []const u8) ParseError![]const u8 {
    const Level = struct { parent: bool, taken: bool, on: bool };
    var stack: std.ArrayList(Level) = .empty;
    var on = true;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const d = directive(line) orelse {
            if (on) {
                try out.appendSlice(arena, line);
                try out.append(arena, '\n');
            }
            continue;
        };
        var words = std.mem.tokenizeAny(u8, d, " \t(");
        const word = words.next() orelse continue;
        const rest = std.mem.trim(u8, d[word.len..], " \t");
        if (std.mem.eql(u8, word, "if") or std.mem.eql(u8, word, "ifdef") or std.mem.eql(u8, word, "ifndef")) {
            const cond = if (std.mem.eql(u8, word, "if"))
                try evalCondition(rest)
            else
                (try macroDefined(rest)) == std.mem.eql(u8, word, "ifdef");
            try stack.append(arena, .{ .parent = on, .taken = cond, .on = on and cond });
        } else if (std.mem.eql(u8, word, "elif") or std.mem.eql(u8, word, "else")) {
            const top = if (stack.items.len == 0) return error.BadDirective else &stack.items[stack.items.len - 1];
            const cond = !top.taken and (std.mem.eql(u8, word, "else") or try evalCondition(rest));
            top.taken = top.taken or cond;
            top.on = top.parent and cond;
        } else if (std.mem.eql(u8, word, "endif")) {
            if (stack.items.len == 0) return error.BadDirective;
            _ = stack.pop();
        } else continue;
        on = if (stack.items.len == 0) true else stack.items[stack.items.len - 1].on;
    }
    return out.items;
}

/// Whether a PC build of the SDK defines `name` at the point of a class body. Only the macros
/// that SDK classes test are known; any other fails the parse, so that a new one gets a
/// decision here instead of a silent guess.
fn macroDefined(name: []const u8) ParseError!bool {
    const defined = [_][]const u8{
        "STEAMNETWORKINGSOCKETS_ENABLE_SDR",
        "STEAMNETWORKINGSOCKETS_STEAM",
        "STEAMNETWORKINGSOCKETS_STEAMAPI",
        "STEAMNETWORKINGSOCKETS_STEAMCLIENT",
    };
    const undefined_ = [_][]const u8{
        "_PS3",
        "_SERVER",
        "STEAMNETWORKINGSOCKETS_STANDALONELIB",
        "STEAMNETWORKINGSOCKETS_OPENSOURCE",
        "STEAMNETWORKINGSOCKETS_STREAMINGCLIENT",
        "STEAMNETWORKINGSOCKETS_STATIC_LINK",
    };
    for (defined) |known| if (std.mem.eql(u8, name, known)) return true;
    for (undefined_) |known| if (std.mem.eql(u8, name, known)) return false;
    return error.UnknownMacro;
}

/// The value of an `#if` condition made of `defined X`, `defined(X)`, a bare macro, `!`,
/// `&&`, `||`, and parentheses. A bare macro counts as true when it is defined.
fn evalCondition(expr: []const u8) ParseError!bool {
    var parser: Condition = .{ .text = expr };
    const value = try parser.orExpr();
    parser.skip();
    if (parser.at != expr.len) return error.BadDirective;
    return value;
}

const Condition = struct {
    text: []const u8,
    at: usize = 0,

    fn skip(c: *Condition) void {
        c.at = skipSpace(c.text, c.at);
    }

    fn eat(c: *Condition, token: []const u8) bool {
        c.skip();
        if (!std.mem.startsWith(u8, c.text[c.at..], token)) return false;
        c.at += token.len;
        return true;
    }

    fn orExpr(c: *Condition) ParseError!bool {
        var value = try c.andExpr();
        while (c.eat("||")) value = (try c.andExpr()) or value;
        return value;
    }

    fn andExpr(c: *Condition) ParseError!bool {
        var value = try c.unary();
        while (c.eat("&&")) value = (try c.unary()) and value;
        return value;
    }

    fn unary(c: *Condition) ParseError!bool {
        if (c.eat("!")) return !(try c.unary());
        if (c.eat("(")) {
            const value = try c.orExpr();
            if (!c.eat(")")) return error.BadDirective;
            return value;
        }
        const word = c.ident();
        if (!std.mem.eql(u8, word, "defined")) return macroDefined(word);
        const paren = c.eat("(");
        const value = try macroDefined(c.ident());
        if (paren and !c.eat(")")) return error.BadDirective;
        return value;
    }

    fn ident(c: *Condition) []const u8 {
        c.skip();
        const start = c.at;
        while (c.at < c.text.len and isIdent(c.text[c.at])) c.at += 1;
        return c.text[start..c.at];
    }
};

/// `source` without its comments. Line breaks stay, so that preprocessor lines keep their
/// own lines, and comment markers inside string literals stay too.
fn stripComments(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, source.len);
    var i: usize = 0;
    while (i < source.len) {
        const c = source[i];
        if (c == '"') {
            const end = stringEnd(source, i);
            out.appendSliceAssumeCapacity(source[i..end]);
            i = end;
        } else if (std.mem.startsWith(u8, source[i..], "//")) {
            i = std.mem.findScalarPos(u8, source, i, '\n') orelse source.len;
        } else if (std.mem.startsWith(u8, source[i..], "/*")) {
            const end = if (std.mem.findPos(u8, source, i + 2, "*/")) |e| e + 2 else source.len;
            for (source[i..end]) |skipped| if (skipped == '\n') out.appendAssumeCapacity('\n');
            i = end;
        } else {
            out.appendAssumeCapacity(c);
            i += 1;
        }
    }
    return out.items;
}

/// The index just past the string literal that starts at `start`, or the end of its line.
fn stringEnd(source: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < source.len and source[i] != '"' and source[i] != '\n') : (i += 1) {
        if (source[i] == '\\') i += 1;
    }
    return @min(i + 1, source.len);
}

/// `text` with each `STEAM_PRIVATE_API( … )` replaced by its contents. The macro hides a
/// declaration from the API docs, but the function still takes its vtable slot.
fn expandPrivateApi(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const macro = "STEAM_PRIVATE_API";
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, macro)) |start| {
        const open = skipSpace(text, start + macro.len);
        if (open >= text.len or text[open] != '(') {
            try out.appendSlice(arena, text[at .. start + macro.len]);
            at = start + macro.len;
            continue;
        }
        var depth: usize = 1;
        var close = open + 1;
        while (close < text.len) : (close += 1) {
            if (text[close] == '(') depth += 1;
            if (text[close] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        try out.appendSlice(arena, text[at..start]);
        try out.appendSlice(arena, text[open + 1 .. close]);
        at = @min(close + 1, text.len);
    }
    try out.appendSlice(arena, text[at..]);
    return out.items;
}

fn startsWord(text: []const u8, at: usize, word: []const u8) bool {
    if (!std.mem.startsWith(u8, text[at..], word)) return false;
    if (at > 0 and isIdent(text[at - 1])) return false;
    const end = at + word.len;
    return end == text.len or !isIdent(text[end]);
}

fn skipSpace(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    return i;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn occurrences(names: []const []const u8, name: []const u8) usize {
    var n: usize = 0;
    for (names) |other| n += @intFromBool(std.mem.eql(u8, other, name));
    return n;
}

fn firstIndex(names: []const []const u8, name: []const u8) usize {
    for (names, 0..) |other, i| if (std.mem.eql(u8, other, name)) return i;
    unreachable;
}

// ─── merging ────────────────────────────────────────────────────────────────

const Merged = struct {
    /// The new lookup as JSON, with the versions sorted and the functions in vtable order.
    text: []const u8,
    /// The versions that were not in the old lookup, sorted.
    added: []const []const u8,
    /// The versions that gained functions, sorted.
    changed: []const []const u8,
    /// The versions in which a parsed name has another ordinal than in the old lookup. When
    /// there is one, the merge gives no text.
    conflicts: []const []const u8,
    count: usize,
};

/// The old lookup in `existing` (JSON), with the functions of each of `parsed` added to the
/// entry of its version, by the rule of `combine`. A version that only the old lookup holds
/// stays. A name that `parsed` puts at another ordinal fails the merge.
fn merge(arena: std.mem.Allocator, existing: []const u8, parsed: []const Interface) !Merged {
    var all: std.array_hash_map.String([]const Function) = .empty;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, existing, .{});
    if (root != .object) return error.BadLookup;
    var it = root.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) return error.BadLookup;
        var functions: std.ArrayList(Function) = .empty;
        var fit = entry.value_ptr.object.iterator();
        while (fit.next()) |f| {
            if (f.value_ptr.* != .integer) return error.BadLookup;
            try functions.append(arena, .{ .name = f.key_ptr.*, .ordinal = @intCast(f.value_ptr.integer) });
        }
        std.mem.sort(Function, functions.items, {}, byOrdinalThenName);
        try all.put(arena, entry.key_ptr.*, functions.items);
    }

    var added: std.ArrayList([]const u8) = .empty;
    var changed: std.ArrayList([]const u8) = .empty;
    var conflicts: std.ArrayList([]const u8) = .empty;
    for (parsed) |interface| {
        const entry = try all.getOrPut(arena, interface.version);
        if (!entry.found_existing) {
            try added.append(arena, interface.version);
            entry.value_ptr.* = interface.functions;
            continue;
        }
        const combined = try combine(arena, entry.value_ptr.*, interface.functions);
        if (combined.conflict != null) try conflicts.append(arena, interface.version);
        if (!sameFunctions(entry.value_ptr.*, combined.functions)) try changed.append(arena, interface.version);
        entry.value_ptr.* = combined.functions;
    }
    if (conflicts.items.len != 0) return .{ .text = "", .added = &.{}, .changed = &.{}, .conflicts = conflicts.items, .count = 0 };

    const versions = try arena.dupe([]const u8, all.keys());
    std.mem.sort([]const u8, versions, {}, lessThan);
    std.mem.sort([]const u8, added.items, {}, lessThan);
    std.mem.sort([]const u8, changed.items, {}, lessThan);

    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.writeAll("{\n");
    for (versions, 0..) |version, vi| {
        try w.print("    \"{s}\": {{", .{version});
        const functions = all.get(version).?;
        for (functions, 0..) |f, fi| {
            try w.print("\n        \"{s}\": {d}{s}", .{ f.name, f.ordinal, if (fi + 1 < functions.len) "," else "" });
        }
        try w.print("{s}}}{s}\n", .{ if (functions.len != 0) "\n    " else "", if (vi + 1 < versions.len) "," else "" });
    }
    try w.writeAll("}\n");
    return .{ .text = text.written(), .added = added.items, .changed = changed.items, .conflicts = &.{}, .count = versions.len };
}

fn byOrdinalThenName(_: void, a: Function, b: Function) bool {
    if (a.ordinal != b.ordinal) return a.ordinal < b.ordinal;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn fail(out: *Io.Writer, comptime fmt: []const u8, args: anytype) noreturn {
    out.print(fmt, args) catch {};
    out.flush() catch {};
    std.process.exit(1);
}

// ─── tests ──────────────────────────────────────────────────────────────────

const test_header =
    \\#ifndef ISTEAMAPPS_H
    \\#define ISTEAMAPPS_H
    \\class ISteamApps;   // a forward declaration
    \\/* class ISteamUser { virtual void Commented() = 0; } */
    \\class ISteamApps
    \\{
    \\public:
    \\    virtual bool BIsSubscribed() = 0;
    \\#ifdef _PS3
    \\    virtual void PS3Only() = 0;
    \\#else
    \\    virtual void PcOnly() = 0;
    \\#endif
    \\    STEAM_PRIVATE_API( virtual void RunFrame() = 0; )
    \\    virtual uint32 GetStat( int32 *pData ) = 0; // two overloads
    \\    virtual uint32 GetStat( float *pData ) = 0;
    \\    STEAM_CALL_RESULT( FileDetailsResult_t )
    \\    virtual SteamAPICall_t GetFileDetails( const char *pszFileName ) = 0;
    \\};
    \\#define STEAMAPPS_INTERFACE_VERSION "STEAMAPPS_INTERFACE_VERSION008"
    \\#define STEAMAPPS_URL "http://example.com/a//b"
    \\#endif
;

test "parseHeader gives PC ordinals in declaration order, and leaves out overloads" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const header = try parseHeader(arena.allocator(), test_header);
    try std.testing.expectEqual(@as(usize, 1), header.interfaces.len);
    const apps = header.interfaces[0];
    try std.testing.expectEqualStrings("STEAMAPPS_INTERFACE_VERSION008", apps.version);
    const want = [_]Function{
        .{ .name = "BIsSubscribed", .ordinal = 0 },
        .{ .name = "PcOnly", .ordinal = 1 },
        .{ .name = "RunFrame", .ordinal = 2 },
        .{ .name = "GetFileDetails", .ordinal = 5 },
    };
    try std.testing.expect(sameFunctions(&want, apps.functions));
    try std.testing.expectEqual(@as(usize, 1), header.overloads.len);
    try std.testing.expectEqualStrings("GetStat", header.overloads[0]);
}

test "parseHeader pairs each class of a header with its own define" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const header = try parseHeader(arena.allocator(),
        \\class ISteamMatchmaking { public: virtual int GetFavoriteGameCount() = 0; };
        \\#define STEAMMATCHMAKING_INTERFACE_VERSION "SteamMatchMaking009"
        \\class ISteamMatchmakingPingResponse { public: virtual void ServerResponded() = 0; };
        \\class ISteamMatchmakingServers { public: virtual void A() = 0; virtual void B() = 0; };
        \\#define STEAMMATCHMAKINGSERVERS_INTERFACE_VERSION "SteamMatchMakingServers002"
    );
    try std.testing.expectEqual(@as(usize, 2), header.interfaces.len);
    try std.testing.expectEqualStrings("SteamMatchMaking009", header.interfaces[0].version);
    try std.testing.expectEqualStrings("SteamMatchMakingServers002", header.interfaces[1].version);
    try std.testing.expectEqual(@as(usize, 2), header.interfaces[1].functions.len);
}

test "parseHeader skips a class with a virtual destructor" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const header = try parseHeader(arena.allocator(),
        \\class ISteamHTMLSurface { public: virtual ~ISteamHTMLSurface() {} virtual bool Init() = 0; };
        \\#define STEAMHTMLSURFACE_INTERFACE_VERSION "STEAMHTMLSURFACE_INTERFACE_VERSION_005"
    );
    try std.testing.expectEqual(@as(usize, 0), header.interfaces.len);
    try std.testing.expectEqualStrings("ISteamHTMLSurface", header.skipped[0]);
}

test "parseHeader fails on a macro inside a class that it does not know" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.UnknownMacro, parseHeader(arena.allocator(),
        \\class ISteamApps {
        \\#ifdef SOME_NEW_PLATFORM
        \\    virtual void A() = 0;
        \\#endif
        \\};
        \\#define STEAMAPPS_INTERFACE_VERSION "STEAMAPPS_INTERFACE_VERSION008"
    ));
}

test "evalCondition reads the forms that SDK classes use" {
    try std.testing.expect(!try evalCondition("defined(_PS3) || defined(_SERVER)"));
    try std.testing.expect(try evalCondition("!defined( _PS3 )"));
    try std.testing.expect(!try evalCondition("_PS3"));
    try std.testing.expect(try evalCondition("defined STEAMNETWORKINGSOCKETS_STEAM && !( _PS3 )"));
    try std.testing.expectError(error.BadDirective, evalCondition("defined(_PS3"));
}

test "sameKey matches a class and a define without case, the leading I, and underscores" {
    try std.testing.expect(sameKey("ISteamGameServerStats", "STEAMGAMESERVERSTATS_INTERFACE_VERSION"));
    try std.testing.expect(sameKey("ISteamUGC", "STEAMUGC_INTERFACE_VERSION"));
    try std.testing.expect(!sameKey("ISteamMatchmaking", "STEAMMATCHMAKINGSERVERS_INTERFACE_VERSION"));
    try std.testing.expect(!sameKey("ISteamMatchmakingServers", "STEAMMATCHMAKING_INTERFACE_VERSION"));
}

test "isHeader picks the headers of public/steam only" {
    try std.testing.expect(isHeader("sdk/public/steam/isteamapps.h"));
    try std.testing.expect(!isHeader("sdk/public/steam/lib/linux32/libsdkencryptedappticket.so"));
    try std.testing.expect(!isHeader("sdk/public/steam/sub/x.h"));
    try std.testing.expect(!isHeader("sdk/glmgr/glmgr.h"));
}

test "combine keeps appended and renamed functions, and flags a moved name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const old = [_]Function{ .{ .name = "A", .ordinal = 0 }, .{ .name = "Connect", .ordinal = 1 } };
    const new = [_]Function{
        .{ .name = "A", .ordinal = 0 },
        .{ .name = "Connect_DEPRECATED", .ordinal = 1 },
        .{ .name = "Appended", .ordinal = 2 },
    };
    const combined = try combine(arena.allocator(), &old, &new);
    try std.testing.expectEqual(@as(?[]const u8, null), combined.conflict);
    const want = [_]Function{
        .{ .name = "A", .ordinal = 0 },
        .{ .name = "Connect", .ordinal = 1 },
        .{ .name = "Connect_DEPRECATED", .ordinal = 1 },
        .{ .name = "Appended", .ordinal = 2 },
    };
    try std.testing.expect(sameFunctions(&want, combined.functions));

    const moved = [_]Function{.{ .name = "A", .ordinal = 3 }};
    try std.testing.expectEqualStrings("A", (try combine(arena.allocator(), &old, &moved)).conflict.?);
}

test "merge adds new versions, extends known ones, keeps the rest, and sorts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const existing =
        \\{ "SteamUser023": { "B": 1, "A": 0 }, "SteamApps001": { "X": 0 } }
    ;
    const parsed = [_]Interface{
        .{ .version = "SteamApps001", .functions = &.{.{ .name = "Y", .ordinal = 1 }} },
        .{ .version = "SteamApps002", .functions = &.{} },
    };
    const merged = try merge(arena.allocator(), existing, &parsed);
    try std.testing.expectEqualStrings(
        \\{
        \\    "SteamApps001": {
        \\        "X": 0,
        \\        "Y": 1
        \\    },
        \\    "SteamApps002": {},
        \\    "SteamUser023": {
        \\        "A": 0,
        \\        "B": 1
        \\    }
        \\}
        \\
    , merged.text);
    try std.testing.expectEqualStrings("SteamApps002", merged.added[0]);
    try std.testing.expectEqualStrings("SteamApps001", merged.changed[0]);
    try std.testing.expectEqual(@as(usize, 3), merged.count);

    const moved = [_]Interface{.{ .version = "SteamApps001", .functions = &.{.{ .name = "X", .ordinal = 2 }} }};
    const failed = try merge(arena.allocator(), existing, &moved);
    try std.testing.expectEqualStrings("SteamApps001", failed.conflicts[0]);
    try std.testing.expectEqualStrings("", failed.text);
}
