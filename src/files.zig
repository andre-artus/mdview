//! The sidebar's Files tab: one folder at a time, with an Up button and the path from the opened
//! folder at the top, then subfolders, then Markdown files, in Explorer's order. Also the opened
//! folder's index of Markdown files, for wiki links found anywhere under it.

const std = @import("std");
const d2d = @import("d2d.zig");
const w = @import("win32.zig");
const view = @import("view.zig");
const theme = @import("theme.zig");
const L = w.L;

pub const head_h: f32 = 34; // Up button and path
const row_h: f32 = 26;
const pad_x: f32 = 10;
const icon_w: f32 = 24;
const font_size: f32 = 13.5;
const up_rect: d2d.RectF = .{ .left = 6, .top = 4, .right = 34, .bottom = 30 }; // relative to the panel

/// Extensions listed (the Markdown ones; not .txt, which would list every text file).
const listed_exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx" };

const Entry = struct {
    name: [:0]u16,
    dir: bool,
    layout: ?*d2d.TextLayout = null, // made when the row first comes into view
};

pub const Hit = union(enum) {
    up,
    entry: usize,

    pub fn eql(a: ?Hit, b: ?Hit) bool {
        if (a == null or b == null) return a == null and b == null;
        return switch (a.?) {
            .up => b.? == .up,
            .entry => |i| b.? == .entry and b.?.entry == i,
        };
    }
};

const IndexEntry = struct { name: []const u16, path: [:0]const u16 }; // name lowercased

pub const Files = struct {
    gpa: std.mem.Allocator = undefined,
    dw: *d2d.DWriteFactory = undefined,
    root: [w.MAX_PATH_W]u16 = undefined, // the opened folder (no trailing backslash, except "C:\")
    root_len: usize = 0,
    dir: [w.MAX_PATH_W]u16 = undefined, // the folder shown: the root or one below it
    dir_len: usize = 0,
    entries: std.ArrayList(Entry) = .empty,
    listed: bool = false, // `entries` are `dir`'s
    fmt: ?*d2d.TextFormat = null,
    icons: [3]?*d2d.TextLayout = @splat(null), // folder, file, up
    crumb: ?*d2d.TextLayout = null,
    empty: ?*d2d.TextLayout = null,
    scroll: f32 = 0,
    hover: ?Hit = null,
    reveal: bool = false, // scroll the current file into view after listing
    watch: ?w.HANDLE = null, // change notifications for `dir`
    index: std.ArrayList(IndexEntry) = .empty,
    index_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    index_time: u64 = 0, // when `index` was built (0: never)

    pub fn init(f: *Files, gpa: std.mem.Allocator, dw: *d2d.DWriteFactory) void {
        f.gpa = gpa;
        f.dw = dw;
        f.fmt = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, font_size);
        if (f.fmt) |fm| {
            fm.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
            f.empty = dw.createTextLayout(L("No Markdown files here"), fm, 1000);
        }
        const icon_fmt = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 14) orelse return;
        defer d2d.release(icon_fmt);
        icon_fmt.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
        // Segoe MDL2 Assets: Folder (classic outline), Page, Up.
        for ([_][]const u16{ L("\u{F12B}"), L("\u{E7C3}"), L("\u{E74A}") }, &f.icons) |g, *slot| slot.* = dw.createTextLayout(g, icon_fmt, icon_w);
    }

    pub fn hasRoot(f: *const Files) bool {
        return f.root_len > 0;
    }

    pub fn rootPath(f: *const Files) []const u16 {
        return f.root[0..f.root_len];
    }

    /// Opens a folder: it becomes the root (for the path shown and for wiki links) and is shown.
    pub fn open(f: *Files, path: []const u16) void {
        const p = trimSlash(path);
        if (p.len == 0 or p.len >= f.root.len) return;
        @memcpy(f.root[0..p.len], p);
        f.root_len = p.len;
        f.index_time = 0;
        f.show(p);
    }

    /// Shows the folder holding a file: within the root if it's under it, else as the new root.
    pub fn showFileFolder(f: *Files, file: []const u16) void {
        const slash = std.mem.lastIndexOfScalar(u16, file, '\\') orelse return;
        const folder = if (slash == 2 and file.len > 2 and file[1] == ':') file[0..3] else file[0..slash];
        if (f.hasRoot() and isUnder(folder, f.rootPath())) {
            if (!eqlFold(folder, f.dir[0..f.dir_len])) f.show(folder);
        } else f.open(folder);
        f.reveal = true;
    }

    fn show(f: *Files, folder: []const u16) void {
        const p = trimSlash(folder);
        @memcpy(f.dir[0..p.len], p);
        f.dir_len = p.len;
        f.listed = false;
        f.scroll = 0;
        f.hover = null;
    }

    /// Into a subfolder of the list.
    pub fn enter(f: *Files, i: usize) void {
        if (i >= f.entries.items.len or !f.entries.items[i].dir) return;
        var buf: [w.MAX_PATH_W]u16 = undefined;
        const p = f.pathOf(i, &buf) orelse return;
        f.show(p);
    }

    /// Up one folder; above the root, the parent becomes the root.
    pub fn up(f: *Files) void {
        const cur = f.dir[0..f.dir_len];
        const parent = parentOf(cur) orelse return;
        if (eqlFold(cur, f.rootPath())) {
            var buf: [w.MAX_PATH_W]u16 = undefined;
            @memcpy(buf[0..parent.len], parent);
            f.open(buf[0..parent.len]);
        } else f.show(parent);
    }

    pub fn canGoUp(f: *const Files) bool {
        return parentOf(f.dir[0..f.dir_len]) != null;
    }

    /// Full path of entry `i`.
    pub fn pathOf(f: *const Files, i: usize, buf: *[w.MAX_PATH_W]u16) ?[:0]const u16 {
        const dir = f.dir[0..f.dir_len];
        const name = f.entries.items[i].name;
        const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
        if (dir.len + sep + name.len + 1 > buf.len) return null;
        @memcpy(buf[0..dir.len], dir);
        if (sep == 1) buf[dir.len] = '\\';
        @memcpy(buf[dir.len + sep ..][0..name.len], name);
        buf[dir.len + sep + name.len] = 0;
        return buf[0 .. dir.len + sep + name.len :0];
    }

    pub fn isDir(f: *const Files, i: usize) bool {
        return f.entries.items[i].dir;
    }

    /// README.md (or index.md) in the list, if any.
    pub fn readme(f: *const Files) ?usize {
        for ([_][]const u16{ L("readme.md"), L("index.md"), L("readme.markdown") }) |want| {
            for (f.entries.items, 0..) |e, i| if (!e.dir and eqlFold(e.name, want)) return i;
        }
        return null;
    }

    fn releaseEntries(f: *Files) void {
        for (f.entries.items) |e| {
            if (e.layout) |l| d2d.release(l);
            f.gpa.free(e.name);
        }
        f.entries.clearRetainingCapacity();
    }

    /// Reads the shown folder (if it changed), and watches it for changes.
    pub fn ensureListed(f: *Files) void {
        if (f.listed or f.dir_len == 0) return;
        f.listed = true;
        f.releaseEntries();
        var pat: [w.MAX_PATH_W]u16 = undefined;
        const dir = f.dir[0..f.dir_len];
        const sep: usize = if (dir[dir.len - 1] == '\\') 0 else 1;
        if (dir.len + 3 > pat.len) return;
        @memcpy(pat[0..dir.len], dir);
        if (sep == 1) pat[dir.len] = '\\';
        pat[dir.len + sep] = '*';
        pat[dir.len + sep + 1] = 0;
        var fd: w.WIN32_FIND_DATAW = undefined;
        const h = w.FindFirstFileExW(pat[0 .. dir.len + sep + 1 :0], w.FindExInfoBasic, &fd, w.FindExSearchNameMatch, null, w.FIND_FIRST_EX_LARGE_FETCH);
        if (h != w.INVALID_HANDLE_VALUE) {
            defer _ = w.FindClose(h);
            while (true) {
                f.consider(&fd);
                if (w.FindNextFileW(h, &fd) == 0) break;
            }
        }
        std.mem.sort(Entry, f.entries.items, {}, before);
        f.buildCrumb();
        f.rewatch();
    }

    fn consider(f: *Files, fd: *const w.WIN32_FIND_DATAW) void {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        if (name.len == 0 or name[0] == '.') return; // ".", "..", dot files and folders
        if (fd.dwFileAttributes & (w.FILE_ATTRIBUTE_HIDDEN | w.FILE_ATTRIBUTE_SYSTEM) != 0) return;
        const dir = fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY != 0;
        if (!dir and !hasListedExt(name)) return;
        const copy = f.gpa.dupeSentinel(u16, name, 0) catch return;
        f.entries.append(f.gpa, .{ .name = copy, .dir = dir }) catch f.gpa.free(copy);
    }

    fn before(_: void, a: Entry, b: Entry) bool {
        if (a.dir != b.dir) return a.dir;
        return w.StrCmpLogicalW(a.name.ptr, b.name.ptr) < 0;
    }

    /// "root › sub › folder": the shown folder's path from the opened one.
    fn buildCrumb(f: *Files) void {
        if (f.crumb) |c| d2d.release(c);
        f.crumb = null;
        const fm = f.fmt orelse return;
        var buf: [1024]u16 = undefined;
        var n: usize = 0;
        const root = f.rootPath();
        const root_name = lastSegment(root);
        for (root_name) |c| {
            if (n >= buf.len - 4) break;
            buf[n] = c;
            n += 1;
        }
        if (f.dir_len > root.len) {
            var it = std.mem.splitScalar(u16, f.dir[root.len..f.dir_len], '\\');
            while (it.next()) |seg| {
                if (seg.len == 0) continue;
                if (n + seg.len + 3 >= buf.len) break;
                for (L(" \u{203A} ")) |c| {
                    buf[n] = c;
                    n += 1;
                }
                @memcpy(buf[n..][0..seg.len], seg);
                n += seg.len;
            }
        }
        f.crumb = f.dw.createTextLayout(buf[0..n], fm, 10000);
    }

    fn rewatch(f: *Files) void {
        if (f.watch) |h| _ = w.FindCloseChangeNotification(h);
        f.watch = null;
        var z: [w.MAX_PATH_W]u16 = undefined;
        const dir = f.dir[0..f.dir_len];
        @memcpy(z[0..dir.len], dir);
        z[dir.len] = 0;
        const h = w.FindFirstChangeNotificationW(z[0..dir.len :0], w.FALSE, w.FILE_NOTIFY_CHANGE_FILE_NAME | w.FILE_NOTIFY_CHANGE_DIR_NAME);
        if (h != w.INVALID_HANDLE_VALUE) f.watch = h;
    }

    /// The folder changed (files added, removed or renamed): read it again when next shown.
    pub fn onChange(f: *Files) void {
        if (f.watch) |h| _ = w.FindNextChangeNotification(h);
        f.listed = false;
        f.index_time = 0; // the wiki-link index may be stale too
    }

    fn contentH(f: *const Files) f32 {
        return @as(f32, @floatFromInt(f.entries.items.len)) * row_h + 8;
    }

    pub fn clampScroll(f: *Files, panel_h: f32) void {
        f.scroll = std.math.clamp(f.scroll, 0, @max(0, f.contentH() - (panel_h - head_h)));
    }

    /// What's under a point relative to the panel's top-left corner.
    pub fn hit(f: *const Files, x: f32, y: f32) ?Hit {
        if (x < 0 or y < 0) return null;
        if (y < head_h) {
            const r = up_rect;
            return if (f.canGoUp() and x >= r.left and x < r.right and y >= r.top and y < r.bottom) .up else null;
        }
        const ly = y - head_h + f.scroll - 4;
        if (ly < 0) return null;
        const i: usize = @intFromFloat(ly / row_h);
        return if (i < f.entries.items.len) .{ .entry = i } else null;
    }

    /// `current`: the open document's path, highlighted in the list.
    pub fn paint(f: *Files, rt: *d2d.HwndRenderTarget, res: *const view.Res, top: f32, width: f32, panel_h: f32, current: []const u16) void {
        f.ensureListed();
        const cur_i = f.indexOf(current);
        if (f.reveal) {
            f.reveal = false;
            if (cur_i) |i| {
                const y = @as(f32, @floatFromInt(i)) * row_h;
                const list_h = panel_h - head_h;
                if (y < f.scroll or y + row_h > f.scroll + list_h) f.scroll = y - list_h / 3;
            }
        }
        f.clampScroll(panel_h);

        rt.fillRect(.{ .left = 0, .top = top, .right = width, .bottom = top + panel_h }, res.brush(.table_head));
        rt.fillRect(.{ .left = width - 1, .top = top, .right = width, .bottom = top + panel_h }, res.brush(.rule));

        // Header: Up button and the path.
        const ur: d2d.RectF = .{ .left = up_rect.left, .top = top + up_rect.top, .right = up_rect.right, .bottom = top + up_rect.bottom };
        const can_up = f.canGoUp();
        if (can_up and Hit.eql(f.hover, .up)) rt.fillRoundedRect(ur, 4, res.brush(.inline_bg));
        if (f.icons[2]) |g| rt.drawText(ur.left + (ur.right - ur.left - icon_w) / 2, ur.top + (ur.bottom - ur.top - g.metrics().height) / 2, g, res.brush(if (can_up) .text else .rule));
        if (f.crumb) |c| {
            const x0 = ur.right + 6;
            const avail = width - 8 - x0;
            const m = c.metrics();
            rt.pushClip(.{ .left = x0, .top = top, .right = width - 8, .bottom = top + head_h });
            // A long path shows its end (the folder you're in).
            rt.drawText(if (m.width > avail) x0 + avail - m.width else x0, top + (head_h - m.height) / 2, c, res.brush(.muted));
            rt.popClip();
        }
        rt.fillRect(.{ .left = 0, .top = top + head_h - 1, .right = width - 1, .bottom = top + head_h }, res.brush(.rule));

        const list_top = top + head_h;
        if (f.entries.items.len == 0) {
            if (f.empty) |l| rt.drawText(pad_x + 2, list_top + 10, l, res.brush(.muted));
            return;
        }
        rt.pushClip(.{ .left = 0, .top = list_top, .right = width - 1, .bottom = top + panel_h });
        defer rt.popClip();
        const first: usize = @intFromFloat(@max(0, (f.scroll - 4) / row_h));
        var i = first;
        while (i < f.entries.items.len) : (i += 1) {
            const y = list_top + 4 + @as(f32, @floatFromInt(i)) * row_h - f.scroll;
            if (y > top + panel_h) break;
            const e = &f.entries.items[i];
            const row: d2d.RectF = .{ .left = 4, .top = y, .right = width - 5, .bottom = y + row_h };
            const is_cur = cur_i == i;
            if (is_cur or Hit.eql(f.hover, .{ .entry = i })) rt.fillRoundedRect(row, 4, res.brush(.inline_bg));
            if (is_cur) rt.fillRoundedRect(.{ .left = 4, .top = y + 4, .right = 7, .bottom = y + row_h - 4 }, 1.5, res.brush(.link));
            if (f.icons[if (e.dir) 0 else 1]) |g| rt.drawText(pad_x, y + (row_h - g.metrics().height) / 2, g, res.brush(if (e.dir) .link else .muted));
            if (e.layout == null) if (f.fmt) |fm| {
                e.layout = f.dw.createTextLayout(e.name, fm, 10000);
            };
            if (e.layout) |l| {
                const x = pad_x + icon_w + 6;
                rt.pushClip(.{ .left = x, .top = y, .right = width - 10, .bottom = y + row_h });
                rt.drawText(x, y + (row_h - l.metrics().height) / 2, l, res.brush(if (is_cur) .text else .muted));
                rt.popClip();
            }
        }
    }

    /// The list row of a file, if it's in the shown folder.
    fn indexOf(f: *const Files, path: []const u16) ?usize {
        const slash = std.mem.lastIndexOfScalar(u16, path, '\\') orelse return null;
        const folder = trimSlash(if (slash == 2) path[0..3] else path[0..slash]);
        if (!eqlFold(folder, f.dir[0..f.dir_len])) return null;
        const name = path[slash + 1 ..];
        for (f.entries.items, 0..) |e, i| if (!e.dir and eqlFold(e.name, name)) return i;
        return null;
    }

    // --- wiki links: Markdown files anywhere under the root, by name

    /// Path of the Markdown file called `name` (e.g. "Note.md") somewhere under the root.
    pub fn findByName(f: *Files, name: []const u16) ?[:0]const u16 {
        if (!f.hasRoot()) return null;
        // (Re)index on first use, after the shown folder changed, or when a lookup misses and
        // the index is more than a few seconds old.
        const now = w.GetTickCount64();
        if (f.index_time == 0) f.buildIndex(now);
        if (f.lookup(name)) |p| return p;
        if (now -% f.index_time > 5000) {
            f.buildIndex(now);
            return f.lookup(name);
        }
        return null;
    }

    fn lookup(f: *const Files, name: []const u16) ?[:0]const u16 {
        for (f.index.items) |e| if (eqlFold(e.name, name)) return e.path;
        return null;
    }

    /// Walks the root (breadth first, skipping hidden and dot folders; at most 20000 files and
    /// 10 levels, in case the root is something like C:\).
    fn buildIndex(f: *Files, now: u64) void {
        f.index_time = now;
        f.index = .empty;
        _ = f.index_arena.reset(.retain_capacity);
        const a = f.index_arena.allocator();
        var queue: std.ArrayList(struct { path: []const u16, depth: u8 }) = .empty;
        queue.append(a, .{ .path = a.dupe(u16, f.rootPath()) catch return, .depth = 0 }) catch return;
        var qi: usize = 0;
        var files: usize = 0;
        while (qi < queue.items.len and files < 20000) : (qi += 1) {
            const item = queue.items[qi];
            const dir = item.path;
            const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
            const pat = a.alloc(u16, dir.len + sep + 2) catch return;
            @memcpy(pat[0..dir.len], dir);
            if (sep == 1) pat[dir.len] = '\\';
            pat[dir.len + sep] = '*';
            pat[dir.len + sep + 1] = 0;
            var fd: w.WIN32_FIND_DATAW = undefined;
            const h = w.FindFirstFileExW(pat[0 .. pat.len - 1 :0], w.FindExInfoBasic, &fd, w.FindExSearchNameMatch, null, w.FIND_FIRST_EX_LARGE_FETCH);
            if (h == w.INVALID_HANDLE_VALUE) continue;
            defer _ = w.FindClose(h);
            while (true) {
                const name = std.mem.sliceTo(&fd.cFileName, 0);
                const skip = name.len == 0 or name[0] == '.' or fd.dwFileAttributes & (w.FILE_ATTRIBUTE_HIDDEN | w.FILE_ATTRIBUTE_SYSTEM) != 0;
                if (!skip) {
                    const is_dir = fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY != 0;
                    if (is_dir or hasListedExt(name)) {
                        const full = a.allocSentinel(u16, dir.len + sep + name.len, 0) catch return;
                        @memcpy(full[0..dir.len], dir);
                        if (sep == 1) full[dir.len] = '\\';
                        @memcpy(full[dir.len + sep ..], name);
                        if (is_dir) {
                            if (item.depth < 10) queue.append(a, .{ .path = full, .depth = item.depth + 1 }) catch {};
                        } else {
                            f.index.append(a, .{ .name = full[dir.len + sep ..], .path = full }) catch {};
                            files += 1;
                        }
                    }
                }
                if (w.FindNextFileW(h, &fd) == 0) break;
            }
        }
    }
};

fn hasListedExt(name: []const u16) bool {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return false;
    const ext = name[dot..];
    inline for (listed_exts) |e| if (eqlFold(ext, L(e))) return true;
    return false;
}

/// Case-insensitive comparison (ASCII letters; enough for paths and extensions here).
fn eqlFold(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (fold(x) != fold(y)) return false;
    return true;
}

fn fold(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else if (c == '/') '\\' else c;
}

/// Is `path` the folder `root` or inside it?
fn isUnder(path: []const u16, root: []const u16) bool {
    const r = trimSlash(root);
    if (path.len < r.len or !eqlFold(path[0..r.len], r)) return false;
    return path.len == r.len or path[r.len] == '\\' or (r.len > 0 and r[r.len - 1] == '\\');
}

/// A folder path without its trailing backslash, except for a drive root ("C:\").
fn trimSlash(p: []const u16) []const u16 {
    var s = p;
    while (s.len > 3 and (s[s.len - 1] == '\\' or s[s.len - 1] == '/')) s = s[0 .. s.len - 1];
    if (s.len == 2 and s[1] == ':') return p[0..@min(p.len, 3)]; // "C:" -> "C:\" when available
    return s;
}

fn parentOf(p: []const u16) ?[]const u16 {
    const s = trimSlash(p);
    if (s.len <= 3) return null; // a drive root has no parent
    const slash = std.mem.lastIndexOfScalar(u16, s, '\\') orelse return null;
    return if (slash == 2 and s[1] == ':') s[0..3] else s[0..slash];
}

fn lastSegment(p: []const u16) []const u16 {
    const s = trimSlash(p);
    if (s.len <= 3) return s; // "C:\"
    const slash = std.mem.lastIndexOfScalar(u16, s, '\\') orelse return s;
    return s[slash + 1 ..];
}

test "paths" {
    try std.testing.expect(isUnder(L("C:\\notes\\a"), L("C:\\Notes")));
    try std.testing.expect(isUnder(L("C:\\notes"), L("C:\\notes\\")));
    try std.testing.expect(!isUnder(L("C:\\notes2"), L("C:\\notes")));
    try std.testing.expect(isUnder(L("C:\\x"), L("C:\\")));
    try std.testing.expectEqualSlices(u16, L("C:\\a"), parentOf(L("C:\\a\\b\\")).?);
    try std.testing.expectEqualSlices(u16, L("C:\\"), parentOf(L("C:\\a")).?);
    try std.testing.expect(parentOf(L("C:\\")) == null);
    try std.testing.expectEqualSlices(u16, L("b"), lastSegment(L("C:\\a\\b\\")));
    try std.testing.expect(hasListedExt(L("Note.MD")));
    try std.testing.expect(!hasListedExt(L("notes.txt")));
}
