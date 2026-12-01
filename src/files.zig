//! The sidebar's Files tab: one folder at a time, with an Up button, breadcrumb path,
//! and live type-to-filter box (Ctrl+P) at the top, then subfolders and Markdown files in
//! Explorer's order (or recursive ranked matches across the opened folder when filtering).
//! Also maintains the opened folder's index of Markdown files for wiki links and search.

const std = @import("std");
const d2d = @import("d2d.zig");
const w = @import("win32.zig");
const view = @import("view.zig");
const theme = @import("theme.zig");
const L = w.L;

pub const head_h: f32 = 34; // Up button and path
pub const filter_h: f32 = 34; // type-to-filter box
pub const top_h: f32 = head_h + filter_h;
const row_h: f32 = 26;
const filter_row_h: f32 = 40;
const pad_x: f32 = 10;
const icon_w: f32 = 24;
const font_size: f32 = 13.5;
const sb_w: f32 = 10;
const up_rect: d2d.RectF = .{ .left = 6, .top = 4, .right = 34, .bottom = 30 }; // relative to the panel

/// Extensions listed (the Markdown ones; not .txt, which would list every text file).
const listed_exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx" };

const Entry = struct {
    name: [:0]u16,
    dir: bool,
    layout: ?*d2d.TextLayout = null, // made when the row first comes into view
};

const FilterEntry = struct {
    name: []const u16,
    sub: []const u16,
    path: [:0]const u16,
    score: i32,
    layout_name: ?*d2d.TextLayout = null,
    layout_sub: ?*d2d.TextLayout = null,
};

pub const Hit = union(enum) {
    up,
    filter_input,
    filter_clear,
    entry: usize,
    filter_entry: usize,

    pub fn eql(a: ?Hit, b: ?Hit) bool {
        if (a == null or b == null) return a == null and b == null;
        return switch (a.?) {
            .up => b.? == .up,
            .filter_input => b.? == .filter_input,
            .filter_clear => b.? == .filter_clear,
            .entry => |i| b.? == .entry and b.?.entry == i,
            .filter_entry => |i| b.? == .filter_entry and b.?.filter_entry == i,
        };
    }
};

pub const IndexEntry = struct {
    name: []const u16,
    rel: []const u16,
    path: [:0]const u16,
};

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
    fmt_sub: ?*d2d.TextFormat = null,
    fmt_hint: ?*d2d.TextFormat = null,
    icons: [5]?*d2d.TextLayout = @splat(null), // folder, file, up, filter, clear
    crumb: ?*d2d.TextLayout = null,
    empty: ?*d2d.TextLayout = null,
    empty_filter: ?*d2d.TextLayout = null,
    scroll: f32 = 0,
    hover: ?Hit = null,
    reveal: bool = false, // scroll the current file into view after listing
    key_sel: ?usize = null, // keyboard selection in normal list
    watch: ?w.HANDLE = null, // change notifications for `dir`
    index: std.ArrayList(IndexEntry) = .empty,
    index_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    index_time: u64 = 0, // when `index` was built (0: never)

    // Filter state (Ctrl+P)
    filter_query: [256]u16 = undefined,
    filter_len: usize = 0,
    filter_focused: bool = false,
    filter_results: std.ArrayList(FilterEntry) = .empty,
    filter_sel: ?usize = null,
    filter_scroll: f32 = 0,

    pub fn init(f: *Files, gpa: std.mem.Allocator, dw: *d2d.DWriteFactory) void {
        f.gpa = gpa;
        f.dw = dw;
        f.fmt = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, font_size);
        f.fmt_sub = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 11.5);
        f.fmt_hint = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 11.5);
        if (f.fmt) |fm| {
            fm.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
            f.empty = dw.createTextLayout(L("No Markdown files here"), fm, 1000);
            f.empty_filter = dw.createTextLayout(L("No matching files"), fm, 1000);
        }
        if (f.fmt_sub) |fs| fs.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
        if (f.fmt_hint) |fh| fh.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
        const icon_fmt = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 14) orelse return;
        defer d2d.release(icon_fmt);
        icon_fmt.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
        // Segoe MDL2 Assets: Folder (classic outline), Page, Up, Filter, Clear.
        for ([_][]const u16{ L("\u{F12B}"), L("\u{E7C3}"), L("\u{E74A}"), L("\u{E71C}"), L("\u{E711}") }, &f.icons) |g, *slot| {
            slot.* = dw.createTextLayout(g, icon_fmt, icon_w);
        }
    }

    pub fn filterBoxRect(width: f32) d2d.RectF {
        return .{ .left = 8, .top = head_h + 4, .right = width - 8, .bottom = head_h + filter_h - 4 };
    }

    pub fn filterClearRect(width: f32) d2d.RectF {
        return .{ .left = width - 30, .top = head_h + 5, .right = width - 9, .bottom = head_h + filter_h - 5 };
    }

    pub fn filterActive(f: *const Files) bool {
        return std.mem.trim(u16, f.filter_query[0..f.filter_len], &.{ ' ', '\t', '\r', '\n' }).len > 0;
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
        f.clearFilterResults();
        f.show(p);
        if (f.filterActive()) f.applyFilter();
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
        f.key_sel = null;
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

    pub fn filterPathOf(f: *const Files, i: usize) ?[:0]const u16 {
        if (i >= f.filter_results.items.len) return null;
        return f.filter_results.items[i].path;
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

    fn clearFilterResults(f: *Files) void {
        for (f.filter_results.items) |e| {
            if (e.layout_name) |l| d2d.release(l);
            if (e.layout_sub) |l| d2d.release(l);
        }
        f.filter_results.clearRetainingCapacity();
        f.filter_sel = null;
        if (f.hover != null and f.hover.? == .filter_entry) f.hover = null;
    }

    /// Updates the filter query and recomputes matching indexed files.
    pub fn setFilter(f: *Files, query: []const u16) void {
        const take = @min(query.len, f.filter_query.len);
        @memcpy(f.filter_query[0..take], query[0..take]);
        f.filter_len = take;
        f.applyFilter();
    }

    pub fn applyFilter(f: *Files) void {
        f.clearFilterResults();
        f.filter_scroll = 0;
        const trimmed = std.mem.trim(u16, f.filter_query[0..f.filter_len], &.{ ' ', '\t', '\r', '\n' });
        if (trimmed.len == 0 or !f.hasRoot()) return;

        f.ensureIndex(false);
        for (f.index.items) |e| {
            const sc = scoreMatch(e.name, e.rel, trimmed) orelse continue;
            f.filter_results.append(f.gpa, .{
                .name = e.name,
                .sub = subfolderOfRel(e.rel),
                .path = e.path,
                .score = sc,
            }) catch break;
        }
        std.mem.sort(FilterEntry, f.filter_results.items, {}, filterBefore);
        if (f.filter_results.items.len > 0) f.filter_sel = 0;
    }

    fn filterBefore(_: void, a: FilterEntry, b: FilterEntry) bool {
        if (a.score != b.score) return a.score > b.score;
        return w.StrCmpLogicalW(a.path.ptr, b.path.ptr) < 0;
    }

    pub fn moveSelection(f: *Files, dir: i32, panel_h: f32) void {
        const list_h = @max(1, panel_h - top_h);
        if (f.filterActive()) {
            const len = f.filter_results.items.len;
            if (len == 0) return;
            const cur: isize = if (f.filter_sel) |s| @intCast(s) else if (dir >= 0) -1 else @intCast(len);
            const next: usize = @intCast(std.math.clamp(cur + dir, 0, @as(isize, @intCast(len - 1))));
            f.filter_sel = next;
            const y = 4 + @as(f32, @floatFromInt(next)) * filter_row_h;
            if (y < f.filter_scroll) f.filter_scroll = y;
            if (y + filter_row_h > f.filter_scroll + list_h) f.filter_scroll = y + filter_row_h - list_h;
            f.clampScroll(panel_h);
        } else {
            f.ensureListed();
            const len = f.entries.items.len;
            if (len == 0) return;
            const cur: isize = if (f.key_sel) |s| @intCast(s) else if (dir >= 0) -1 else @intCast(len);
            const next: usize = @intCast(std.math.clamp(cur + dir, 0, @as(isize, @intCast(len - 1))));
            f.key_sel = next;
            const y = 4 + @as(f32, @floatFromInt(next)) * row_h;
            if (y < f.scroll) f.scroll = y;
            if (y + row_h > f.scroll + list_h) f.scroll = y + row_h - list_h;
            f.clampScroll(panel_h);
        }
    }

    pub fn scrollBy(f: *Files, delta_y: f32, panel_h: f32) void {
        if (f.filterActive()) {
            f.filter_scroll += delta_y;
        } else {
            f.scroll += delta_y;
        }
        f.clampScroll(panel_h);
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
        f.index_time = 0; // the index may be stale too
        if (f.filterActive()) f.applyFilter();
    }

    fn contentH(f: *const Files) f32 {
        if (f.filterActive()) {
            return @as(f32, @floatFromInt(f.filter_results.items.len)) * filter_row_h + 8;
        }
        return @as(f32, @floatFromInt(f.entries.items.len)) * row_h + 8;
    }

    pub fn clampScroll(f: *Files, panel_h: f32) void {
        const list_h = @max(0, panel_h - top_h);
        if (f.filterActive()) {
            f.filter_scroll = std.math.clamp(f.filter_scroll, 0, @max(0, f.contentH() - list_h));
        } else {
            f.scroll = std.math.clamp(f.scroll, 0, @max(0, f.contentH() - list_h));
        }
    }

    /// What's under a point relative to the panel's top-left corner.
    pub fn hit(f: *const Files, x: f32, y: f32, width: f32) ?Hit {
        if (x < 0 or y < 0 or x >= width) return null;
        if (y < head_h) {
            const r = up_rect;
            return if (f.canGoUp() and x >= r.left and x < r.right and y >= r.top and y < r.bottom) .up else null;
        }
        if (y < top_h) {
            if (f.filter_len > 0) {
                const cb = filterClearRect(width);
                if (x >= cb.left and x < cb.right and y >= cb.top and y < cb.bottom) return .filter_clear;
            }
            const fb = filterBoxRect(width);
            if (x >= fb.left and x < fb.right and y >= fb.top and y < fb.bottom) return .filter_input;
            return null;
        }
        if (f.filterActive()) {
            const ly = y - top_h + f.filter_scroll - 4;
            if (ly < 0) return null;
            const i: usize = @intFromFloat(ly / filter_row_h);
            return if (i < f.filter_results.items.len) .{ .filter_entry = i } else null;
        }
        const ly = y - top_h + f.scroll - 4;
        if (ly < 0) return null;
        const i: usize = @intFromFloat(ly / row_h);
        return if (i < f.entries.items.len) .{ .entry = i } else null;
    }

    /// `current`: the open document's path, highlighted in the list.
    pub fn paint(
        f: *Files,
        rt: *d2d.HwndRenderTarget,
        res: *const view.Res,
        top: f32,
        width: f32,
        panel_h: f32,
        current: []const u16,
        edit_visible: bool,
    ) void {
        f.ensureListed();
        const filtering = f.filterActive();
        const cur_i = if (!filtering) f.indexOf(current) else null;
        if (!filtering and f.reveal) {
            f.reveal = false;
            if (cur_i) |i| {
                const y = @as(f32, @floatFromInt(i)) * row_h;
                const list_h = @max(0, panel_h - top_h);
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

        // Filter box (Ctrl+P)
        const fb_rel = filterBoxRect(width);
        const fb: d2d.RectF = .{ .left = fb_rel.left, .top = top + fb_rel.top, .right = fb_rel.right, .bottom = top + fb_rel.bottom };
        rt.fillRoundedRect(fb, 5, res.brush(.code_bg));
        rt.drawRoundedRect(fb, 5, res.brush(if (f.filter_focused) .link else .rule), 1);
        if (f.icons[3]) |g| rt.drawText(fb.left + 2, fb.top + (fb.bottom - fb.top - g.metrics().height) / 2, g, res.brush(.muted));
        if (!edit_visible) {
            if (f.filter_len == 0) {
                if (f.fmt) |fm| if (f.dw.createTextLayout(L("Filter files\u{2026}"), fm, @max(40, width - 84))) |tl| {
                    defer d2d.release(tl);
                    rt.drawText(fb.left + 24, fb.top + (fb.bottom - fb.top - tl.metrics().height) / 2, tl, res.brush(.muted));
                };
                if (f.fmt_hint) |fh| if (f.dw.createTextLayout(L("Ctrl+P"), fh, 54)) |tl| {
                    defer d2d.release(tl);
                    tl.setAlignment(d2d.TEXT_ALIGNMENT_TRAILING);
                    rt.drawText(fb.right - 60, fb.top + (fb.bottom - fb.top - tl.metrics().height) / 2, tl, res.brush(.rule));
                };
            } else if (f.fmt) |fm| if (f.dw.createTextLayout(f.filter_query[0..f.filter_len], fm, @max(40, width - 64))) |tl| {
                defer d2d.release(tl);
                rt.pushClip(.{ .left = fb.left + 24, .top = fb.top, .right = fb.right - 26, .bottom = fb.bottom });
                rt.drawText(fb.left + 24, fb.top + (fb.bottom - fb.top - tl.metrics().height) / 2, tl, res.brush(.text));
                rt.popClip();
            };
        }
        if (f.filter_len > 0) {
            const cb_rel = filterClearRect(width);
            const cb: d2d.RectF = .{ .left = cb_rel.left, .top = top + cb_rel.top, .right = cb_rel.right, .bottom = top + cb_rel.bottom };
            if (Hit.eql(f.hover, .filter_clear)) rt.fillRoundedRect(cb, 3, res.brush(.inline_bg));
            if (f.icons[4]) |g| rt.drawText(cb.left - 1, cb.top + (cb.bottom - cb.top - g.metrics().height) / 2, g, res.brush(if (Hit.eql(f.hover, .filter_clear)) .text else .muted));
        }
        rt.fillRect(.{ .left = 0, .top = top + top_h - 1, .right = width - 1, .bottom = top + top_h }, res.brush(.rule));

        const list_top = top + top_h;
        const list_h = @max(0, panel_h - top_h);
        if (list_h <= 0) return;

        if (filtering) {
            if (f.filter_results.items.len == 0) {
                if (f.empty_filter) |l| rt.drawText(pad_x + 2, list_top + 10, l, res.brush(.muted));
                return;
            }
            const ch = f.contentH();
            const has_sb = ch > list_h;
            const r_pad: f32 = if (has_sb) sb_w + 2 else 5;
            rt.pushClip(.{ .left = 0, .top = list_top, .right = width - 1, .bottom = top + panel_h });
            defer rt.popClip();
            const first: usize = @intFromFloat(@max(0, (f.filter_scroll - 4) / filter_row_h));
            var i = first;
            while (i < f.filter_results.items.len) : (i += 1) {
                const y = list_top + 4 + @as(f32, @floatFromInt(i)) * filter_row_h - f.filter_scroll;
                if (y > top + panel_h) break;
                const e = &f.filter_results.items[i];
                const row: d2d.RectF = .{ .left = 4, .top = y, .right = width - r_pad, .bottom = y + filter_row_h };
                const is_sel = f.filter_sel == i;
                const is_cur = eqlFold(e.path, current);
                if (is_sel or is_cur or Hit.eql(f.hover, .{ .filter_entry = i })) rt.fillRoundedRect(row, 4, res.brush(.inline_bg));
                if (is_sel or is_cur) rt.fillRoundedRect(.{ .left = 4, .top = y + 5, .right = 7, .bottom = y + filter_row_h - 5 }, 1.5, res.brush(.link));
                if (f.icons[1]) |g| rt.drawText(pad_x, y + (filter_row_h - g.metrics().height) / 2, g, res.brush(.muted));

                if (e.layout_name == null) if (f.fmt) |fm| {
                    e.layout_name = f.dw.createTextLayout(e.name, fm, 10000);
                };
                if (e.layout_sub == null and e.sub.len > 0) if (f.fmt_sub) |fs| {
                    e.layout_sub = f.dw.createTextLayout(e.sub, fs, 10000);
                };
                const x = pad_x + icon_w + 6;
                const text_right = width - r_pad - 6;
                if (e.layout_name) |ln| {
                    rt.pushClip(.{ .left = x, .top = y, .right = text_right, .bottom = y + filter_row_h });
                    const ny = if (e.sub.len > 0) y + 3 else y + (filter_row_h - ln.metrics().height) / 2;
                    rt.drawText(x, ny, ln, res.brush(.text));
                    rt.popClip();
                }
                if (e.layout_sub) |ls| {
                    const avail = @max(10, text_right - x);
                    const m = ls.metrics();
                    rt.pushClip(.{ .left = x, .top = y, .right = text_right, .bottom = y + filter_row_h });
                    rt.drawText(if (m.width > avail) x + avail - m.width else x, y + 21, ls, res.brush(.muted));
                    rt.popClip();
                }
            }
            if (has_sb) paintMiniScrollbar(rt, res, width, list_top, list_h, ch, f.filter_scroll);
            return;
        }

        if (f.entries.items.len == 0) {
            if (f.empty) |l| rt.drawText(pad_x + 2, list_top + 10, l, res.brush(.muted));
            return;
        }
        const ch = f.contentH();
        const has_sb = ch > list_h;
        const r_pad: f32 = if (has_sb) sb_w + 2 else 5;
        rt.pushClip(.{ .left = 0, .top = list_top, .right = width - 1, .bottom = top + panel_h });
        defer rt.popClip();
        const first: usize = @intFromFloat(@max(0, (f.scroll - 4) / row_h));
        var i = first;
        while (i < f.entries.items.len) : (i += 1) {
            const y = list_top + 4 + @as(f32, @floatFromInt(i)) * row_h - f.scroll;
            if (y > top + panel_h) break;
            const e = &f.entries.items[i];
            const row: d2d.RectF = .{ .left = 4, .top = y, .right = width - r_pad, .bottom = y + row_h };
            const is_cur = cur_i == i;
            const is_key = f.filter_focused and f.key_sel == i;
            if (is_cur or is_key or Hit.eql(f.hover, .{ .entry = i })) rt.fillRoundedRect(row, 4, res.brush(.inline_bg));
            if (is_cur or is_key) rt.fillRoundedRect(.{ .left = 4, .top = y + 4, .right = 7, .bottom = y + row_h - 4 }, 1.5, res.brush(.link));
            if (f.icons[if (e.dir) 0 else 1]) |g| rt.drawText(pad_x, y + (row_h - g.metrics().height) / 2, g, res.brush(if (e.dir) .link else .muted));
            if (e.layout == null) if (f.fmt) |fm| {
                e.layout = f.dw.createTextLayout(e.name, fm, 10000);
            };
            if (e.layout) |l| {
                const x = pad_x + icon_w + 6;
                rt.pushClip(.{ .left = x, .top = y, .right = width - r_pad - 6, .bottom = y + row_h });
                rt.drawText(x, y + (row_h - l.metrics().height) / 2, l, res.brush(if (is_cur or is_key) .text else .muted));
                rt.popClip();
            }
        }
        if (has_sb) paintMiniScrollbar(rt, res, width, list_top, list_h, ch, f.scroll);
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

    // --- wiki links & search/filter index: Markdown files anywhere under the root

    /// Ensures the recursive index under `root` is populated (refreshing if `refresh_if_stale` and > 5s old).
    pub fn ensureIndex(f: *Files, refresh_if_stale: bool) void {
        if (!f.hasRoot()) return;
        const now = w.GetTickCount64();
        if (f.index_time == 0 or (refresh_if_stale and now -% f.index_time > 5000)) {
            f.buildIndex(now);
        }
    }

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
        f.clearFilterResults();
        f.index_time = now;
        f.index = .empty;
        _ = f.index_arena.reset(.retain_capacity);
        const a = f.index_arena.allocator();
        const root = f.rootPath();
        const root_prefix_len = if (root.len > 0 and root[root.len - 1] == '\\') root.len else root.len + 1;

        var queue: std.ArrayList(struct { path: []const u16, depth: u8 }) = .empty;
        queue.append(a, .{ .path = a.dupe(u16, root) catch return, .depth = 0 }) catch return;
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
                            const rel = if (root_prefix_len <= full.len) full[root_prefix_len..] else full[dir.len + sep ..];
                            f.index.append(a, .{ .name = full[dir.len + sep ..], .rel = rel, .path = full }) catch {};
                            files += 1;
                        }
                    }
                }
                if (w.FindNextFileW(h, &fd) == 0) break;
            }
        }
    }
};

fn paintMiniScrollbar(rt: *d2d.HwndRenderTarget, res: *const view.Res, width: f32, list_top: f32, list_h: f32, content_h: f32, scroll: f32) void {
    if (content_h <= list_h or list_h <= 16) return;
    const thumb_h = std.math.clamp(list_h * (list_h / content_h), @min(24.0, list_h - 8), list_h - 8);
    const travel = @max(0, (list_h - 8) - thumb_h);
    const max_s = @max(1, content_h - list_h);
    const frac = std.math.clamp(scroll / max_s, 0, 1);
    const ty = list_top + 4 + travel * frac;
    if (res.scratch) |sb| {
        const fg = res.palette.get(.text);
        sb.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 0.28 });
        rt.fillRoundedRect(.{ .left = width - 8, .top = ty, .right = width - 3, .bottom = ty + thumb_h }, 2.5, sb);
    }
}

// ---------------------------------------------------------------- pure filter matching & ranking

/// Extracts the relative subfolder part from `rel` (e.g. `"guides\\intro.md"` -> `"guides"`).
pub fn subfolderOfRel(rel: []const u16) []const u16 {
    const slash = std.mem.lastIndexOfAny(u16, rel, &.{ '\\', '/' }) orelse return &.{};
    return rel[0..slash];
}

/// Scores a query against `(name, rel)` using case-insensitive whitespace-tokenized
/// exact/prefix/word-boundary/substring/subsequence matching. Returns null if no match.
pub fn scoreMatch(name: []const u16, rel: []const u16, query: []const u16) ?i32 {
    const trimmed = std.mem.trim(u16, query, &.{ ' ', '\t', '\r', '\n' });
    if (trimmed.len == 0) return null;

    var total: i32 = 0;
    var ntokens: usize = 0;
    var it = std.mem.tokenizeAny(u16, trimmed, &.{ ' ', '\t' });
    while (it.next()) |tok| {
        const sc = scoreToken(name, rel, tok) orelse return null;
        total += sc;
        ntokens += 1;
        if (ntokens >= 16) break;
    }
    if (ntokens == 0) return null;

    var depth: i32 = 0;
    for (rel) |c| {
        if (c == '\\' or c == '/') depth += 1;
    }
    return total - depth * 6 - @as(i32, @intCast(@min(rel.len, 160) / 4));
}

fn scoreToken(name: []const u16, rel: []const u16, tok: []const u16) ?i32 {
    if (tok.len == 0) return 0;

    // 1. Exact filename or filename stem match
    if (eqlFold(name, tok)) return 1200;
    if (std.mem.lastIndexOfScalar(u16, name, '.')) |dot| {
        if (dot > 0 and eqlFold(name[0..dot], tok)) return 1050;
    }

    // 2. Filename prefix
    if (startsWithFold(name, tok)) {
        return 850 - @as(i32, @intCast(@min(name.len, 100)));
    }

    // 3. Filename substring (prefer word boundary)
    if (indexOfFold(name, tok)) |idx| {
        const bonus: i32 = if (isWordBoundary(name, idx)) 150 else 0;
        return 550 + bonus - @as(i32, @intCast(@min(idx * 2, 100))) - @as(i32, @intCast(@min(name.len, 80)));
    }

    // 4. Relative path substring (prefer segment start)
    if (indexOfFold(rel, tok)) |idx| {
        const seg_bonus: i32 = if (idx == 0 or rel[idx - 1] == '\\' or rel[idx - 1] == '/') 100 else 0;
        return 350 + seg_bonus - @as(i32, @intCast(@min(idx, 100)));
    }

    // 5. Ordered subsequence on filename
    if (subseqScore(name, tok)) |bonus| {
        return 180 + bonus;
    }

    // 6. Ordered subsequence on relative path
    if (subseqScore(rel, tok)) |bonus| {
        return 60 + bonus;
    }

    return null;
}

fn startsWithFold(hay: []const u16, needle: []const u16) bool {
    if (needle.len > hay.len) return false;
    return eqlFold(hay[0..needle.len], needle);
}

fn indexOfFold(hay: []const u16, needle: []const u16) ?usize {
    if (needle.len == 0 or needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (eqlFold(hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn isWordBoundary(s: []const u16, idx: usize) bool {
    if (idx == 0) return true;
    const prev = s[idx - 1];
    const cur = s[idx];
    if (prev == '-' or prev == '_' or prev == ' ' or prev == '.' or prev == '\\' or prev == '/') return true;
    return (prev >= 'a' and prev <= 'z') and (cur >= 'A' and cur <= 'Z');
}

fn subseqScore(hay: []const u16, needle: []const u16) ?i32 {
    if (needle.len > hay.len) return null;
    var hi: usize = 0;
    var last_hit: ?usize = null;
    var bonus: i32 = 0;
    for (needle) |nc| {
        const fc = fold(nc);
        var found: ?usize = null;
        while (hi < hay.len) : (hi += 1) {
            if (fold(hay[hi]) == fc) {
                found = hi;
                hi += 1;
                break;
            }
        }
        const pos = found orelse return null;
        if (isWordBoundary(hay, pos)) bonus += 16;
        if (last_hit) |lh| {
            if (pos == lh + 1) bonus += 24 else bonus -= @as(i32, @intCast(@min(pos - lh, 20)));
        } else if (pos == 0) {
            bonus += 16;
        }
        last_hit = pos;
    }
    return bonus;
}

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

test "filter matching, ranking, tokens, and subfolder hint" {
    try std.testing.expectEqual(@as(usize, 0), subfolderOfRel(L("README.md")).len);
    try std.testing.expectEqualSlices(u16, L("guides\\deep"), subfolderOfRel(L("guides\\deep\\intro.md")));

    try std.testing.expect(scoreMatch(L("README.md"), L("README.md"), L("   ")) == null);

    // Exact stem beats prefix beats boundary substring beats path substring beats subsequence
    const s_exact = scoreMatch(L("math.md"), L("math.md"), L("math")).?;
    const s_prefix = scoreMatch(L("mathematics.md"), L("mathematics.md"), L("math")).?;
    const s_sub = scoreMatch(L("notes-math.md"), L("notes-math.md"), L("math")).?;
    const s_path = scoreMatch(L("intro.md"), L("math\\intro.md"), L("math")).?;
    const s_seq = scoreMatch(L("matrix_theory.md"), L("matrix_theory.md"), L("math")).?;
    try std.testing.expect(s_exact > s_prefix);
    try std.testing.expect(s_prefix > s_sub);
    try std.testing.expect(s_sub > s_path);
    try std.testing.expect(s_path > s_seq);

    // Multi-token and forward-slash matching against relative path
    try std.testing.expect(scoreMatch(L("intro.md"), L("guides\\intro.md"), L("gui int")) != null);
    try std.testing.expect(scoreMatch(L("intro.md"), L("guides\\intro.md"), L("guides/intro")) != null);
    try std.testing.expect(scoreMatch(L("intro.md"), L("guides\\intro.md"), L("guides missing")) == null);
}
