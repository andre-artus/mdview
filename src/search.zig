//! Full-text search across the opened folder: pure UTF-8/UTF-16 search & snippet engine,
//! cancellable background worker thread (generation counter + WM_APP notification), and
//! Direct2D Search sidebar panel.

const std = @import("std");
const d2d = @import("d2d.zig");
const w = @import("win32.zig");
const view = @import("view.zig");
const theme = @import("theme.zig");
const L = w.L;

/// Posted to the main window when a background search finishes; lParam is *ResultBatch.
pub const WM_SEARCH = w.WM_APP + 2;

const gpa = std.heap.smp_allocator;

pub const input_h: f32 = 36;
pub const summary_h: f32 = 22;
pub const head_h: f32 = input_h + summary_h;
const file_row_h: f32 = 26;
const hit_row_h: f32 = 24;
const sb_w: f32 = 10;

pub const Options = struct {
    max_file_bytes: usize = 16 * 1024 * 1024,
    max_hits_per_file: usize = 50,
    max_total_hits: usize = 2000,
    max_files: usize = 500,
};

pub const Target = struct {
    path: [:0]const u16,
    rel: []const u16,
};

pub const HitItem = struct {
    line: u32,
    byte_offset: u32,
    snippet: []u16, // UTF-16LE trimmed 1-line snippet (owned by gpa)
    hl_start: u32, // UTF-16 code unit offset in `snippet`
    hl_len: u32, // UTF-16 code unit length
    layout: ?*d2d.TextLayout = null,

    fn deinit(self: *HitItem, alloc: std.mem.Allocator) void {
        if (self.layout) |l| d2d.release(l);
        alloc.free(self.snippet);
    }
};

pub const FileGroup = struct {
    path: [:0]u16,
    rel: []u16,
    total_matches: usize,
    hits: []HitItem,
    header_layout: ?*d2d.TextLayout = null,
    count_layout: ?*d2d.TextLayout = null,

    fn deinit(self: *FileGroup, alloc: std.mem.Allocator) void {
        if (self.header_layout) |l| d2d.release(l);
        if (self.count_layout) |l| d2d.release(l);
        for (self.hits) |*h| h.deinit(alloc);
        if (self.hits.len > 0) alloc.free(self.hits);
        alloc.free(self.path);
        alloc.free(self.rel);
    }
};

pub const ResultBatch = struct {
    gen: u64,
    groups: []FileGroup,
    total_matches: usize,
    truncated: bool,

    pub fn deinit(self: *ResultBatch, alloc: std.mem.Allocator) void {
        for (self.groups) |*g| g.deinit(alloc);
        if (self.groups.len > 0) alloc.free(self.groups);
        alloc.destroy(self);
    }
};

// ---------------------------------------------------------------- pure search & snippet engine

pub const DecodedBytes = struct {
    text: []const u8,
    owned: ?[]u8 = null,

    pub fn deinit(self: *DecodedBytes, alloc: std.mem.Allocator) void {
        if (self.owned) |o| alloc.free(o);
    }
};

/// Checks for binary content (NUL bytes) or converts UTF-16 LE/BE BOM buffers to UTF-8.
/// Returns null if `raw` appears to be binary.
pub fn decodeFileBytes(alloc: std.mem.Allocator, raw: []const u8) !?DecodedBytes {
    if (raw.len >= 2 and raw[0] == 0xFF and raw[1] == 0xFE) {
        return .{ .text = "", .owned = try utf16BomToUtf8(alloc, raw[2..], false) };
    }
    if (raw.len >= 2 and raw[0] == 0xFE and raw[1] == 0xFF) {
        return .{ .text = "", .owned = try utf16BomToUtf8(alloc, raw[2..], true) };
    }
    const probe = raw[0..@min(raw.len, 4096)];
    if (std.mem.indexOfScalar(u8, probe, 0) != null) return null;
    // Also strip UTF-8 BOM if present at byte 0? Keep offsets exact for doc.zig SourceSpan!
    return .{ .text = raw, .owned = null };
}

fn utf16BomToUtf8(alloc: std.mem.Allocator, bytes: []const u8, big_endian: bool) ![]u8 {
    const nunits = bytes.len / 2;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, nunits);
    var i: usize = 0;
    while (i < nunits) : (i += 1) {
        const u = readU16(bytes[i * 2 ..][0..2], big_endian);
        var cp: u21 = 0xFFFD;
        if (u >= 0xD800 and u <= 0xDBFF) {
            if (i + 1 < nunits) {
                const lo = readU16(bytes[(i + 1) * 2 ..][0..2], big_endian);
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    cp = 0x10000 + ((@as(u21, u - 0xD800) << 10) | @as(u21, lo - 0xDC00));
                    i += 1;
                }
            }
        } else if (u < 0xDC00 or u > 0xDFFF) {
            cp = u;
        }
        var enc: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &enc) catch 0;
        try out.appendSlice(alloc, enc[0..len]);
    }
    return out.toOwnedSlice(alloc);
}

fn readU16(pair: *const [2]u8, big_endian: bool) u16 {
    return if (big_endian) std.mem.readInt(u16, pair, .big) else std.mem.readInt(u16, pair, .little);
}

inline fn foldByte(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// Case-insensitive (ASCII-folded) substring search inside `haystack[start..]`.
pub fn findFoldAscii(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len == 0 or start + needle.len > haystack.len) return null;
    const f0 = foldByte(needle[0]);
    var i = start;
    const end = haystack.len - needle.len;
    while (i <= end) : (i += 1) {
        if (foldByte(haystack[i]) != f0) continue;
        var k: usize = 1;
        while (k < needle.len and foldByte(haystack[i + k]) == foldByte(needle[k])) : (k += 1) {}
        if (k == needle.len) return i;
    }
    return null;
}

pub const SnippetResult = struct {
    text: []u16,
    hl_start: u32,
    hl_len: u32,
};

fn utf8CharFloor(s: []const u8, idx: usize) usize {
    var i = @min(idx, s.len);
    if (i == s.len) return s.len;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

fn utf8CharCeil(s: []const u8, idx: usize) usize {
    var i = @min(idx, s.len);
    while (i < s.len and (s[i] & 0xC0) == 0x80) : (i += 1) {}
    return i;
}

/// Builds a compact 1-line UTF-16 snippet around `[match_start, match_start + match_len)` inside `raw_line`,
/// trimming indentation, normalizing tabs, adding `…` when windowed, and tracking exact UTF-16 highlight bounds.
pub fn makeSnippet(alloc: std.mem.Allocator, raw_line: []const u8, match_start: usize, match_len: usize) !SnippetResult {
    var lead: usize = 0;
    while (lead < match_start and (raw_line[lead] == ' ' or raw_line[lead] == '\t')) : (lead += 1) {}
    var trail: usize = raw_line.len;
    while (trail > match_start + match_len and (raw_line[trail - 1] == ' ' or raw_line[trail - 1] == '\t' or raw_line[trail - 1] == '\r')) : (trail -= 1) {}

    const line = raw_line[lead..trail];
    const m_start = match_start - lead;
    const m_end = m_start + match_len;

    const max_bytes: usize = 92;
    var win_start: usize = 0;
    var win_end: usize = line.len;
    if (line.len > max_bytes) {
        if (m_start > 28) {
            win_start = utf8CharFloor(line, m_start - 22);
            // Nudge to a word boundary if one is right nearby without crowding the match.
            var probe = win_start;
            const limit = @min(m_start, win_start + 8);
            while (probe < limit) : (probe += 1) {
                if (line[probe] == ' ' or line[probe] == '\t') {
                    if (probe + 1 <= m_start) win_start = probe + 1;
                    break;
                }
            }
        }
        const target_end = @max(m_end + 16, win_start + max_bytes - 4);
        win_end = utf8CharFloor(line, @min(line.len, target_end));
        if (win_end < @min(line.len, m_end)) {
            win_end = utf8CharCeil(line, @min(line.len, m_end));
        }
    }

    const hl_u8_start = @max(win_start, @min(m_start, win_end));
    const hl_u8_end = @max(hl_u8_start, @min(m_end, win_end));

    var u8_before: std.ArrayList(u8) = .empty;
    defer u8_before.deinit(alloc);
    var u8_match: std.ArrayList(u8) = .empty;
    defer u8_match.deinit(alloc);
    var u8_after: std.ArrayList(u8) = .empty;
    defer u8_after.deinit(alloc);

    if (win_start > 0) try u8_before.appendSlice(alloc, "\xE2\x80\xA6");
    try appendSanitized(&u8_before, alloc, line[win_start..hl_u8_start]);
    try appendSanitized(&u8_match, alloc, line[hl_u8_start..hl_u8_end]);
    try appendSanitized(&u8_after, alloc, line[hl_u8_end..win_end]);
    if (win_end < line.len) try u8_after.appendSlice(alloc, "\xE2\x80\xA6");

    var u16_out: std.ArrayList(u16) = .empty;
    errdefer u16_out.deinit(alloc);
    try appendUtf8ToUtf16(&u16_out, alloc, u8_before.items);
    const hl_start: u32 = @intCast(u16_out.items.len);
    try appendUtf8ToUtf16(&u16_out, alloc, u8_match.items);
    const hl_len: u32 = @intCast(u16_out.items.len - hl_start);
    try appendUtf8ToUtf16(&u16_out, alloc, u8_after.items);

    return .{
        .text = try u16_out.toOwnedSlice(alloc),
        .hl_start = hl_start,
        .hl_len = hl_len,
    };
}

fn appendSanitized(dst: *std.ArrayList(u8), alloc: std.mem.Allocator, src: []const u8) !void {
    try dst.ensureUnusedCapacity(alloc, src.len);
    for (src) |c| {
        const out_c: u8 = if (c == '\t' or c == '\r' or c == '\n') ' ' else c;
        dst.appendAssumeCapacity(out_c);
    }
}

fn appendUtf8ToUtf16(dst: *std.ArrayList(u16), alloc: std.mem.Allocator, src: []const u8) !void {
    var i: usize = 0;
    while (i < src.len) {
        const b0 = src[i];
        if (b0 < 0x80) {
            try dst.append(alloc, b0);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
            try dst.append(alloc, 0xFFFD);
            i += 1;
            continue;
        };
        if (i + seq_len > src.len) {
            try dst.append(alloc, 0xFFFD);
            break;
        }
        const cp = std.unicode.utf8Decode(src[i..][0..seq_len]) catch {
            try dst.append(alloc, 0xFFFD);
            i += 1;
            continue;
        };
        if (cp <= 0xFFFF) {
            try dst.append(alloc, @intCast(cp));
        } else {
            const v = cp - 0x10000;
            try dst.append(alloc, @intCast(0xD800 + (v >> 10)));
            try dst.append(alloc, @intCast(0xDC00 + (v & 0x3FF)));
        }
        i += seq_len;
    }
}

/// Searches `text` line by line for case-insensitive occurrences of `query`, collecting up to `max_store`
/// snippets while counting `total_in_file`. Checks `cancel_gen` periodically to abort promptly on new queries.
pub fn searchText(
    alloc: std.mem.Allocator,
    text: []const u8,
    query: []const u8,
    max_store: usize,
    cancel_gen: ?*const std.atomic.Value(u64),
    expected_gen: u64,
    total_in_file: *usize,
    out: *std.ArrayList(HitItem),
) !bool {
    total_in_file.* = 0;
    if (query.len == 0 or text.len == 0) return true;

    var line_num: u32 = 1;
    var line_start: usize = 0;
    while (line_start < text.len) {
        if (cancel_gen) |cg| if ((line_num & 255) == 0 and cg.load(.acquire) != expected_gen) return false;
        const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n');
        const line_end = nl orelse text.len;
        const raw_line = text[line_start..line_end];
        const clean_line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r') raw_line[0 .. raw_line.len - 1] else raw_line;

        var pos: usize = 0;
        while (findFoldAscii(clean_line, pos, query)) |found| {
            total_in_file.* += 1;
            if (out.items.len < max_store) {
                const sn = try makeSnippet(alloc, clean_line, found, query.len);
                errdefer alloc.free(sn.text);
                try out.append(alloc, .{
                    .line = line_num,
                    .byte_offset = @intCast(line_start + found),
                    .snippet = sn.text,
                    .hl_start = sn.hl_start,
                    .hl_len = sn.hl_len,
                });
            }
            pos = found + query.len;
        }

        if (nl == null) break;
        line_start = line_end + 1;
        line_num += 1;
    }
    return true;
}

// ---------------------------------------------------------------- background search worker

pub const Worker = struct {
    const SnapshotFile = struct { path: [:0]u16, rel: []u16 };
    const Job = struct {
        gen: u64,
        query_u8: []u8,
        files: []SnapshotFile,

        fn deinit(self: *Job) void {
            for (self.files) |f| {
                gpa.free(f.path);
                gpa.free(f.rel);
            }
            if (self.files.len > 0) gpa.free(self.files);
            gpa.free(self.query_u8);
            gpa.destroy(self);
        }
    };

    generation: std.atomic.Value(u64) = .init(0),
    lock: w.SRWLOCK = .{},
    pending: ?*Job = null,
    event: ?w.HANDLE = null,
    thread: ?w.HANDLE = null,
    target_hwnd: ?w.HWND = null,

    pub fn ensureStarted(self: *Worker, hwnd: w.HWND) void {
        if (self.thread != null) return;
        self.target_hwnd = hwnd;
        self.event = w.CreateEventW(null, w.FALSE, w.FALSE, null) orelse return;
        self.thread = w.CreateThread(null, 0, workerMain, self, 0, null);
    }

    pub fn cancel(self: *Worker) u64 {
        const gen = self.generation.fetchAdd(1, .seq_cst) + 1;
        w.AcquireSRWLockExclusive(&self.lock);
        if (self.pending) |old| {
            self.pending = null;
            w.ReleaseSRWLockExclusive(&self.lock);
            old.deinit();
        } else {
            w.ReleaseSRWLockExclusive(&self.lock);
        }
        return gen;
    }

    pub fn start(self: *Worker, hwnd: w.HWND, targets: []const Target, query_u16: []const u16) u64 {
        self.ensureStarted(hwnd);
        const trimmed = std.mem.trim(u16, query_u16, &.{ ' ', '\t', '\r', '\n' });
        if (trimmed.len == 0 or targets.len == 0) return self.cancel();

        const gen = self.generation.fetchAdd(1, .seq_cst) + 1;
        const q8 = utf16ToUtf8Alloc(gpa, trimmed) catch return gen;
        const files = gpa.alloc(SnapshotFile, targets.len) catch {
            gpa.free(q8);
            return gen;
        };
        var n: usize = 0;
        for (targets) |t| {
            const p = gpa.dupeSentinel(u16, t.path, 0) catch break;
            const r = gpa.dupe(u16, t.rel) catch {
                gpa.free(p);
                break;
            };
            files[n] = .{ .path = p, .rel = r };
            n += 1;
        }
        const used_files = if (n == files.len) files else blk: {
            const shrunk = gpa.realloc(files, n) catch files[0..n];
            break :blk shrunk;
        };
        const job = gpa.create(Job) catch {
            for (used_files) |f| {
                gpa.free(f.path);
                gpa.free(f.rel);
            }
            if (files.len > 0) gpa.free(used_files);
            gpa.free(q8);
            return gen;
        };
        job.* = .{ .gen = gen, .query_u8 = q8, .files = used_files };

        w.AcquireSRWLockExclusive(&self.lock);
        const prev = self.pending;
        self.pending = job;
        w.ReleaseSRWLockExclusive(&self.lock);
        if (prev) |p| p.deinit();
        if (self.event) |ev| _ = w.SetEvent(ev);
        return gen;
    }

    fn takePending(self: *Worker) ?*Job {
        w.AcquireSRWLockExclusive(&self.lock);
        defer w.ReleaseSRWLockExclusive(&self.lock);
        const j = self.pending;
        self.pending = null;
        return j;
    }

    fn workerMain(ctx: ?*anyopaque) callconv(.winapi) u32 {
        const self: *Worker = @ptrCast(@alignCast(ctx orelse return 0));
        while (true) {
            _ = w.WaitForSingleObject(self.event.?, w.INFINITE);
            while (self.takePending()) |job| {
                self.runJob(job);
                job.deinit();
            }
        }
    }

    fn runJob(self: *Worker, job: *const Job) void {
        const opts: Options = .{};
        if (self.generation.load(.acquire) != job.gen) return;

        var groups: std.ArrayList(FileGroup) = .empty;
        var total_hits: usize = 0;
        var stored_hits: usize = 0;
        var truncated = false;

        defer {
            for (groups.items) |*g| g.deinit(gpa);
            groups.deinit(gpa);
        }

        for (job.files) |f| {
            if (self.generation.load(.acquire) != job.gen) return;
            if (stored_hits >= opts.max_total_hits or groups.items.len >= opts.max_files) {
                truncated = true;
                break;
            }
            const raw = readBoundedFile(f.path, opts.max_file_bytes) orelse continue;
            defer gpa.free(raw);

            var dec = (decodeFileBytes(gpa, raw) catch continue) orelse continue;
            defer dec.deinit(gpa);
            const text = if (dec.owned) |o| o else dec.text;

            var file_hits: std.ArrayList(HitItem) = .empty;
            var file_total: usize = 0;
            const budget = @min(opts.max_hits_per_file, opts.max_total_hits - stored_hits);
            const ok = searchText(gpa, text, job.query_u8, budget, &self.generation, job.gen, &file_total, &file_hits) catch {
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            if (!ok) {
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                return;
            }
            if (file_hits.items.len == 0) {
                file_hits.deinit(gpa);
                continue;
            }
            total_hits += file_total;
            stored_hits += file_hits.items.len;

            const path_dup = gpa.dupeSentinel(u16, f.path, 0) catch {
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            const rel_dup = gpa.dupe(u16, f.rel) catch {
                gpa.free(path_dup);
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            const owned_hits = file_hits.toOwnedSlice(gpa) catch {
                gpa.free(path_dup);
                gpa.free(rel_dup);
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            groups.append(gpa, .{
                .path = path_dup,
                .rel = rel_dup,
                .total_matches = file_total,
                .hits = owned_hits,
            }) catch {
                gpa.free(path_dup);
                gpa.free(rel_dup);
                for (owned_hits) |*h| h.deinit(gpa);
                gpa.free(owned_hits);
            };
        }

        if (self.generation.load(.acquire) != job.gen) return;
        const batch = gpa.create(ResultBatch) catch return;
        batch.* = .{
            .gen = job.gen,
            .groups = groups.toOwnedSlice(gpa) catch {
                gpa.destroy(batch);
                return;
            },
            .total_matches = total_hits,
            .truncated = truncated,
        };
        if (self.target_hwnd) |hwnd| {
            if (w.PostMessageW(hwnd, WM_SEARCH, 0, @bitCast(@intFromPtr(batch))) == 0) {
                batch.deinit(gpa);
            }
        } else {
            batch.deinit(gpa);
        }
    }
};

fn readBoundedFile(path: [:0]const u16, max_bytes: usize) ?[]u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, w.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.CloseHandle(h);
    var size: i64 = 0;
    if (w.GetFileSizeEx(h, &size) == 0 or size <= 0 or @as(u64, @intCast(size)) > max_bytes) return null;
    const buf = gpa.alloc(u8, @intCast(size)) catch return null;
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0) {
        gpa.free(buf);
        return null;
    }
    if (got == buf.len) return buf;
    return gpa.realloc(buf, got) catch buf[0..got];
}

fn utf16ToUtf8Alloc(alloc: std.mem.Allocator, src: []const u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.unicode.Utf16LeIterator.init(src);
    while (it.nextCodepoint() catch null) |cp| {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch continue;
        try out.appendSlice(alloc, enc[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------- Search sidebar panel

pub const Row = union(enum) {
    file: usize,
    hit: struct { file: usize, hit: usize },
};

pub const PanelHit = union(enum) {
    input,
    clear,
    row: usize,

    pub fn eql(a: ?PanelHit, b: ?PanelHit) bool {
        if (a == null or b == null) return a == null and b == null;
        return switch (a.?) {
            .input => b.? == .input,
            .clear => b.? == .clear,
            .row => |ra| b.? == .row and b.?.row == ra,
        };
    }
};

pub const SearchPanel = struct {
    dw: *d2d.DWriteFactory = undefined,
    fmt_file: ?*d2d.TextFormat = null,
    fmt_snip: ?*d2d.TextFormat = null,
    fmt_hint: ?*d2d.TextFormat = null,
    icon_search: ?*d2d.TextLayout = null,
    icon_file: ?*d2d.TextLayout = null,
    icon_clear: ?*d2d.TextLayout = null,

    worker: Worker = .{},
    query: [256]u16 = undefined,
    query_len: usize = 0,
    focused: bool = false,
    searching: bool = false,
    active_gen: u64 = 0,

    groups: []FileGroup = &.{},
    rows: std.ArrayList(Row) = .empty,
    total_matches: usize = 0,
    truncated: bool = false,
    scroll: f32 = 0,
    content_h: f32 = 0,
    selected: ?usize = null, // index into `rows`
    hover: ?PanelHit = null,

    pub fn init(sp: *SearchPanel, dw: *d2d.DWriteFactory) void {
        sp.dw = dw;
        sp.fmt_file = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_SEMIBOLD, d2d.FONT_STYLE_NORMAL, 13.0);
        sp.fmt_snip = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 12.5);
        sp.fmt_hint = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 11.5);
        inline for (.{ sp.fmt_file, sp.fmt_snip, sp.fmt_hint }) |mf| {
            if (mf) |f| f.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
        }
        const icon_fmt = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 13) orelse return;
        defer d2d.release(icon_fmt);
        icon_fmt.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
        sp.icon_search = dw.createTextLayout(L("\u{E721}"), icon_fmt, 20);
        sp.icon_file = dw.createTextLayout(L("\u{E7C3}"), icon_fmt, 20);
        sp.icon_clear = dw.createTextLayout(L("\u{E711}"), icon_fmt, 18);
    }

    pub fn inputBoxRect(width: f32) d2d.RectF {
        return .{ .left = 8, .top = 5, .right = width - 8, .bottom = input_h - 5 };
    }

    pub fn clearBtnRect(width: f32) d2d.RectF {
        return .{ .left = width - 30, .top = 6, .right = width - 9, .bottom = input_h - 6 };
    }

    pub fn releaseLayouts(sp: *SearchPanel) void {
        for (sp.groups) |*g| {
            if (g.header_layout) |l| d2d.release(l);
            if (g.count_layout) |l| d2d.release(l);
            g.header_layout = null;
            g.count_layout = null;
            for (g.hits) |*h| {
                if (h.layout) |l| d2d.release(l);
                h.layout = null;
            }
        }
    }

    pub fn clearResults(sp: *SearchPanel) void {
        for (sp.groups) |*g| g.deinit(gpa);
        if (sp.groups.len > 0) gpa.free(sp.groups);
        sp.groups = &.{};
        sp.rows.clearRetainingCapacity();
        sp.total_matches = 0;
        sp.truncated = false;
        sp.scroll = 0;
        sp.content_h = 0;
        sp.selected = null;
        if (sp.hover != null and sp.hover.? == .row) sp.hover = null;
    }

    pub fn startSearch(sp: *SearchPanel, hwnd: w.HWND, targets: []const Target, query: []const u16) void {
        const take = @min(query.len, sp.query.len);
        @memcpy(sp.query[0..take], query[0..take]);
        sp.query_len = take;
        const trimmed = std.mem.trim(u16, sp.query[0..sp.query_len], &.{ ' ', '\t', '\r', '\n' });
        if (trimmed.len == 0) {
            sp.active_gen = sp.worker.cancel();
            sp.searching = false;
            sp.clearResults();
            return;
        }
        sp.searching = true;
        sp.active_gen = sp.worker.start(hwnd, targets, trimmed);
    }

    pub fn cancelSearch(sp: *SearchPanel) void {
        sp.active_gen = sp.worker.cancel();
        sp.searching = false;
    }

    pub fn onResult(sp: *SearchPanel, lp: w.LPARAM) bool {
        const batch: *ResultBatch = @ptrFromInt(@as(usize, @bitCast(lp)));
        if (batch.gen != sp.active_gen or batch.gen != sp.worker.generation.load(.acquire)) {
            batch.deinit(gpa);
            return false;
        }
        sp.clearResults();
        sp.groups = batch.groups;
        sp.total_matches = batch.total_matches;
        sp.truncated = batch.truncated;
        sp.searching = false;
        gpa.destroy(batch);

        for (sp.groups, 0..) |g, gi| {
            sp.rows.append(gpa, .{ .file = gi }) catch break;
            for (0..g.hits.len) |hi| {
                sp.rows.append(gpa, .{ .hit = .{ .file = gi, .hit = hi } }) catch break;
            }
        }
        sp.content_h = sp.computeContentH();
        sp.selected = for (sp.rows.items, 0..) |r, idx| {
            if (r == .hit) break idx;
        } else null;
        return true;
    }

    fn computeContentH(sp: *const SearchPanel) f32 {
        var h: f32 = 4;
        for (sp.rows.items) |r| {
            h += switch (r) {
                .file => file_row_h,
                .hit => hit_row_h,
            };
        }
        return h + 6;
    }

    fn rowY(sp: *const SearchPanel, row_idx: usize) struct { y: f32, h: f32 } {
        var y: f32 = 4;
        for (sp.rows.items[0..row_idx]) |r| {
            y += switch (r) {
                .file => file_row_h,
                .hit => hit_row_h,
            };
        }
        const h: f32 = switch (sp.rows.items[row_idx]) {
            .file => file_row_h,
            .hit => hit_row_h,
        };
        return .{ .y = y, .h = h };
    }

    pub fn clampScroll(sp: *SearchPanel, panel_h: f32) void {
        const list_h = @max(0, panel_h - head_h);
        sp.scroll = std.math.clamp(sp.scroll, 0, @max(0, sp.content_h - list_h));
    }

    pub fn moveSelection(sp: *SearchPanel, dir: i32, panel_h: f32) void {
        if (sp.rows.items.len == 0) return;
        const n = sp.rows.items.len;
        var idx: isize = if (sp.selected) |s| @intCast(s) else if (dir >= 0) -1 else @intCast(n);
        while (true) {
            idx += dir;
            if (idx < 0 or idx >= @as(isize, @intCast(n))) return;
            if (sp.rows.items[@intCast(idx)] == .hit) {
                sp.selected = @intCast(idx);
                const list_h = @max(1, panel_h - head_h);
                const ry = sp.rowY(sp.selected.?);
                const keep_top = if (sp.selected.? > 0 and sp.rows.items[sp.selected.? - 1] == .file) ry.y - file_row_h else ry.y;
                if (keep_top < sp.scroll) sp.scroll = keep_top;
                if (ry.y + ry.h > sp.scroll + list_h) sp.scroll = ry.y + ry.h - list_h;
                sp.clampScroll(panel_h);
                return;
            }
        }
    }

    pub fn targetForRow(sp: *const SearchPanel, row_idx: usize) ?struct {
        path: [:0]const u16,
        byte_offset: u32,
        snippet: []const u16,
        hl_start: u32,
        hl_len: u32,
    } {
        if (row_idx >= sp.rows.items.len) return null;
        return switch (sp.rows.items[row_idx]) {
            .file => |fi| blk: {
                if (fi >= sp.groups.len or sp.groups[fi].hits.len == 0) break :blk null;
                const g = sp.groups[fi];
                const h = g.hits[0];
                break :blk .{ .path = g.path, .byte_offset = h.byte_offset, .snippet = h.snippet, .hl_start = h.hl_start, .hl_len = h.hl_len };
            },
            .hit => |ht| blk: {
                if (ht.file >= sp.groups.len) break :blk null;
                const g = sp.groups[ht.file];
                if (ht.hit >= g.hits.len) break :blk null;
                const h = g.hits[ht.hit];
                break :blk .{ .path = g.path, .byte_offset = h.byte_offset, .snippet = h.snippet, .hl_start = h.hl_start, .hl_len = h.hl_len };
            },
        };
    }

    pub fn hit(sp: *const SearchPanel, x: f32, y: f32, width: f32) ?PanelHit {
        if (x < 0 or x >= width or y < 0) return null;
        if (y < input_h) {
            if (sp.query_len > 0) {
                const cb = clearBtnRect(width);
                if (x >= cb.left and x < cb.right and y >= cb.top and y < cb.bottom) return .clear;
            }
            const ib = inputBoxRect(width);
            if (x >= ib.left and x < ib.right and y >= ib.top and y < ib.bottom) return .input;
            return null;
        }
        if (y < head_h) return null;
        const ly = (y - head_h) + sp.scroll;
        if (ly < 4) return null;
        var cur: f32 = 4;
        for (sp.rows.items, 0..) |r, idx| {
            const rh = switch (r) {
                .file => file_row_h,
                .hit => hit_row_h,
            };
            if (ly >= cur and ly < cur + rh) return .{ .row = idx };
            cur += rh;
        }
        return null;
    }

    pub fn paint(
        sp: *SearchPanel,
        rt: *d2d.HwndRenderTarget,
        res: *const view.Res,
        top: f32,
        width: f32,
        panel_h: f32,
        edit_visible: bool,
    ) void {
        sp.clampScroll(panel_h);
        rt.fillRect(.{ .left = 0, .top = top, .right = width, .bottom = top + panel_h }, res.brush(.table_head));
        rt.fillRect(.{ .left = width - 1, .top = top, .right = width, .bottom = top + panel_h }, res.brush(.rule));

        // Search input box
        const ib_rel = inputBoxRect(width);
        const ib: d2d.RectF = .{ .left = ib_rel.left, .top = top + ib_rel.top, .right = ib_rel.right, .bottom = top + ib_rel.bottom };
        rt.fillRoundedRect(ib, 5, res.brush(.code_bg));
        rt.drawRoundedRect(ib, 5, res.brush(if (sp.focused) .link else .rule), 1);
        if (sp.icon_search) |ic| {
            rt.drawText(ib.left + 4, ib.top + (ib.bottom - ib.top - ic.metrics().height) / 2, ic, res.brush(.muted));
        }
        if (!edit_visible) {
            if (sp.query_len == 0) {
                if (sp.fmt_snip) |fs| if (sp.dw.createTextLayout(L("Search folder\u{2026}"), fs, @max(40, width - 90))) |tl| {
                    defer d2d.release(tl);
                    rt.drawText(ib.left + 24, ib.top + (ib.bottom - ib.top - tl.metrics().height) / 2, tl, res.brush(.muted));
                };
                if (sp.fmt_hint) |fh| if (sp.dw.createTextLayout(L("Ctrl+Shift+F"), fh, 80)) |tl| {
                    defer d2d.release(tl);
                    tl.setAlignment(d2d.TEXT_ALIGNMENT_TRAILING);
                    rt.drawText(ib.right - 86, ib.top + (ib.bottom - ib.top - tl.metrics().height) / 2, tl, res.brush(.rule));
                };
            } else if (sp.fmt_snip) |fs| if (sp.dw.createTextLayout(sp.query[0..sp.query_len], fs, @max(40, width - 64))) |tl| {
                defer d2d.release(tl);
                rt.pushClip(.{ .left = ib.left + 24, .top = ib.top, .right = ib.right - 26, .bottom = ib.bottom });
                rt.drawText(ib.left + 24, ib.top + (ib.bottom - ib.top - tl.metrics().height) / 2, tl, res.brush(.text));
                rt.popClip();
            };
        }
        if (sp.query_len > 0) {
            const cb_rel = clearBtnRect(width);
            const cb: d2d.RectF = .{ .left = cb_rel.left, .top = top + cb_rel.top, .right = cb_rel.right, .bottom = top + cb_rel.bottom };
            if (PanelHit.eql(sp.hover, .clear)) rt.fillRoundedRect(cb, 3, res.brush(.inline_bg));
            if (sp.icon_clear) |ic| {
                rt.drawText(cb.left + 1, cb.top + (cb.bottom - cb.top - ic.metrics().height) / 2, ic, res.brush(if (PanelHit.eql(sp.hover, .clear)) .text else .muted));
            }
        }

        // Summary line
        const sum_top = top + input_h;
        var sum_buf8: [96]u8 = undefined;
        var sum_buf16: [96]u16 = undefined;
        const trimmed_len = std.mem.trim(u16, sp.query[0..sp.query_len], &.{ ' ', '\t', '\r', '\n' }).len;
        const sum_text: []const u16 = if (trimmed_len == 0)
            L("Type to search Markdown files")
        else if (sp.searching)
            L("Searching\u{2026}")
        else if (sp.groups.len == 0)
            L("No matches")
        else blk: {
            const s = std.fmt.bufPrint(&sum_buf8, "{d}{s} {s} in {d} {s}", .{
                sp.total_matches,
                if (sp.truncated) "+" else "",
                if (sp.total_matches == 1) "match" else "matches",
                sp.groups.len,
                if (sp.groups.len == 1) "file" else "files",
            }) catch "Matches";
            for (s, 0..) |c, k| sum_buf16[k] = c;
            break :blk sum_buf16[0..s.len];
        };
        if (sp.fmt_hint) |fh| if (sp.dw.createTextLayout(sum_text, fh, @max(40, width - 20))) |tl| {
            defer d2d.release(tl);
            rt.drawText(10, sum_top + (summary_h - tl.metrics().height) / 2 - 1, tl, res.brush(.muted));
        };
        rt.fillRect(.{ .left = 0, .top = top + head_h - 1, .right = width - 1, .bottom = top + head_h }, res.brush(.rule));

        // Results list
        const list_top = top + head_h;
        const list_h = @max(0, panel_h - head_h);
        if (list_h <= 0 or sp.rows.items.len == 0) return;

        rt.pushClip(.{ .left = 0, .top = list_top, .right = width - 1, .bottom = top + panel_h });
        defer rt.popClip();

        const has_sb = sp.content_h > list_h;
        const list_r_pad: f32 = if (has_sb) sb_w + 2 else 6;
        var cur: f32 = 4;
        for (sp.rows.items, 0..) |row, idx| {
            const rh = switch (row) {
                .file => file_row_h,
                .hit => hit_row_h,
            };
            const y = list_top + cur - sp.scroll;
            cur += rh;
            if (y + rh < list_top) continue;
            if (y > top + panel_h) break;

            const is_sel = sp.selected == idx;
            const is_hov = PanelHit.eql(sp.hover, .{ .row = idx });
            switch (row) {
                .file => |fi| {
                    const g = &sp.groups[fi];
                    if (is_hov) rt.fillRoundedRect(.{ .left = 4, .top = y + 1, .right = width - list_r_pad, .bottom = y + rh - 1 }, 4, res.brush(.inline_bg));
                    if (sp.icon_file) |ic| rt.drawText(8, y + (rh - ic.metrics().height) / 2, ic, res.brush(.muted));

                    // Match count badge on right
                    var cbuf8: [24]u8 = undefined;
                    var cbuf16: [24]u16 = undefined;
                    const cs = std.fmt.bufPrint(&cbuf8, "{d}", .{g.total_matches}) catch "";
                    if (g.count_layout == null and cs.len > 0) {
                        for (cs, 0..) |c, k| cbuf16[k] = c;
                        if (sp.fmt_hint) |fh| g.count_layout = sp.dw.createTextLayout(cbuf16[0..cs.len], fh, 48);
                    }
                    var badge_w: f32 = 0;
                    if (g.count_layout) |cl| {
                        const cm = cl.metrics();
                        badge_w = @max(20, cm.width + 10);
                        const bx = width - list_r_pad - badge_w - 2;
                        rt.fillRoundedRect(.{ .left = bx, .top = y + 4, .right = bx + badge_w, .bottom = y + rh - 4 }, 8, res.brush(.inline_bg));
                        rt.drawText(bx + (badge_w - cm.width) / 2, y + (rh - cm.height) / 2, cl, res.brush(.muted));
                    }

                    if (g.header_layout == null) if (sp.fmt_file) |ff| {
                        g.header_layout = sp.dw.createTextLayout(g.rel, ff, 10000);
                    };
                    if (g.header_layout) |hl| {
                        const x0: f32 = 28;
                        const max_x = width - list_r_pad - badge_w - 8;
                        const m = hl.metrics();
                        const avail = @max(10, max_x - x0);
                        rt.pushClip(.{ .left = x0, .top = y, .right = max_x, .bottom = y + rh });
                        // Right-align when long so the filename stays visible.
                        rt.drawText(if (m.width > avail) x0 + avail - m.width else x0, y + (rh - m.height) / 2, hl, res.brush(.text));
                        rt.popClip();
                    }
                },
                .hit => |ht| {
                    const g = &sp.groups[ht.file];
                    const hitem = &g.hits[ht.hit];
                    const rr: d2d.RectF = .{ .left = 10, .top = y, .right = width - list_r_pad, .bottom = y + rh };
                    if (is_sel or is_hov) rt.fillRoundedRect(rr, 4, res.brush(.inline_bg));
                    if (is_sel) rt.fillRoundedRect(.{ .left = 10, .top = y + 4, .right = 13, .bottom = y + rh - 4 }, 1.5, res.brush(.link));

                    if (hitem.layout == null) if (sp.fmt_snip) |fs| {
                        hitem.layout = sp.dw.createTextLayout(hitem.snippet, fs, 10000);
                        if (hitem.layout) |l| if (hitem.hl_len > 0) {
                            l.setWeight(d2d.FONT_WEIGHT_BOLD, .{ .start = hitem.hl_start, .length = hitem.hl_len });
                        };
                    };
                    if (hitem.layout) |l| {
                        const sx: f32 = 18;
                        const sy = y + (rh - l.metrics().height) / 2;
                        rt.pushClip(.{ .left = sx, .top = y, .right = width - list_r_pad - 4, .bottom = y + rh });
                        if (hitem.hl_len > 0) {
                            l.setBrush(res.brush(.text), .{ .start = hitem.hl_start, .length = hitem.hl_len });
                            var rects: [4]d2d.HitTestMetrics = undefined;
                            for (l.rangeRects(hitem.hl_start, hitem.hl_len, &rects)) |rm| {
                                rt.fillRoundedRect(.{
                                    .left = sx + rm.left - 1,
                                    .top = sy + rm.top,
                                    .right = sx + rm.left + @max(rm.width, 3) + 1,
                                    .bottom = sy + rm.top + rm.height,
                                }, 2, res.brush(.find_match));
                            }
                        }
                        rt.drawText(sx, sy, l, res.brush(if (is_sel) .text else .muted));
                        rt.popClip();
                    }
                },
            }
        }

        if (has_sb) {
            const thumb_h = std.math.clamp(list_h * (list_h / sp.content_h), @min(24.0, list_h - 8), list_h - 8);
            const travel = @max(0, (list_h - 8) - thumb_h);
            const max_s = @max(1, sp.content_h - list_h);
            const frac = std.math.clamp(sp.scroll / max_s, 0, 1);
            const ty = list_top + 4 + travel * frac;
            if (res.scratch) |sb| {
                const fg = res.palette.get(.text);
                sb.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 0.28 });
                rt.fillRoundedRect(.{ .left = width - 8, .top = ty, .right = width - 3, .bottom = ty + thumb_h }, 2.5, sb);
            }
        }
    }
};

// ---------------------------------------------------------------- tests

test "searchText case-insensitive matches, line numbers, and limits" {
    const alloc = std.testing.allocator;
    const text =
        "First line\n" ++
        "  Hello World and HELLO again\r\n" ++
        "Third line\n" ++
        "hello bottom";
    var hits: std.ArrayList(HitItem) = .empty;
    defer {
        for (hits.items) |*h| h.deinit(alloc);
        hits.deinit(alloc);
    }
    var total: usize = 0;
    const ok = try searchText(alloc, text, "hello", 2, null, 0, &total, &hits);
    try std.testing.expect(ok);
    try std.testing.expectEqual(@as(usize, 3), total);
    try std.testing.expectEqual(@as(usize, 2), hits.items.len);

    // Line 2, first match: leading spaces trimmed.
    try std.testing.expectEqual(@as(u32, 2), hits.items[0].line);
    try std.testing.expectEqual(@as(u32, 13), hits.items[0].byte_offset);
    try std.testing.expectEqualSlices(u16, L("Hello World and HELLO again"), hits.items[0].snippet);
    try std.testing.expectEqual(@as(u32, 0), hits.items[0].hl_start);
    try std.testing.expectEqual(@as(u32, 5), hits.items[0].hl_len);

    // Line 2, second match.
    try std.testing.expectEqual(@as(u32, 2), hits.items[1].line);
    try std.testing.expectEqual(@as(u32, 16), hits.items[1].hl_start);
    try std.testing.expectEqual(@as(u32, 5), hits.items[1].hl_len);
}

test "makeSnippet windows long lines and keeps UTF-16 highlight indices exact" {
    const alloc = std.testing.allocator;
    const filler1 = "word word word word word word word word word word word word word word word ";
    const filler2 = "more more more more more more more more more more more more ";
    const line = "    \tPrefix café résumé " ++ filler1 ++ "targetMatch trailing context " ++ filler2;
    const idx = std.mem.indexOf(u8, line, "targetMatch").?;
    const sn = try makeSnippet(alloc, line, idx, "targetMatch".len);
    defer alloc.free(sn.text);

    try std.testing.expect(sn.text[0] == 0x2026);
    try std.testing.expect(sn.text[sn.text.len - 1] == 0x2026);
    try std.testing.expectEqualSlices(u16, L("targetMatch"), sn.text[sn.hl_start..][0..sn.hl_len]);

    // Multi-byte UTF-8 before match aligns UTF-16 highlight accurately.
    const mb_line = "café ☕ match here";
    const mb_idx = std.mem.indexOf(u8, mb_line, "match").?;
    const mb_sn = try makeSnippet(alloc, mb_line, mb_idx, "match".len);
    defer alloc.free(mb_sn.text);
    try std.testing.expectEqualSlices(u16, L("match"), mb_sn.text[mb_sn.hl_start..][0..mb_sn.hl_len]);
}

test "decodeFileBytes skips binary files and converts UTF-16 BOM" {
    const alloc = std.testing.allocator;
    const bin = "PNG\x89\x00\x01\x02";
    try std.testing.expect((try decodeFileBytes(alloc, bin)) == null);

    // UTF-16LE BOM + "hi"
    const u16le = [_]u8{ 0xFF, 0xFE, 'h', 0, 'i', 0 };
    var dec = (try decodeFileBytes(alloc, &u16le)).?;
    defer dec.deinit(alloc);
    try std.testing.expectEqualStrings("hi", dec.owned.?);

    // UTF-16BE BOM + "ok"
    const u16be = [_]u8{ 0xFE, 0xFF, 0, 'o', 0, 'k' };
    var dec_be = (try decodeFileBytes(alloc, &u16be)).?;
    defer dec_be.deinit(alloc);
    try std.testing.expectEqualStrings("ok", dec_be.owned.?);
}

test "searchText aborts promptly when generation changes" {
    const alloc = std.testing.allocator;
    var gen: std.atomic.Value(u64) = .init(2);
    const big = try alloc.alloc(u8, 300 * 9);
    defer alloc.free(big);
    for (0..300) |i| @memcpy(big[i * 9 ..][0..9], "line one\n");
    var total: usize = 0;
    var hits: std.ArrayList(HitItem) = .empty;
    defer {
        for (hits.items) |*h| h.deinit(alloc);
        hits.deinit(alloc);
    }
    const ok = try searchText(alloc, big, "line", 500, &gen, 1, &total, &hits);
    try std.testing.expect(!ok);
}

test "SearchPanel row hit-testing and keyboard navigation skip file headers" {
    var sp: SearchPanel = .{};
    defer {
        sp.clearResults();
        sp.rows.deinit(gpa);
    }

    const p1 = try gpa.dupeSentinel(u16, L("C:\\notes\\a.md"), 0);
    const r1 = try gpa.dupe(u16, L("a.md"));
    const h1 = try gpa.alloc(HitItem, 1);
    h1[0] = .{ .line = 2, .byte_offset = 10, .snippet = try gpa.dupe(u16, L("alpha match")), .hl_start = 6, .hl_len = 5 };

    const p2 = try gpa.dupeSentinel(u16, L("C:\\notes\\b.md"), 0);
    const r2 = try gpa.dupe(u16, L("b.md"));
    const h2 = try gpa.alloc(HitItem, 1);
    h2[0] = .{ .line = 5, .byte_offset = 42, .snippet = try gpa.dupe(u16, L("beta match")), .hl_start = 5, .hl_len = 4 };

    const groups = try gpa.alloc(FileGroup, 2);
    groups[0] = .{ .path = p1, .rel = r1, .total_matches = 1, .hits = h1 };
    groups[1] = .{ .path = p2, .rel = r2, .total_matches = 1, .hits = h2 };
    sp.groups = groups;
    try sp.rows.appendSlice(gpa, &.{
        .{ .file = 0 },
        .{ .hit = .{ .file = 0, .hit = 0 } },
        .{ .file = 1 },
        .{ .hit = .{ .file = 1, .hit = 0 } },
    });
    sp.content_h = sp.computeContentH();
    sp.selected = 1;

    sp.moveSelection(1, 300);
    try std.testing.expectEqual(@as(?usize, 3), sp.selected);
    const tgt = sp.targetForRow(3).?;
    try std.testing.expectEqualSlices(u16, L("C:\\notes\\b.md"), tgt.path);
    try std.testing.expectEqual(@as(u32, 42), tgt.byte_offset);

    // Hit-test input, clear, and rows
    sp.query_len = 4;
    try std.testing.expectEqual(PanelHit.input, sp.hit(40, 12, 276).?);
    try std.testing.expectEqual(PanelHit.clear, sp.hit(255, 12, 276).?);
    const row0_hit = sp.hit(40, head_h + 6, 276).?;
    try std.testing.expect(PanelHit.eql(row0_hit, .{ .row = 0 }));
    const row1_hit = sp.hit(40, head_h + 6 + file_row_h, 276).?;
    try std.testing.expect(PanelHit.eql(row1_hit, .{ .row = 1 }));
}
