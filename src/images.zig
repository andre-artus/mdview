//! Images in image blocks: sizes are probed when a document loads (so layout is final
//! straight away), pixels are decoded on a background thread (WIC for raster images,
//! qwire for SVG, at the on-screen size), and Direct2D bitmaps are created on the UI thread.
//! Decoded images are kept by path + modification time, so a live reload of the Markdown
//! file doesn't re-decode (or flash) unchanged images.

const std = @import("std");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");
const wic = @import("wic.zig");
const dm = @import("doc.zig");
const qsvg = @import("qsvg");
const qdraw = @import("qdraw");
const qdiag = @import("qdiag");
const warnings = @import("warnings.zig");
const stylem = @import("style.zig");

/// Posted to the window when a decode finishes; lParam is a *Result for Store.onDecoded.
pub const WM_IMAGE = w.WM_APP + 1;
/// Longest side of a decoded image, in pixels (bounds memory for large photos).
const max_side = 2048;
const gpa = std.heap.smp_allocator; // thread-safe pure-Zig allocator (also used from worker thread)

pub const State = enum { pending, ready, missing, failed, remote };

/// What layout and painting need to know about one image reference.
pub const Look = struct {
    state: State,
    w: f32 = 0, // natural size in pixels (upright)
    h: f32 = 0,
    bitmap: ?*d2d.Bitmap = null,
};

pub const Diag = struct {
    kind: qdiag.Kind,
    location: qdiag.Location,
    message: []const u8,
    fallback: []const u8,
};

fn freeDiags(diags: []Diag) void {
    for (diags) |d| {
        gpa.free(d.message);
        if (d.fallback.len > 0) gpa.free(d.fallback);
    }
    if (diags.len > 0) gpa.free(diags);
}

fn copyDiags(diags: *const qdiag.Diagnostics) []Diag {
    if (diags.items.items.len == 0) return &.{};
    var list: std.ArrayList(Diag) = .empty;
    for (diags.items.items) |d| {
        const msg = gpa.dupe(u8, d.message) catch continue;
        const fb = if (d.fallback.len > 0) (gpa.dupe(u8, d.fallback) catch &.{}) else &.{};
        list.append(gpa, .{ .kind = d.kind, .location = d.location, .message = msg, .fallback = fb }) catch {
            gpa.free(msg);
            if (fb.len > 0) gpa.free(fb);
            continue;
        };
    }
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |d| {
            gpa.free(d.message);
            if (d.fallback.len > 0) gpa.free(d.fallback);
        }
        list.deinit(gpa);
        return &.{};
    };
}

const Entry = struct {
    id: u32,
    path: [:0]u16, // owned
    mtime: u64,
    info: wic.Info = .{ .w = 0, .h = 0, .orient = 1 },
    state: State,
    pixels: ?wic.Pixels = null, // decoded, waiting for a render target
    bitmap: ?*d2d.Bitmap = null,
    svg: bool = false, // rendered by qwire at the on-screen size (re-rendered on zoom/DPI/theme changes)
    svg_scale: f32 = 0, // scale of the last SVG render requested
    svg_dark: bool = false, // theme of the last SVG render requested
    svg_fg: d2d.ColorF = .{ .r = 0, .g = 0, .b = 0 },
    svg_vars_sig: u64 = 0, // hash of :root CSS variables used for the last render
    diags: []Diag = &.{}, // qwire diagnostics from the last SVG render
    taken: bool = false, // scratch flag while re-syncing

    fn deinit(e: *Entry) void {
        if (e.bitmap) |b| d2d.release(b);
        if (e.pixels) |p| gpa.free(p.data);
        freeDiags(e.diags);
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
    dark: bool = false,
    fg: d2d.ColorF = .{ .r = 0, .g = 0, .b = 0 },
    svg_vars: []qsvg.Theme.Variable = &.{},
    svg_vars_sig: u64 = 0,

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

        // Every image: those in image-only paragraphs and those inside text.
        for (doc.images.items, 0..) |img, idx| s.refs.items[idx] = s.refFor(img.src, resolve, &old);

        for (old.items) |*e| if (!e.taken) e.deinit();
        old.deinit(gpa);

        // Anything still waiting for pixels (new, or whose job was just cancelled) gets queued,
        // and SVGs rendered for another zoom level or theme are rendered again.
        for (s.entries.items) |*e| {
            if (e.state == .pending and e.pixels == null and e.bitmap == null) {
                s.queue(e);
            } else if (e.svg and e.state == .ready and (e.svg_scale != s.scale or e.svg_dark != s.dark or !sameColor(e.svg_fg, s.fg) or e.svg_vars_sig != s.svg_vars_sig)) s.queue(e);
        }
    }

    /// Zoom or DPI changed: SVGs are rendered again at the new size (the old bitmap stays
    /// on screen, scaled, until the new one arrives).
    pub fn setScale(s: *Store, scale: f32) void {
        if (@abs(scale - s.scale) < 0.001) return;
        s.scale = scale;
        for (s.entries.items) |*e| if (e.svg and e.state != .failed and e.state != .missing) s.queue(e);
    }

    /// Theme changed: SVGs are rendered again for `prefers-color-scheme` and `currentColor`.
    pub fn setTheme(s: *Store, dark: bool, fg: d2d.ColorF) void {
        s.setThemeVars(dark, fg, &.{});
    }

    /// Theme or `:root` CSS variables changed: SVGs are rendered again with the new palette
    /// and host variables (`var(--accent)` etc.).
    pub fn setThemeVars(s: *Store, dark: bool, fg: d2d.ColorF, vars: []const stylem.SvgVar) void {
        const sig = hashVars(vars);
        if (s.dark == dark and sameColor(s.fg, fg) and s.svg_vars_sig == sig) return;
        s.dark = dark;
        s.fg = fg;
        if (s.svg_vars_sig != sig) {
            freeVars(s.svg_vars);
            s.svg_vars = dupeVars(vars);
            s.svg_vars_sig = sig;
        }
        for (s.entries.items) |*e| if (e.svg and e.state != .failed and e.state != .missing) s.queue(e);
    }

    fn queue(s: *Store, e: *Entry) void {
        if (!e.svg) return worker.push(e.id, e.path, .{ 0, 0 }, false, .{ .r = 0, .g = 0, .b = 0 }, &.{});
        e.svg_scale = s.scale;
        e.svg_dark = s.dark;
        e.svg_fg = s.fg;
        e.svg_vars_sig = s.svg_vars_sig;
        // Pixel size on screen at 100% width (layout may scale it down further), capped.
        var pw = @as(f32, @floatFromInt(e.info.w)) * s.scale;
        var ph = @as(f32, @floatFromInt(e.info.h)) * s.scale;
        const longest = @max(pw, ph);
        if (longest > max_side) {
            pw *= max_side / longest;
            ph *= max_side / longest;
        }
        worker.push(e.id, e.path, .{ @max(1, @as(u32, @intFromFloat(@round(pw)))), @max(1, @as(u32, @intFromFloat(@round(ph)))) }, s.dark, s.fg, s.svg_vars);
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
            // SVG: probe root element size from the file header now; qwire renders on the worker thread.
            if (probeSvgSize(path)) |sz| {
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

    /// Handles WM_IMAGE. Returns true if something new can be painted (or diagnostics changed).
    pub fn onDecoded(s: *Store, lp: w.LPARAM) bool {
        const r: *worker.Result = @ptrFromInt(@as(usize, @bitCast(lp)));
        defer gpa.destroy(r);
        for (s.entries.items) |*e| {
            if (e.id != r.id) continue;
            if (e.svg) {
                // A (re-)render: replace whatever is shown and update qwire diagnostics.
                freeDiags(e.diags);
                e.diags = r.diags;
                if (r.pixels) |p| {
                    if (e.pixels) |old| gpa.free(old.data);
                    e.pixels = p;
                    e.state = .ready;
                } else if (e.bitmap == null) e.state = .failed;
                return true;
            }
            freeDiags(r.diags);
            if (e.state != .pending or e.pixels != null or e.bitmap != null) break; // duplicate result
            if (r.pixels) |p| {
                e.pixels = p;
                e.state = .ready;
            } else e.state = .failed;
            return true;
        }
        freeDiags(r.diags);
        if (r.pixels) |p| gpa.free(p.data); // stale: the document changed meanwhile
        return false;
    }

    /// Appends qwire SVG diagnostics from all rendered SVG entries to `out`.
    pub fn collectWarnings(s: *const Store, doc: *const dm.Doc, out: *warnings.List) void {
        for (s.entries.items, 0..) |e, entry_idx| {
            if (!e.svg or e.diags.len == 0) continue;
            var name_buf: [260]u8 = undefined;
            const origin = basenameUtf8(e.path, &name_buf);
            const block = firstBlockForEntry(s, doc, @intCast(entry_idx));
            for (e.diags) |d| {
                out.add(.{
                    .source = .svg,
                    .kind = d.kind,
                    .origin = origin,
                    .location = d.location,
                    .message = d.message,
                    .fallback = d.fallback,
                    .block = block,
                });
            }
        }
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

fn sameColor(a: d2d.ColorF, b: d2d.ColorF) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

fn hashVars(vars: []const stylem.SvgVar) u64 {
    if (vars.len == 0) return 0;
    var h = std.hash.Wyhash.init(vars.len);
    for (vars) |v| {
        h.update(v.name);
        h.update(&.{0});
        h.update(v.value);
        h.update(&.{0});
    }
    return h.final();
}

fn dupeVars(vars: []const stylem.SvgVar) []qsvg.Theme.Variable {
    if (vars.len == 0) return &.{};
    var list: std.ArrayList(qsvg.Theme.Variable) = .empty;
    for (vars) |v| {
        const n = gpa.dupe(u8, v.name) catch continue;
        const val = gpa.dupe(u8, v.value) catch {
            gpa.free(n);
            continue;
        };
        list.append(gpa, .{ .name = n, .value = val }) catch {
            gpa.free(n);
            gpa.free(val);
            continue;
        };
    }
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |v| {
            gpa.free(v.name);
            gpa.free(v.value);
        }
        list.deinit(gpa);
        return &.{};
    };
}

fn cloneQVars(vars: []const qsvg.Theme.Variable) []qsvg.Theme.Variable {
    if (vars.len == 0) return &.{};
    var list: std.ArrayList(qsvg.Theme.Variable) = .empty;
    for (vars) |v| {
        const n = gpa.dupe(u8, v.name) catch continue;
        const val = gpa.dupe(u8, v.value) catch {
            gpa.free(n);
            continue;
        };
        list.append(gpa, .{ .name = n, .value = val }) catch {
            gpa.free(n);
            gpa.free(val);
            continue;
        };
    }
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |v| {
            gpa.free(v.name);
            gpa.free(v.value);
        }
        list.deinit(gpa);
        return &.{};
    };
}

fn freeVars(vars: []qsvg.Theme.Variable) void {
    for (vars) |v| {
        gpa.free(v.name);
        gpa.free(v.value);
    }
    if (vars.len > 0) gpa.free(vars);
}

/// Worker-thread SVG state: initialised lazily on the first SVG so raster-only documents
/// never spin up a WARP device.
const SvgWorker = struct {
    ctx: ?qsvg.Context = null,
    renderer: ?qdraw.Renderer = null,
    failed: bool = false,

    fn ensure(self: *SvgWorker) bool {
        if (self.ctx != null and self.renderer != null) return true;
        if (self.failed) return false;
        self.ctx = qsvg.Context.init(gpa, .{}) catch {
            self.failed = true;
            return false;
        };
        self.renderer = qdraw.Renderer.init(.{}) catch {
            self.ctx.?.deinit();
            self.ctx = null;
            self.failed = true;
            return false;
        };
        return true;
    }
};

fn hasScheme(href: []const u8) bool {
    for (href, 0..) |c, i| {
        if (c == ':') return i > 0;
        if (c == '/' or c == '\\' or c == '?' or c == '#') return false;
    }
    return false;
}

/// Resolves relative `<image href="...">` references next to the SVG file (local files only).
const DirResolver = struct {
    dir: []const u16,

    fn read(ctx_ptr: ?*anyopaque, href: []const u8, alloc: std.mem.Allocator) ?[]u8 {
        const self: *const DirResolver = @ptrCast(@alignCast(ctx_ptr orelse return null));
        if (href.len == 0 or hasScheme(href)) return null;
        var buf: [w.MAX_PATH_W]u16 = undefined;
        if (self.dir.len + 1 >= buf.len) return null;
        @memcpy(buf[0..self.dir.len], self.dir);
        var n = self.dir.len;
        if (n > 0 and buf[n - 1] != '\\' and buf[n - 1] != '/') {
            buf[n] = '\\';
            n += 1;
        }
        const rem: c_int = @intCast(buf.len - n - 1);
        if (rem <= 0) return null;
        const added = w.MultiByteToWideChar(w.CP_UTF8, 0, href.ptr, @intCast(href.len), buf[n..].ptr, rem);
        if (added <= 0) return null;
        for (buf[n .. n + @as(usize, @intCast(added))]) |*ch| if (ch.* == '/') {
            ch.* = '\\';
        };
        const total = n + @as(usize, @intCast(added));
        buf[total] = 0;
        return readFileAlloc(buf[0..total :0], alloc);
    }
};

const SvgRender = struct {
    pixels: ?wic.Pixels = null,
    diags: []Diag = &.{},
};

/// Renders an SVG file with qwire to premultiplied BGRA at `px` (worker thread).
fn renderSvg(sv: *SvgWorker, path: [:0]const u16, px: [2]u32, dark: bool, fg: d2d.ColorF, vars: []const qsvg.Theme.Variable) SvgRender {
    if (!sv.ensure()) return .{};
    const bytes = readFile(path) orelse return .{};
    defer gpa.free(bytes);

    var diags: qdiag.Diagnostics = .init(gpa);
    defer diags.deinit();

    var doc = qsvg.Document.parse(gpa, bytes, .{ .diagnostics = &diags }) catch |err| {
        if (diags.count() == 0) diags.add(.syntax, .unknown, "failed to parse SVG ({s})", .{@errorName(err)});
        return .{ .pixels = null, .diags = copyDiags(&diags) };
    };
    defer doc.deinit();

    const dir_end = std.mem.lastIndexOfAny(u16, path, &.{ '\\', '/' }) orelse 0;
    var resolver_ctx: DirResolver = .{ .dir = path[0..dir_end] };
    const pix = qsvg.renderToPixels(gpa, &sv.ctx.?, &sv.renderer.?, &doc, .{
        .width = px[0],
        .height = px[1],
        .theme = .{
            .color_scheme = if (dark) .dark else .light,
            .current_color = .{ .r = fg.r, .g = fg.g, .b = fg.b, .a = fg.a },
            .variables = vars,
        },
        .diagnostics = &diags,
        .resolver = .{ .context = @ptrCast(&resolver_ctx), .read = DirResolver.read },
    }) catch |err| {
        if (diags.count() == 0) diags.add(.host, .unknown, "failed to render SVG ({s})", .{@errorName(err)});
        return .{ .pixels = null, .diags = copyDiags(&diags) };
    };
    return .{
        .pixels = .{ .data = pix.data, .w = pix.width, .h = pix.height },
        .diags = copyDiags(&diags),
    };
}

/// One background thread decoding images (and rendering SVGs) in document order.
const worker = struct {
    const Job = struct { id: u32, path: [:0]u16, svg_px: [2]u32, dark: bool, fg: d2d.ColorF, vars: []qsvg.Theme.Variable = &.{} }; // svg_px {0, 0}: raster image
    pub const Result = struct { id: u32, pixels: ?wic.Pixels, diags: []Diag = &.{} };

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

    fn push(id: u32, path: [:0]const u16, svg_px: [2]u32, dark: bool, fg: d2d.ColorF, vars: []const qsvg.Theme.Variable) void {
        const copy = gpa.dupeSentinel(u16, path, 0) catch return;
        const vcopy = cloneQVars(vars);
        w.AcquireSRWLockExclusive(&lock);
        // A newer request for the same image replaces a queued one (e.g. while zooming).
        for (jobs.items, 0..) |j, k| if (j.id == id) {
            gpa.free(j.path);
            freeVars(j.vars);
            _ = jobs.orderedRemove(k);
            break;
        };
        jobs.append(gpa, .{ .id = id, .path = copy, .svg_px = svg_px, .dark = dark, .fg = fg, .vars = vcopy }) catch {
            gpa.free(copy);
            freeVars(vcopy);
        };
        w.ReleaseSRWLockExclusive(&lock);
        if (event) |e| _ = w.SetEvent(e);
    }

    fn cancelAll() void {
        w.AcquireSRWLockExclusive(&lock);
        defer w.ReleaseSRWLockExclusive(&lock);
        for (jobs.items) |j| {
            gpa.free(j.path);
            freeVars(j.vars);
        }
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
        var sv: SvgWorker = .{};
        while (true) {
            _ = w.WaitForSingleObject(event.?, w.INFINITE);
            while (pop()) |job| {
                const res: SvgRender = if (job.svg_px[0] > 0)
                    renderSvg(&sv, job.path, job.svg_px, job.dark, job.fg, job.vars)
                else
                    .{ .pixels = if (f) |fac| wic.decode(fac, job.path, max_side, gpa) else null };
                gpa.free(job.path);
                freeVars(job.vars);
                const r = gpa.create(Result) catch {
                    if (res.pixels) |p| gpa.free(p.data);
                    freeDiags(res.diags);
                    continue;
                };
                r.* = .{ .id = job.id, .pixels = res.pixels, .diags = res.diags };
                if (w.PostMessageW(target.?, WM_IMAGE, 0, @bitCast(@intFromPtr(r))) == 0) {
                    if (res.pixels) |p| gpa.free(p.data);
                    freeDiags(res.diags);
                    gpa.destroy(r);
                }
            }
        }
    }
};

fn basenameUtf8(path: []const u16, buf: []u8) []const u8 {
    const start = if (std.mem.lastIndexOfAny(u16, path, &.{ '\\', '/' })) |i| i + 1 else 0;
    var out_len: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(path[start..]);
    while (it.nextCodepoint() catch null) |cp| {
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch continue;
        if (out_len + n > buf.len) break;
        @memcpy(buf[out_len..][0..n], tmp[0..n]);
        out_len += n;
    }
    return if (out_len > 0) buf[0..out_len] else "image.svg";
}

fn firstBlockForEntry(s: *const Store, doc: *const dm.Doc, entry_idx: u32) ?u32 {
    for (s.refs.items, 0..) |ref, img_idx| {
        const ei = switch (ref) {
            .entry => |i| i,
            else => continue,
        };
        if (ei != entry_idx or img_idx >= doc.images.items.len) continue;
        const img = doc.images.items[img_idx];
        for (doc.blocks.items, 0..) |b, bi| {
            if (b.kind == .images and img_idx >= b.images.start and img_idx < b.images.start + b.images.len)
                return @intCast(bi);
            if (img.text.len > 0 and img.text.start >= b.text.start and img.text.start < b.text.start + b.text.len)
                return @intCast(bi);
        }
    }
    return null;
}

// ---------------------------------------------------------------- SVG helpers

fn isSvg(path: []const u16) bool {
    if (path.len < 4) return false;
    const ext = path[path.len - 4 ..];
    const want = [_]u16{ '.', 's', 'v', 'g' };
    for (ext, want) |c, x| if ((if (c >= 'A' and c <= 'Z') c + 32 else c) != x) return false;
    return true;
}

/// Reads just the first 4 KB of an SVG to probe its root `<svg>` dimensions without
/// reading multi-megabyte embedded images or paths on the UI thread; falls back to the
/// full file if `<svg ...>` extends past 4 KB (e.g. long XML comments or DOCTYPE).
fn probeSvgSize(path: [:0]const u16) ?[2]u32 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, 0, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    var head: [4096]u8 = undefined;
    var got: u32 = 0;
    const ok = w.ReadFile(h, &head, head.len, &got, null) != 0 and got > 0;
    _ = w.CloseHandle(h);
    if (!ok) return null;
    const slice = head[0..got];
    if (got < head.len or hasClosedSvgStartTag(slice)) return svgSize(slice);
    const full = readFile(path) orelse return null;
    defer gpa.free(full);
    return svgSize(full);
}

fn hasClosedSvgStartTag(bytes: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "<svg")) |at| {
        const after = if (at + 4 < bytes.len) bytes[at + 4] else 0;
        if (after == ' ' or after == '\t' or after == '\r' or after == '\n' or after == '>') {
            return std.mem.indexOfScalarPos(u8, bytes, at, '>') != null;
        }
        i = at + 4;
    }
    return false;
}

fn readFile(path: [:0]const u16) ?[]u8 {
    return readFileAlloc(path, gpa);
}

fn readFileAlloc(path: [:0]const u16, alloc: std.mem.Allocator) ?[]u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, 0, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.CloseHandle(h);
    var size: i64 = 0;
    if (w.GetFileSizeEx(h, &size) == 0 or size <= 0 or size > 64 * 1024 * 1024) return null;
    const buf = alloc.alloc(u8, @intCast(size)) catch return null;
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0 or got != buf.len) {
        alloc.free(buf);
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

test "render sample SVGs with qwire" {
    _ = w.CoInitializeEx(null, w.COINIT_MULTITHREADED);
    var sv: SvgWorker = .{};
    defer {
        if (sv.renderer) |*r| r.deinit();
        if (sv.ctx) |*c| c.deinit();
    }
    const paths = [_][:0]const u16{
        w.L("samples\\images\\ok.svg"),
        w.L("samples\\images\\warn.svg"),
        w.L("samples\\images\\badge.svg"),
        w.L("samples\\images\\logo.svg"),
        w.L("samples\\images\\fractions.svg"),
        w.L("samples\\images\\features.svg"),
        w.L("samples\\images\\labelled.svg"),
    };
    for (paths) |p| {
        const bytes = readFile(p) orelse return error.TestUnexpectedResult;
        defer gpa.free(bytes);
        const sz = svgSize(bytes);
        const res = renderSvg(&sv, p, sz, false, .{ .r = 0.12, .g = 0.14, .b = 0.16 }, &.{});
        defer freeDiags(res.diags);
        const px = res.pixels orelse return error.TestUnexpectedResult;
        defer gpa.free(px.data);
        try std.testing.expectEqual(sz[0], px.w);
        try std.testing.expectEqual(sz[1], px.h);
        var non_zero: usize = 0;
        for (px.data) |b| if (b != 0) {
            non_zero += 1;
        };
        try std.testing.expect(non_zero > 0);
    }
}
