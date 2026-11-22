//! LaTeX math via MicroTeX (vendored, C++). A formula is parsed once; MicroTeX's drawing
//! commands are compiled into a short op list in which glyph outlines become Direct2D path
//! geometries, cached by glyph id across all formulas. Drawing replays the ops.
//!
//! Formulas are kept in a cache keyed by (source, size, style), so relayouts and live
//! reloads don't re-parse; `beginBuild`/`endBuild` drop formulas a layout no longer uses.

const std = @import("std");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");

const gpa = std.heap.c_allocator;

// ---------------------------------------------------------------- MicroTeX C API

const FontDesc = extern struct { is_bold: bool, is_italic: bool, is_sans: bool, is_mono: bool, size: f32 };
const Bounds = extern struct { width: f32, height: f32, ascent: f32 };

extern fn mdview_math_init(len: c_ulong, data: [*]const u8) ?*anyopaque;
extern fn mdview_math_parse(tex: [*:0]const u8, size: f32, color: u32, display: bool) ?*anyopaque;
extern fn mdview_math_drawing(render: *anyopaque) ?[*]u8;
extern fn mdview_math_delete(render: *anyopaque) void;
extern fn microtex_registerCallbacks(
    create: *const fn ([*:0]const u8, *FontDesc) callconv(.c) c_uint,
    bounds: *const fn (c_uint, *Bounds) callconv(.c) void,
    release: *const fn (c_uint) callconv(.c) void,
    exists: *const fn (c_uint) callconv(.c) bool,
) void;
extern fn microtex_freeDrawingData(data: *anyopaque) void;
extern fn microtex_getRenderWidth(r: *anyopaque) c_int;
extern fn microtex_getRenderHeight(r: *anyopaque) c_int;
extern fn microtex_getRenderDepth(r: *anyopaque) c_int;
extern fn microtex_releaseFontMeta(p: *anyopaque) void;

const font_data = @embedFile("math-font.clm2");

/// Foreground colour handed to MicroTeX; drawn in the theme's text colour. Explicit
/// \color{...} values come through as themselves.
const default_color: u32 = 0xFF123457;

// ---------------------------------------------------------------- state

var factory: ?*d2d.Factory = null;
var dwrite: ?*d2d.DWriteFactory = null;
var mono_family: w.WSTR = w.L("Consolas");
var engine: enum { off, ready, failed } = .off;

/// Glyph outlines by MicroTeX path id (glyph ids are stable for the one font).
var paths: std.AutoHashMapUnmanaged(i32, *d2d.PathGeometry) = .empty;

/// Text layouts MicroTeX asked for (\text{...} etc.), by id = index + 1.
const TextSlot = struct { layout: *d2d.TextLayout, baseline: f32 };
var texts: std.ArrayList(?TextSlot) = .empty;

var cache: std.AutoHashMapUnmanaged(u64, *Formula) = .empty;
var generation: u32 = 0;

pub fn setup(f: *d2d.Factory, dw: *d2d.DWriteFactory, mono: w.WSTR) void {
    factory = f;
    dwrite = dw;
    mono_family = mono;
}

fn ensureEngine() bool {
    switch (engine) {
        .ready => return true,
        .failed => return false,
        .off => {},
    }
    engine = .failed;
    microtex_registerCallbacks(cbCreateText, cbTextBounds, cbReleaseText, cbPathExists);
    const meta = mdview_math_init(font_data.len, font_data.ptr) orelse return false;
    microtex_releaseFontMeta(meta);
    engine = .ready;
    return true;
}

// ---------------------------------------------------------------- formulas

const Op = union(enum) {
    color: u32,
    transform: d2d.Matrix3x2F, // relative to the formula's top-left corner
    fill: *d2d.PathGeometry,
    line: struct { x1: f32, y1: f32, x2: f32, y2: f32, width: f32 },
    rect: struct { r: d2d.RectF, radius: f32, fill: bool, width: f32 },
    text: struct { layout: *d2d.TextLayout, x: f32, y: f32 },
};

pub const Formula = struct {
    /// Lets the formula sit in DirectWrite's text flow (see `inline_vtbl`).
    obj: d2d.InlineObject = .{ .vtbl = &inline_vtbl },
    render: *anyopaque,
    ops: []Op,
    owned: []*d2d.PathGeometry, // uncacheable paths, released with the formula
    width: f32,
    ascent: f32, // above the baseline
    depth: f32, // below the baseline
    used: u32 = 0,

    pub fn height(f: *const Formula) f32 {
        return f.ascent + f.depth;
    }

    fn deinit(f: *Formula) void {
        for (f.owned) |g| d2d.release(g);
        gpa.free(f.owned);
        gpa.free(f.ops);
        mdview_math_delete(f.render); // also releases its text layouts (callback)
        gpa.destroy(f);
    }
};

/// Call before a layout pass; formulas not requested during the pass are freed by `endBuild`.
pub fn beginBuild() void {
    generation +%= 1;
}

pub fn endBuild() void {
    var it = cache.iterator();
    var stale: std.ArrayList(u64) = .empty;
    defer stale.deinit(gpa);
    while (it.next()) |e| if (e.value_ptr.*.used != generation) stale.append(gpa, e.key_ptr.*) catch {};
    for (stale.items) |k| if (cache.fetchRemove(k)) |kv| kv.value.deinit();
}

/// The formula for a LaTeX source (UTF-16, as stored in the document), or null if MicroTeX
/// can't parse it (the caller shows the source instead).
pub fn get(tex: []const u16, size: f32, display: bool) ?*Formula {
    const src = trimSpace(tex);
    if (src.len == 0) return null;
    var h = std.hash.Wyhash.init(@as(u64, @intFromBool(display)) << 32 | @as(u32, @bitCast(size)));
    h.update(std.mem.sliceAsBytes(src));
    const key = h.final();
    if (cache.get(key)) |f| {
        f.used = generation;
        return f;
    }
    const f = create(src, size, display) orelse return null;
    f.used = generation;
    cache.put(gpa, key, f) catch {
        f.deinit();
        return null;
    };
    return f;
}

fn trimSpace(s: []const u16) []const u16 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and isSpace(s[a])) a += 1;
    while (b > a and isSpace(s[b - 1])) b -= 1;
    return s[a..b];
}

fn isSpace(c: u16) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x2028;
}

fn create(src: []const u16, size: f32, display: bool) ?*Formula {
    if (!ensureEngine()) return null;
    // UTF-16 -> UTF-8, NUL-terminated (U+2028 line breaks become spaces).
    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(gpa);
    var it = std.unicode.Utf16LeIterator.init(src);
    while (it.nextCodepoint() catch null) |cp0| {
        const cp: u21 = if (cp0 == 0x2028) ' ' else cp0;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch continue;
        utf8.appendSlice(gpa, buf[0..n]) catch return null;
    }
    utf8.append(gpa, 0) catch return null;

    const render = mdview_math_parse(@ptrCast(utf8.items.ptr), size, default_color, display) orelse return null;
    const data = mdview_math_drawing(render) orelse {
        mdview_math_delete(render);
        return null;
    };
    defer microtex_freeDrawingData(data);

    var c: Compiler = .{};
    c.run(data) catch {
        c.deinit();
        mdview_math_delete(render);
        return null;
    };
    const f = gpa.create(Formula) catch {
        c.deinit();
        mdview_math_delete(render);
        return null;
    };
    const total: f32 = @floatFromInt(microtex_getRenderHeight(render));
    const depth: f32 = @floatFromInt(microtex_getRenderDepth(render));
    f.* = .{
        .render = render,
        .ops = c.ops.toOwnedSlice(gpa) catch &.{},
        .owned = c.owned.toOwnedSlice(gpa) catch &.{},
        .width = @floatFromInt(microtex_getRenderWidth(render)),
        .ascent = total - depth,
        .depth = depth,
    };
    return f;
}

/// Turns MicroTeX's byte-coded drawing commands (see wrapper/cwrapper.h) into ops.
const Compiler = struct {
    ops: std.ArrayList(Op) = .empty,
    owned: std.ArrayList(*d2d.PathGeometry) = .empty,
    m: d2d.Matrix3x2F = .{},
    emitted: ?d2d.Matrix3x2F = null,
    stroke: f32 = 1,
    // path being built
    geo: ?*d2d.PathGeometry = null,
    sink: ?*d2d.GeometrySink = null,
    figure_open: bool = false,
    path_id: i32 = -1,
    reuse: ?*d2d.PathGeometry = null, // cached outline for the current path id

    bytes: []const u8 = &.{},
    pos: usize = 0,

    fn deinit(c: *Compiler) void {
        if (c.sink) |s| {
            _ = s.vtbl.Close(s);
            d2d.release(s);
        }
        if (c.geo) |g| d2d.release(g);
        for (c.owned.items) |g| d2d.release(g);
        c.owned.deinit(gpa);
        c.ops.deinit(gpa);
    }

    fn rd(c: *Compiler, comptime T: type) !T {
        if (c.pos + @sizeOf(T) > c.bytes.len) return error.Truncated;
        const U = switch (@sizeOf(T)) {
            1 => u8,
            2 => u16,
            4 => u32,
            else => @compileError("unsupported size"),
        };
        const v = std.mem.readInt(U, c.bytes[c.pos..][0..@sizeOf(T)], .little);
        c.pos += @sizeOf(T);
        return @bitCast(v);
    }
    fn pt(c: *Compiler) !d2d.Point2F {
        return .{ .x = try c.rd(f32), .y = try c.rd(f32) };
    }

    /// Emits the current transform if it changed since the last drawing op.
    fn sync(c: *Compiler) !void {
        if (c.emitted) |e| if (std.mem.eql(u8, std.mem.asBytes(&e), std.mem.asBytes(&c.m))) return;
        try c.ops.append(gpa, .{ .transform = c.m });
        c.emitted = c.m;
    }

    fn run(c: *Compiler, data: [*]u8) !void {
        const len = std.mem.readInt(u32, data[0..4], .little);
        c.bytes = data[0..len];
        c.pos = 4;
        while (c.pos < c.bytes.len) {
            const cmd = try c.rd(u8);
            switch (cmd) {
                0 => try c.ops.append(gpa, .{ .color = try c.rd(u32) }),
                1 => {
                    c.stroke = try c.rd(f32);
                    c.pos += 12; // miter limit, cap, join
                },
                2 => c.pos += 1, // dash on/off (not used by formulas we care about)
                3 => { // font family (path rendering doesn't need it)
                    while (c.pos < c.bytes.len and c.bytes[c.pos] != 0) c.pos += 1;
                    c.pos += 1;
                },
                4 => c.pos += 4, // font size
                5 => {
                    const t = try c.pt();
                    c.m = d2d.Matrix3x2F.mul(.translation(t.x, t.y), c.m);
                },
                6 => {
                    const s = try c.pt();
                    c.m = d2d.Matrix3x2F.mul(.scaling(s.x, s.y), c.m);
                },
                7 => {
                    const a = try c.rd(f32);
                    const p = try c.pt();
                    const r = d2d.Matrix3x2F.mul(d2d.Matrix3x2F.mul(.translation(-p.x, -p.y), .rotation(a)), .translation(p.x, p.y));
                    c.m = d2d.Matrix3x2F.mul(r, c.m);
                },
                8 => c.m = .{},
                9 => c.pos += 10, // glyph by id: not produced in path mode
                10 => try c.beginPath(try c.rd(i32)),
                11 => try c.moveTo(try c.pt()),
                12 => {
                    const p = try c.pt();
                    if (c.sink) |s| s.vtbl.AddLine(s, p);
                },
                13 => {
                    const seg: d2d.BezierSegment = .{ .p1 = try c.pt(), .p2 = try c.pt(), .p3 = try c.pt() };
                    if (c.sink) |s| s.vtbl.AddBezier(s, &seg);
                },
                14 => {
                    const seg: d2d.QuadraticBezierSegment = .{ .p1 = try c.pt(), .p2 = try c.pt() };
                    if (c.sink) |s| s.vtbl.AddQuadraticBezier(s, &seg);
                },
                15 => if (c.sink) |s| if (c.figure_open) {
                    s.vtbl.EndFigure(s, d2d.FIGURE_END_CLOSED);
                    c.figure_open = false;
                },
                16 => try c.fillPath(try c.rd(i32)),
                17 => {
                    const a = try c.pt();
                    const b = try c.pt();
                    try c.sync();
                    try c.ops.append(gpa, .{ .line = .{ .x1 = a.x, .y1 = a.y, .x2 = b.x, .y2 = b.y, .width = c.stroke } });
                },
                18, 19, 20, 21 => {
                    const x = try c.rd(f32);
                    const y = try c.rd(f32);
                    const rw = try c.rd(f32);
                    const rh = try c.rd(f32);
                    var radius: f32 = 0;
                    if (cmd >= 20) {
                        radius = try c.rd(f32);
                        c.pos += 4; // ry (same as rx in practice)
                    }
                    try c.sync();
                    try c.ops.append(gpa, .{ .rect = .{
                        .r = .{ .left = x, .top = y, .right = x + rw, .bottom = y + rh },
                        .radius = radius,
                        .fill = cmd == 19 or cmd == 21,
                        .width = c.stroke,
                    } });
                },
                22 => {
                    const id = try c.rd(u32);
                    const p = try c.pt();
                    if (id >= 1 and id <= texts.items.len) if (texts.items[id - 1]) |t| {
                        try c.sync();
                        try c.ops.append(gpa, .{ .text = .{ .layout = t.layout, .x = p.x, .y = p.y - t.baseline } });
                    };
                },
                else => return error.UnknownCommand,
            }
        }
    }

    fn beginPath(c: *Compiler, id: i32) !void {
        c.path_id = id;
        c.reuse = if (id >= 0) paths.get(id) else null;
        if (c.reuse != null) return; // outline already known: ignore any path data that follows
        const g = factory.?.createPath() orelse return error.OutOfMemory;
        const s = g.open() orelse {
            d2d.release(g);
            return error.OutOfMemory;
        };
        s.vtbl.SetFillMode(s, d2d.FILL_MODE_WINDING); // like canvas/cairo: nonzero
        c.geo = g;
        c.sink = s;
        c.figure_open = false;
    }

    fn moveTo(c: *Compiler, p: d2d.Point2F) !void {
        const s = c.sink orelse return;
        if (c.figure_open) s.vtbl.EndFigure(s, d2d.FIGURE_END_OPEN);
        s.vtbl.BeginFigure(s, p, d2d.FIGURE_BEGIN_FILLED);
        c.figure_open = true;
    }

    fn fillPath(c: *Compiler, id: i32) !void {
        var g: ?*d2d.PathGeometry = c.reuse;
        if (g == null) g = if (id >= 0) paths.get(id) else null;
        if (c.sink) |s| {
            if (c.figure_open) s.vtbl.EndFigure(s, d2d.FIGURE_END_CLOSED);
            _ = s.vtbl.Close(s);
            d2d.release(s);
            c.sink = null;
            c.figure_open = false;
            const built = c.geo.?;
            c.geo = null;
            if (g != null) {
                d2d.release(built); // duplicate of a cached outline
            } else if (id >= 0) {
                paths.put(gpa, id, built) catch {
                    d2d.release(built);
                    return error.OutOfMemory;
                };
                g = built;
            } else {
                try c.owned.append(gpa, built);
                g = built;
            }
        }
        c.reuse = null;
        if (g) |geo| {
            try c.sync();
            try c.ops.append(gpa, .{ .fill = geo });
        }
    }
};

// ---------------------------------------------------------------- drawing

fn argb(v: u32) d2d.ColorF {
    // "#RRGGBB" colours come through with alpha 0; a fully transparent colour is never meant.
    const a = v >> 24;
    return .{
        .a = if (a == 0) 1 else @as(f32, @floatFromInt(a)) / 255.0,
        .r = @as(f32, @floatFromInt((v >> 16) & 0xff)) / 255.0,
        .g = @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255.0,
        .b = @as(f32, @floatFromInt(v & 0xff)) / 255.0,
    };
}

/// Draws `f` with its top-left corner at the origin of `base` (a full render-target
/// transform). `brush` is recoloured as needed; `fg` is the colour for default-coloured parts.
pub fn draw(f: *const Formula, rt: *d2d.HwndRenderTarget, base: d2d.Matrix3x2F, brush: *d2d.SolidColorBrush, fg: d2d.ColorF) void {
    const saved = rt.getTransform();
    defer rt.setTransform(saved);
    brush.setColor(fg);
    rt.setTransform(base);
    for (f.ops) |op| switch (op) {
        .color => |v| brush.setColor(if (v == default_color) fg else argb(v)),
        .transform => |m| rt.setTransform(d2d.Matrix3x2F.mul(m, base)),
        .fill => |g| rt.fillGeometry(g, brush),
        .line => |l| rt.drawLine(.{ .x = l.x1, .y = l.y1 }, .{ .x = l.x2, .y = l.y2 }, brush, l.width),
        .rect => |r| {
            if (r.fill) {
                if (r.radius > 0) rt.fillRoundedRect(r.r, r.radius, brush) else rt.fillRect(r.r, brush);
            } else {
                if (r.radius > 0) rt.drawRoundedRect(r.r, r.radius, brush, r.width) else rt.drawRect(r.r, brush, r.width);
            }
        },
        .text => |t| rt.drawText(t.x, t.y, t.layout, brush),
    };
}

/// What inline formulas draw with; set before painting text that may contain them.
pub const PaintContext = struct { rt: *d2d.HwndRenderTarget, brush: *d2d.SolidColorBrush, fg: d2d.ColorF };
pub var paint_ctx: ?PaintContext = null;

// ---------------------------------------------------------------- IDWriteInlineObject

const inline_vtbl: d2d.InlineObject.Vtbl = .{
    .unk = .{ .QueryInterface = ioQuery, .AddRef = ioAddRef, .Release = ioRelease },
    .Draw = ioDraw,
    .GetMetrics = ioMetrics,
    .GetOverhangMetrics = ioOverhang,
    .GetBreakConditions = ioBreak,
};

fn formulaOf(obj: *d2d.InlineObject) *Formula {
    return @fieldParentPtr("obj", obj);
}

fn ioQuery(self: *anyopaque, iid: *const d2d.GUID, out: *?*anyopaque) callconv(.winapi) w.HRESULT {
    const eq = std.mem.eql;
    if (eq(u8, std.mem.asBytes(iid), std.mem.asBytes(&d2d.InlineObject.iid)) or eq(u8, std.mem.asBytes(iid), std.mem.asBytes(&d2d.IID_IUnknown))) {
        out.* = self;
        return 0;
    }
    out.* = null;
    return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
}
// Lifetime is owned by the formula cache, not by COM reference counts.
fn ioAddRef(_: *anyopaque) callconv(.winapi) u32 {
    return 1;
}
fn ioRelease(_: *anyopaque) callconv(.winapi) u32 {
    return 1;
}

fn ioDraw(obj: *d2d.InlineObject, _: ?*anyopaque, _: ?*anyopaque, x: f32, y: f32, _: w.BOOL, _: w.BOOL, _: ?*anyopaque) callconv(.winapi) w.HRESULT {
    const ctx = paint_ctx orelse return 0;
    const base = d2d.Matrix3x2F.mul(.translation(x, y), ctx.rt.getTransform());
    draw(formulaOf(obj), ctx.rt, base, ctx.brush, ctx.fg);
    return 0;
}

fn ioMetrics(obj: *d2d.InlineObject, m: *d2d.InlineObjectMetrics) callconv(.winapi) w.HRESULT {
    const f = formulaOf(obj);
    m.* = .{ .width = f.width, .height = f.height(), .baseline = f.ascent, .supports_sideways = w.FALSE };
    return 0;
}

fn ioOverhang(_: *d2d.InlineObject, m: *d2d.OverhangMetrics) callconv(.winapi) w.HRESULT {
    m.* = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    return 0;
}

fn ioBreak(_: *d2d.InlineObject, before: *u32, after: *u32) callconv(.winapi) w.HRESULT {
    before.* = 0; // DWRITE_BREAK_CONDITION_NEUTRAL
    after.* = 0;
    return 0;
}

// ---------------------------------------------------------------- MicroTeX callbacks

fn cbCreateText(txt: [*:0]const u8, desc: *FontDesc) callconv(.c) c_uint {
    const dw = dwrite orelse return 0;
    const s = std.mem.span(txt);
    var buf: [1024]u16 = undefined;
    const n = w.MultiByteToWideChar(w.CP_UTF8, 0, s.ptr, @intCast(@min(s.len, 1023)), &buf, buf.len);
    const family: w.WSTR = if (desc.is_mono) mono_family else if (desc.is_sans) w.L("Segoe UI") else w.L("Cambria");
    const fmt = dw.createTextFormat(family, if (desc.is_bold) d2d.FONT_WEIGHT_BOLD else d2d.FONT_WEIGHT_NORMAL, if (desc.is_italic) d2d.FONT_STYLE_ITALIC else d2d.FONT_STYLE_NORMAL, @max(1, desc.size)) orelse return 0;
    defer d2d.release(fmt);
    fmt.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
    const lay = dw.createTextLayout(buf[0..@intCast(@max(0, n))], fmt, 100000) orelse return 0;
    const slot: TextSlot = .{ .layout = lay, .baseline = lay.firstBaseline() };
    for (texts.items, 0..) |*t, i| if (t.* == null) {
        t.* = slot;
        return @intCast(i + 1);
    };
    texts.append(gpa, slot) catch {
        d2d.release(lay);
        return 0;
    };
    return @intCast(texts.items.len);
}

fn cbTextBounds(id: c_uint, b: *Bounds) callconv(.c) void {
    b.* = .{ .width = 0, .height = 0, .ascent = 0 };
    if (id < 1 or id > texts.items.len) return;
    const t = texts.items[id - 1] orelse return;
    const m = t.layout.metrics();
    b.* = .{ .width = m.width_incl_trailing, .height = m.height, .ascent = -t.baseline };
}

fn cbReleaseText(id: c_uint) callconv(.c) void {
    if (id < 1 or id > texts.items.len) return;
    if (texts.items[id - 1]) |t| d2d.release(t.layout);
    texts.items[id - 1] = null;
}

fn cbPathExists(id: c_uint) callconv(.c) bool {
    return paths.contains(@bitCast(id));
}
