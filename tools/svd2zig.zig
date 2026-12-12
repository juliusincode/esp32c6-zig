//! svd2zig — CMSIS-SVD -> typed Zig register definitions.
//!
//! usage: svd2zig INPUT.svd OUTPUT.zig
//!
//! Emits (see src/mmio.zig for the register wrappers):
//!   regs.types.<PERIPH>   extern struct, one field per register
//!   regs.<INSTANCE>       *volatile regs.types.<PERIPH> at its base address
//!   regs.Interrupt        enum(u8) of all interrupt *sources* in the SVD
//!
//! Only the SVD subset used by Espressif is supported: flat registers (no
//! clusters), `dim` arrays, `derivedFrom` peripherals, 32-bit registers.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ------------------------------------------------------------------ mini XML

const Attr = struct { key: []const u8, val: []const u8 };

const Node = struct {
    tag: []const u8,
    attrs: []const Attr = &.{},
    /// raw (still entity-encoded) text content, trimmed
    text: []const u8 = "",
    children: std.ArrayList(*Node) = .empty,

    fn child(n: *const Node, tag: []const u8) ?*Node {
        for (n.children.items) |c| if (std.mem.eql(u8, c.tag, tag)) return c;
        return null;
    }
    fn attr(n: *const Node, key: []const u8) ?[]const u8 {
        for (n.attrs) |a| if (std.mem.eql(u8, a.key, key)) return a.val;
        return null;
    }
    fn textOf(n: *const Node, tag: []const u8) ?[]const u8 {
        return if (n.child(tag)) |c| c.text else null;
    }
};

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    arena: Allocator,

    const Error = error{ BadXml, OutOfMemory };

    fn skipWs(p: *Parser) void {
        while (p.pos < p.src.len and std.ascii.isWhitespace(p.src[p.pos])) p.pos += 1;
    }

    fn startsWith(p: *Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }

    fn skipPast(p: *Parser, s: []const u8) Error!void {
        const i = std.mem.indexOfPos(u8, p.src, p.pos, s) orelse return error.BadXml;
        p.pos = i + s.len;
    }

    /// Parse the document and return the root element.
    fn parseDocument(p: *Parser) Error!*Node {
        while (true) {
            p.skipWs();
            if (p.startsWith("<?")) {
                try p.skipPast("?>");
            } else if (p.startsWith("<!--")) {
                try p.skipPast("-->");
            } else if (p.startsWith("<!")) {
                try p.skipPast(">");
            } else break;
        }
        return p.parseElement();
    }

    fn isNameChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == ':' or c == '.';
    }

    fn parseElement(p: *Parser) Error!*Node {
        if (p.pos >= p.src.len or p.src[p.pos] != '<') return error.BadXml;
        p.pos += 1;
        const name_start = p.pos;
        while (p.pos < p.src.len and isNameChar(p.src[p.pos])) p.pos += 1;
        const node = try p.arena.create(Node);
        node.* = .{ .tag = p.src[name_start..p.pos] };

        var attrs: std.ArrayList(Attr) = .empty;
        while (true) {
            p.skipWs();
            if (p.pos >= p.src.len) return error.BadXml;
            const c = p.src[p.pos];
            if (c == '/') { // self closing
                if (!p.startsWith("/>")) return error.BadXml;
                p.pos += 2;
                node.attrs = try attrs.toOwnedSlice(p.arena);
                return node;
            }
            if (c == '>') {
                p.pos += 1;
                break;
            }
            const ks = p.pos;
            while (p.pos < p.src.len and isNameChar(p.src[p.pos])) p.pos += 1;
            const key = p.src[ks..p.pos];
            if (key.len == 0) return error.BadXml;
            p.skipWs();
            if (p.pos >= p.src.len or p.src[p.pos] != '=') return error.BadXml;
            p.pos += 1;
            p.skipWs();
            if (p.pos >= p.src.len) return error.BadXml;
            const q = p.src[p.pos];
            if (q != '"' and q != '\'') return error.BadXml;
            p.pos += 1;
            const vs = p.pos;
            const ve = std.mem.indexOfScalarPos(u8, p.src, p.pos, q) orelse return error.BadXml;
            p.pos = ve + 1;
            try attrs.append(p.arena, .{ .key = key, .val = p.src[vs..ve] });
        }
        node.attrs = try attrs.toOwnedSlice(p.arena);

        // content
        var text_start: usize = p.pos;
        var text_end: usize = p.pos;
        var have_text = false;
        while (true) {
            const lt = std.mem.indexOfScalarPos(u8, p.src, p.pos, '<') orelse return error.BadXml;
            if (!have_text) {
                const chunk = std.mem.trim(u8, p.src[p.pos..lt], " \t\r\n");
                if (chunk.len > 0) {
                    have_text = true;
                    text_start = p.pos;
                }
            }
            if (have_text) text_end = lt;
            p.pos = lt;
            if (p.startsWith("</")) {
                try p.skipPast(">");
                break;
            } else if (p.startsWith("<!--")) {
                try p.skipPast("-->");
            } else if (p.startsWith("<![CDATA[")) {
                try p.skipPast("]]>");
            } else {
                const c = try p.parseElement();
                try node.children.append(p.arena, c);
            }
        }
        if (have_text and node.children.items.len == 0) {
            node.text = std.mem.trim(u8, p.src[text_start..text_end], " \t\r\n");
        }
        return node;
    }
};

/// Decode the five predefined XML entities and numeric references.
fn decodeEntities(arena: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, s, i, ';')) |semi| {
                const ent = s[i + 1 .. semi];
                const rep: ?[]const u8 = if (std.mem.eql(u8, ent, "amp")) "&" else if (std.mem.eql(u8, ent, "lt")) "<" else if (std.mem.eql(u8, ent, "gt")) ">" else if (std.mem.eql(u8, ent, "quot")) "\"" else if (std.mem.eql(u8, ent, "apos")) "'" else null;
                if (rep) |r| {
                    try out.appendSlice(arena, r);
                    i = semi + 1;
                    continue;
                }
                if (ent.len > 1 and ent[0] == '#') {
                    const cp = if (ent[1] == 'x') std.fmt.parseInt(u21, ent[2..], 16) else std.fmt.parseInt(u21, ent[1..], 10);
                    if (cp) |c| {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(c, &buf) catch 0;
                        try out.appendSlice(arena, buf[0..n]);
                        i = semi + 1;
                        continue;
                    } else |_| {}
                }
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

// ------------------------------------------------------------------ model

const AccessClass = enum { rw, ro, wo };

const Field = struct { name: []const u8, offset: u6, width: u6, desc: []const u8, access: AccessClass };

const Register = struct {
    name: []const u8,
    offset: u32,
    desc: []const u8,
    fields: []const Field,
    class: AccessClass,
    reset: ?u32,
    /// >0 => emitted as an array of `count` identical registers at stride 4
    count: u32 = 0,
};

fn parseNum(s: []const u8) !u32 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return std.fmt.parseInt(u32, t, 0);
}

fn accessOf(s: ?[]const u8) AccessClass {
    const a = s orelse return .rw;
    if (std.mem.eql(u8, a, "read-only")) return .ro;
    if (std.mem.eql(u8, a, "write-only")) return .wo;
    return .rw;
}

fn fieldLess(_: void, a: Field, b: Field) bool {
    return a.offset < b.offset;
}
fn regLess(_: void, a: Register, b: Register) bool {
    return a.offset < b.offset;
}

fn parseFields(arena: Allocator, reg: *const Node) ![]const Field {
    var list: std.ArrayList(Field) = .empty;
    if (reg.child("fields")) |fs| {
        for (fs.children.items) |f| {
            if (!std.mem.eql(u8, f.tag, "field")) continue;
            const off = try parseNum(f.textOf("bitOffset") orelse return error.BadSvd);
            const w = try parseNum(f.textOf("bitWidth") orelse return error.BadSvd);
            if (w == 0 or off + w > 32) return error.BadSvd;
            try list.append(arena, .{
                .name = f.textOf("name") orelse return error.BadSvd,
                .offset = @intCast(off),
                .width = @intCast(w),
                .desc = try decodeEntities(arena, f.textOf("description") orelse ""),
                .access = accessOf(f.textOf("access")),
            });
        }
    }
    std.mem.sort(Field, list.items, {}, fieldLess);
    return list.items;
}

fn classOf(fields: []const Field, reg_access: ?[]const u8) AccessClass {
    if (fields.len == 0) return accessOf(reg_access);
    var all_ro = true;
    var all_wo = true;
    for (fields) |f| {
        if (f.access != .ro) all_ro = false;
        if (f.access != .wo) all_wo = false;
    }
    return if (all_ro) .ro else if (all_wo) .wo else .rw;
}

/// Expand `dimIndex`: "0-3" or "a,b,c"; absent => 0..dim-1.
fn dimIndices(arena: Allocator, dim: u32, idx: ?[]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (idx) |s| {
        if (std.mem.indexOfScalar(u8, s, '-')) |dash| {
            const a = try std.fmt.parseInt(u32, s[0..dash], 10);
            const b = try std.fmt.parseInt(u32, s[dash + 1 ..], 10);
            var i = a;
            while (i <= b) : (i += 1) try out.append(arena, try std.fmt.allocPrint(arena, "{d}", .{i}));
        } else {
            var it = std.mem.splitScalar(u8, s, ',');
            while (it.next()) |part| try out.append(arena, std.mem.trim(u8, part, " "));
        }
    } else {
        var i: u32 = 0;
        while (i < dim) : (i += 1) try out.append(arena, try std.fmt.allocPrint(arena, "{d}", .{i}));
    }
    return out.items;
}

fn collectRegisters(arena: Allocator, periph: *const Node) ![]const Register {
    var regs: std.ArrayList(Register) = .empty;
    const rs = periph.child("registers") orelse return regs.items;
    for (rs.children.items) |r| {
        if (!std.mem.eql(u8, r.tag, "register")) continue;
        const name = r.textOf("name") orelse return error.BadSvd;
        const off = try parseNum(r.textOf("addressOffset") orelse return error.BadSvd);
        const fields = try parseFields(arena, r);
        const base: Register = .{
            .name = name,
            .offset = off,
            .desc = try decodeEntities(arena, r.textOf("description") orelse ""),
            .fields = fields,
            .class = classOf(fields, r.textOf("access")),
            .reset = if (r.textOf("resetValue")) |v| try parseNum(v) else null,
        };
        if (r.textOf("dim")) |dim_s| {
            const dim = try parseNum(dim_s);
            const inc = try parseNum(r.textOf("dimIncrement") orelse return error.BadSvd);
            if (std.mem.endsWith(u8, name, "[%s]") and inc == 4) {
                var a = base;
                a.name = name[0 .. name.len - 4];
                a.count = dim;
                try regs.append(arena, a);
            } else {
                const idxs = try dimIndices(arena, dim, r.textOf("dimIndex"));
                for (idxs, 0..) |ix, k| {
                    var a = base;
                    a.name = try std.mem.replaceOwned(u8, arena, name, "[%s]", ix);
                    a.name = try std.mem.replaceOwned(u8, arena, a.name, "%s", ix);
                    a.offset = off + @as(u32, @intCast(k)) * inc;
                    try regs.append(arena, a);
                }
            }
        } else {
            try regs.append(arena, base);
        }
    }
    std.mem.sort(Register, regs.items, {}, regLess);
    return regs.items;
}

// ------------------------------------------------------------------ emitter

fn writeId(w: *std.Io.Writer, name: []const u8) !void {
    if (std.zig.isValidId(name)) {
        try w.writeAll(name);
    } else {
        try w.print("@\"{s}\"", .{name});
    }
}

/// One-line doc comment text: collapse all whitespace.
fn writeDoc(w: *std.Io.Writer, indent: []const u8, desc: []const u8, extra: ?[]const u8) !void {
    if (desc.len > 0) {
        try w.writeAll(indent);
        try w.writeAll("/// ");
        var prev_space = false;
        for (desc) |c| {
            const sp = std.ascii.isWhitespace(c);
            if (sp) {
                if (!prev_space) try w.writeByte(' ');
            } else try w.writeByte(c);
            prev_space = sp;
        }
        try w.writeByte('\n');
    }
    if (extra) |e| {
        try w.writeAll(indent);
        try w.print("/// {s}\n", .{e});
    }
}

fn emitFieldStruct(w: *std.Io.Writer, fields: []const Field) !void {
    if (fields.len == 0) {
        try w.writeAll("packed struct(u32) { value: u32 = 0 }");
        return;
    }
    try w.writeAll("packed struct(u32) {\n");
    var cursor: u32 = 0;
    var pad_n: u32 = 0;
    for (fields) |f| {
        if (f.offset > cursor) {
            try w.print("            _r{d}: u{d} = 0,\n", .{ pad_n, f.offset - cursor });
            pad_n += 1;
        }
        try writeDoc(w, "            ", f.desc, null);
        try w.writeAll("            ");
        try writeId(w, f.name);
        if (f.width == 1) {
            try w.writeAll(": bool = false,\n");
        } else {
            try w.print(": u{d} = 0,\n", .{f.width});
        }
        cursor = @as(u32, f.offset) + f.width;
    }
    if (cursor < 32) try w.print("            _r{d}: u{d} = 0,\n", .{ pad_n, 32 - cursor });
    try w.writeAll("        }");
}

fn emitPeripheralType(arena: Allocator, w: *std.Io.Writer, name: []const u8, desc: []const u8, regs: []const Register, skipped: *u32) !void {
    try writeDoc(w, "    ", desc, null);
    try w.print("    pub const {s} = extern struct {{\n", .{name});
    var cursor: u32 = 0;
    var pad_n: u32 = 0;
    var kept: std.ArrayList(Register) = .empty;
    for (regs) |r| {
        if (r.offset < cursor) {
            // overlapping/aliased register: cannot be represented in an extern struct
            try w.print("        // skipped (overlaps previous register): {s} @ 0x{x}\n", .{ r.name, r.offset });
            skipped.* += 1;
            continue;
        }
        if (r.offset > cursor) {
            try w.print("        _pad{d}: [{d}]u8,\n", .{ pad_n, r.offset - cursor });
            pad_n += 1;
        }
        var buf: [64]u8 = undefined;
        const rst = if (r.reset) |v| std.fmt.bufPrint(&buf, "reset: 0x{X:0>8}", .{v}) catch null else null;
        try writeDoc(w, "        ", r.desc, rst);
        try w.writeAll("        ");
        try writeId(w, r.name);
        try w.writeAll(": ");
        if (r.count > 0) try w.print("[{d}]", .{r.count});
        try w.writeAll(switch (r.class) {
            .rw => "mmio.Reg(",
            .ro => "mmio.RoReg(",
            .wo => "mmio.WoReg(",
        });
        try emitFieldStruct(w, r.fields);
        try w.writeAll("),\n");
        cursor = r.offset + 4 * @max(r.count, 1);
        try kept.append(arena, r);
    }
    // self-check: layout must match the SVD (evaluated only when the type is used)
    try w.writeAll("\n        comptime {\n");
    for (kept.items) |r| {
        try w.writeAll("            std.debug.assert(@offsetOf(@This(), \"");
        try w.writeAll(r.name);
        try w.print("\") == 0x{x});\n", .{r.offset});
    }
    try w.writeAll("        }\n    };\n\n");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: svd2zig INPUT.svd OUTPUT.zig\n", .{});
        std.process.exit(2);
    }
    const src = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(64 * 1024 * 1024));

    var parser: Parser = .{ .src = src, .arena = arena };
    const root = try parser.parseDocument();

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    const dev_name = root.textOf("name") orelse "device";
    try w.print(
        \\//! GENERATED by tools/svd2zig.zig from the {s} SVD (v{s}). DO NOT EDIT.
        \\//!
        \\//! {s}
        \\const std = @import("std");
        \\const mmio = @import("mmio");
        \\
        \\
    , .{ dev_name, root.textOf("version") orelse "?", try decodeEntities(arena, root.textOf("description") orelse "") });

    const periphs = (root.child("peripherals") orelse return error.BadSvd).children.items;

    // lookup table for derivedFrom
    var by_name: std.StringHashMapUnmanaged(*Node) = .empty;
    for (periphs) |p| try by_name.put(arena, p.textOf("name") orelse return error.BadSvd, p);

    try w.writeAll("/// Register block layouts, one type per peripheral.\npub const types = struct {\n");
    var skipped: u32 = 0;
    for (periphs) |p| {
        if (p.attr("derivedFrom") != null) continue;
        const name = p.textOf("name").?;
        const regs = try collectRegisters(arena, p);
        try emitPeripheralType(arena, w, name, try decodeEntities(arena, p.textOf("description") orelse ""), regs, &skipped);
    }
    try w.writeAll("};\n\n");

    try w.writeAll("// ---- peripheral instances ----\n\n");
    for (periphs) |p| {
        const name = p.textOf("name").?;
        const type_name = p.attr("derivedFrom") orelse name;
        const base = try parseNum(p.textOf("baseAddress") orelse return error.BadSvd);
        try writeDoc(w, "", try decodeEntities(arena, p.textOf("description") orelse ""), null);
        try w.print("pub const {s}: *volatile types.{s} = @ptrFromInt(0x{x:0>8});\n", .{ name, type_name, base });
    }

    // interrupt sources
    const IntSrc = struct { name: []const u8, value: u32 };
    var ints: std.ArrayList(IntSrc) = .empty;
    for (periphs) |p| {
        for (p.children.items) |c| {
            if (!std.mem.eql(u8, c.tag, "interrupt")) continue;
            try ints.append(arena, .{ .name = c.textOf("name").?, .value = try parseNum(c.textOf("value").?) });
        }
    }
    std.mem.sort(IntSrc, ints.items, {}, struct {
        fn f(_: void, a: IntSrc, b: IntSrc) bool {
            return a.value < b.value;
        }
    }.f);
    try w.writeAll("\n/// Interrupt *sources* as routed by the interrupt matrix (INTERRUPT_CORE0).\npub const Interrupt = enum(u8) {\n");
    for (ints.items) |i| {
        try w.writeAll("    ");
        try writeId(w, i.name);
        try w.print(" = {d},\n", .{i.value});
    }
    try w.writeAll("};\n");

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = aw.written() });
}
