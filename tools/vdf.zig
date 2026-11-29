//! Minimal reader and editor for Valve's KeyValues text format (`libraryfolders.vdf`,
//! `appmanifest_*.acf`, `localconfig.vdf`, `config.vdf`). The reader pulls named scalar values
//! out of a document. The editor changes one value or block in place and keeps the rest of
//! the text byte for byte, so Steam's own formatting survives.

const std = @import("std");

/// One lexical unit: a quoted string, or a brace opening/closing a subtree.
const Token = union(enum) {
    string: []const u8,
    open,
    close,
};

/// Every value whose key matches `key`, in document order, unescaped and owned by `gpa`.
/// A key holding a subtree (`"apps" { ... }`) is skipped — braces break the pairing, so
/// only scalar `"key" "value"` pairs are collected.
pub fn values(gpa: std.mem.Allocator, text: []const u8, key: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |v| gpa.free(v);
        out.deinit(gpa);
    }

    var i: usize = 0;
    var pending: ?[]const u8 = null;
    while (nextToken(text, &i)) |tok| switch (tok) {
        .open, .close => pending = null,
        .string => |s| {
            if (pending) |k| {
                if (std.mem.eql(u8, k, key)) try out.append(gpa, try unescape(gpa, s));
                pending = null;
            } else {
                pending = s;
            }
        },
    };

    return out.toOwnedSlice(gpa);
}

/// The first value matching `key`, or null. Owned by `gpa`.
pub fn firstValue(gpa: std.mem.Allocator, text: []const u8, key: []const u8) !?[]u8 {
    const all = try values(gpa, text, key);
    defer gpa.free(all);
    if (all.len == 0) return null;
    for (all[1..]) |v| gpa.free(v);
    return all[0];
}

/// Advance `i` past whitespace and `//` comments, then read one token. Returns the raw
/// slice for a string — escapes are resolved later by `unescape`.
fn nextToken(text: []const u8, i: *usize) ?Token {
    skipTrivia(text, i);
    if (i.* >= text.len) return null;

    switch (text[i.*]) {
        '{' => {
            i.* += 1;
            return .open;
        },
        '}' => {
            i.* += 1;
            return .close;
        },
        '"' => {
            i.* += 1;
            const start = i.*;
            while (i.* < text.len and text[i.*] != '"') {
                // A backslash escapes the next byte, so an escaped quote does not end it.
                i.* += if (text[i.*] == '\\' and i.* + 1 < text.len) 2 else 1;
            }
            const end = @min(i.*, text.len);
            if (i.* < text.len) i.* += 1;
            return .{ .string = text[start..end] };
        },
        // Unquoted tokens are legal KeyValues but Valve never writes them in these files;
        // consume one byte so a malformed document cannot stall the scan.
        else => {
            i.* += 1;
            return .{ .string = text[i.* - 1 .. i.*] };
        },
    }
}

/// Advance `i` past whitespace and `//` comments.
fn skipTrivia(text: []const u8, i: *usize) void {
    while (i.* < text.len) {
        const c = text[i.*];
        if (std.ascii.isWhitespace(c)) {
            i.* += 1;
        } else if (c == '/' and i.* + 1 < text.len and text[i.* + 1] == '/') {
            while (i.* < text.len and text[i.*] != '\n') i.* += 1;
        } else break;
    }
}

// ─── editing ────────────────────────────────────────────────────────────────

/// The inside of a block: from just after its `{` to its `}`. The whole document is a block
/// too, from 0 to its length.
pub const Block = struct { start: usize, end: usize };

pub fn document(text: []const u8) Block {
    return .{ .start = 0, .end = text.len };
}

/// One direct child of a block: its key, and either a scalar value or a block.
const Child = struct {
    key: []const u8,
    /// Where the key's opening quote is.
    key_start: usize,
    /// Just past the value's closing quote, or past the block's `}`.
    end: usize,
    value: union(enum) {
        /// The raw value between the quotes.
        scalar: Block,
        block: Block,
    },
};

/// The next direct child of `parent` at or after `i`, or null at the end of the block.
fn nextChild(text: []const u8, parent: Block, i: *usize) ?Child {
    skipTrivia(text, i);
    const key_start = i.*;
    if (key_start >= parent.end) return null;
    const key = switch (nextToken(text, i) orelse return null) {
        .string => |s| s,
        .open, .close => return null,
    };
    skipTrivia(text, i);
    const value_start = i.*;
    switch (nextToken(text, i) orelse return null) {
        .string => |s| return .{
            .key = key,
            .key_start = key_start,
            .end = i.*,
            .value = .{ .scalar = .{ .start = value_start + 1, .end = value_start + 1 + s.len } },
        },
        .open => {
            const inner = i.*;
            var depth: usize = 1;
            while (depth > 0) {
                skipTrivia(text, i);
                const at = i.*;
                switch (nextToken(text, i) orelse return null) {
                    .open => depth += 1,
                    .close => {
                        depth -= 1;
                        if (depth == 0) return .{
                            .key = key,
                            .key_start = key_start,
                            .end = i.*,
                            .value = .{ .block = .{ .start = inner, .end = at } },
                        };
                    },
                    .string => {},
                }
            }
            unreachable;
        },
        .close => return null,
    }
}

/// The direct child `key` of `parent`. Keys match without regard to case, as Steam reads them.
fn findChild(text: []const u8, parent: Block, key: []const u8) ?Child {
    var i = parent.start;
    while (nextChild(text, parent, &i)) |c| {
        if (std.ascii.eqlIgnoreCase(c.key, key)) return c;
    }
    return null;
}

/// The block reached from `parent` through the keys of `path`, or null if one is missing.
pub fn findBlock(text: []const u8, parent: Block, path: []const []const u8) ?Block {
    var block = parent;
    for (path) |key| {
        const c = findChild(text, block, key) orelse return null;
        block = switch (c.value) {
            .block => |b| b,
            .scalar => return null,
        };
    }
    return block;
}

/// The keys of the direct children of `parent` that hold blocks, in document order.
pub fn blockKeys(gpa: std.mem.Allocator, text: []const u8, parent: Block) ![][]const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    errdefer keys.deinit(gpa);
    var i = parent.start;
    while (nextChild(text, parent, &i)) |c| {
        if (c.value == .block) try keys.append(gpa, c.key);
    }
    return keys.toOwnedSlice(gpa);
}

/// The value of the direct scalar child `key` of `parent`, unescaped and owned by `gpa`.
pub fn scalar(gpa: std.mem.Allocator, text: []const u8, parent: Block, key: []const u8) !?[]u8 {
    const c = findChild(text, parent, key) orelse return null;
    return switch (c.value) {
        .scalar => |v| try unescape(gpa, text[v.start..v.end]),
        .block => null,
    };
}

/// A copy of `text` in which the direct scalar child `key` of `parent` holds `value`. A
/// missing child is added as the block's last line, indented one level deeper than its `}`.
pub fn setScalar(gpa: std.mem.Allocator, text: []const u8, parent: Block, key: []const u8, value: []const u8) ![]u8 {
    const escaped = try escape(gpa, value);
    defer gpa.free(escaped);
    if (findChild(text, parent, key)) |c| switch (c.value) {
        .scalar => |v| return std.mem.concat(gpa, u8, &.{ text[0..v.start], escaped, text[v.end..] }),
        .block => return error.NotAScalar,
    };
    const line = lineStart(text, parent.end);
    const indent = text[line..parent.end];
    const added = try gpa.print("{s}\t\"{s}\"\t\t\"{s}\"\n", .{ indent, key, escaped });
    defer gpa.free(added);
    return std.mem.concat(gpa, u8, &.{ text[0..line], added, text[line..] });
}

/// A copy of `text` with a new child block `key` holding the scalar `pairs`, added as the
/// last child of `parent`.
pub fn addBlock(gpa: std.mem.Allocator, text: []const u8, parent: Block, key: []const u8, pairs: []const [2][]const u8) ![]u8 {
    const line = lineStart(text, parent.end);
    const indent = text[line..parent.end];
    var added: std.ArrayList(u8) = .empty;
    defer added.deinit(gpa);
    try added.print(gpa, "{s}\t\"{s}\"\n{s}\t{{\n", .{ indent, key, indent });
    for (pairs) |pair| {
        const escaped = try escape(gpa, pair[1]);
        defer gpa.free(escaped);
        try added.print(gpa, "{s}\t\t\"{s}\"\t\t\"{s}\"\n", .{ indent, pair[0], escaped });
    }
    try added.print(gpa, "{s}\t}}\n", .{indent});
    return std.mem.concat(gpa, u8, &.{ text[0..line], added.items, text[line..] });
}

/// A copy of `text` without the direct child `key` of `parent`, whole lines included. An
/// absent child leaves the text unchanged.
pub fn removeChild(gpa: std.mem.Allocator, text: []const u8, parent: Block, key: []const u8) ![]u8 {
    const c = findChild(text, parent, key) orelse return gpa.dupe(u8, text);
    const start = lineStart(text, c.key_start);
    const end = if (std.mem.findScalarPos(u8, text, c.end, '\n')) |nl| nl + 1 else text.len;
    return std.mem.concat(gpa, u8, &.{ text[0..start], text[end..] });
}

/// The index just past the newline before `i`, or 0.
fn lineStart(text: []const u8, i: usize) usize {
    return if (std.mem.findScalarLast(u8, text[0..i], '\n')) |nl| nl + 1 else 0;
}

/// Escape backslashes and quotes, the inverse of `unescape` for the text Steam writes.
fn escape(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (s) |c| {
        if (c == '\\' or c == '"') try out.append(gpa, '\\');
        try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

/// Resolve backslash escapes. Windows library paths arrive as `D:\\Games\\Steam`.
fn unescape(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            try out.append(gpa, s[i]);
            continue;
        }
        i += 1;
        try out.append(gpa, switch (s[i]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            else => s[i],
        });
    }

    return out.toOwnedSlice(gpa);
}

// ─── tests ──────────────────────────────────────────────────────────────────

const sample_libraryfolders =
    \\"libraryfolders"
    \\{
    \\    "0"
    \\    {
    \\        "path"        "/home/u/.local/share/Steam"
    \\        "label"        ""
    \\        "apps"
    \\        {
    \\            "228980"        "317470826"
    \\        }
    \\    }
    \\    "1"
    \\    {
    \\        "path"        "/media/games/Steam"
    \\        "apps"
    \\        {
    \\            "100200"        "1000000000"
    \\        }
    \\    }
    \\}
;

test "values collects every matching key across nested blocks" {
    const gpa = std.testing.allocator;
    const paths = try values(gpa, sample_libraryfolders, "path");
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }

    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("/home/u/.local/share/Steam", paths[0]);
    try std.testing.expectEqualStrings("/media/games/Steam", paths[1]);
}

test "a key introducing a subtree yields no value" {
    const gpa = std.testing.allocator;
    const apps = try values(gpa, sample_libraryfolders, "apps");
    defer gpa.free(apps);
    try std.testing.expectEqual(@as(usize, 0), apps.len);
}

test "firstValue reads installdir from an app manifest" {
    const manifest =
        \\"AppState"
        \\{
        \\    "appid"        "100200"
        \\    "name"        "Example Game"
        \\    "installdir"        "ExampleGame"
        \\}
    ;
    const gpa = std.testing.allocator;
    const dir = (try firstValue(gpa, manifest, "installdir")).?;
    defer gpa.free(dir);
    try std.testing.expectEqualStrings("ExampleGame", dir);
}

test "firstValue reports null for an absent key" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try firstValue(gpa, sample_libraryfolders, "nope"));
}

test "escaped backslashes and quotes are resolved" {
    const gpa = std.testing.allocator;
    const doc =
        \\"path"        "D:\\Games\\Steam"
        \\"label"        "a \"quoted\" name"
    ;

    const p = (try firstValue(gpa, doc, "path")).?;
    defer gpa.free(p);
    try std.testing.expectEqualStrings("D:\\Games\\Steam", p);

    const l = (try firstValue(gpa, doc, "label")).?;
    defer gpa.free(l);
    try std.testing.expectEqualStrings("a \"quoted\" name", l);
}

test "comments are ignored" {
    const gpa = std.testing.allocator;
    const doc =
        \\// leading comment
        \\"installdir"        "Spacewar" // trailing comment
    ;
    const v = (try firstValue(gpa, doc, "installdir")).?;
    defer gpa.free(v);
    try std.testing.expectEqualStrings("Spacewar", v);
}

test "an unterminated quote does not stall the scan" {
    const gpa = std.testing.allocator;
    const v = try values(gpa, "\"installdir\" \"Unclosed", "installdir");
    defer {
        for (v) |s| gpa.free(s);
        gpa.free(v);
    }
    try std.testing.expectEqual(@as(usize, 1), v.len);
    try std.testing.expectEqualStrings("Unclosed", v[0]);
}

// Steam indents with tabs, which a Zig multiline string cannot hold.
const sample_localconfig =
    "\"UserLocalConfigStore\"\n" ++
    "{\n" ++
    "\t\"apptickets\"\n" ++
    "\t{\n" ++
    "\t\t\"100100\"\t\t\"ticket\"\n" ++
    "\t}\n" ++
    "\t\"Software\"\n" ++
    "\t{\n" ++
    "\t\t\"Valve\"\n" ++
    "\t\t{\n" ++
    "\t\t\t\"Steam\"\n" ++
    "\t\t\t{\n" ++
    "\t\t\t\t\"apps\"\n" ++
    "\t\t\t\t{\n" ++
    "\t\t\t\t\t\"100100\"\n" ++
    "\t\t\t\t\t{\n" ++
    "\t\t\t\t\t\t\"LastPlayed\"\t\t\"1700000000\"\n" ++
    "\t\t\t\t\t\t\"LaunchOptions\"\t\t\"\"\n" ++
    "\t\t\t\t\t}\n" ++
    "\t\t\t\t\t\"100200\"\n" ++
    "\t\t\t\t\t{\n" ++
    "\t\t\t\t\t\t\"LastPlayed\"\t\t\"1\"\n" ++
    "\t\t\t\t\t}\n" ++
    "\t\t\t\t}\n" ++
    "\t\t\t}\n" ++
    "\t\t}\n" ++
    "\t}\n" ++
    "}\n";

const apps_path = [_][]const u8{ "UserLocalConfigStore", "Software", "Valve", "Steam", "apps" };

test "findBlock follows a key path, matching keys without regard to case" {
    const apps = findBlock(sample_localconfig, document(sample_localconfig), &.{ "userlocalconfigstore", "software", "valve", "steam", "apps" }).?;
    const keys = try blockKeys(std.testing.allocator, sample_localconfig, apps);
    defer std.testing.allocator.free(keys);
    try std.testing.expectEqual(@as(usize, 2), keys.len);
    try std.testing.expectEqualStrings("100100", keys[0]);
    try std.testing.expectEqualStrings("100200", keys[1]);
    // The ticket "100100" is a scalar in another block, so it is not the app's block.
    try std.testing.expect(findBlock(sample_localconfig, document(sample_localconfig), &.{ "UserLocalConfigStore", "apptickets", "100100" }) == null);
}

test "setScalar replaces a value and escapes its quotes" {
    const gpa = std.testing.allocator;
    const app = findBlock(sample_localconfig, document(sample_localconfig), &(apps_path ++ .{"100100"})).?;
    const edited = try setScalar(gpa, sample_localconfig, app, "LaunchOptions", "WINEDLLOVERRIDES=\"version=n,b\" %command%");
    defer gpa.free(edited);
    try std.testing.expect(std.mem.find(u8, edited, "\t\t\t\t\t\t\"LaunchOptions\"\t\t\"WINEDLLOVERRIDES=\\\"version=n,b\\\" %command%\"\n") != null);

    const app2 = findBlock(edited, document(edited), &(apps_path ++ .{"100100"})).?;
    const read = (try scalar(gpa, edited, app2, "LaunchOptions")).?;
    defer gpa.free(read);
    try std.testing.expectEqualStrings("WINEDLLOVERRIDES=\"version=n,b\" %command%", read);
    // Only the value changed.
    try std.testing.expectEqual(sample_localconfig.len + "WINEDLLOVERRIDES=\\\"version=n,b\\\" %command%".len, edited.len);
}

test "setScalar adds a missing value as the block's last line" {
    const gpa = std.testing.allocator;
    const app = findBlock(sample_localconfig, document(sample_localconfig), &(apps_path ++ .{"100200"})).?;
    const edited = try setScalar(gpa, sample_localconfig, app, "LaunchOptions", "-x");
    defer gpa.free(edited);
    try std.testing.expect(std.mem.find(u8, edited, "\t\t\t\t\t\t\"LastPlayed\"\t\t\"1\"\n" ++
        "\t\t\t\t\t\t\"LaunchOptions\"\t\t\"-x\"\n" ++
        "\t\t\t\t\t}\n") != null);
}

test "addBlock and removeChild are inverse" {
    const gpa = std.testing.allocator;
    const apps = findBlock(sample_localconfig, document(sample_localconfig), &apps_path).?;
    const added = try addBlock(gpa, sample_localconfig, apps, "480", &.{ .{ "name", "proton-stable" }, .{ "priority", "250" } });
    defer gpa.free(added);
    try std.testing.expect(std.mem.find(u8, added, "\t\t\t\t\t\"480\"\n" ++
        "\t\t\t\t\t{\n" ++
        "\t\t\t\t\t\t\"name\"\t\t\"proton-stable\"\n" ++
        "\t\t\t\t\t\t\"priority\"\t\t\"250\"\n" ++
        "\t\t\t\t\t}\n" ++
        "\t\t\t\t}\n") != null);

    const apps2 = findBlock(added, document(added), &apps_path).?;
    const removed = try removeChild(gpa, added, apps2, "480");
    defer gpa.free(removed);
    try std.testing.expectEqualStrings(sample_localconfig, removed);
}
