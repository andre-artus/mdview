//! Most-Recently-Used (MRU) folders and Markdown files: deduplication, capping,
//! registry persistence (HKCU\Software\mdview), Direct2D popover, and welcome view.

const std = @import("std");
const d2d = @import("d2d.zig");
const w = @import("win32.zig");
const view = @import("view.zig");
const theme = @import("theme.zig");
const scrollbar = @import("scrollbar.zig");
const L = w.L;

pub const max_entries: usize = 12;

pub const ItemKind = enum { folder, file };
pub const ItemRef = struct {
    kind: ItemKind,
    index: usize,

    pub fn eql(a: ?ItemRef, b: ?ItemRef) bool {
        if (a == null or b == null) return a == null and b == null;
        return a.?.kind == b.?.kind and a.?.index == b.?.index;
    }
};

pub const Entry = struct {
    path: [:0]u16,
    exists: bool = true,
};

/// Case-insensitive, slash-normalized path list capped at `max_entries` (most recent first).
pub const List = struct {
    items: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *List, alloc: std.mem.Allocator) void {
        self.clear(alloc);
        self.items.deinit(alloc);
    }

    pub fn clear(self: *List, alloc: std.mem.Allocator) void {
        for (self.items.items) |e| alloc.free(e.path);
        self.items.clearRetainingCapacity();
    }

    pub fn removeAt(self: *List, alloc: std.mem.Allocator, idx: usize) void {
        if (idx >= self.items.items.len) return;
        const removed = self.items.orderedRemove(idx);
        alloc.free(removed.path);
    }

    /// Inserts or moves `raw_path` to the front. Returns true if the stored list changed.
    pub fn record(self: *List, alloc: std.mem.Allocator, raw_path: []const u16) bool {
        const p = trimSlash(raw_path);
        if (p.len == 0) return false;

        var existing_idx: ?usize = null;
        for (self.items.items, 0..) |e, i| {
            if (eqlFold(e.path, p)) {
                existing_idx = i;
                break;
            }
        }

        if (existing_idx) |idx| {
            if (idx == 0) {
                const same_case = std.mem.eql(u16, self.items.items[0].path, p);
                const was_exists = self.items.items[0].exists;
                self.items.items[0].exists = true;
                if (!same_case) {
                    const dup = alloc.dupeSentinel(u16, p, 0) catch return !was_exists;
                    alloc.free(self.items.items[0].path);
                    self.items.items[0].path = dup;
                    return true;
                }
                return !was_exists;
            }
            const old = self.items.orderedRemove(idx);
            const dup = alloc.dupeSentinel(u16, p, 0) catch old.path;
            if (dup.ptr != old.path.ptr) alloc.free(old.path);
            self.items.insert(alloc, 0, .{ .path = dup, .exists = true }) catch {
                alloc.free(dup);
                return false;
            };
            return true;
        }

        const dup = alloc.dupeSentinel(u16, p, 0) catch return false;
        self.items.insert(alloc, 0, .{ .path = dup, .exists = true }) catch {
            alloc.free(dup);
            return false;
        };
        while (self.items.items.len > max_entries) {
            const tail = self.items.pop().?;
            alloc.free(tail.path);
        }
        return true;
    }

    /// Encodes as newline-delimited UTF-16LE string for REG_SZ persistence.
    pub fn encode(self: *const List, alloc: std.mem.Allocator) ![:0]u16 {
        var total: usize = 0;
        for (self.items.items, 0..) |e, i| {
            if (i > 0) total += 1;
            total += e.path.len;
        }
        const out = try alloc.allocSentinel(u16, total, 0);
        var pos: usize = 0;
        for (self.items.items, 0..) |e, i| {
            if (i > 0) {
                out[pos] = '\n';
                pos += 1;
            }
            @memcpy(out[pos..][0..e.path.len], e.path);
            pos += e.path.len;
        }
        return out;
    }

    /// Decodes newline-delimited UTF-16LE paths, deduplicating case-insensitively and capping at `max_entries`.
    pub fn decode(self: *List, alloc: std.mem.Allocator, raw: []const u16) !void {
        self.clear(alloc);
        var it = std.mem.splitAny(u16, raw, &.{ '\n', '\r', 0 });
        while (it.next()) |line| {
            const p = trimSlash(line);
            if (p.len == 0) continue;
            var dup_found = false;
            for (self.items.items) |e| {
                if (eqlFold(e.path, p)) {
                    dup_found = true;
                    break;
                }
            }
            if (dup_found) continue;
            const copy = try alloc.dupeSentinel(u16, p, 0);
            errdefer alloc.free(copy);
            try self.items.append(alloc, .{ .path = copy, .exists = true });
            if (self.items.items.len >= max_entries) break;
        }
    }
};

pub fn loadRegistry(alloc: std.mem.Allocator, key: w.WSTR, value: w.WSTR, list: *List) void {
    var size: u32 = 0;
    const rc0 = w.RegGetValueW(w.HKEY_CURRENT_USER, key, value, w.RRF_RT_REG_SZ, null, null, &size);
    if (rc0 != 0 or size < 2) {
        list.clear(alloc);
        return;
    }
    const units = size / 2;
    const buf = alloc.alloc(u16, units) catch return;
    defer alloc.free(buf);
    var actual: u32 = size;
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, key, value, w.RRF_RT_REG_SZ, null, buf.ptr, &actual) != 0) return;
    const n = @min(units, actual / 2);
    list.decode(alloc, buf[0..n]) catch {};
}

pub fn saveRegistry(alloc: std.mem.Allocator, key: w.WSTR, value: w.WSTR, list: *const List) void {
    if (list.items.items.len == 0) {
        _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, key, value);
        return;
    }
    const encoded = list.encode(alloc) catch return;
    defer alloc.free(encoded);
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, value, w.REG_SZ, encoded.ptr, @intCast((encoded.len + 1) * 2));
}

pub fn refreshExists(list: *List, want_dir: bool) void {
    for (list.items.items) |*e| {
        const a = w.GetFileAttributesW(e.path);
        e.exists = a != w.INVALID_FILE_ATTRIBUTES and ((a & w.FILE_ATTRIBUTE_DIRECTORY != 0) == want_dir);
    }
}

pub const DisplayParts = struct {
    name: []const u16,
    parent: []const u16,
};

/// Splits a path into its final segment (`name`) and its parent folder (`parent`).
pub fn splitDisplay(path: []const u16) DisplayParts {
    const s = trimSlash(path);
    if (s.len <= 3) return .{ .name = s, .parent = &.{} };
    const slash = std.mem.lastIndexOfAny(u16, s, &.{ '\\', '/' }) orelse return .{ .name = s, .parent = &.{} };
    const parent = if (slash == 2 and s[1] == ':') s[0..3] else s[0..slash];
    return .{ .name = s[slash + 1 ..], .parent = parent };
}

/// Truncates a long parent folder path from the middle/left while keeping drive prefix and nearest subfolders.
pub fn truncateParent(parent: []const u16, max_chars: usize, buf: []u16) []const u16 {
    if (parent.len <= max_chars) return parent;
    if (max_chars == 0 or buf.len == 0) return &.{};
    const cap = @min(max_chars, buf.len);
    if (cap <= 3) {
        const take = @min(parent.len, cap);
        @memcpy(buf[0..take], parent[parent.len - take ..]);
        return buf[0..take];
    }

    const has_drive = parent.len >= 3 and parent[1] == ':' and (parent[2] == '\\' or parent[2] == '/');
    if (has_drive and cap >= 6) {
        // Format: "C:\…\tail"
        const avail_tail = cap - 4; // X:\…
        if (tailSegments(parent[3..], avail_tail)) |tail| {
            buf[0] = parent[0];
            buf[1] = ':';
            buf[2] = '\\';
            buf[3] = 0x2026;
            @memcpy(buf[4..][0..tail.len], tail);
            return buf[0 .. 4 + tail.len];
        }
    }

    if (tailSegments(parent, cap - 1)) |tail| {
        buf[0] = 0x2026;
        @memcpy(buf[1..][0..tail.len], tail);
        return buf[0 .. 1 + tail.len];
    }

    const take = cap - 1;
    buf[0] = 0x2026;
    @memcpy(buf[1..][0..take], parent[parent.len - take ..]);
    return buf[0 .. 1 + take];
}

fn tailSegments(path: []const u16, budget: usize) ?[]const u16 {
    if (budget < 2) return null;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '\\' or path[i] == '/') {
            const tail = path[i..];
            if (tail.len <= budget and tail.len > 1) return tail;
        }
    }
    return null;
}

fn trimSlash(p: []const u16) []const u16 {
    var s = p;
    while (s.len > 3 and (s[s.len - 1] == '\\' or s[s.len - 1] == '/')) s = s[0 .. s.len - 1];
    if (s.len == 2 and s[1] == ':') return p[0..@min(p.len, 3)];
    return s;
}

fn fold(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else if (c == '/') '\\' else c;
}

fn eqlFold(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (fold(x) != fold(y)) return false;
    return true;
}

// ---------------------------------------------------------------- UI: Popover & Welcome State

const pop_header_h: f32 = 34;
const section_h: f32 = 24;
const row_h: f32 = 42;
const pop_pad_y: f32 = 6;
const sb_w: f32 = 10;

pub const PopHit = union(enum) {
    clear,
    item: ItemRef,

    pub fn eql(a: ?PopHit, b: ?PopHit) bool {
        if (a == null or b == null) return a == null and b == null;
        return switch (a.?) {
            .clear => b.? == .clear,
            .item => |ia| b.? == .item and ItemRef.eql(ia, b.?.item),
        };
    }
};

pub const Ui = struct {
    fmt_title: ?*d2d.TextFormat = null,
    fmt_name: ?*d2d.TextFormat = null,
    fmt_sub: ?*d2d.TextFormat = null,
    fmt_sec: ?*d2d.TextFormat = null,
    fmt_icon: ?*d2d.TextFormat = null,
    fmt_hero: ?*d2d.TextFormat = null,
    icons: [2]?*d2d.TextLayout = @splat(null), // folder, file

    // Popover state
    open: bool = false,
    scroll: f32 = 0,
    hover: ?PopHit = null,
    sel: ?ItemRef = null,

    // Welcome view state
    welcome_scroll: f32 = 0,
    welcome_hover: ?ItemRef = null,
    welcome_sel: ?ItemRef = null,

    pub fn init(u: *Ui, dw: *d2d.DWriteFactory) void {
        u.fmt_title = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_SEMIBOLD, d2d.FONT_STYLE_NORMAL, 13.5);
        u.fmt_name = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 13.5);
        u.fmt_sub = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 11.5);
        u.fmt_sec = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_SEMIBOLD, d2d.FONT_STYLE_NORMAL, 11.0);
        u.fmt_hero = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_SEMIBOLD, d2d.FONT_STYLE_NORMAL, 24.0);
        inline for (.{ u.fmt_title, u.fmt_name, u.fmt_sub, u.fmt_sec }) |mf| {
            if (mf) |f| f.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
        }
        u.fmt_icon = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 14);
        if (u.fmt_icon) |fi| {
            fi.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
            u.icons[0] = dw.createTextLayout(L("\u{F12B}"), fi, 22); // Folder
            u.icons[1] = dw.createTextLayout(L("\u{E7C3}"), fi, 22); // File
        }
    }

    pub fn contentHeight(folders: *const List, files: *const List) f32 {
        const nf = folders.items.items.len;
        const nd = files.items.items.len;
        if (nf == 0 and nd == 0) return 56;
        var h: f32 = pop_pad_y;
        if (nf > 0) h += section_h + @as(f32, @floatFromInt(nf)) * row_h + 4;
        if (nd > 0) h += section_h + @as(f32, @floatFromInt(nd)) * row_h + 4;
        return h + pop_pad_y;
    }

    pub fn popoverRect(client_w: f32, client_h: f32, anchor_left: f32, top_y: f32, folders: *const List, files: *const List) d2d.RectF {
        const w_pop = @min(@as(f32, 380), @max(@as(f32, 220), client_w - 16));
        const left = std.math.clamp(anchor_left, 8, @max(8, client_w - w_pop - 8));
        const max_h = @max(@as(f32, 120), @min(@as(f32, 460), client_h - top_y - 12));
        const want_h = pop_header_h + contentHeight(folders, files);
        const h_pop = @min(max_h, @max(@as(f32, 92), want_h));
        return .{ .left = left, .top = top_y, .right = left + w_pop, .bottom = top_y + h_pop };
    }

    fn clearBtnRect(r: d2d.RectF) d2d.RectF {
        return .{ .left = r.right - 56, .top = r.top + 5, .right = r.right - 8, .bottom = r.top + pop_header_h - 5 };
    }

    pub fn clampScroll(u: *Ui, r: d2d.RectF, folders: *const List, files: *const List) void {
        const body_h = @max(1, (r.bottom - r.top) - pop_header_h);
        const ch = contentHeight(folders, files);
        u.scroll = std.math.clamp(u.scroll, 0, @max(0, ch - body_h));
    }

    pub fn hitPopover(u: *const Ui, r: d2d.RectF, folders: *const List, files: *const List, x: f32, y: f32) ?PopHit {
        if (x < r.left or x >= r.right or y < r.top or y >= r.bottom) return null;
        if (y < r.top + pop_header_h) {
            if (folders.items.items.len > 0 or files.items.items.len > 0) {
                const cb = clearBtnRect(r);
                if (x >= cb.left and x < cb.right and y >= cb.top and y < cb.bottom) return .clear;
            }
            return null;
        }
        const ly = (y - (r.top + pop_header_h)) + u.scroll;
        if (hitSectionList(folders, files, ly)) |ref| return .{ .item = ref };
        return null;
    }

    fn hitSectionList(folders: *const List, files: *const List, ly: f32) ?ItemRef {
        if (ly < 0) return null;
        var cur: f32 = pop_pad_y;
        const nf = folders.items.items.len;
        const nd = files.items.items.len;
        if (nf > 0) {
            cur += section_h;
            const end = cur + @as(f32, @floatFromInt(nf)) * row_h;
            if (ly >= cur and ly < end) {
                const idx: usize = @intFromFloat((ly - cur) / row_h);
                if (idx < nf) return .{ .kind = .folder, .index = idx };
            }
            cur = end + 4;
        }
        if (nd > 0) {
            cur += section_h;
            const end = cur + @as(f32, @floatFromInt(nd)) * row_h;
            if (ly >= cur and ly < end) {
                const idx: usize = @intFromFloat((ly - cur) / row_h);
                if (idx < nd) return .{ .kind = .file, .index = idx };
            }
        }
        return null;
    }

    fn itemOffsetY(folders: *const List, ref: ItemRef) f32 {
        var cur: f32 = pop_pad_y;
        const nf = folders.items.items.len;
        if (ref.kind == .folder) {
            return cur + section_h + @as(f32, @floatFromInt(ref.index)) * row_h;
        }
        if (nf > 0) cur += section_h + @as(f32, @floatFromInt(nf)) * row_h + 4;
        return cur + section_h + @as(f32, @floatFromInt(ref.index)) * row_h;
    }

    pub fn moveSelection(u: *Ui, folders: *const List, files: *const List, dir: i32, pop_rect: ?d2d.RectF, is_welcome: bool) void {
        var refs: [max_entries * 2]ItemRef = undefined;
        var count: usize = 0;
        for (folders.items.items, 0..) |e, i| {
            if (e.exists) {
                refs[count] = .{ .kind = .folder, .index = i };
                count += 1;
            }
        }
        for (files.items.items, 0..) |e, i| {
            if (e.exists) {
                refs[count] = .{ .kind = .file, .index = i };
                count += 1;
            }
        }
        // If all items are missing, still allow navigating across them so Enter reports/cleans up cleanly.
        if (count == 0) {
            for (0..folders.items.items.len) |i| {
                refs[count] = .{ .kind = .folder, .index = i };
                count += 1;
            }
            for (0..files.items.items.len) |i| {
                refs[count] = .{ .kind = .file, .index = i };
                count += 1;
            }
        }
        if (count == 0) return;

        const cur_ptr = if (is_welcome) &u.welcome_sel else &u.sel;
        var next_idx: usize = if (dir >= 0) 0 else count - 1;
        if (cur_ptr.*) |cur| {
            for (refs[0..count], 0..) |r, k| {
                if (ItemRef.eql(r, cur)) {
                    const ni = @as(isize, @intCast(k)) + dir;
                    next_idx = @intCast(std.math.clamp(ni, 0, @as(isize, @intCast(count - 1))));
                    break;
                }
            }
        }
        cur_ptr.* = refs[next_idx];
        if (!is_welcome) if (pop_rect) |r| {
            const body_h = @max(1, (r.bottom - r.top) - pop_header_h);
            const iy = itemOffsetY(folders, refs[next_idx]);
            if (iy < u.scroll + 4) u.scroll = @max(0, iy - 4);
            if (iy + row_h > u.scroll + body_h - 4) u.scroll = iy + row_h - body_h + 4;
            u.clampScroll(r, folders, files);
        };
    }

    pub fn paintPopover(u: *Ui, rt: *d2d.HwndRenderTarget, res: *const view.Res, r: d2d.RectF, folders: *const List, files: *const List) void {
        u.clampScroll(r, folders, files);

        // Soft drop shadow
        if (res.scratch) |sb| {
            const fg = res.palette.get(.text);
            for ([_]struct { d: f32, a: f32 }{
                .{ .d = 6, .a = 0.04 },
                .{ .d = 3, .a = 0.06 },
                .{ .d = 1, .a = 0.09 },
            }) |s| {
                sb.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = s.a });
                rt.fillRoundedRect(.{
                    .left = r.left - s.d * 0.4,
                    .top = r.top + s.d * 0.5,
                    .right = r.right + s.d * 0.4,
                    .bottom = r.bottom + s.d,
                }, 8 + s.d * 0.3, sb);
            }
        }

        rt.fillRoundedRect(r, 8, res.brush(.code_bg));
        rt.drawRoundedRect(r, 8, res.brush(.rule), 1);

        // Header
        if (u.fmt_title) |ft| if (res.dw.createTextLayout(L("Recent"), ft, 160)) |tl| {
            defer d2d.release(tl);
            rt.drawText(r.left + 14, r.top + (pop_header_h - tl.metrics().height) / 2, tl, res.brush(.text));
        };
        if (folders.items.items.len > 0 or files.items.items.len > 0) {
            const cb = clearBtnRect(r);
            const hov = PopHit.eql(u.hover, .clear);
            if (hov) rt.fillRoundedRect(cb, 4, res.brush(.inline_bg));
            if (u.fmt_sub) |fs| if (res.dw.createTextLayout(L("Clear"), fs, cb.right - cb.left)) |tl| {
                defer d2d.release(tl);
                tl.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
                rt.drawText(cb.left, cb.top + (cb.bottom - cb.top - tl.metrics().height) / 2, tl, res.brush(if (hov) .text else .muted));
            };
        } else if (u.fmt_sub) |fs| if (res.dw.createTextLayout(L("Ctrl+R"), fs, 80)) |tl| {
            defer d2d.release(tl);
            tl.setAlignment(d2d.TEXT_ALIGNMENT_TRAILING);
            rt.drawText(r.right - 94, r.top + (pop_header_h - tl.metrics().height) / 2, tl, res.brush(.muted));
        };
        rt.fillRect(.{ .left = r.left + 1, .top = r.top + pop_header_h - 1, .right = r.right - 1, .bottom = r.top + pop_header_h }, res.brush(.rule));

        // Body
        const body_top = r.top + pop_header_h;
        const body_h = @max(1, r.bottom - body_top);
        const ch = contentHeight(folders, files);
        rt.pushClip(.{ .left = r.left + 1, .top = body_top, .right = r.right - 1, .bottom = r.bottom - 1 });
        defer rt.popClip();

        if (folders.items.items.len == 0 and files.items.items.len == 0) {
            if (u.fmt_name) |fnm| if (res.dw.createTextLayout(L("No recent folders or files yet"), fnm, r.right - r.left - 28)) |tl| {
                defer d2d.release(tl);
                rt.drawText(r.left + 14, body_top + 16, tl, res.brush(.muted));
            };
            return;
        }

        const list_w = r.right - r.left - (if (ch > body_h) sb_w else @as(f32, 0));
        u.paintSectionList(rt, res, r.left, body_top, list_w, body_h, u.scroll, folders, files, false);

        if (ch > body_h) {
            paintMiniScrollbar(rt, res, r.right - sb_w - 2, body_top + 4, sb_w - 2, body_h - 8, ch, body_h, u.scroll);
        }
    }

    fn paintSectionList(
        u: *const Ui,
        rt: *d2d.HwndRenderTarget,
        res: *const view.Res,
        x0: f32,
        y0: f32,
        w_area: f32,
        view_h: f32,
        scroll: f32,
        folders: *const List,
        files: *const List,
        is_welcome: bool,
    ) void {
        var cur: f32 = pop_pad_y;
        const sections = [_]struct { kind: ItemKind, label: []const u16, list: *const List }{
            .{ .kind = .folder, .label = L("RECENT FOLDERS"), .list = folders },
            .{ .kind = .file, .label = L("RECENT FILES"), .list = files },
        };
        for (sections) |sec| {
            if (sec.list.items.items.len == 0) continue;
            const sy = y0 + cur - scroll;
            if (sy + section_h >= y0 and sy <= y0 + view_h) {
                if (u.fmt_sec) |fs| if (res.dw.createTextLayout(sec.label, fs, @max(40, w_area - 28))) |tl| {
                    defer d2d.release(tl);
                    rt.drawText(x0 + 14, sy + (section_h - tl.metrics().height) / 2, tl, res.brush(.muted));
                };
            }
            cur += section_h;
            for (sec.list.items.items, 0..) |entry, idx| {
                const ry = y0 + cur - scroll;
                cur += row_h;
                if (ry + row_h < y0 or ry > y0 + view_h) continue;
                const ref: ItemRef = .{ .kind = sec.kind, .index = idx };
                const is_sel = if (is_welcome) ItemRef.eql(u.welcome_sel, ref) else ItemRef.eql(u.sel, ref);
                const is_hov = if (is_welcome) ItemRef.eql(u.welcome_hover, ref) else PopHit.eql(u.hover, .{ .item = ref });
                const rr: d2d.RectF = .{ .left = x0 + 6, .top = ry, .right = x0 + w_area - 6, .bottom = ry + row_h };
                if (is_sel or is_hov) rt.fillRoundedRect(rr, 5, res.brush(.inline_bg));
                if (is_sel) rt.fillRoundedRect(.{ .left = x0 + 6, .top = ry + 6, .right = x0 + 9, .bottom = ry + row_h - 6 }, 1.5, res.brush(.link));

                const icon_idx: usize = if (sec.kind == .folder) 0 else 1;
                if (u.icons[icon_idx]) |ic| {
                    const ink: theme.Ink = if (!entry.exists) .rule else if (sec.kind == .folder) .link else .muted;
                    rt.drawText(x0 + 12, ry + (row_h - ic.metrics().height) / 2, ic, res.brush(ink));
                }

                const parts = splitDisplay(entry.path);
                const tx = x0 + 40;
                const tw = @max(40, w_area - 52);
                const name_ink: theme.Ink = if (entry.exists) .text else .muted;
                if (u.fmt_name) |fnm| if (res.dw.createTextLayout(parts.name, fnm, tw)) |tl| {
                    defer d2d.release(tl);
                    rt.pushClip(.{ .left = tx, .top = ry, .right = x0 + w_area - 10, .bottom = ry + row_h });
                    const ny = if (parts.parent.len == 0 and entry.exists) ry + (row_h - tl.metrics().height) / 2 else ry + 3;
                    rt.drawText(tx, ny, tl, res.brush(name_ink));
                    rt.popClip();
                };
                if (parts.parent.len > 0 or !entry.exists) {
                    var trunc_buf: [128]u16 = undefined;
                    var sub_buf: [144]u16 = undefined;
                    const max_chars: usize = @intFromFloat(@max(16, tw / 6.3));
                    const parent_disp = truncateParent(parts.parent, max_chars, &trunc_buf);
                    const sub_slice: []const u16 = if (!entry.exists) blk: {
                        const miss = L("missing");
                        if (parent_disp.len == 0) break :blk miss;
                        const sep = L("  \u{00B7}  ");
                        const take = @min(parent_disp.len, sub_buf.len - sep.len - miss.len);
                        @memcpy(sub_buf[0..take], parent_disp[0..take]);
                        @memcpy(sub_buf[take..][0..sep.len], sep);
                        @memcpy(sub_buf[take + sep.len ..][0..miss.len], miss);
                        break :blk sub_buf[0 .. take + sep.len + miss.len];
                    } else parent_disp;
                    if (u.fmt_sub) |fs| if (res.dw.createTextLayout(sub_slice, fs, tw)) |tl| {
                        defer d2d.release(tl);
                        rt.pushClip(.{ .left = tx, .top = ry, .right = x0 + w_area - 10, .bottom = ry + row_h });
                        rt.drawText(tx, ry + 22, tl, res.brush(if (entry.exists) .muted else .rule));
                        rt.popClip();
                    };
                }
            }
            cur += 4;
        }
    }

    // --- Empty / Welcome state in the main area

    fn welcomeLayout(client_w: f32, top_y: f32) struct { x: f32, w: f32, list_y: f32 } {
        const w_col = @min(@as(f32, 560), @max(@as(f32, 220), client_w - 2 * theme.margin));
        const x = @max(theme.margin, (client_w - w_col) / 2);
        return .{ .x = x, .w = w_col, .list_y = top_y + 92 };
    }

    pub fn clampWelcomeScroll(u: *Ui, client_h: f32, top_y: f32, folders: *const List, files: *const List) void {
        const list_top = top_y + 92;
        const avail_h = @max(1, client_h - list_top - 16);
        const ch = contentHeight(folders, files);
        u.welcome_scroll = std.math.clamp(u.welcome_scroll, 0, @max(0, ch - avail_h));
    }

    pub fn hitWelcome(u: *const Ui, client_w: f32, client_h: f32, top_y: f32, folders: *const List, files: *const List, x: f32, y: f32) ?ItemRef {
        if (folders.items.items.len == 0 and files.items.items.len == 0) return null;
        const wl = welcomeLayout(client_w, top_y);
        if (x < wl.x or x >= wl.x + wl.w or y < wl.list_y or y >= client_h - 12) return null;
        return hitSectionList(folders, files, (y - wl.list_y) + u.welcome_scroll);
    }

    pub fn paintWelcome(u: *Ui, rt: *d2d.HwndRenderTarget, res: *const view.Res, client_w: f32, client_h: f32, top_y: f32, folders: *const List, files: *const List) void {
        const wl = welcomeLayout(client_w, top_y);
        if (u.fmt_hero) |fh| if (res.dw.createTextLayout(L("mdview"), fh, wl.w)) |tl| {
            defer d2d.release(tl);
            rt.drawText(wl.x + 6, top_y + 18, tl, res.brush(.heading));
        };
        const sub_msg = if (folders.items.items.len > 0 or files.items.items.len > 0)
            L("Drop a Markdown file or folder here, or pick a recent item (Ctrl+R).")
        else
            L("Drop a Markdown file or a folder here.\nRun  mdview.exe --register  to add mdview to Explorer's \"Open with\" menus.");
        if (res.body) |fb| if (res.dw.createTextLayout(sub_msg, fb, wl.w - 12)) |tl| {
            defer d2d.release(tl);
            rt.drawText(wl.x + 6, top_y + 52, tl, res.brush(.muted));
        };

        if (folders.items.items.len == 0 and files.items.items.len == 0) return;

        u.clampWelcomeScroll(client_h, top_y, folders, files);
        const avail_h = @max(1, client_h - wl.list_y - 16);
        const ch = contentHeight(folders, files);
        const list_r: d2d.RectF = .{ .left = wl.x, .top = wl.list_y, .right = wl.x + wl.w, .bottom = @min(client_h - 12, wl.list_y + ch + 4) };
        rt.fillRoundedRect(list_r, 8, res.brush(.code_bg));
        rt.drawRoundedRect(list_r, 8, res.brush(.rule), 1);

        rt.pushClip(.{ .left = list_r.left + 1, .top = list_r.top + 1, .right = list_r.right - 1, .bottom = list_r.bottom - 1 });
        defer rt.popClip();
        const inner_w = wl.w - (if (ch > avail_h) sb_w else @as(f32, 0));
        u.paintSectionList(rt, res, wl.x, wl.list_y, inner_w, avail_h, u.welcome_scroll, folders, files, true);
        if (ch > avail_h) {
            paintMiniScrollbar(rt, res, list_r.right - sb_w - 2, list_r.top + 6, sb_w - 2, (list_r.bottom - list_r.top) - 12, ch, avail_h, u.welcome_scroll);
        }
    }
};

fn paintMiniScrollbar(rt: *d2d.HwndRenderTarget, res: *const view.Res, x: f32, y: f32, width: f32, track_h: f32, content_h: f32, view_h: f32, scroll: f32) void {
    if (content_h <= view_h or track_h <= 12) return;
    const thumb_h = std.math.clamp(track_h * (view_h / content_h), @min(24.0, track_h), track_h);
    const travel = @max(0, track_h - thumb_h);
    const max_s = @max(1, content_h - view_h);
    const frac = std.math.clamp(scroll / max_s, 0, 1);
    const ty = y + travel * frac;
    const tw: f32 = @min(6, width);
    const tx = x + (width - tw) / 2;
    if (res.scratch) |sb| {
        const fg = res.palette.get(.text);
        sb.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 0.28 });
        rt.fillRoundedRect(.{ .left = tx, .top = ty, .right = tx + tw, .bottom = ty + thumb_h }, tw / 2, sb);
    }
}

test "MRU deduplication, case insensitivity, slash trimming, and capping" {
    const gpa = std.testing.allocator;
    var list: List = .{};
    defer list.deinit(gpa);

    try std.testing.expect(list.record(gpa, L("C:\\Notes\\alpha.md")));
    try std.testing.expect(list.record(gpa, L("C:\\Notes\\beta.md")));
    // Recording same path in different case moves it to front without duplicating.
    try std.testing.expect(list.record(gpa, L("c:/notes/ALPHA.md")));
    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
    try std.testing.expectEqualSlices(u16, L("c:/notes/ALPHA.md"), list.items.items[0].path);

    // Recording same front item again returns false.
    try std.testing.expect(!list.record(gpa, L("c:/notes/ALPHA.md")));

    // Trailing slash normalized for folders, while drive root kept.
    try std.testing.expect(list.record(gpa, L("C:\\Folder\\")));
    try std.testing.expectEqualSlices(u16, L("C:\\Folder"), list.items.items[0].path);
    try std.testing.expect(list.record(gpa, L("C:\\")));
    try std.testing.expectEqualSlices(u16, L("C:\\"), list.items.items[0].path);

    // Cap at max_entries (12).
    var buf: [64]u16 = undefined;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const prefix = L("C:\\dir\\item");
        @memcpy(buf[0..prefix.len], prefix);
        buf[prefix.len] = @intCast('A' + i);
        _ = list.record(gpa, buf[0 .. prefix.len + 1]);
    }
    try std.testing.expectEqual(max_entries, list.items.items.len);
    try std.testing.expectEqualSlices(u16, L("C:\\dir\\itemT"), list.items.items[0].path);
}

test "MRU encode and decode round-trip with dedup and cap" {
    const gpa = std.testing.allocator;
    var src: List = .{};
    defer src.deinit(gpa);
    _ = src.record(gpa, L("C:\\a\\one.md"));
    _ = src.record(gpa, L("C:\\b\\two.md"));
    const encoded = try src.encode(gpa);
    defer gpa.free(encoded);

    var dst: List = .{};
    defer dst.deinit(gpa);
    try dst.decode(gpa, encoded);
    try std.testing.expectEqual(@as(usize, 2), dst.items.items.len);
    try std.testing.expectEqualSlices(u16, L("C:\\b\\two.md"), dst.items.items[0].path);
    try std.testing.expectEqualSlices(u16, L("C:\\a\\one.md"), dst.items.items[1].path);

    // Decode handles duplicate case variants, CRLF, and empty lines.
    try dst.decode(gpa, L("C:\\x\\a.md\r\n\r\nC:\\X\\A.MD\nC:\\y\\b.md\\"));
    try std.testing.expectEqual(@as(usize, 2), dst.items.items.len);
    try std.testing.expectEqualSlices(u16, L("C:\\x\\a.md"), dst.items.items[0].path);
    try std.testing.expectEqualSlices(u16, L("C:\\y\\b.md"), dst.items.items[1].path);
}

test "MRU display split and parent truncation" {
    const p1 = splitDisplay(L("C:\\Users\\alice\\notes\\guide.md"));
    try std.testing.expectEqualSlices(u16, L("guide.md"), p1.name);
    try std.testing.expectEqualSlices(u16, L("C:\\Users\\alice\\notes"), p1.parent);

    const p2 = splitDisplay(L("C:\\notes\\"));
    try std.testing.expectEqualSlices(u16, L("notes"), p2.name);
    try std.testing.expectEqualSlices(u16, L("C:\\"), p2.parent);

    const p3 = splitDisplay(L("C:\\"));
    try std.testing.expectEqualSlices(u16, L("C:\\"), p3.name);
    try std.testing.expectEqual(@as(usize, 0), p3.parent.len);

    var buf: [64]u16 = undefined;
    const t = truncateParent(L("C:\\Users\\alice\\Documents\\vault\\chapter1"), 24, &buf);
    try std.testing.expect(t.len <= 24);
    try std.testing.expectEqualSlices(u16, L("C:\\\u{2026}\\vault\\chapter1"), t);
}

test "MRU popover and welcome hit-testing and keyboard navigation" {
    const gpa = std.testing.allocator;
    var folders: List = .{};
    defer folders.deinit(gpa);
    var files: List = .{};
    defer files.deinit(gpa);

    _ = folders.record(gpa, L("C:\\Notes"));
    _ = files.record(gpa, L("C:\\Notes\\missing.md"));
    _ = files.record(gpa, L("C:\\Notes\\readme.md"));
    files.items.items[1].exists = false; // simulate missing entry at index 1

    var ui: Ui = .{};
    const r = Ui.popoverRect(800, 600, 140, 40, &folders, &files);
    try std.testing.expect(r.left >= 8 and r.right <= 792);

    // Hit Clear button
    try std.testing.expect(PopHit.eql(ui.hitPopover(r, &folders, &files, r.right - 20, r.top + 12), .clear));
    // Hit folder item 0
    const folder_y = r.top + pop_header_h + pop_pad_y + section_h + 10;
    try std.testing.expect(PopHit.eql(ui.hitPopover(r, &folders, &files, r.left + 20, folder_y), .{ .item = .{ .kind = .folder, .index = 0 } }));

    // Keyboard navigation skips missing entry (index 1) and lands only on existing folder 0 & file 0.
    ui.moveSelection(&folders, &files, 1, r, false);
    try std.testing.expect(ItemRef.eql(ui.sel, .{ .kind = .folder, .index = 0 }));
    ui.moveSelection(&folders, &files, 1, r, false);
    try std.testing.expect(ItemRef.eql(ui.sel, .{ .kind = .file, .index = 0 }));
    ui.moveSelection(&folders, &files, 1, r, false);
    try std.testing.expect(ItemRef.eql(ui.sel, .{ .kind = .file, .index = 0 }));

    // Welcome view hit-testing
    const wh = ui.hitWelcome(800, 600, 36, &folders, &files, 400, 36 + 92 + pop_pad_y + section_h + 10);
    try std.testing.expect(ItemRef.eql(wh, .{ .kind = .folder, .index = 0 }));
}
