//! Images in image blocks: sizes are probed when a document loads (so layout is final
//! straight away), pixels are decoded on a background thread, and Direct2D bitmaps are
//! created on the UI thread. Decoded images are kept by path + modification time, so a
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

        // Anything still waiting for pixels (new, or whose job was just cancelled) gets queued.
        for (s.entries.items) |e| {
            if (e.state == .pending and e.pixels == null and e.bitmap == null) worker.push(e.id, e.path);
        }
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
        if (exists) {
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
            e.bitmap = rt.createBitmap(p.w, p.h, p.data);
            if (e.bitmap == null) e.state = .failed;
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
            worker.push(e.id, e.path);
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

/// One background thread decoding images in document order.
const worker = struct {
    const Job = struct { id: u32, path: [:0]u16 };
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

    fn push(id: u32, path: [:0]const u16) void {
        const copy = gpa.dupeSentinel(u16, path, 0) catch return;
        w.AcquireSRWLockExclusive(&lock);
        jobs.append(gpa, .{ .id = id, .path = copy }) catch gpa.free(copy);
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
                const px = if (f) |fac| wic.decode(fac, job.path, max_side, gpa) else null;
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
