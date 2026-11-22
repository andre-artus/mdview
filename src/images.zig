//! Images in image blocks: sizes are probed when a document loads (so layout is final
//! straight away), pixels are decoded on a background thread (WIC for raster images,
//! lunasvg for SVG, at the on-screen size), and Direct2D bitmaps are created on the UI thread. Decoded images are kept by path + modification time, so a
//! live reload of the Markdown file doesn't re-decode (or flash) unchanged images.

const std = @import("std");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");
const wic = @import("wic.zig");
const dm = @import("doc.zig");

/// Posted to the window when a decode finishes; lParam is a *Result for Store.onDecoded.
pub const WM_IMAGE = w.WM_APP + 1;
/// Longest side of a decoded image, in pixels (bounds memory for large photos).
const max_side = 2048;
const gpa = std.heap.c_allocator; // also used from the worker thread

pub const State = enum { pending, ready, missing, failed, remote };

/// What layout and painting need to know about one image reference.
pub const Look = struct {
    state: State,
    w: f32 = 0, // natural size in pixels (upright)
    h: f32 = 0,
    bitmap: ?*d2d.Bitmap = null,
};

const Entry = struct {
    id: u32,
    path: [:0]u16, // owned
    mtime: u64,
    info: wic.Info = .{ .w = 0, .h = 0, .orient = 1 },
    state: State,
    pixels: ?wic.Pixels = null, // decoded, waiting for a render target
    bitmap: ?*d2d.Bitmap = null,
    svg: bool = false, // rendered by lunasvg at the on-screen size (re-rendered on zoom/DPI changes)
    svg_scale: f32 = 0, // scale of the last SVG render requested
    taken: bool = false, // scratch flag while re-syncing

    fn deinit(e: *Entry) void {
        if (e.bitmap) |b| d2d.release(b);
        if (e.pixels) |p| gpa.free(p.data);
        gpa.free(e.path);
    }
};

const Ref = union(enum) { none, remote, missing, entry: u32 };

pub const Resolver = *const fn (src: []const u8, buf: *[w.MAX_PATH_W]u16) ?[:0]const u16;

pub const Store = struct {
    hwnd: ?w.HWND = null,
    factory: ?*wic.Factory = null,
    entries: std.ArrayList(Entry) = .empty,
    refs: std.ArrayList(Ref) = .empty, // parallel to doc.images
    next_id: u32 = 1,
    scale: f32 = 1, // device pixels per image pixel at 100%: DPI / 96 x zoom (sizes SVG renders)

    /// Call once the window exists: decoding results are posted to it.
    pub fn setWindow(s: *Store, hwnd: w.HWND) void {
        s.hwnd = hwnd;
        worker.start(hwnd);
    }

    /// Matches the store to a freshly loaded document. Cheap for documents without images.
    pub fn sync(s: *Store, doc: *const dm.Doc, resolve: Resolver) void {
        worker.cancelAll();
        s.refs.clearRetainingCapacity();
        s.refs.appendNTimes(gpa, .none, doc.images.items.len) catch return;

        var old = s.entries;
        s.entries = .empty;
        for (old.items) |*e| e.taken = false;

        for (doc.blocks.items) |b| {
            if (b.kind != .images) continue;
            var idx = b.images.start;
            while (idx < b.images.start + b.images.len) : (idx += 1) {
                s.refs.items[idx] = s.refFor(doc.images.items[idx].src, resolve, &old);
            }
        }

        for (old.items) |*e| if (!e.taken) e.deinit();
        old.deinit(gpa);

        // Anything still waiting for pixels (new, or whose job was just cancelled) gets queued,
        // and SVGs rendered for another zoom level are rendered again.
        for (s.entries.items) |*e| {
            if (e.state == .pending and e.pixels == null and e.bitmap == null) {
                s.queue(e);
            } else if (e.svg and e.state == .ready and e.svg_scale != s.scale) s.queue(e);
        }
    }

    /// Zoom or DPI changed: SVGs are rendered again at the new size (the old bitmap stays
    /// on screen, scaled, until the new one arrives).
    pub fn setScale(s: *Store, scale: f32) void {
        if (@abs(scale - s.scale) < 0.001) return;
        s.scale = scale;
        for (s.entries.items) |*e| if (e.svg and e.state != .failed and e.state != .missing) s.queue(e);
    }

    fn queue(s: *Store, e: *Entry) void {
        if (!e.svg) return worker.push(e.id, e.path, .{ 0, 0 });
        e.svg_scale = s.scale;
        // Pixel size on screen at 100% width (layout may scale it down further), capped.
        var pw = @as(f32, @floatFromInt(e.info.w)) * s.scale;
        var ph = @as(f32, @floatFromInt(e.info.h)) * s.scale;
        const longest = @max(pw, ph);
        if (longest > max_side) {
            pw *= max_side / longest;
            ph *= max_side / longest;
        }
        worker.push(e.id, e.path, .{ @max(1, @as(u32, @intFromFloat(@round(pw)))), @max(1, @as(u32, @intFromFloat(@round(ph)))) });
    }

    fn refFor(s: *Store, src: []const u8, resolve: Resolver, old: *std.ArrayList(Entry)) Ref {
        if (dm.schemeOf(src) != null) return .remote;
        var buf: [w.MAX_PATH_W]u16 = undefined;
        const path = resolve(src, &buf) orelse return .missing;

        var attrs: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
        const exists = w.GetFileAttributesExW(path, 0, &attrs) != 0;
        const mtime = if (exists) w.filetimeTicks(attrs.ftLastWriteTime) else 0;

        // Same image used twice in this document?
        for (s.entries.items, 0..) |e, i| if (std.mem.eql(u16, e.path, path)) return .{ .entry = @intCast(i) };
        // Unchanged since the previous load? Keep it (and its bitmap).
        for (old.items) |*e| {
            if (!e.taken and e.mtime == mtime and std.mem.eql(u16, e.path, path)) {
                e.taken = true;
                s.entries.append(gpa, e.*) catch {
                    e.taken = false;
                    return .missing;
                };
                return .{ .entry = @intCast(s.entries.items.len - 1) };
            }
        }

        var e: Entry = .{
            .id = s.next_id,
            .path = gpa.dupeSentinel(u16, path, 0) catch return .missing,
            .mtime = mtime,
            .state = .missing,
        };
        s.next_id +%= 1;
        if (exists and isSvg(path)) {
            // SVG: size from the root element now; lunasvg renders it on the worker thread.
            if (readFile(path)) |bytes| {
                defer gpa.free(bytes);
                const sz = svgSize(bytes);
                e.info = .{ .w = sz[0], .h = sz[1], .orient = 1 };
                e.svg = true;
                e.state = .pending;
            } else e.state = .failed;
        } else if (exists) {
            if (s.ensureFactory()) |f| {
                if (wic.probe(f, path)) |info| {
                    e.info = info;
                    e.state = .pending;
                } else e.state = .failed;
            } else e.state = .failed;
        }
        s.entries.append(gpa, e) catch {
            gpa.free(e.path);
            return .missing;
        };
        return .{ .entry = @intCast(s.entries.items.len - 1) };
    }

    fn ensureFactory(s: *Store) ?*wic.Factory {
        if (s.factory == null) {
            _ = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED | w.COINIT_DISABLE_OLE1DDE);
            s.factory = wic.createFactory();
        }
        return s.factory;
    }

    /// Handles WM_IMAGE. Returns true if something new can be painted.
    pub fn onDecoded(s: *Store, lp: w.LPARAM) bool {
        const r: *worker.Result = @ptrFromInt(@as(usize, @bitCast(lp)));
        defer gpa.destroy(r);
        for (s.entries.items) |*e| {
            if (e.id != r.id) continue;
            if (e.svg) {
                // A (re-)render: replace whatever is shown.
                if (r.pixels) |p| {
                    if (e.pixels) |old| gpa.free(old.data);
                    e.pixels = p;
                    e.state = .ready;
                } else if (e.bitmap == null) e.state = .failed;
                return true;
            }
            if (e.state != .pending or e.pixels != null or e.bitmap != null) break; // duplicate result
            if (r.pixels) |p| {
                e.pixels = p;
                e.state = .ready;
            } else e.state = .failed;
            return true;
        }
        if (r.pixels) |p| gpa.free(p.data); // stale: the document changed meanwhile
        return false;
    }

    /// Turns decoded pixels into bitmaps for this render target (call before painting).
    pub fn realize(s: *Store, rt: *d2d.HwndRenderTarget) void {
        for (s.entries.items) |*e| {
            const p = e.pixels orelse continue;
            const bm = rt.createBitmap(p.w, p.h, p.data);
            if (bm) |b| {
                if (e.bitmap) |old| d2d.release(old);
                e.bitmap = b;
            } else if (e.bitmap == null) e.state = .failed;
            gpa.free(p.data);
            e.pixels = null;
        }
    }

    /// The render target is going away: drop bitmaps and decode again for the next one.
    pub fn releaseBitmaps(s: *Store) void {
        for (s.entries.items) |*e| {
            const b = e.bitmap orelse continue;
            d2d.release(b);
            e.bitmap = null;
            e.state = .pending;
            s.queue(e);
        }
    }

    pub fn look(s: *const Store, image_index: u32) Look {
        if (image_index >= s.refs.items.len) return .{ .state = .missing };
        return switch (s.refs.items[image_index]) {
            .none, .missing => .{ .state = .missing },
            .remote => .{ .state = .remote },
            .entry => |i| blk: {
                const e = s.entries.items[i];
                break :blk .{
                    .state = e.state,
                    .w = @floatFromInt(e.info.w),
                    .h = @floatFromInt(e.info.h),
                    .bitmap = e.bitmap,
                };
            },
        };
    }
};

extern fn mdview_svg_render(data: [*]const u8, len: usize, width: c_int, height: c_int, out: [*]u8) bool;

/// Renders an SVG file with lunasvg to premultiplied BGRA at exactly `px` (worker thread).
fn renderSvg(path: [:0]const u16, px: [2]u32) ?wic.Pixels {
    const bytes = readFile(path) orelse return null;
    defer gpa.free(bytes);
    const data = gpa.alloc(u8, @as(usize, px[0]) * px[1] * 4) catch return null;
    if (!mdview_svg_render(bytes.ptr, bytes.len, @intCast(px[0]), @intCast(px[1]), data.ptr)) {
        gpa.free(data);
        return null;
    }
    return .{ .data = data, .w = px[0], .h = px[1] };
}

/// One background thread decoding images (and rendering SVGs) in document order.
const worker = struct {
    const Job = struct { id: u32, path: [:0]u16, svg_px: [2]u32 }; // svg_px {0, 0}: raster image
    pub const Result = struct { id: u32, pixels: ?wic.Pixels };

    var lock: w.SRWLOCK = .{};
    var jobs: std.ArrayList(Job) = .empty; // guarded by `lock`
    var event: ?w.HANDLE = null;
    var thread: ?w.HANDLE = null;
    var target: ?w.HWND = null;

    fn start(hwnd: w.HWND) void {
        if (thread != null) return;
        target = hwnd;
        event = w.CreateEventW(null, w.FALSE, w.FALSE, null) orelse return;
        thread = w.CreateThread(null, 0, run, null, 0, null);
        _ = w.SetEvent(event.?); // jobs may have been queued before the window existed
    }

    fn push(id: u32, path: [:0]const u16, svg_px: [2]u32) void {
        const copy = gpa.dupeSentinel(u16, path, 0) catch return;
        w.AcquireSRWLockExclusive(&lock);
        // A newer request for the same image replaces a queued one (e.g. while zooming).
        for (jobs.items, 0..) |j, k| if (j.id == id) {
            gpa.free(j.path);
            _ = jobs.orderedRemove(k);
            break;
        };
        jobs.append(gpa, .{ .id = id, .path = copy, .svg_px = svg_px }) catch gpa.free(copy);
        w.ReleaseSRWLockExclusive(&lock);
        if (event) |e| _ = w.SetEvent(e);
    }

    fn cancelAll() void {
        w.AcquireSRWLockExclusive(&lock);
        defer w.ReleaseSRWLockExclusive(&lock);
        for (jobs.items) |j| gpa.free(j.path);
        jobs.clearRetainingCapacity();
    }

    fn pop() ?Job {
        w.AcquireSRWLockExclusive(&lock);
        defer w.ReleaseSRWLockExclusive(&lock);
        if (jobs.items.len == 0) return null;
        return jobs.orderedRemove(0);
    }

    fn run(_: ?*anyopaque) callconv(.winapi) u32 {
        _ = w.CoInitializeEx(null, w.COINIT_MULTITHREADED);
        const f = wic.createFactory();
        while (true) {
            _ = w.WaitForSingleObject(event.?, w.INFINITE);
            while (pop()) |job| {
                const px = if (job.svg_px[0] > 0)
                    renderSvg(job.path, job.svg_px)
                else if (f) |fac| wic.decode(fac, job.path, max_side, gpa) else null;
                gpa.free(job.path);
                const r = gpa.create(Result) catch {
                    if (px) |p| gpa.free(p.data);
                    continue;
                };
                r.* = .{ .id = job.id, .pixels = px };
                if (w.PostMessageW(target.?, WM_IMAGE, 0, @bitCast(@intFromPtr(r))) == 0) {
                    if (px) |p| gpa.free(p.data);
                    gpa.destroy(r);
                }
            }
        }
    }
};

// ---------------------------------------------------------------- SVG helpers

fn isSvg(path: []const u16) bool {
    if (path.len < 4) return false;
    const ext = path[path.len - 4 ..];
    const want = [_]u16{ '.', 's', 'v', 'g' };
    for (ext, want) |c, x| if ((if (c >= 'A' and c <= 'Z') c + 32 else c) != x) return false;
    return true;
}

fn readFile(path: [:0]const u16) ?[]u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, 0, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.CloseHandle(h);
    var size: i64 = 0;
    if (w.GetFileSizeEx(h, &size) == 0 or size <= 0 or size > 64 * 1024 * 1024) return null;
    const buf = gpa.alloc(u8, @intCast(size)) catch return null;
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0 or got != buf.len) {
        gpa.free(buf);
        return null;
    }
    return buf;
}

/// Natural size of an SVG from its root element: width/height (with units), else the
/// viewBox, else SVG's default 300 x 150.
pub fn svgSize(bytes: []const u8) [2]u32 {
    var tag: []const u8 = "";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "<svg")) |at| {
        const after = if (at + 4 < bytes.len) bytes[at + 4] else 0;
        if (after == ' ' or after == '\t' or after == '\r' or after == '\n' or after == '>') {
            const end = std.mem.indexOfScalarPos(u8, bytes, at, '>') orelse bytes.len;
            tag = bytes[at..end];
            break;
        }
        i = at + 4;
    }
    var vb_w: f32 = 0;
    var vb_h: f32 = 0;
    if (attr(tag, "viewBox")) |vb| {
        var nums: [4]f32 = .{ 0, 0, 0, 0 };
        var it = std.mem.tokenizeAny(u8, vb, " ,\t\r\n");
        var n: usize = 0;
        while (it.next()) |t| : (n += 1) {
            if (n >= 4) break;
            nums[n] = std.fmt.parseFloat(f32, t) catch 0;
        }
        vb_w = nums[2];
        vb_h = nums[3];
    }
    var width = if (attr(tag, "width")) |v| length(v) else 0;
    var height = if (attr(tag, "height")) |v| length(v) else 0;
    if (width <= 0 and height <= 0) {
        width = if (vb_w > 0) vb_w else 300;
        height = if (vb_h > 0) vb_h else 150;
    } else if (width <= 0) {
        width = if (vb_h > 0) height * vb_w / vb_h else height;
    } else if (height <= 0) {
        height = if (vb_w > 0) width * vb_h / vb_w else width;
    }
    const clampv = struct {
        fn f(v: f32) u32 {
            return @intFromFloat(@round(std.math.clamp(v, 1, 8192)));
        }
    }.f;
    return .{ clampv(width), clampv(height) };
}

/// Value of a name="value" (or 'value') attribute in a start tag.
fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, tag, i, name)) |at| {
        i = at + name.len;
        const before = if (at > 0) tag[at - 1] else ' ';
        if (before != ' ' and before != '\t' and before != '\r' and before != '\n') continue;
        var k = at + name.len;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len or tag[k] != '=') continue;
        k += 1;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len or (tag[k] != '"' and tag[k] != '\'')) continue;
        const q = tag[k];
        const end = std.mem.indexOfScalarPos(u8, tag, k + 1, q) orelse continue;
        return tag[k + 1 .. end];
    }
    return null;
}

/// CSS length in px; percentages and unknown units give 0 (use the viewBox instead).
fn length(v: []const u8) f32 {
    const s = std.mem.trim(u8, v, " ");
    var n: usize = 0;
    while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '.' or s[n] == '-' or s[n] == '+' or s[n] == 'e' or s[n] == 'E')) n += 1;
    // "e"/"E" may start a unit ("em", "ex") rather than an exponent.
    while (n > 0 and (s[n - 1] == 'e' or s[n - 1] == 'E')) n -= 1;
    const num = std.fmt.parseFloat(f32, s[0..n]) catch return 0;
    const unit = std.mem.trim(u8, s[n..], " ");
    const scale: f32 = if (unit.len == 0 or std.mem.eql(u8, unit, "px")) 1 else if (std.mem.eql(u8, unit, "pt")) 4.0 / 3.0 else if (std.mem.eql(u8, unit, "pc")) 16 else if (std.mem.eql(u8, unit, "in")) 96 else if (std.mem.eql(u8, unit, "cm")) 96.0 / 2.54 else if (std.mem.eql(u8, unit, "mm")) 96.0 / 25.4 else if (std.mem.eql(u8, unit, "em")) 16 else if (std.mem.eql(u8, unit, "ex")) 8 else 0;
    return num * scale;
}

test "svg size from width/height, units and viewBox" {
    try std.testing.expectEqual([2]u32{ 120, 80 }, svgSize("<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"80px\">"));
    try std.testing.expectEqual([2]u32{ 200, 100 }, svgSize("<svg viewBox=\"0 0 200 100\">"));
    try std.testing.expectEqual([2]u32{ 96, 48 }, svgSize("<svg width='1in' viewBox='0,0,2,1'>"));
    try std.testing.expectEqual([2]u32{ 300, 150 }, svgSize("<svg>"));
    try std.testing.expectEqual([2]u32{ 32, 16 }, svgSize("<svg width=\"2em\" height=\"1em\">"));
}
