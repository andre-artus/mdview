//! mdview: a small native Markdown viewer (Win32 + Direct2D + DirectWrite + vellum + qwire).

const std = @import("std");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");
const theme = @import("theme.zig");
const dm = @import("doc.zig");
const view = @import("view.zig");
const toolbar = @import("toolbar.zig");
const findbar = @import("findbar.zig");
const scrollbar = @import("scrollbar.zig");
const tocm = @import("toc.zig");
const filesm = @import("files.zig");
const images = @import("images.zig");
const lightbox = @import("lightbox.zig");
const math = @import("math.zig");
const warnings = @import("warnings.zig");
const stylem = @import("style.zig");
const shell = @import("shell.zig");
const tasks = @import("tasks.zig");
const searchm = @import("search.zig");
const mrum = @import("mru.zig");
const L = w.L;

const gpa = std.heap.smp_allocator;
const TIMER_RELOAD = 1;
const TIMER_AUTOSCROLL = 2; // while drag-selecting past the window edge
const TIMER_NOTICE = 3; // hides the notice
const TIMER_VSCROLL = 4; // repeating page scroll while holding scrollbar track
const TIMER_CARET_IDLE = 5; // auto-dismisses click-placed caret after ~8s idle
const caret_idle_ms: u32 = 8000;

const BannerHit = union(enum) {
    header,
    header_copy,
    drawer_pad,
    row: u32,
    row_copy: u32,

    fn eql(a: ?BannerHit, b: ?BannerHit) bool {
        if (a == null or b == null) return a == null and b == null;
        return switch (a.?) {
            .header => b.? == .header,
            .header_copy => b.? == .header_copy,
            .drawer_pad => b.? == .drawer_pad,
            .row => |i| b.? == .row and b.?.row == i,
            .row_copy => |i| b.? == .row_copy and b.?.row_copy == i,
        };
    }
};

const HistoryEntry = struct { path: []u16, scroll: f32, place: ?view.Place = null };
const WatchedSheet = struct { path: [:0]u16, mtime: u64 };

const SearchJump = struct {
    active: bool = false,
    byte_offset: u32 = 0,
    query: [256]u16 = undefined,
    query_len: usize = 0,
    ctx_before: [64]u16 = undefined,
    ctx_before_len: usize = 0,
    ctx_after: [64]u16 = undefined,
    ctx_after_len: usize = 0,
};

const App = struct {
    hwnd: ?w.HWND = null,
    d2f: *d2d.Factory = undefined,
    res: view.Res = undefined,
    rt: ?*d2d.HwndRenderTarget = null,
    doc: ?*dm.Doc = null,
    v: view.View = .{},

    dialect_override: ?dm.Dialect = null,
    dialect: dm.Dialect = .github,
    dark: bool = false,

    dpi: f32 = 96,
    client_w: f32 = 0, // DIPs
    client_h: f32 = 0,
    laid_w: f32 = -1, // width the current layout was built for (-1 = stale)
    scroll: f32 = 0,
    hover_link: ?u32 = null,
    hover_text: bool = false, // over the document text (I-beam cursor)

    // Selection: anchor and focus positions in doc.text (unordered).
    sel_a: u32 = 0,
    sel_b: u32 = 0,
    selecting: bool = false, // mouse button down, dragging
    sel_moved: bool = false, // the drag moved: not a click
    down_x: f32 = 0,
    down_y: f32 = 0,
    down_link: ?u32 = null,
    dbl_time: i32 = 0, // last double-click, to detect a triple-click
    dbl_x: f32 = 0,
    dbl_y: f32 = 0,

    // Caret (click-to-place + F7 Caret Browsing) and structural expand/shrink selection history.
    caret_active: bool = false,
    caret_browsing: bool = false,
    caret_pos: u32 = 0,
    caret_x: ?f32 = null,
    expand_hist: dm.ExpandStack = .{},

    // Find box (Ctrl+F) & sidebar Edit controls (Files filter Ctrl+P, Search Ctrl+Shift+F).
    find_open: bool = false,
    find_edit: ?w.HWND = null,
    find_old_proc: isize = 0,
    find_font: ?w.HANDLE = null,
    side_edit_font: ?w.HANDLE = null,
    edit_brush: ?w.HANDLE = null,
    files_filter_edit: ?w.HWND = null,
    files_filter_old_proc: isize = 0,
    search_edit: ?w.HWND = null,
    search_old_proc: isize = 0,
    find_query: [256]u16 = undefined,
    find_len: usize = 0,
    matches: std.ArrayList(dm.Span) = .empty,
    match_current: ?usize = null,
    fb: findbar.FindBar = .{},
    tb: toolbar.Toolbar = .{},
    toc: tocm.Toc = .{},
    files: filesm.Files = .{},
    search: searchm.SearchPanel = .{},
    search_jump: SearchJump = .{},
    recent_folders: mrum.List = .{},
    recent_files: mrum.List = .{},
    mru_ui: mrum.Ui = .{},
    side: Side = .contents, // the sidebar's tab
    side_hover: ?Side = null, // tab under the mouse
    tab_labels: [3]?*d2d.TextLayout = @splat(null),
    imgs: images.Store = .{},
    lb: lightbox.Lightbox = .{},
    toc_open: bool = false,
    mouse_x: f32 = 0, // last cursor position (client DIPs)
    mouse_y: f32 = 0,
    pill: ?*d2d.TextLayout = null, // hover status: where the link goes
    notice: ?*d2d.TextLayout = null, // short-lived message in the same place (e.g. a rejected drop)
    pill_fmt: ?*d2d.TextFormat = null,
    tracking_mouse: bool = false,

    path: [w.MAX_PATH_W]u16 = undefined, // NUL-terminated
    path_len: usize = 0,
    file_time: u64 = 0,
    file_size: u64 = 0,
    file_utf16: bool = false,
    down_checkbox: ?usize = null,
    undo: tasks.ToggleHistory = .{},
    persist_warn: [256]u8 = undefined,
    persist_warn_len: usize = 0,
    watch: ?w.HANDLE = null,
    anchor: [256]u8 = undefined, // fragment to scroll to after the next layout
    anchor_len: usize = 0,
    keep_place: ?view.Place = null, // where the view was before a reload (see relayout)
    hdrag: ?struct { block: usize, x0: f32, sx0: f32, ratio: f32 } = null, // dragging a wide block's scrollbar
    vscroll_hover: scrollbar.Hit = .none,
    vscroll_active: scrollbar.Active = .none,
    vscroll_grab: f32 = 0, // cursor offset from thumb top when dragging
    last_commit: i64 = 0, // when background-measured heights were last applied

    back: std.ArrayList(HistoryEntry) = .empty,
    forward: std.ArrayList(HistoryEntry) = .empty,

    first_paint: bool = true,
    startup_ms: f64 = 0,
    parse_ms: f64 = 0,
    layout_ms: f64 = 0,
    error_msg: ?[]const u8 = null,

    // Warning bar (UTF-8 + qwire math and SVG diagnostics).
    bad_utf8: ?dm.Utf8Error = null,
    warns: warnings.List = .init(gpa),
    warns_sig: u64 = 0,
    doc_style: stylem.DocumentStyle = .init(gpa),
    css_watch: std.ArrayList(WatchedSheet) = .empty,
    banner: ?*d2d.TextLayout = null,
    banner_toggle: ?*d2d.TextLayout = null,
    banner_rows: std.ArrayList(?*d2d.TextLayout) = .empty,
    banner_h: f32 = 0,
    banner_open: bool = false,
    banner_hover: ?BannerHit = null,
    banner_scroll: f32 = 0,
    banner_content_h: f32 = 0,
};
var app: App = .{};

// `--trace`: show per-phase startup timings (ms since process creation) in the title.
const Mark = struct { name: []const u8, ms: f64 };
var trace = false;
var theme_override: ?bool = null; // --light / --dark: ignore the Windows setting
var software = false; // --software: D2D's software rasterizer instead of the GPU
var paint_ms: f64 = 0;
var marks: [16]Mark = undefined;
var nmarks: usize = 0;
fn mark(name: []const u8) void {
    if (!trace or nmarks >= marks.len) return;
    marks[nmarks] = .{ .name = name, .ms = msSinceProcessStart() };
    nmarks += 1;
}

const Side = enum(u32) { contents, files, search };

// ---------------------------------------------------------------- entry

const usage_text = blk: {
    const lines = [_][]const u8{
        "mdview: a Markdown viewer",
        "",
        "Usage: mdview [options] [file.md | folder]",
        "",
        "  A folder opens in the sidebar's Files tab, with its README.md if it has one.",
        "  With no file or folder, mdview reopens the last folder.",
        "",
        "Options:",
        "  --register      Add mdview to Explorer's \"Open with\" for Markdown files,",
        "                  and \"Open in mdview\" for folders (per user, no admin)",
        "  --unregister    Remove those entries",
        "  --light         Light colours, whatever the Windows setting",
        "  --dark          Dark colours, whatever the Windows setting",
        "  --software      Draw with Direct2D's software rasterizer instead of the GPU",
        "  --trace         Startup timings and paint time in the title bar",
        "  -h, --help      Show this help",
    };
    var s: []const u8 = "";
    for (lines) |l| s = s ++ l ++ "\r\n";
    break :blk s;
};

/// Prints the usage text: to redirected output (`mdview --help | more`), else to the console
/// mdview was started from (a GUI app has none of its own), else in a message box.
fn showUsage() u8 {
    @setEvalBranchQuota(40000);
    if (w.GetStdHandle(w.STD_OUTPUT_HANDLE)) |out| if (out != w.INVALID_HANDLE_VALUE) {
        if (w.WriteFile(out, usage_text.ptr, usage_text.len, null, null) != 0) return 0;
    };
    if (w.AttachConsole(w.ATTACH_PARENT_PROCESS) != 0) {
        const con = w.CreateFileW(L("CONOUT$"), w.GENERIC_WRITE, w.FILE_SHARE_WRITE, null, w.OPEN_EXISTING, 0, null);
        if (con != w.INVALID_HANDLE_VALUE) {
            // The shell has already printed its prompt (it doesn't wait for GUI apps): start below it.
            const text = L("\r\n" ++ usage_text);
            _ = w.WriteConsoleW(con, text.ptr, text.len, null, null);
            _ = w.CloseHandle(con);
            return 0;
        }
    }
    _ = w.MessageBoxW(null, L(usage_text), L("mdview"), w.MB_OK | w.MB_ICONINFORMATION);
    return 0;
}

pub fn wWinMain(inst: w.HINSTANCE, prev: ?w.HINSTANCE, cmdline: [*:0]u16, show: c_int) c_int {
    _ = prev;
    _ = cmdline;
    const entry_ms = msSinceProcessStart();
    var argc: i32 = 0;
    const argv = w.CommandLineToArgvW(w.GetCommandLineW(), &argc) orelse return 1;
    var file_arg: ?[*:0]const u16 = null;
    for (argv[1..@intCast(argc)]) |arg| {
        const a = std.mem.span(arg);
        for ([_][]const u16{ L("-h"), L("--help"), L("-?"), L("/?") }) |h| if (std.mem.eql(u16, a, h)) return showUsage();
        if (std.mem.eql(u16, a, L("--register"))) return shell.register();
        if (std.mem.eql(u16, a, L("--unregister"))) return shell.unregister();
        if (std.mem.eql(u16, a, L("--light")) or std.mem.eql(u16, a, L("--dark"))) {
            theme_override = std.mem.eql(u16, a, L("--dark"));
            continue;
        }
        if (std.mem.eql(u16, a, L("--software")) or std.mem.eql(u16, a, L("--gpu"))) {
            software = std.mem.eql(u16, a, L("--software")); // --gpu: the default, still accepted
            continue;
        }
        if (std.mem.eql(u16, a, L("--trace"))) {
            trace = true;
            continue;
        }
        file_arg = arg;
    }
    if (trace) {
        marks[0] = .{ .name = "entry", .ms = entry_ms };
        nmarks = 1;
    }

    var f: ?*d2d.Factory = null;
    var dw: ?*d2d.DWriteFactory = null;
    if (!d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &f)) or
        !d2d.succeeded(d2d.DWriteCreateFactory(0, &d2d.DWriteFactory.iid, &dw)))
    {
        _ = w.MessageBoxW(null, L("Direct2D/DirectWrite is not available."), L("mdview"), w.MB_OK | w.MB_ICONWARNING);
        return 1;
    }
    app.d2f = f.?;
    mark("factories");
    app.res = .{ .dw = dw.?, .mono = pickMono(dw.?) };
    app.res.buildFormats();
    math.setup(app.d2f, dw.?, app.res.mono); // qwire math starts on the first formula
    app.tb.init(dw.?);
    app.fb.init(dw.?);
    app.lb.init(dw.?);
    app.toc.init(dw.?);
    app.files.init(gpa, dw.?);
    app.search.init(dw.?);
    app.mru_ui.init(dw.?);
    app.toc_open = loadTocSetting();
    app.side = loadSideSetting();
    mrum.loadRegistry(gpa, settings_key, L("RecentFolders"), &app.recent_folders);
    mrum.loadRegistry(gpa, settings_key, L("RecentFiles"), &app.recent_files);
    refreshMruExists();
    app.pill_fmt = dw.?.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 12.5);
    if (app.pill_fmt) |pf| pf.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
    app.dark = systemDark();
    app.doc_style.reset(app.dark);
    app.imgs.setTheme(app.dark, palette().get(.text));
    mark("fonts");

    // Parse before the window exists so the first paint has content.
    if (file_arg) |p| {
        var full: [w.MAX_PATH_W]u16 = undefined;
        const n = w.GetFullPathNameW(p, full.len, &full, null);
        if (n > 0 and n < full.len) {
            if (isFolder(full[0..n :0])) openFolder(full[0..n]) else _ = loadFile(full[0..n], false);
        }
        mark("file");
    } else {
        var last: [w.MAX_PATH_W]u16 = undefined;
        if (loadLastFolder(&last)) |folder| openFolder(folder);
    }

    const class = L("mdview");
    _ = w.RegisterClassExW(&.{
        .style = w.CS_HREDRAW | w.CS_VREDRAW | w.CS_DBLCLKS,
        .lpfnWndProc = wndProc,
        .hInstance = inst,
        .hCursor = w.LoadCursorW(null, w.IDC_ARROW),
        // The icon resource (res/mdview.rc); Windows picks the small size from it too.
        .hIcon = w.LoadIconW(inst, 1) orelse w.LoadIconW(null, w.IDI_APPLICATION),
        .lpszClassName = class,
    });
    const hwnd = w.CreateWindowExW(0, class, L("mdview"), w.WS_OVERLAPPEDWINDOW | w.WS_CLIPCHILDREN, w.CW_USEDEFAULT, w.CW_USEDEFAULT, w.CW_USEDEFAULT, w.CW_USEDEFAULT, null, null, inst, null) orelse return 1;
    app.hwnd = hwnd;
    app.imgs.setWindow(hwnd);
    app.dpi = @floatFromInt(w.GetDpiForWindow(hwnd));
    applyDarkTitle();
    w.DragAcceptFiles(hwnd, w.TRUE);
    updateTitle();
    mark("window");
    _ = w.ShowWindow(hwnd, show);
    mark("shown");

    // Message loop that also wakes for file-change notifications (live reload).
    var msg: w.MSG = undefined;
    while (true) {
        // Live reload (the document's folder) and the Files list (the folder shown).
        var handles: [2]w.HANDLE = undefined;
        var n: u32 = 0;
        var files_slot: ?u32 = null;
        if (app.watch) |h| {
            handles[n] = h;
            n += 1;
        }
        if (app.files.watch) |h| {
            files_slot = n;
            handles[n] = h;
            n += 1;
        }
        const busy = idleWork();
        const r = w.MsgWaitForMultipleObjects(n, &handles, w.FALSE, if (busy) 0 else w.INFINITE, w.QS_ALLINPUT);
        if (busy and r == w.WAIT_TIMEOUT) {
            idleSlice();
            continue;
        }
        if (files_slot != null and r == w.WAIT_OBJECT_0 + files_slot.?) {
            app.files.onChange();
            if (stylesheetsChanged()) _ = w.SetTimer(hwnd, TIMER_RELOAD, 120, null);
            if (app.side == .search and app.search.query_len > 0) {
                app.files.ensureIndex(false);
                triggerFolderSearch();
            }
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        } else if (app.watch != null and r == w.WAIT_OBJECT_0) {
            _ = w.FindNextChangeNotification(app.watch.?);
            _ = w.SetTimer(hwnd, TIMER_RELOAD, 120, null); // debounce editor save bursts
        }
        while (w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            if (msg.message == w.WM_QUIT) return @intCast(msg.wParam);
            _ = w.TranslateMessage(&msg);
            _ = w.DispatchMessageW(&msg);
        }
    }
}

/// Blocks still to measure in the background (large documents)?
fn idleWork() bool {
    return app.doc != null and app.laid_w == contentW() and app.v.idlePending();
}

/// Measures a few milliseconds' worth of blocks; applies the heights a few times a second
/// (repainting, which keeps the view in place and updates the scrollbar).
fn idleSlice() void {
    const d = app.doc orelse return;
    app.v.idle(&app.res, d, &app.imgs, 6000);
    if (!app.v.idlePending() or msSince(app.last_commit) > 250) {
        app.last_commit = qpc();
        _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
    }
}

fn pickMono(dw: *d2d.DWriteFactory) [*:0]const u16 {
    for (theme.mono_fonts) |name| if (dw.hasFamily(name)) return name;
    return theme.mono_fonts[theme.mono_fonts.len - 1];
}

// ---------------------------------------------------------------- window procedure

fn wndProc(hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    switch (msg) {
        w.WM_PAINT => {
            paint();
            _ = w.ValidateRect(hwnd, null);
            return 0;
        },
        w.WM_ERASEBKGND => return 1,
        w.WM_SIZE => {
            const px_w = w.loword(lp);
            const px_h = w.hiword(lp);
            app.client_w = @as(f32, @floatFromInt(px_w)) * 96 / app.dpi;
            app.client_h = @as(f32, @floatFromInt(px_h)) * 96 / app.dpi;
            app.caret_x = null;
            if (app.rt) |rt| rt.resize(px_w, px_h);
            if (app.lb.open) {
                const lk = app.imgs.look(app.lb.img);
                app.lb.onResize(app.client_w, app.client_h, lk.w, lk.h);
            }
            syncChildEdits();
            clampScroll();
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
            return 0;
        },
        w.WM_DPICHANGED => {
            app.dpi = @floatFromInt(w.loword(wp));
            if (app.rt) |rt| rt.setDpi(app.dpi);
            const r: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
            _ = w.SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, w.SWP_NOZORDER | w.SWP_NOACTIVATE);
            syncChildEdits();
            return 0;
        },
        w.WM_MOUSEWHEEL => {
            const delta: f32 = @floatFromInt(@as(i16, @bitCast(w.hiword(wp))));
            var pt: w.POINT = .{ .x = w.xParam(lp), .y = w.yParam(lp) }; // screen coordinates
            _ = w.ScreenToClient(hwnd, &pt);
            const px = @as(f32, @floatFromInt(pt.x)) * 96 / app.dpi;
            const py = @as(f32, @floatFromInt(pt.y)) * 96 / app.dpi;
            if (app.lb.open) {
                const lk = app.imgs.look(app.lb.img);
                app.lb.zoomAt(app.client_w, app.client_h, lk.w, lk.h, px, py, if (delta > 0) 1.15 else 1.0 / 1.15);
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
                return 0;
            }
            if (app.mru_ui.open) {
                app.mru_ui.scroll -= delta / 120 * 3 * 42;
                if (recentPopoverRect()) |pr| app.mru_ui.clampScroll(pr, &app.recent_folders, &app.recent_files);
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            } else if (app.banner_open and py >= chromeH() and py < chromeH() + bannerDrawerH()) {
                app.banner_scroll = std.math.clamp(app.banner_scroll - delta / 120 * 3 * banner_row_h, 0, @max(0, app.banner_content_h + 10 - bannerDrawerH()));
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            } else if (px < tocW() and py >= sideTop()) {
                switch (app.side) {
                    .files => app.files.scrollBy(-delta / 120 * 3 * 26, sideH()),
                    .search => {
                        app.search.scroll -= delta / 120 * 3 * 24;
                        app.search.clampScroll(sideH());
                    },
                    .contents => {
                        app.toc.scroll -= delta / 120 * 3 * 20;
                        app.toc.clampScroll(sideH());
                    },
                }
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            } else if (app.doc == null and !app.files.hasRoot() and app.error_msg == null) {
                app.mru_ui.welcome_scroll -= delta / 120 * 3 * 42;
                app.mru_ui.clampWelcomeScroll(app.client_h, chromeH(), &app.recent_folders, &app.recent_files);
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            } else if (w.loword(wp) & w.MK_CONTROL != 0) {
                zoom(if (delta > 0) 1.1 else 1.0 / 1.1);
            } else if (w.loword(wp) & w.MK_SHIFT != 0) {
                scrollWide(px, py, -delta / 120 * 3 * lineStep()); // wheel down: right
            } else {
                scrollTo(app.scroll - delta / 120 * 3 * lineStep());
                if (app.caret_active and !app.caret_browsing and !isCaretInView()) hideCaret();
                app.mouse_x = px;
                app.mouse_y = py;
                const ch = checkboxAtClient(px, py);
                if (ch != app.v.checkbox_hover) {
                    app.v.checkbox_hover = ch;
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                }
                app.hover_text = ch == null and textPosAtClient(px, py) != null;
            }
            return 0;
        },
        w.WM_KEYDOWN => if (onKey(@intCast(wp))) return 0,
        w.WM_SYSKEYDOWN => {
            if (app.lb.open) return 0;
            if (wp == w.VK_LEFT) return navigate(.back);
            if (wp == w.VK_RIGHT) return navigate(.forward);
            if (wp == w.VK_UP and app.files.hasRoot()) {
                filesClick(.up);
                return 0;
            }
        },
        w.WM_XBUTTONUP => {
            if (app.lb.open) return 1;
            _ = navigate(if (w.hiword(wp) == 1) .back else .forward);
            return 1;
        },
        w.WM_MOUSEMOVE => {
            if (!app.tracking_mouse) {
                var tme: w.TRACKMOUSEEVENT = .{ .dwFlags = w.TME_LEAVE, .hwndTrack = hwnd };
                app.tracking_mouse = w.TrackMouseEvent(&tme) != 0;
            }
            const p = toDip(lp);
            app.mouse_x = p.x;
            app.mouse_y = p.y;
            if (app.lb.open) {
                onLightboxMove(p.x, p.y);
                return 0;
            }
            if (app.vscroll_active == .drag) {
                if (vbarGeom()) |g| {
                    scrollTo(scrollbar.scrollForDrag(g, p.y, app.vscroll_grab));
                } else {
                    _ = w.ReleaseCapture();
                }
                return 0;
            }
            if (app.vscroll_active != .none) return 0;
            if (app.hdrag) |dr| {
                if (app.v.setScrollX(dr.block, dr.sx0 + (p.x - dr.x0) * dr.ratio)) _ = w.InvalidateRect(hwnd, null, w.FALSE);
                return 0;
            }
            if (app.down_checkbox) |down_cb| {
                const ch = if (checkboxAtClient(p.x, p.y) == down_cb) down_cb else null;
                if (ch != app.v.checkbox_hover) {
                    app.v.checkbox_hover = ch;
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                }
                return 0;
            }
            if (app.selecting) {
                if (@abs(p.x - app.down_x) > 3 or @abs(p.y - app.down_y) > 3) app.sel_moved = true;
                if (app.sel_moved) {
                    extendSelection(p.x, p.y);
                    if (app.sel_a != app.sel_b) {
                        if (app.caret_browsing) {
                            app.caret_pos = app.sel_b;
                            app.caret_active = true;
                        } else {
                            hideCaret();
                        }
                    }
                }
                // Past the top or bottom edge: keep scrolling while the button is held.
                const outside = p.y < chromeH() or p.y > app.client_h;
                if (outside) _ = w.SetTimer(hwnd, TIMER_AUTOSCROLL, 30, null) else _ = w.KillTimer(hwnd, TIMER_AUTOSCROLL);
                return 0;
            }
            const prev_cursor = cursorId();
            if (app.mru_ui.open) {
                setToolbarHover(toolbar.Toolbar.hit(p.x, p.y, toolbarEnabled()));
                const rh = if (recentPopoverRect()) |pr| app.mru_ui.hitPopover(pr, &app.recent_folders, &app.recent_files, p.x, p.y) else null;
                if (!mrum.PopHit.eql(rh, app.mru_ui.hover)) {
                    app.mru_ui.hover = rh;
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                }
                const next_cursor = cursorId();
                if (next_cursor != prev_cursor) _ = w.SetCursor(w.LoadCursorW(null, next_cursor));
                return 0;
            }
            const bn = bannerHit(p.x, p.y);
            const in_find = bn == null and app.find_open and findbar.FindBar.contains(findRect(), p.x, p.y);
            const fbh: ?findbar.Button = if (in_find) findbar.FindBar.hitButton(findRect(), p.x, p.y, app.matches.items.len > 0) else null;
            const vh: scrollbar.Hit = if (bn == null and !in_find) vbarHit(p.x, p.y) else .none;
            const bh = if (vh == .none and !in_find) barAtClient(p.x, p.y) else null;
            const ch = if (bn == null and !in_find and vh == .none and bh == null) checkboxAtClient(p.x, p.y) else null;
            if (vh != app.vscroll_hover or bh != app.v.bar_hover or ch != app.v.checkbox_hover or !BannerHit.eql(bn, app.banner_hover) or fbh != app.fb.hover) {
                app.vscroll_hover = vh;
                app.v.bar_hover = bh;
                app.v.checkbox_hover = ch;
                app.banner_hover = bn;
                app.fb.hover = fbh;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            setToolbarHover(toolbar.Toolbar.hit(p.x, p.y, toolbarEnabled()));
            const in_side = bn == null and p.x < tocW() and p.y >= sideTop();
            const th: ?usize = if (in_side and app.side == .contents) app.toc.hit(p.x, p.y - sideTop()) else null;
            const fh: ?filesm.Hit = if (in_side and app.side == .files) app.files.hit(p.x, p.y - sideTop(), tocm.width) else null;
            const srh: ?searchm.PanelHit = if (in_side and app.side == .search) app.search.hit(p.x, p.y - sideTop(), tocm.width) else null;
            const sh: ?Side = if (bn == null and p.x < tocW() and p.y >= chromeH() and p.y < sideTop()) tabAt(p.x) else null;
            const wh: ?mrum.ItemRef = if (bn == null and p.x >= tocW() and p.y >= chromeH() and app.doc == null and !app.files.hasRoot() and app.error_msg == null)
                app.mru_ui.hitWelcome(app.client_w, app.client_h, chromeH(), &app.recent_folders, &app.recent_files, p.x, p.y)
            else
                null;
            app.hover_text = (ch == null and textPosAtClient(p.x, p.y) != null) or (fh != null and fh.? == .filter_input) or (srh != null and srh.? == .input);
            const link = if (ch == null) linkAtCursor(lp) else null;
            if (th != app.toc.hover or !filesm.Hit.eql(fh, app.files.hover) or !searchm.PanelHit.eql(srh, app.search.hover) or sh != app.side_hover or !mrum.ItemRef.eql(wh, app.mru_ui.welcome_hover)) {
                app.toc.hover = th;
                app.files.hover = fh;
                app.search.hover = srh;
                app.side_hover = sh;
                app.mru_ui.welcome_hover = wh;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            if (link != app.hover_link) setHoverLink(link);
            const next_cursor = cursorId();
            if (next_cursor != prev_cursor) _ = w.SetCursor(w.LoadCursorW(null, next_cursor));
            return 0;
        },
        w.WM_SETCURSOR => if (w.loword(lp) == w.HTCLIENT) {
            _ = w.SetCursor(w.LoadCursorW(null, cursorId()));
            return 1;
        },
        w.WM_MOUSELEAVE => {
            app.tracking_mouse = false;
            if (app.lb.open) {
                if (app.lb.hover != null) {
                    app.lb.hover = null;
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                }
                return 0;
            }
            app.hover_text = false;
            if (app.hdrag == null) app.v.bar_hover = null;
            if (app.v.checkbox_hover != null) {
                app.v.checkbox_hover = null;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            if (app.vscroll_active == .none and app.vscroll_hover != .none) {
                app.vscroll_hover = .none;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            setHoverLink(null);
            if (app.toc.hover != null or app.files.hover != null or app.search.hover != null or app.side_hover != null or app.mru_ui.hover != null or app.mru_ui.welcome_hover != null) {
                app.toc.hover = null;
                app.files.hover = null;
                app.search.hover = null;
                app.side_hover = null;
                app.mru_ui.hover = null;
                app.mru_ui.welcome_hover = null;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            app.tb.pressed = null;
            setToolbarHover(null);
            if (app.fb.hover != null or app.fb.pressed != null) {
                app.fb.hover = null;
                app.fb.pressed = null;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            if (app.banner_hover != null) {
                app.banner_hover = null;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            return 0;
        },
        w.WM_LBUTTONDOWN => {
            const p = toDip(lp);
            if (app.lb.open) {
                onLightboxDown(hwnd, p.x, p.y);
                return 0;
            }
            if (toolbar.Toolbar.hit(p.x, p.y, toolbarEnabled())) |b| {
                app.tb.pressed = b;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
                return 0;
            }
            if (app.mru_ui.open) {
                if (recentPopoverRect()) |pr| {
                    if (p.x >= pr.left and p.x < pr.right and p.y >= pr.top and p.y < pr.bottom) {
                        if (app.mru_ui.hitPopover(pr, &app.recent_folders, &app.recent_files, p.x, p.y)) |hit| {
                            switch (hit) {
                                .clear => clearRecent(),
                                .item => |ref| activateRecentItem(ref, false),
                            }
                        }
                        return 0;
                    }
                }
                closeRecent();
                return 0;
            }
            if (bannerHit(p.x, p.y)) |hit| {
                onBannerClick(hit);
                return 0;
            }
            if (app.banner_open) {
                app.banner_open = false;
                app.banner_hover = null;
                syncChildEdits();
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            if (app.find_open) {
                const fr = findRect();
                if (findbar.FindBar.contains(fr, p.x, p.y)) {
                    if (findbar.FindBar.hitButton(fr, p.x, p.y, app.matches.items.len > 0)) |b| {
                        app.fb.pressed = b;
                        _ = w.InvalidateRect(hwnd, null, w.FALSE);
                    } else if (app.find_edit) |e| {
                        _ = w.SetFocus(e);
                    }
                    return 0;
                }
            }
            if (p.x < tocW() and p.y >= sideTop()) {
                if (app.side == .files) {
                    if (app.files.hit(p.x, p.y - sideTop(), tocm.width)) |h| {
                        if (h == .filter_input) {
                            focusFilesFilter(false);
                            return 0;
                        }
                    }
                } else if (app.side == .search) {
                    if (app.search.hit(p.x, p.y - sideTop(), tocm.width)) |h| {
                        if (h == .input) {
                            focusSearchInput(false);
                            return 0;
                        }
                    }
                }
            }
            if (onVbarDown(hwnd, p.x, p.y)) return 0;
            if (barAtClient(p.x, p.y)) |i| {
                const it = app.v.items[i];
                const bar = view.hbar(it).?;
                const dx = p.x - tocW();
                if (dx >= bar.thumb.left and dx < bar.thumb.right) {
                    app.hdrag = .{ .block = i, .x0 = p.x, .sx0 = it.sx, .ratio = app.v.barRatio(i) };
                    _ = w.SetCapture(hwnd);
                } else {
                    _ = app.v.setScrollX(i, it.sx + (if (dx < bar.thumb.left) -it.w else it.w) * 0.8); // page
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                }
                return 0;
            }
            if (!inContent(p.x, p.y)) return 0;
            _ = w.SetFocus(hwnd); // out of the find box
            if (checkboxAtClient(p.x, p.y)) |cb| {
                app.down_checkbox = cb;
                _ = w.SetCapture(hwnd);
                return 0;
            }
            const pos = posAtClient(p.x, p.y);
            // Third click of a triple-click: the whole paragraph.
            if (@as(u32, @bitCast(w.GetMessageTime() -% app.dbl_time)) <= w.GetDoubleClickTime() and @abs(p.x - app.dbl_x) < 4 and @abs(p.y - app.dbl_y) < 4) {
                app.expand_hist.clear();
                app.caret_x = null;
                if (app.doc) |d| if (d.spanAt(pos)) |sp| {
                    setSelection(sp.start, sp.start + sp.len);
                    if (app.caret_browsing) {
                        app.caret_pos = app.sel_b;
                        app.caret_active = true;
                    } else {
                        hideCaret();
                    }
                };
                app.dbl_time = 0;
                return 0;
            }
            app.expand_hist.clear();
            app.caret_x = null;
            const text_pos = textPosAtClient(p.x, p.y);
            const link = linkAtCursor(lp);
            const shift = w.GetKeyState(w.VK_SHIFT) < 0;
            if (shift) {
                if (app.sel_a == app.sel_b and app.caret_active) app.sel_a = app.caret_pos;
                app.sel_b = pos; // extend
                if (text_pos != null or app.caret_browsing) {
                    app.caret_pos = pos;
                    app.caret_active = true;
                    resetCaretIdleTimer();
                }
            } else {
                app.sel_a = pos;
                app.sel_b = pos;
                if (text_pos) |tp| {
                    if (!linkWillNavigate(link)) {
                        placeCaret(tp);
                    } else if (!app.caret_browsing) {
                        hideCaret();
                    }
                } else if (!app.caret_browsing) {
                    hideCaret();
                }
            }
            app.selecting = true;
            app.sel_moved = shift;
            app.down_x = p.x;
            app.down_y = p.y;
            app.down_link = link;
            _ = w.SetCapture(hwnd);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
            return 0;
        },
        w.WM_RBUTTONUP => {
            if (!app.lb.open and !app.mru_ui.open) {
                const p = toDip(lp);
                if (bannerHit(p.x, p.y)) |hit| {
                    switch (hit) {
                        .header, .header_copy => copyWarningsAllOrSingle(),
                        .row, .row_copy => |idx| copyWarningRow(idx),
                        .drawer_pad => {},
                    }
                    return 0;
                }
            }
            return w.DefWindowProcW(hwnd, msg, wp, lp);
        },
        w.WM_LBUTTONDBLCLK => {
            const p = toDip(lp);
            if (app.lb.open) {
                if (lbHit(p.x, p.y) == .image) {
                    const lk = app.imgs.look(app.lb.img);
                    app.lb.toggleZoomAt(app.client_w, app.client_h, lk.w, lk.h, p.x, p.y);
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                }
                return 0;
            }
            if (app.find_open) {
                const fr = findRect();
                if (findbar.FindBar.contains(fr, p.x, p.y)) {
                    if (findbar.FindBar.hitButton(fr, p.x, p.y, app.matches.items.len > 0)) |b| {
                        app.fb.pressed = b;
                        _ = w.InvalidateRect(hwnd, null, w.FALSE);
                    }
                    return 0;
                }
            }
            if (bannerHit(p.x, p.y) == null and onVbarDown(hwnd, p.x, p.y)) return 0;
            if (!inContent(p.x, p.y)) return 0;
            if (blockSvgAtClient(p.x, p.y)) |img_idx| {
                openLightbox(img_idx);
                return 0;
            }
            if (checkboxAtClient(p.x, p.y)) |cb| {
                app.down_checkbox = cb;
                _ = w.SetCapture(hwnd);
                return 0;
            }
            app.expand_hist.clear();
            app.caret_x = null;
            if (app.doc) |d| {
                const word = d.wordAt(posAtClient(p.x, p.y));
                setSelection(word.start, word.start + word.len);
                if (app.caret_browsing) {
                    app.caret_pos = app.sel_b;
                    app.caret_active = true;
                } else {
                    hideCaret();
                }
            }
            app.dbl_time = w.GetMessageTime();
            app.dbl_x = p.x;
            app.dbl_y = p.y;
            return 0;
        },
        w.WM_MOUSEHWHEEL => {
            const delta: f32 = @floatFromInt(@as(i16, @bitCast(w.hiword(wp))));
            if (app.lb.open) {
                const lk = app.imgs.look(app.lb.img);
                app.lb.panBy(app.client_w, app.client_h, lk.w, lk.h, -delta / 120 * 48, 0);
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
                return 1;
            }
            var pt: w.POINT = .{ .x = w.xParam(lp), .y = w.yParam(lp) }; // screen coordinates
            _ = w.ScreenToClient(hwnd, &pt);
            scrollWide(@as(f32, @floatFromInt(pt.x)) * 96 / app.dpi, @as(f32, @floatFromInt(pt.y)) * 96 / app.dpi, delta / 120 * 3 * lineStep());
            return 1;
        },
        w.WM_CAPTURECHANGED => {
            if (app.lb.open) {
                app.lb.clearInput();
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            app.hdrag = null;
            app.selecting = false;
            app.down_checkbox = null;
            _ = w.KillTimer(hwnd, TIMER_AUTOSCROLL);
            if (app.vscroll_active != .none) {
                app.vscroll_active = .none;
                _ = w.KillTimer(hwnd, TIMER_VSCROLL);
                app.vscroll_hover = vbarHit(app.mouse_x, app.mouse_y);
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            return 0;
        },
        w.WM_LBUTTONUP => {
            const p = toDip(lp);
            if (app.lb.open) {
                onLightboxUp(p.x, p.y);
                return 0;
            }
            if (app.vscroll_active != .none) {
                _ = w.ReleaseCapture(); // ends the drag/track (WM_CAPTURECHANGED)
                app.hover_text = textPosAtClient(p.x, p.y) != null;
                setHoverLink(linkAtCursor(lp));
                _ = w.SetCursor(w.LoadCursorW(null, cursorId()));
                return 0;
            }
            if (app.hdrag != null) {
                _ = w.ReleaseCapture(); // ends the drag (WM_CAPTURECHANGED)
                return 0;
            }
            if (app.tb.pressed) |pressed| {
                app.tb.pressed = null;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
                if (toolbar.Toolbar.hit(p.x, p.y, toolbarEnabled()) == pressed) {
                    if (pressed != .recent and app.mru_ui.open) closeRecent();
                    switch (pressed) {
                        .toc => toggleToc(),
                        .back => _ = navigate(.back),
                        .forward => _ = navigate(.forward),
                        .recent => toggleRecent(),
                    }
                    // The enabled state may have changed under the cursor.
                    setToolbarHover(toolbar.Toolbar.hit(p.x, p.y, toolbarEnabled()));
                }
                return 0;
            }
            if (app.fb.pressed) |pressed| {
                app.fb.pressed = null;
                const fr = findRect();
                if (app.find_open and findbar.FindBar.hitButton(fr, p.x, p.y, app.matches.items.len > 0) == pressed) {
                    switch (pressed) {
                        .prev => findStep(-1),
                        .next => findStep(1),
                        .close => closeFind(),
                    }
                }
                app.fb.hover = if (app.find_open) findbar.FindBar.hitButton(findRect(), p.x, p.y, app.matches.items.len > 0) else null;
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
                return 0;
            }
            if (p.x < tocW() and p.y >= chromeH()) {
                if (p.y < sideTop()) {
                    if (tabAt(p.x)) |t| setSide(t);
                } else if (app.side == .files) {
                    if (app.files.hit(p.x, p.y - sideTop(), tocm.width)) |h| filesClick(h);
                } else if (app.side == .search) {
                    if (app.search.hit(p.x, p.y - sideTop(), tocm.width)) |h| searchClick(h);
                } else if (app.toc.hit(p.x, p.y - sideTop())) |i| {
                    _ = w.SetFocus(hwnd);
                    jumpToBlock(app.toc.entries.items[i].block);
                }
                return 0;
            }
            if (app.doc == null and !app.files.hasRoot() and app.error_msg == null) {
                if (app.mru_ui.hitWelcome(app.client_w, app.client_h, chromeH(), &app.recent_folders, &app.recent_files, p.x, p.y)) |ref| {
                    activateRecentItem(ref, true);
                    return 0;
                }
            }
            if (app.down_checkbox) |down_cb| {
                app.down_checkbox = null;
                _ = w.ReleaseCapture();
                if (checkboxAtClient(p.x, p.y) == down_cb) toggleCheckbox(down_cb);
                return 0;
            }
            if (app.selecting) {
                const moved = app.sel_moved;
                _ = w.ReleaseCapture(); // ends the drag (WM_CAPTURECHANGED)
                // A click without dragging follows a link (if it went down and up on the same one).
                if (!moved) if (app.down_link) |dl| if (linkAtCursor(lp) == dl and linkWillNavigate(dl)) followLink(dl);
            }
            return 0;
        },
        w.WM_DROPFILES => {
            // Open the first Markdown file among those dropped; anything else is refused.
            const drop: w.HDROP = @ptrFromInt(wp);
            var buf: [w.MAX_PATH_W]u16 = undefined;
            var found: usize = 0;
            var folder = false;
            const count = w.DragQueryFileW(drop, 0xFFFFFFFF, null, 0);
            var k: u32 = 0;
            while (k < count) : (k += 1) {
                const n = w.DragQueryFileW(drop, k, &buf, buf.len);
                if (n == 0 or n >= buf.len) continue;
                folder = isFolder(buf[0..n :0]);
                if (folder or extIn(buf[0..n], &dm.markdown_exts)) {
                    found = n;
                    break;
                }
            }
            w.DragFinish(drop);
            if (folder) {
                openFolder(buf[0..found]);
            } else if (found > 0) {
                pushHistory();
                _ = loadFile(buf[0..found], false);
            } else {
                showNotice("Not a Markdown file: mdview opens folders and .md, .markdown, .mdown, .mkd, .mkdn, .mdwn, .mdx and .txt files");
            }
            return 0;
        },
        w.WM_TIMER => if (wp == TIMER_NOTICE) {
            _ = w.KillTimer(hwnd, TIMER_NOTICE);
            if (app.notice) |n| d2d.release(n);
            app.notice = null;
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
            return 0;
        } else if (wp == TIMER_AUTOSCROLL) {
            autoScroll();
            return 0;
        } else if (wp == TIMER_RELOAD) {
            _ = w.KillTimer(hwnd, TIMER_RELOAD);
            const t = lastWriteTime(app.path[0..app.path_len :0]);
            if (t == 0) {
                _ = w.SetTimer(hwnd, TIMER_RELOAD, 250, null); // mid atomic-save; retry
            } else if (t != app.file_time or stylesheetsChanged() or app.imgs.filesChanged()) {
                _ = loadFile(app.path[0..app.path_len], true);
            }
            return 0;
        } else if (wp == TIMER_CARET_IDLE) {
            _ = w.KillTimer(hwnd, TIMER_CARET_IDLE);
            if (app.caret_active and !app.caret_browsing) hideCaret();
            return 0;
        } else if (wp == TIMER_VSCROLL) {
            if (app.vscroll_active == .track_up or app.vscroll_active == .track_down) {
                if (vbarGeom()) |g| {
                    if (app.mouse_x >= g.lane.left and app.mouse_x <= g.lane.right) {
                        if (app.vscroll_active == .track_up and app.mouse_y < g.thumb.top) {
                            scrollTo(app.scroll - pageStep());
                        } else if (app.vscroll_active == .track_down and app.mouse_y >= g.thumb.bottom) {
                            scrollTo(app.scroll + pageStep());
                        }
                    }
                    _ = w.SetTimer(hwnd, TIMER_VSCROLL, 60, null);
                } else {
                    _ = w.ReleaseCapture();
                }
            } else {
                _ = w.KillTimer(hwnd, TIMER_VSCROLL);
            }
            return 0;
        },
        w.WM_SETTINGCHANGE => {
            if (lp != 0) {
                const s: [*:0]const u16 = @ptrFromInt(@as(usize, @bitCast(lp)));
                if (std.mem.eql(u16, std.mem.span(s), L("ImmersiveColorSet"))) {
                    app.dark = systemDark();
                    app.doc_style.setDark(app.dark);
                    app.res.setStyle(app.doc_style.computed);
                    if (app.rt != null) app.res.setPalette(palette());
                    app.imgs.setThemeVars(app.dark, palette().get(.text), app.doc_style.computed.svg_vars);
                    refreshWarnings(true);
                    applyDarkTitle();
                    invalidateEditBrush();
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                }
            }
        },
        w.WM_COMMAND => {
            const code = w.hiword(wp);
            if (editControlFor(lp)) |kind| {
                switch (code) {
                    w.EN_CHANGE => switch (kind) {
                        .find => runFind(),
                        .files_filter => onFilesFilterChange(),
                        .search => onSearchQueryChange(),
                    },
                    w.EN_SETFOCUS => switch (kind) {
                        .files_filter => {
                            app.files.filter_focused = true;
                            _ = w.InvalidateRect(hwnd, null, w.FALSE);
                        },
                        .search => {
                            app.search.focused = true;
                            _ = w.InvalidateRect(hwnd, null, w.FALSE);
                        },
                        .find => {},
                    },
                    w.EN_KILLFOCUS => switch (kind) {
                        .files_filter => {
                            app.files.filter_focused = false;
                            syncChildEdits();
                            _ = w.InvalidateRect(hwnd, null, w.FALSE);
                        },
                        .search => {
                            app.search.focused = false;
                            syncChildEdits();
                            _ = w.InvalidateRect(hwnd, null, w.FALSE);
                        },
                        .find => {},
                    },
                    else => {},
                }
                return 0;
            }
        },
        w.WM_CTLCOLOREDIT => {
            // The find, filter, and search edit boxes in the theme's colours.
            const dc: w.HANDLE = @ptrFromInt(wp);
            _ = w.SetTextColor(dc, colorRef(palette().get(.text)));
            _ = w.SetBkColor(dc, colorRef(palette().get(.code_bg)));
            if (app.edit_brush == null) app.edit_brush = w.CreateSolidBrush(colorRef(palette().get(.code_bg)));
            return @bitCast(@intFromPtr(app.edit_brush));
        },
        images.WM_IMAGE => {
            switch (app.imgs.onDecoded(lp)) {
                .none => {},
                .repaint => {
                    refreshWarnings(false);
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                },
                .relayout => {
                    app.laid_w = -1;
                    refreshWarnings(false);
                    _ = w.InvalidateRect(hwnd, null, w.FALSE);
                },
            }
            return 0;
        },
        searchm.WM_SEARCH => {
            if (app.search.onResult(lp)) {
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
            return 0;
        },
        w.WM_DESTROY => {
            app.search.cancelSearch();
            w.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return w.DefWindowProcW(hwnd, msg, wp, lp);
}

fn onKey(vk: u32) bool {
    const ctrl = w.GetKeyState(w.VK_CONTROL) < 0;
    const shift = w.GetKeyState(w.VK_SHIFT) < 0;
    const alt = w.GetKeyState(w.VK_MENU) < 0;
    if (alt) return false;
    if (app.lb.open) return onLightboxKey(vk, ctrl);
    const page = pageStep();
    if (ctrl) {
        switch (vk) {
            w.VK_F4 => _ = w.DestroyWindow(app.hwnd.?),
            'W' => if (shift) shrinkSelection() else expandSelection(),
            w.VK_OEM_PLUS, w.VK_ADD => zoom(1.1),
            w.VK_OEM_MINUS, w.VK_SUBTRACT => zoom(1.0 / 1.1),
            '0' => zoom(1 / app.res.zoom),
            '1' => setDialect(.commonmark),
            '2' => setDialect(.github),
            '3' => setDialect(.obsidian),
            'B' => toggleToc(),
            'A' => if (app.doc) |d| {
                app.expand_hist.clear();
                app.caret_x = null;
                setSelection(0, @intCast(d.text.items.len));
                if (app.caret_browsing) {
                    app.caret_pos = @intCast(d.text.items.len);
                    app.caret_active = true;
                }
            },
            'C' => copySelection(),
            'F' => if (shift) openFolderSearch() else openFind(),
            'P' => openFilesFilter(),
            'R' => toggleRecent(),
            'Z' => stepHistory(shift),
            'Y' => stepHistory(true),
            w.VK_LEFT => if (hasCaretOrSelection()) moveCaret(.word_left, shift) else return false,
            w.VK_RIGHT => if (hasCaretOrSelection()) moveCaret(.word_right, shift) else return false,
            w.VK_HOME => if (hasCaretOrSelection()) moveCaret(.doc_start, shift) else scrollTo(0),
            w.VK_END => if (hasCaretOrSelection()) moveCaret(.doc_end, shift) else scrollTo(app.v.height),
            else => return false,
        }
        return true;
    }
    if (app.mru_ui.open) {
        switch (vk) {
            w.VK_UP => {
                app.mru_ui.moveSelection(&app.recent_folders, &app.recent_files, -1, recentPopoverRect(), false);
                _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
                return true;
            },
            w.VK_DOWN => {
                app.mru_ui.moveSelection(&app.recent_folders, &app.recent_files, 1, recentPopoverRect(), false);
                _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
                return true;
            },
            w.VK_RETURN => {
                if (app.mru_ui.sel) |ref| activateRecentItem(ref, false);
                return true;
            },
            w.VK_ESCAPE => {
                closeRecent();
                return true;
            },
            else => {},
        }
    }
    if (app.doc == null and !app.files.hasRoot() and app.error_msg == null) {
        switch (vk) {
            w.VK_UP => {
                app.mru_ui.moveSelection(&app.recent_folders, &app.recent_files, -1, null, true);
                _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
                return true;
            },
            w.VK_DOWN => {
                app.mru_ui.moveSelection(&app.recent_folders, &app.recent_files, 1, null, true);
                _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
                return true;
            },
            w.VK_RETURN => {
                if (app.mru_ui.welcome_sel) |ref| {
                    activateRecentItem(ref, true);
                    return true;
                }
            },
            else => {},
        }
    }
    switch (vk) {
        w.VK_F7 => toggleCaretBrowsing(),
        w.VK_LEFT => if (hasCaretOrSelection()) moveCaret(.char_left, shift) else return false,
        w.VK_RIGHT => if (hasCaretOrSelection()) moveCaret(.char_right, shift) else return false,
        w.VK_UP => if (hasCaretOrSelection()) moveCaret(.line_up, shift) else scrollTo(app.scroll - lineStep()),
        w.VK_DOWN => if (hasCaretOrSelection()) moveCaret(.line_down, shift) else scrollTo(app.scroll + lineStep()),
        w.VK_PRIOR => scrollTo(app.scroll - page),
        w.VK_NEXT => scrollTo(app.scroll + page),
        w.VK_SPACE => {
            if (!shift and app.caret_active and app.sel_a == app.sel_b) {
                if (app.doc) |d| if (d.taskBlockAt(app.caret_pos)) |tb| {
                    resetCaretIdleTimer();
                    toggleCheckbox(tb);
                    return true;
                };
            }
            scrollTo(app.scroll + if (shift) -page else page);
        },
        w.VK_RETURN => {
            if (!shift and app.caret_active and app.sel_a == app.sel_b) {
                if (app.doc) |d| if (d.spanLocAt(app.caret_pos)) |loc| {
                    if (d.linkAt(loc.runs, app.caret_pos)) |link_idx| {
                        if (linkWillNavigate(link_idx)) followLink(link_idx);
                        return true;
                    }
                    if (d.taskBlockAt(app.caret_pos)) |tb| {
                        resetCaretIdleTimer();
                        toggleCheckbox(tb);
                        return true;
                    }
                };
            }
            return false;
        },
        w.VK_HOME => if (hasCaretOrSelection()) moveCaret(.line_home, shift) else scrollTo(0),
        w.VK_END => if (hasCaretOrSelection()) moveCaret(.line_end, shift) else scrollTo(app.v.height),
        w.VK_BACK => _ = navigate(.back),
        w.VK_F5 => if (app.path_len > 0) {
            _ = loadFile(app.path[0..app.path_len], true);
        },
        w.VK_F3 => if (app.find_open and app.find_len > 0) findStep(if (shift) -1 else 1) else openFind(),
        // Esc: close recent popover -> close find box -> close warnings drawer -> clear selection -> dismiss caret -> close window.
        w.VK_ESCAPE => if (app.mru_ui.open) closeRecent() else if (app.find_open) closeFind() else if (app.banner_open) {
            app.banner_open = false;
            app.banner_hover = null;
            syncChildEdits();
            _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
        } else if (app.sel_a != app.sel_b) {
            app.expand_hist.clear();
            app.caret_x = null;
            if (app.caret_browsing) {
                setSelection(app.caret_pos, app.caret_pos);
            } else {
                setSelection(0, 0);
                hideCaret();
            }
        } else if (app.caret_active or app.caret_browsing) {
            app.expand_hist.clear();
            disableCaretBrowsing();
        } else {
            _ = w.DestroyWindow(app.hwnd.?);
        },
        else => return false,
    }
    return true;
}

// ---------------------------------------------------------------- painting

fn palette() *const theme.Palette {
    return &app.doc_style.computed.palette;
}

fn ensureTarget() bool {
    if (app.rt != null) return true;
    const hwnd = app.hwnd orelse return false;
    var rc: w.RECT = undefined;
    _ = w.GetClientRect(hwnd, &rc);
    var rt: ?*d2d.HwndRenderTarget = null;
    const hr = app.d2f.vtbl.CreateHwndRenderTarget(app.d2f, &.{ .type = if (software) 1 else 0, .dpi_x = app.dpi, .dpi_y = app.dpi }, &.{
        .hwnd = hwnd,
        .size = .{ .width = @intCast(rc.right - rc.left), .height = @intCast(rc.bottom - rc.top) },
    }, &rt);
    if (!d2d.succeeded(hr)) return false;
    app.rt = rt;
    app.res.createBrushes(rt.?, palette());
    mark("target");
    app.laid_w = -1; // layouts hold brushes from the old target
    return true;
}

fn discardTarget() void {
    app.v.release();
    app.search.releaseLayouts();
    releaseBanner();
    app.imgs.releaseBitmaps();
    app.res.releaseBrushes();
    if (app.rt) |rt| d2d.release(rt);
    app.rt = null;
    app.laid_w = -1;
}

fn paint() void {
    if (!ensureTarget()) return;
    if (app.laid_w != contentW()) relayout();
    syncView();
    if (app.first_paint) mark("layout");
    const rt = app.rt.?;
    const t_paint = qpc();
    rt.beginDraw();
    rt.setTransform(.{});
    rt.clear(palette().get(.bg));
    if (app.doc) |d| {
        app.imgs.realize(rt);
        app.v.paint(rt, &app.res, d, &app.imgs, .{
            .sel_a = @min(app.sel_a, app.sel_b),
            .sel_b = @max(app.sel_a, app.sel_b),
            .caret = if (app.caret_active) app.caret_pos else null,
            .dpi = app.dpi,
            .matches = if (app.find_open) app.matches.items else &.{},
            .current = if (app.find_open) app.match_current else null,
        }, tocW(), app.scroll, app.client_h);
        paintScrollbar(rt);
    } else if (app.files.hasRoot() and app.error_msg == null) {
        paintMessage(rt, "Pick a Markdown file from the list — or press Ctrl+P to filter, Ctrl+Shift+F to search.");
    } else if (app.error_msg) |msg| {
        paintMessage(rt, msg);
    } else {
        app.mru_ui.paintWelcome(rt, &app.res, app.client_w, app.client_h, chromeH(), &app.recent_folders, &app.recent_files);
    }
    if (tocW() > 0) paintSidebar(rt);
    if (app.doc != null) paintBanner(rt);
    paintFind(rt);
    if (recentPopoverRect()) |pr| app.mru_ui.paintPopover(rt, &app.res, pr, &app.recent_folders, &app.recent_files);
    app.tb.paint(rt, &app.res, app.client_w, toolbarEnabled(), .init(.{
        .toc = app.toc_open and tocW() > 0,
        .back = false,
        .forward = false,
        .recent = app.mru_ui.open,
    }));
    paintPill(rt);
    if (app.lb.open) app.lb.paint(rt, &app.res, &app.imgs, app.pill_fmt, app.client_w, app.client_h, app.dpi, app.dark);
    const hr_end = rt.endDraw();
    paint_ms = msSince(t_paint);
    if (trace and !app.first_paint) updateTitle();
    if (hr_end == d2d.RECREATE_TARGET) {
        discardTarget();
        _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
    }
    if (app.first_paint) {
        mark("drawn");
        app.first_paint = false;
        app.startup_ms = msSinceProcessStart();
        updateTitle();
    }
}

fn paintMessage(rt: *d2d.HwndRenderTarget, msg: []const u8) void {
    var buf: [512]u16 = undefined;
    const n = w.MultiByteToWideChar(w.CP_UTF8, 0, msg.ptr, @intCast(msg.len), &buf, buf.len);
    const f = app.res.body orelse return;
    const lay = app.res.dw.createTextLayout(buf[0..@intCast(n)], f, @max(100, app.client_w - 2 * theme.margin)) orelse return;
    defer d2d.release(lay);
    rt.drawText(tocW() + theme.margin, toolbar.height + theme.margin, lay, app.res.brush(.muted));
}

// ---------------------------------------------------------------- sidebar

const tab_h: f32 = 32;

/// Top of the sidebar's panel (below the toolbar, the warning bar and the tabs).
fn sideTop() f32 {
    return chromeH() + tab_h;
}

fn sideH() f32 {
    return @max(0, app.client_h - sideTop());
}

fn tabAt(x: f32) ?Side {
    if (x < 0 or x >= tocm.width) return null;
    const third = tocm.width / 3.0;
    return if (x < third) .contents else if (x < 2.0 * third) .files else .search;
}

fn handCursor() bool {
    if (app.mru_ui.open) return app.mru_ui.hover != null;
    const banner_hand = if (app.banner_hover) |h| switch (h) {
        .header_copy, .row_copy => true,
        .header => app.warns.items.items.len > 1 or (app.warns.items.items.len == 1 and app.warns.items.items[0].block != null),
        .row => |idx| idx < app.warns.items.items.len and app.warns.items.items[idx].block != null,
        .drawer_pad => false,
    } else false;
    const files_hand = if (app.files.hover) |fh| fh != .filter_input else false;
    const search_hand = if (app.search.hover) |sh| sh != .input else false;
    const welcome_hand = app.doc == null and !app.files.hasRoot() and app.error_msg == null and app.mru_ui.welcome_hover != null;
    const find_hand = app.find_open and if (app.fb.hover) |b| findbar.FindBar.isEnabled(b, app.matches.items.len > 0) else false;
    return banner_hand or find_hand or app.hover_link != null or app.v.checkbox_hover != null or app.toc.hover != null or files_hand or search_hand or app.side_hover != null or welcome_hand;
}

fn setSide(t: Side) void {
    if (app.side == t) return;
    app.side = t;
    saveSideSetting();
    if (t == .search and app.files.hasRoot()) app.files.ensureIndex(false);
    syncChildEdits();
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

/// Tabs ("Contents | Files | Search") and the current tab's panel.
fn paintSidebar(rt: *d2d.HwndRenderTarget) void {
    const res = &app.res;
    const top = chromeH();
    const wd = tocm.width;
    const tab_w = wd / 3.0;
    rt.fillRect(.{ .left = 0, .top = top, .right = wd, .bottom = top + tab_h }, res.brush(.table_head));
    rt.fillRect(.{ .left = wd - 1, .top = top, .right = wd, .bottom = top + tab_h }, res.brush(.rule));
    rt.fillRect(.{ .left = 0, .top = top + tab_h - 1, .right = wd - 1, .bottom = top + tab_h }, res.brush(.rule));
    const tabs = [_]Side{ .contents, .files, .search };
    const names = [_][]const u16{ L("Contents"), L("Files"), L("Search") };
    for (tabs, names, &app.tab_labels, 0..) |t, label, *lab, idx| {
        const x0 = @as(f32, @floatFromInt(idx)) * tab_w;
        const active = app.side == t;
        if (app.side_hover == t and !active) rt.fillRoundedRect(.{ .left = x0 + 4, .top = top + 4, .right = x0 + tab_w - 4, .bottom = top + tab_h - 5 }, 4, res.brush(.inline_bg));
        if (active) rt.fillRect(.{ .left = x0 + 10, .top = top + tab_h - 3, .right = x0 + tab_w - 10, .bottom = top + tab_h - 1 }, res.brush(.link));
        if (lab.* == null) if (app.toc.fmt) |f| {
            lab.* = res.dw.createTextLayout(label, f, tab_w);
            if (lab.*) |l| l.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
        };
        if (lab.*) |l| rt.drawText(x0, top + (tab_h - l.metrics().height) / 2 - 1, l, res.brush(if (active) .text else .muted));
    }
    switch (app.side) {
        .contents => if (app.doc) |d| {
            app.toc.clampScroll(sideH());
            _ = app.toc.track(&app.v, tocDocTop(), app.scroll, sideH());
            app.toc.realize(res.dw, d, sideH());
            app.toc.paint(rt, res, sideTop(), sideH());
        } else {
            rt.fillRect(.{ .left = 0, .top = sideTop(), .right = wd, .bottom = app.client_h }, res.brush(.table_head));
            rt.fillRect(.{ .left = wd - 1, .top = sideTop(), .right = wd, .bottom = app.client_h }, res.brush(.rule));
        },
        .files => app.files.paint(rt, res, sideTop(), wd, sideH(), app.path[0..app.path_len], isChildVisible(app.files_filter_edit)),
        .search => app.search.paint(rt, res, sideTop(), wd, sideH(), isChildVisible(app.search_edit)),
    }
}

/// A click in the Files tab: up a folder, filter box, into a subfolder, or open a file.
fn filesClick(h: filesm.Hit) void {
    switch (h) {
        .up => app.files.up(),
        .filter_input => focusFilesFilter(false),
        .filter_clear => {
            if (app.files_filter_edit) |e| {
                _ = w.SetWindowTextW(e, L(""));
                _ = w.SetFocus(e);
            }
        },
        .entry => |i| if (app.files.isDir(i)) app.files.enter(i) else {
            var buf: [w.MAX_PATH_W]u16 = undefined;
            const path = app.files.pathOf(i, &buf) orelse return;
            if (!std.mem.eql(u16, path, app.path[0..app.path_len])) {
                pushHistory();
                _ = loadFile(path, false);
            }
            if (app.hwnd) |hwnd| _ = w.SetFocus(hwnd);
        },
        .filter_entry => |i| {
            const path = app.files.filterPathOf(i) orelse return;
            app.files.filter_sel = i;
            if (!std.mem.eql(u16, path, app.path[0..app.path_len])) {
                pushHistory();
                _ = loadFile(path, false);
            }
            if (app.hwnd) |hwnd| _ = w.SetFocus(hwnd);
        },
    }
    app.files.hover = null;
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn searchClick(h: searchm.PanelHit) void {
    switch (h) {
        .input => focusSearchInput(false),
        .clear => {
            if (app.search_edit) |e| {
                _ = w.SetWindowTextW(e, L(""));
                _ = w.SetFocus(e);
            }
        },
        .row => |row_idx| {
            if (app.search.rows.items[row_idx] == .hit) app.search.selected = row_idx;
            openSearchRow(row_idx);
        },
    }
    app.search.hover = null;
    if (app.hwnd) |hwnd| _ = w.InvalidateRect(hwnd, null, w.FALSE);
}

/// Opens a folder in the Files tab, and its README.md (or index.md) if it has one.
fn openFolder(path: []const u16) void {
    app.files.open(path);
    app.files.ensureListed();
    app.side = .files;
    app.toc_open = true;
    saveLastFolder(app.files.rootPath());
    if (app.recent_folders.record(gpa, app.files.rootPath())) {
        mrum.saveRegistry(gpa, settings_key, L("RecentFolders"), &app.recent_folders);
    }
    refreshMruExists();
    app.search.cancelSearch();
    app.search.clearResults();
    if (app.files_filter_edit) |e| _ = w.SetWindowTextW(e, L(""));
    app.files.setFilter(&.{});
    if (app.files.readme()) |i| {
        var buf: [w.MAX_PATH_W]u16 = undefined;
        if (app.files.pathOf(i, &buf)) |p| {
            pushHistory();
            _ = loadFile(p, false);
        }
    }
    app.laid_w = -1;
    syncChildEdits();
    updateTitle();
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn isFolder(path: [:0]const u16) bool {
    const a = w.GetFileAttributesW(path);
    return a != w.INVALID_FILE_ATTRIBUTES and a & w.FILE_ATTRIBUTE_DIRECTORY != 0;
}

const banner_pad: f32 = 8;
const banner_row_h: f32 = 24;
const banner_drawer_max: f32 = 240;

fn releaseBanner() void {
    if (app.banner) |b| d2d.release(b);
    if (app.banner_toggle) |t| d2d.release(t);
    for (app.banner_rows.items) |r| if (r) |lay| d2d.release(lay);
    app.banner_rows.clearRetainingCapacity();
    app.banner = null;
    app.banner_toggle = null;
    app.banner_h = 0;
    app.banner_content_h = 0;
}

fn bannerDrawerH() f32 {
    if (!app.banner_open or app.banner_h == 0 or app.warns.items.items.len <= 1) return 0;
    return @min(banner_drawer_max, app.banner_content_h + 10);
}

fn rectContains(r: d2d.RectF, x: f32, y: f32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

fn bannerToggleW() f32 {
    if (app.warns.items.items.len > 1) return 76;
    if (app.warns.items.items.len == 1 and app.warns.items.items[0].block != null) return 60;
    return 0;
}

fn bannerHeaderCopyRect() d2d.RectF {
    const toggle_w = bannerToggleW();
    const copy_w: f32 = if (app.warns.items.items.len > 1) 66 else 48;
    const right = app.client_w - theme.margin - (if (toggle_w > 0) toggle_w + 8 else 0);
    const top = toolbar.height + 3;
    const bottom = @max(top + 18, toolbar.height + app.banner_h - 4);
    return .{ .left = right - copy_w, .top = top, .right = right, .bottom = bottom };
}

fn bannerRowCopyRect(ry: f32) d2d.RectF {
    const right = app.client_w - theme.margin - 8;
    return .{ .left = right - 48, .top = ry + 2, .right = right, .bottom = ry + banner_row_h - 2 };
}

fn bannerHit(x: f32, y: f32) ?BannerHit {
    if (app.banner_h == 0 or app.doc == null) return null;
    if (y >= toolbar.height and y < chromeH()) {
        if (rectContains(bannerHeaderCopyRect(), x, y)) return .header_copy;
        return .header;
    }
    const dh = bannerDrawerH();
    if (dh > 0 and y >= chromeH() and y < chromeH() + dh) {
        const rel = y - chromeH() - 5 + app.banner_scroll;
        if (rel >= 0) {
            const idx: usize = @intFromFloat(@floor(rel / banner_row_h));
            if (idx < app.warns.items.items.len) {
                const ry = chromeH() + 5 + @as(f32, @floatFromInt(idx)) * banner_row_h - app.banner_scroll;
                if (rectContains(bannerRowCopyRect(ry), x, y)) return .{ .row_copy = @intCast(idx) };
                return .{ .row = @intCast(idx) };
            }
        }
        return .drawer_pad; // drawer padding: absorb click
    }
    return null;
}

fn onBannerClick(hit: BannerHit) void {
    switch (hit) {
        .header_copy => copyWarningsAllOrSingle(),
        .header => {
            if (app.warns.items.items.len > 1) {
                app.banner_open = !app.banner_open;
                app.banner_scroll = 0;
                app.banner_hover = null;
                syncChildEdits();
                _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
            } else if (app.warns.items.items.len == 1) {
                if (app.warns.items.items[0].block) |b| jumpToBlock(b);
            }
        },
        .row_copy => |idx| copyWarningRow(idx),
        .row => |idx| {
            if (idx < app.warns.items.items.len) {
                if (app.warns.items.items[idx].block) |b| {
                    app.banner_open = false;
                    app.banner_hover = null;
                    syncChildEdits();
                    jumpToBlock(b);
                    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
                }
            }
        },
        .drawer_pad => {},
    }
}

fn currentDocPathUtf8(buf: []u8) []const u8 {
    return utf16ToUtf8Buf(app.path[0..app.path_len], buf);
}

fn copyWarningRow(idx: u32) void {
    if (idx >= app.warns.items.items.len) return;
    var pbuf: [1024]u8 = undefined;
    const doc_path = currentDocPathUtf8(&pbuf);
    const text = warnings.List.formatSingleForCopy(app.warns.items.items[idx], doc_path, gpa) catch return;
    defer gpa.free(text);
    if (copyUtf8ToClipboard(text)) showNotice("Copied warning to clipboard");
}

fn copyWarningsAllOrSingle() void {
    if (app.warns.isEmpty()) return;
    var pbuf: [1024]u8 = undefined;
    const doc_path = currentDocPathUtf8(&pbuf);
    const text = app.warns.formatAllForCopy(doc_path, gpa) catch return;
    defer gpa.free(text);
    if (copyUtf8ToClipboard(text)) {
        if (app.warns.items.items.len == 1) {
            showNotice("Copied warning to clipboard");
        } else {
            var nbuf: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&nbuf, "Copied {d} warnings to clipboard", .{app.warns.items.items.len}) catch "Copied warnings to clipboard";
            showNotice(msg);
        }
    }
}

/// Re-collects all document warnings (UTF-8 + qwire math & SVG diagnostics) and rebuilds
/// the warning bar when anything changed (or on layout/theme refresh).
fn refreshWarnings(force: bool) void {
    app.warns.clear();
    if (app.bad_utf8) |bad| {
        var msg: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&msg, "This file isn't valid UTF-8. The first bad byte is on line {d}, so some characters show as \u{FFFD}. Re-save it as UTF-8 to fix this.", .{bad.line}) catch "This file isn't valid UTF-8.";
        app.warns.add(.{ .source = .utf8, .kind = .syntax, .origin = "UTF-8", .message = s });
    }
    if (app.persist_warn_len > 0) {
        app.warns.add(.{ .source = .file, .kind = .unsupported, .origin = "file", .message = app.persist_warn[0..app.persist_warn_len] });
    }
    math.collectWarnings(&app.warns);
    if (app.doc) |d| {
        for (d.diagnostics.items) |md_diag| {
            app.warns.add(.{
                .source = .markdown,
                .kind = .syntax,
                .origin = "markdown",
                .location = .{ .line = md_diag.line, .column = md_diag.column },
                .message = md_diag.message,
            });
        }
        app.imgs.collectWarnings(d, &app.warns);
    }
    app.doc_style.collectWarnings(&app.warns);
    app.res.collectWarnings(&app.warns);

    const sig = app.warns.signature();
    if (!force and sig == app.warns_sig) return;
    app.warns_sig = sig;
    if (app.warns.items.items.len <= 1) app.banner_open = false;

    const old_h = app.banner_h;
    buildBanner();
    if (app.banner_h != old_h and !force and app.doc != null) {
        app.laid_w = -1; // chromeH changed; reposition blocks on next paint
    }
}

/// Builds the warning bar's summary and expanded row layouts for `app.warns`.
fn buildBanner() void {
    releaseBanner();
    if (app.warns.isEmpty()) return;
    const f = app.pill_fmt orelse app.res.body orelse return;
    const toggle_w = bannerToggleW();
    const copy_w: f32 = if (app.warns.items.items.len > 1) 66 else 48;
    const actions_w = copy_w + (if (toggle_w > 0) toggle_w + 16 else 10);
    const text_w = @max(100, app.client_w - 2 * theme.margin - actions_w);

    var sum_buf: [512]u8 = undefined;
    const sum = app.warns.formatSummary(&sum_buf);
    var wbuf: [512]u16 = undefined;
    const n = w.MultiByteToWideChar(w.CP_UTF8, 0, sum.ptr, @intCast(sum.len), &wbuf, wbuf.len);
    if (n <= 0) return;
    const lay = app.res.dw.createTextLayout(wbuf[0..@intCast(n)], f, text_w) orelse return;
    if (app.rt != null) lay.setBrush(app.res.brush(.warn_fg), .{ .start = 0, .length = 1 });
    app.banner = lay;
    app.banner_h = @ceil(lay.metrics().height + 2 * banner_pad);

    const hint: []const u8 = if (app.warns.items.items.len > 1)
        "Details \u{25BE}"
    else if (app.warns.items.items[0].block != null)
        "Go to \u{2197}"
    else
        "";
    if (hint.len > 0) {
        var hbuf: [32]u16 = undefined;
        const hn = w.MultiByteToWideChar(w.CP_UTF8, 0, hint.ptr, @intCast(hint.len), &hbuf, hbuf.len);
        if (hn > 0) app.banner_toggle = app.res.dw.createTextLayout(hbuf[0..@intCast(hn)], f, @max(toggle_w, 60));
    }

    if (app.warns.items.items.len > 1) {
        const row_w = @max(100, app.client_w - 2 * theme.margin - 72);
        for (app.warns.items.items) |entry| {
            var ebuf: [512]u8 = undefined;
            const es = warnings.List.formatEntry(entry, &ebuf);
            var ewbuf: [512]u16 = undefined;
            const en = w.MultiByteToWideChar(w.CP_UTF8, 0, es.ptr, @intCast(es.len), &ewbuf, ewbuf.len);
            const rlay = if (en > 0) app.res.dw.createTextLayout(ewbuf[0..@intCast(en)], f, row_w) else null;
            app.banner_rows.append(gpa, rlay) catch {
                if (rlay) |l| d2d.release(l);
            };
        }
        app.banner_content_h = @as(f32, @floatFromInt(app.warns.items.items.len)) * banner_row_h;
    }
}

/// Fixed warning bar at the top of the window, plus an optional dropdown drawer when expanded.
fn paintBanner(rt: *d2d.HwndRenderTarget) void {
    const lay = app.banner orelse return;
    const top = toolbar.height;
    const bottom = top + app.banner_h;
    rt.fillRect(.{ .left = 0, .top = top, .right = app.client_w, .bottom = bottom }, app.res.brush(.warn_bg));
    rt.fillRect(.{ .left = 0, .top = bottom - 1, .right = app.client_w, .bottom = bottom }, app.res.brush(.warn_fg));
    rt.drawText(theme.margin, top + banner_pad, lay, app.res.brush(.text));

    // Header "Copy" / "Copy all" button
    const copy_r = bannerHeaderCopyRect();
    const copy_hot = app.banner_hover != null and app.banner_hover.? == .header_copy;
    if (copy_hot) {
        rt.fillRoundedRect(copy_r, 4, app.res.brush(.code_bg));
    }
    if (app.pill_fmt) |pf| {
        const clabel = if (app.warns.items.items.len > 1) L("Copy all") else L("Copy");
        if (app.res.dw.createTextLayout(clabel, pf, copy_r.right - copy_r.left)) |ctl| {
            defer d2d.release(ctl);
            const cm = ctl.metrics();
            const cx = copy_r.left + (copy_r.right - copy_r.left - cm.width) * 0.5;
            const cy = copy_r.top + (copy_r.bottom - copy_r.top - cm.height) * 0.5;
            rt.drawText(cx, cy, ctl, app.res.brush(if (copy_hot) .link else .warn_fg));
        }
    }

    if (app.warns.items.items.len > 1) {
        const label = if (app.banner_open) L("Hide \u{25B4}") else L("Details \u{25BE}");
        if (app.pill_fmt) |pf| if (app.res.dw.createTextLayout(label, pf, 90)) |tl| {
            defer d2d.release(tl);
            const m = tl.metrics();
            rt.drawText(app.client_w - theme.margin - m.width, top + banner_pad, tl, app.res.brush(.warn_fg));
        };
    } else if (app.banner_toggle) |tl| {
        const m = tl.metrics();
        rt.drawText(app.client_w - theme.margin - m.width, top + banner_pad, tl, app.res.brush(.warn_fg));
    }

    const dh = bannerDrawerH();
    if (dh <= 0) return;
    const dtop = bottom;
    const dbot = dtop + dh;
    rt.fillRect(.{ .left = 0, .top = dtop, .right = app.client_w, .bottom = dbot }, app.res.brush(.code_bg));
    rt.fillRect(.{ .left = 0, .top = dbot - 1, .right = app.client_w, .bottom = dbot }, app.res.brush(.warn_fg));

    rt.pushClip(.{ .left = 0, .top = dtop, .right = app.client_w, .bottom = dbot - 1 });
    defer rt.popClip();
    for (app.banner_rows.items, 0..) |maybe_rlay, idx| {
        const ry = dtop + 5 + @as(f32, @floatFromInt(idx)) * banner_row_h - app.banner_scroll;
        if (ry + banner_row_h < dtop or ry > dbot) continue;
        const row_idx: u32 = @intCast(idx);
        const row_copy_hot = app.banner_hover != null and app.banner_hover.? == .row_copy and app.banner_hover.?.row_copy == row_idx;
        const hovered = row_copy_hot or (app.banner_hover != null and app.banner_hover.? == .row and app.banner_hover.?.row == row_idx);
        if (hovered) {
            rt.fillRect(.{ .left = 0, .top = ry, .right = app.client_w, .bottom = ry + banner_row_h }, app.res.brush(.warn_bg));
        }
        const entry = app.warns.items.items[idx];
        const ink: theme.Ink = if (entry.block != null and hovered and !row_copy_hot) .link else .text;
        if (maybe_rlay) |rlay| {
            const m = rlay.metrics();
            rt.drawText(theme.margin + 8, ry + (banner_row_h - m.height) / 2, rlay, app.res.brush(ink));
        }
        if (hovered) {
            const rcr = bannerRowCopyRect(ry);
            if (row_copy_hot) rt.fillRoundedRect(rcr, 4, app.res.brush(.code_bg));
            if (app.pill_fmt) |pf| if (app.res.dw.createTextLayout(L("Copy"), pf, rcr.right - rcr.left)) |ctl| {
                defer d2d.release(ctl);
                const cm = ctl.metrics();
                const cx = rcr.left + (rcr.right - rcr.left - cm.width) * 0.5;
                const cy = rcr.top + (rcr.bottom - rcr.top - cm.height) * 0.5;
                rt.drawText(cx, cy, ctl, app.res.brush(if (row_copy_hot) .link else .warn_fg));
            };
        }
    }
}

fn relayout() void {
    const d = app.doc orelse {
        app.laid_w = contentW();
        return;
    };
    // Keep the first visible block in place when the width (and so the height) changes.
    const place = app.keep_place orelse app.v.placeAt(app.scroll + chromeH());
    app.keep_place = null;
    const t0 = qpc();
    refreshWarnings(true);
    const h_before = app.banner_h;
    app.v.build(&app.res, d, &app.imgs, contentW(), chromeH());
    app.laid_w = contentW();
    if (place) |pl| if (pl.block < app.v.items.len) {
        app.scroll = app.v.items[pl.block].y - pl.off - chromeH();
    };
    var anchored: ?usize = null;
    if (app.anchor_len > 0) {
        anchored = d.findHeading(app.anchor[0..app.anchor_len]);
        if (anchored) |i| app.scroll = app.v.items[i].y - theme.margin / 2 - chromeH();
        app.anchor_len = 0;
    }
    if (app.search_jump.active) applySearchJump(d);
    clampScroll();
    syncView();
    // If layout/realize discovered math warnings that changed banner height, reposition once.
    if (app.banner_h != h_before) {
        app.v.build(&app.res, d, &app.imgs, contentW(), chromeH());
        app.laid_w = contentW();
        if (place) |pl| if (pl.block < app.v.items.len) {
            app.scroll = app.v.items[pl.block].y - pl.off - chromeH();
        };
        if (anchored) |i| app.scroll = app.v.items[i].y - theme.margin / 2 - chromeH();
        if (app.search_jump.active) applySearchJump(d);
        clampScroll();
        syncView();
    }
    app.search_jump.active = false;
    app.layout_ms = msSince(t0);
    app.last_commit = qpc();
    if (anchored) |i| app.toc.pinBlock(@intCast(i), app.scroll);
    if (app.find_open) refreshMatches();
    syncChildEdits();
    updateTitle();
}

// ---------------------------------------------------------------- scrolling & zoom

fn lineStep() f32 {
    return app.res.size() * theme.line_height;
}

fn pageStep() f32 {
    return @max(lineStep(), app.client_h - chromeH() - 2 * lineStep());
}

fn maxScroll() f32 {
    return @max(0, app.v.height - app.client_h);
}

fn clampScroll() void {
    app.scroll = std.math.clamp(app.scroll, 0, maxScroll());
}

/// Lays out what's on screen (large documents are laid out lazily); may adjust the scroll
/// position to keep the view steady as estimated heights become exact.
fn syncView() void {
    const d = app.doc orelse return;
    if (app.laid_w != contentW()) return;
    _ = app.v.realize(&app.res, d, &app.imgs, &app.scroll, chromeH(), app.client_h);
    if (app.vscroll_active == .none and app.tracking_mouse) {
        app.vscroll_hover = vbarHit(app.mouse_x, app.mouse_y);
        app.v.checkbox_hover = checkboxAtClient(app.mouse_x, app.mouse_y);
        app.hover_text = app.v.checkbox_hover == null and textPosAtClient(app.mouse_x, app.mouse_y) != null;
    }
    refreshWarnings(false);
}

fn scrollTo(y: f32) void {
    const ny = std.math.clamp(y, 0, maxScroll());
    if (ny == app.scroll) return;
    app.scroll = ny;
    syncView();
    if (app.vscroll_active == .none and app.tracking_mouse) {
        app.vscroll_hover = vbarHit(app.mouse_x, app.mouse_y);
        app.v.checkbox_hover = checkboxAtClient(app.mouse_x, app.mouse_y);
        app.hover_text = app.v.checkbox_hover == null and textPosAtClient(app.mouse_x, app.mouse_y) != null;
    }
    setHoverLink(null);
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn vbarGeom() ?scrollbar.Geometry {
    if (app.doc == null or app.laid_w != contentW()) return null;
    return scrollbar.geometry(chromeH(), app.client_w, app.client_h, app.v.height, app.scroll);
}

fn vbarHit(x: f32, y: f32) scrollbar.Hit {
    return scrollbar.hit(vbarGeom(), x, y);
}

fn onVbarDown(hwnd: w.HWND, x: f32, y: f32) bool {
    const g = vbarGeom() orelse return false;
    const h = scrollbar.hit(g, x, y);
    switch (h) {
        .none => return false,
        .thumb => {
            app.vscroll_active = .drag;
            app.vscroll_hover = .thumb;
            app.vscroll_grab = y - g.thumb.top;
            _ = w.SetCapture(hwnd);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        .track_up, .track_down => {
            app.vscroll_active = if (h == .track_up) .track_up else .track_down;
            app.vscroll_hover = h;
            scrollTo(app.scroll + if (h == .track_up) -pageStep() else pageStep());
            _ = w.SetCapture(hwnd);
            _ = w.SetTimer(hwnd, TIMER_VSCROLL, 350, null);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
    }
    return true;
}

fn paintScrollbar(rt: *d2d.HwndRenderTarget) void {
    const g = vbarGeom() orelse return;
    const brush = app.res.scratch orelse return;
    scrollbar.paint(rt, brush, palette(), g, app.vscroll_hover, app.vscroll_active);
}

fn zoom(factor: f32) void {
    app.res.zoom = std.math.clamp(app.res.zoom * factor, 0.5, 3);
    app.res.buildFormats();
    app.caret_x = null;
    app.laid_w = -1;
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

// ---------------------------------------------------------------- files

fn loadFile(path: []const u16, keep_scroll: bool) bool {
    if (path.len >= app.path.len) return false;
    var pathz: [w.MAX_PATH_W]u16 = undefined;
    @memcpy(pathz[0..path.len], path);
    pathz[path.len] = 0;

    var file_is_utf16 = false;
    const src = readFileUtf8(pathz[0..path.len :0], &file_is_utf16) orelse {
        app.error_msg = "Could not read the file.";
        if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
        return false;
    };
    defer gpa.free(src);
    const stats = tasks.readFileStats(pathz[0..path.len :0]);

    const t0 = qpc();
    const dialect = app.dialect_override orelse dm.Dialect.detect(src);
    const d = dm.parse(gpa, src, dialect) catch {
        app.error_msg = "Could not parse the file.";
        return false;
    };
    app.parse_ms = msSince(t0);

    app.keep_place = if (keep_scroll) app.v.placeAt(app.scroll + chromeH()) else null;
    app.v.release();
    if (app.doc) |old| old.deinit();
    app.doc = d;
    app.dialect = dialect;
    app.error_msg = null;
    app.sel_a = 0;
    app.sel_b = 0;
    app.caret_x = null;
    app.expand_hist.clear();
    if (app.caret_browsing) {
        if (keep_scroll) {
            if (d.clampNavPos(app.caret_pos)) |p| {
                app.caret_pos = p;
                app.caret_active = true;
            } else app.caret_active = false;
        } else if (d.firstNavPos()) |p| {
            app.caret_pos = p;
            app.caret_active = true;
        } else {
            app.caret_active = false;
        }
    } else {
        hideCaret();
    }
    app.bad_utf8 = dm.checkUtf8(src);
    if (!keep_scroll) {
        app.banner_open = false;
        app.banner_scroll = 0;
        app.banner_hover = null;
        app.vscroll_hover = .none;
        if (app.vscroll_active != .none and app.hwnd != null) _ = w.ReleaseCapture();
    }
    app.warns_sig = 0;
    app.persist_warn_len = 0;
    app.undo.clear();
    app.down_checkbox = null;
    @memcpy(app.path[0 .. path.len + 1], pathz[0 .. path.len + 1]);
    app.path_len = path.len;
    app.file_time = if (stats) |st| st.mtime else lastWriteTime(app.path[0..path.len :0]);
    app.file_size = if (stats) |st| st.size else src.len;
    app.file_utf16 = file_is_utf16;
    app.files.showFileFolder(app.path[0..app.path_len]);
    if (!keep_scroll) {
        if (app.recent_files.record(gpa, app.path[0..app.path_len])) {
            mrum.saveRegistry(gpa, settings_key, L("RecentFiles"), &app.recent_files);
        }
        refreshMruExists();
    }
    loadStylesheets(d);
    checkLinks(d);
    app.imgs.sync(d, resolveImage);
    if (keep_scroll) app.lb.syncDocument(d, &app.imgs, app.client_w, app.client_h) else app.lb.close();
    loadMathMacros(d);
    app.toc.build(gpa, d);
    if (!keep_scroll) app.toc.scroll = 0;
    if (!keep_scroll) app.scroll = 0;
    app.laid_w = -1;
    setHoverLink(null);
    watchDirectory();
    if (app.hwnd) |h| {
        syncChildEdits();
        updateTitle();
        _ = w.InvalidateRect(h, null, w.FALSE);
    }
    return true;
}

fn clearWatchedSheets() void {
    for (app.css_watch.items) |ws| gpa.free(ws.path);
    app.css_watch.clearRetainingCapacity();
}

fn stylesheetsChanged() bool {
    for (app.css_watch.items) |ws| {
        if (lastWriteTime(ws.path) != ws.mtime) return true;
    }
    return false;
}

/// Discovers the nearest `mdview.css` (walking up from the document's folder up to the
/// opened project folder root, if any) plus any front-matter `css:` files, evaluates them
/// with `qwire`'s CSS engine, and applies palette, typography, and SVG host variables.
fn loadStylesheets(d: *const dm.Doc) void {
    clearWatchedSheets();

    var sheets: std.ArrayList(stylem.SourceSheet) = .empty;
    var path_bufs: std.ArrayList([]u8) = .empty;
    defer {
        for (sheets.items) |s| gpa.free(s.bytes);
        sheets.deinit(gpa);
        for (path_bufs.items) |pb| gpa.free(pb);
        path_bufs.deinit(gpa);
    }
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);

    // 1. Project stylesheet: nearest `mdview.css` from doc folder up to Files root.
    if (findProjectFile(L("\\mdview.css"))) |proj_path| {
        defer gpa.free(proj_path);
        if (readFileUtf8(proj_path, null)) |bytes| {
            const mt = lastWriteTime(proj_path);
            if (gpa.dupeSentinel(u16, proj_path, 0)) |pdup| {
                app.css_watch.append(gpa, .{ .path = pdup, .mtime = mt }) catch gpa.free(pdup);
            } else |_| {}
            var u8buf: [1024]u8 = undefined;
            var p8: []const u8 = "";
            if (gpa.dupe(u8, utf16ToUtf8Buf(proj_path, &u8buf))) |dup| {
                path_bufs.append(gpa, dup) catch gpa.free(dup);
                p8 = dup;
            } else |_| {}
            sheets.append(gpa, .{ .name = "mdview.css", .path = p8, .bytes = bytes }) catch gpa.free(bytes);
        }
    }

    // 2. Document front-matter `css:` list (resolved relative to the document's folder).
    for (d.meta.css) |rel| {
        var buf: [w.MAX_PATH_W]u16 = undefined;
        const resolved = resolveImage(rel, &buf) orelse {
            missing.append(gpa, rel) catch {};
            continue;
        };
        const bytes = readFileUtf8(resolved, null) orelse {
            missing.append(gpa, rel) catch {};
            continue;
        };
        const mt = lastWriteTime(resolved);
        if (gpa.dupeSentinel(u16, resolved, 0)) |pdup| {
            app.css_watch.append(gpa, .{ .path = pdup, .mtime = mt }) catch gpa.free(pdup);
        } else |_| {}
        var u8buf: [1024]u8 = undefined;
        var p8: []const u8 = "";
        if (gpa.dupe(u8, utf16ToUtf8Buf(resolved, &u8buf))) |dup| {
            path_bufs.append(gpa, dup) catch gpa.free(dup);
            p8 = dup;
        } else |_| {}
        sheets.append(gpa, .{ .name = rel, .path = p8, .bytes = bytes }) catch gpa.free(bytes);
    }

    app.doc_style.load(sheets.items, missing.items, app.dark);
    app.res.setStyle(app.doc_style.computed);
    if (app.rt != null) app.res.setPalette(palette());
    invalidateEditBrush();
    app.imgs.setThemeVars(app.dark, palette().get(.text), app.doc_style.computed.svg_vars);
}

/// Discovers the nearest `macros.tex` (walking up from the document's folder up to the
/// opened project folder root, if any), plus any front-matter `macros:` files and
/// `header-includes`, watching loaded files for live reload and configuring `qwire` math.
fn loadMathMacros(d: *const dm.Doc) void {
    var sources: std.ArrayList(math.MacroSource) = .empty;
    var owned_bufs: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_bufs.items) |b| gpa.free(b);
        owned_bufs.deinit(gpa);
        sources.deinit(gpa);
    }
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);

    // 1. Project macros: nearest `macros.tex` from doc folder up to Files root.
    if (findProjectFile(L("\\macros.tex"))) |proj_path| {
        defer gpa.free(proj_path);
        if (readFileUtf8(proj_path, null)) |bytes| {
            const mt = lastWriteTime(proj_path);
            if (gpa.dupeSentinel(u16, proj_path, 0)) |pdup| {
                app.css_watch.append(gpa, .{ .path = pdup, .mtime = mt }) catch gpa.free(pdup);
            } else |_| {}
            owned_bufs.append(gpa, bytes) catch {
                gpa.free(bytes);
                return;
            };
            var u8buf: [1024]u8 = undefined;
            var p8: []const u8 = "";
            if (gpa.dupe(u8, utf16ToUtf8Buf(proj_path, &u8buf))) |dup| {
                owned_bufs.append(gpa, dup) catch gpa.free(dup);
                p8 = dup;
            } else |_| {}
            sources.append(gpa, .{ .name = "macros.tex", .path = p8, .bytes = bytes }) catch {};
        }
    }

    // 2. Document front-matter `macros:` list (resolved relative to the document's folder).
    for (d.meta.macros) |rel| {
        var buf: [w.MAX_PATH_W]u16 = undefined;
        const resolved = resolveImage(rel, &buf) orelse {
            missing.append(gpa, rel) catch {};
            continue;
        };
        const bytes = readFileUtf8(resolved, null) orelse {
            missing.append(gpa, rel) catch {};
            continue;
        };
        const mt = lastWriteTime(resolved);
        if (gpa.dupeSentinel(u16, resolved, 0)) |pdup| {
            app.css_watch.append(gpa, .{ .path = pdup, .mtime = mt }) catch gpa.free(pdup);
        } else |_| {}
        owned_bufs.append(gpa, bytes) catch {
            gpa.free(bytes);
            continue;
        };
        var u8buf: [1024]u8 = undefined;
        var p8: []const u8 = "";
        if (gpa.dupe(u8, utf16ToUtf8Buf(resolved, &u8buf))) |dup| {
            owned_bufs.append(gpa, dup) catch gpa.free(dup);
            p8 = dup;
        } else |_| {}
        sources.append(gpa, .{ .name = rel, .path = p8, .bytes = bytes }) catch {};
    }

    // 3. Document front-matter `header-includes` (highest precedence).
    if (d.meta.header_includes.len > 0) {
        var dbuf: [1024]u8 = undefined;
        var dp: []const u8 = "";
        if (gpa.dupe(u8, currentDocPathUtf8(&dbuf))) |dup| {
            owned_bufs.append(gpa, dup) catch gpa.free(dup);
            dp = dup;
        } else |_| {}
        sources.append(gpa, .{ .name = "header-includes", .path = dp, .bytes = d.meta.header_includes }) catch {};
    }

    math.setDocumentConfig(
        d.meta.math_font orelse app.doc_style.computed.math_font,
        sources.items,
        missing.items,
    );
}

fn findProjectFile(suffix: []const u16) ?[:0]u16 {
    const doc_path = app.path[0..app.path_len];
    var dir_end = std.mem.lastIndexOfScalar(u16, doc_path, '\\') orelse return null;
    const stop_len: usize = if (app.files.hasRoot()) blk: {
        const rp = app.files.rootPath();
        if (dir_end >= rp.len) {
            var same = true;
            for (rp, 0..) |c, k| {
                const a = if (c >= 'A' and c <= 'Z') c + 32 else c;
                const b = if (doc_path[k] >= 'A' and doc_path[k] <= 'Z') doc_path[k] + 32 else doc_path[k];
                if (a != b) {
                    same = false;
                    break;
                }
            }
            if (same and (dir_end == rp.len or doc_path[rp.len] == '\\')) break :blk rp.len;
        }
        break :blk dir_end;
    } else dir_end;

    var cand: [w.MAX_PATH_W]u16 = undefined;
    while (true) {
        if (dir_end + suffix.len < cand.len) {
            @memcpy(cand[0..dir_end], doc_path[0..dir_end]);
            @memcpy(cand[dir_end..][0..suffix.len], suffix);
            cand[dir_end + suffix.len] = 0;
            const z = cand[0 .. dir_end + suffix.len :0];
            const attrs = w.GetFileAttributesW(z);
            if (attrs != w.INVALID_FILE_ATTRIBUTES and attrs & w.FILE_ATTRIBUTE_DIRECTORY == 0) {
                return gpa.dupeSentinel(u16, z, 0) catch null;
            }
        }
        if (dir_end <= stop_len) break;
        dir_end = std.mem.lastIndexOfScalar(u16, doc_path[0..dir_end], '\\') orelse break;
    }
    return null;
}

/// Reads a file and returns UTF-8 (UTF-16 files with a BOM are converted).
fn readFileUtf8(path: [:0]const u16, is_utf16_out: ?*bool) ?[]u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, w.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.CloseHandle(h);
    var size: i64 = 0;
    if (w.GetFileSizeEx(h, &size) == 0 or size > 512 * 1024 * 1024) return null;
    const buf = gpa.alloc(u8, @intCast(size)) catch return null;
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0) {
        gpa.free(buf);
        return null;
    }
    const bytes = buf[0..got];
    const le = bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xFE;
    const be = bytes.len >= 2 and bytes[0] == 0xFE and bytes[1] == 0xFF;
    if (!le and !be) {
        if (is_utf16_out) |out_flag| out_flag.* = false;
        return bytes;
    }
    if (is_utf16_out) |out_flag| out_flag.* = true;

    defer gpa.free(buf);
    const units: []u16 = @alignCast(std.mem.bytesAsSlice(u16, bytes[2 .. 2 + (bytes.len - 2) / 2 * 2]));
    if (be) for (units) |*u| {
        u.* = @byteSwap(u.*);
    };
    if (units.len == 0) return gpa.alloc(u8, 0) catch null;
    const n = w.WideCharToMultiByte(w.CP_UTF8, 0, units.ptr, @intCast(units.len), null, 0, null, null);
    const out = gpa.alloc(u8, @intCast(n)) catch return null;
    _ = w.WideCharToMultiByte(w.CP_UTF8, 0, units.ptr, @intCast(units.len), out.ptr, n, null, null);
    return out;
}

fn lastWriteTime(path: [:0]const u16) u64 {
    var data: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (w.GetFileAttributesExW(path, 0, &data) == 0) return 0;
    return w.filetimeTicks(data.ftLastWriteTime);
}

fn watchDirectory() void {
    if (app.watch) |h| _ = w.FindCloseChangeNotification(h);
    app.watch = null;
    const slash = std.mem.lastIndexOfScalar(u16, app.path[0..app.path_len], '\\') orelse return;
    var dir: [w.MAX_PATH_W]u16 = undefined;
    @memcpy(dir[0..slash], app.path[0..slash]);
    dir[slash] = '\\';
    dir[slash + 1] = 0;
    const h = w.FindFirstChangeNotificationW(dir[0 .. slash + 1 :0], w.FALSE, w.FILE_NOTIFY_CHANGE_FILE_NAME | w.FILE_NOTIFY_CHANGE_LAST_WRITE | w.FILE_NOTIFY_CHANGE_SIZE);
    if (h != w.INVALID_HANDLE_VALUE) app.watch = h;
}

fn setDialect(d: dm.Dialect) void {
    app.dialect_override = d;
    if (app.path_len > 0) _ = loadFile(app.path[0..app.path_len], true);
}

// ---------------------------------------------------------------- toolbar

/// Height of the fixed UI above the document: toolbar plus warning bar.
fn chromeH() f32 {
    return toolbar.height + app.banner_h;
}

fn toolbarEnabled() toolbar.Enabled {
    return .init(.{ .toc = true, .back = app.back.items.len > 0, .forward = app.forward.items.len > 0, .recent = true });
}

// ---------------------------------------------------------------- table of contents

fn tocW() f32 {
    return if (app.toc_open and (app.doc != null or app.files.hasRoot())) tocm.width else 0;
}

/// Width of the document area (client width minus the TOC panel).
fn contentW() f32 {
    return @max(1, app.client_w - tocW());
}

fn panelH() f32 {
    return @max(0, app.client_h - chromeH());
}

/// Document y used to decide the "current" heading: a little below the top of the view,
/// or near the bottom once scrolled all the way down (so the last sections can light up).
fn tocDocTop() f32 {
    const bottom = maxScroll() > 0 and app.scroll >= maxScroll() - 1;
    return if (bottom) app.scroll + app.client_h - 48 else app.scroll + chromeH() + 48;
}

fn toggleToc() void {
    app.toc_open = !app.toc_open;
    app.toc.hover = null;
    app.caret_x = null;
    saveTocSetting();
    app.laid_w = -1;
    syncChildEdits();
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn jumpToBlock(block: u32) void {
    if (block >= app.v.items.len) return;
    pushHistory();
    scrollTo(app.v.items[block].y - theme.margin / 2 - chromeH());
    app.toc.pinBlock(block, app.scroll);
    app.expand_hist.clear();
    app.caret_x = null;
    if (app.caret_browsing) {
        if (app.doc) |d| if (d.blockStartPos(block)) |p| {
            app.caret_pos = p;
            app.caret_active = true;
            app.sel_a = p;
            app.sel_b = p;
        };
    } else {
        hideCaret();
    }
}

const settings_key = L("Software\\mdview");

fn loadTocSetting() bool {
    var v: u32 = 0;
    var size: u32 = 4;
    return w.RegGetValueW(w.HKEY_CURRENT_USER, settings_key, L("Toc"), w.RRF_RT_REG_DWORD, null, &v, &size) == 0 and v != 0;
}

fn loadSideSetting() Side {
    var v: u32 = 0;
    var size: u32 = 4;
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, settings_key, L("Sidebar"), w.RRF_RT_REG_DWORD, null, &v, &size) != 0) return .contents;
    return switch (v) {
        1 => .files,
        2 => .search,
        else => .contents,
    };
}

fn saveSideSetting() void {
    const v: u32 = @intFromEnum(app.side);
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, settings_key, L("Sidebar"), w.REG_DWORD, &v, 4);
}

/// The folder opened last (if it still exists), for starting without a file.
fn loadLastFolder(buf: *[w.MAX_PATH_W]u16) ?[]const u16 {
    var size: u32 = buf.len * 2;
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, settings_key, L("LastFolder"), w.RRF_RT_REG_SZ, null, buf, &size) != 0) return null;
    const n = std.mem.indexOfScalar(u16, buf, 0) orelse return null;
    if (n == 0 or !isFolder(buf[0..n :0])) return null;
    return buf[0..n];
}

fn saveLastFolder(path: []const u16) void {
    var buf: [w.MAX_PATH_W]u16 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, settings_key, L("LastFolder"), w.REG_SZ, &buf, @intCast((path.len + 1) * 2));
}

fn saveTocSetting() void {
    const v: u32 = @intFromBool(app.toc_open);
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, settings_key, L("Toc"), w.REG_DWORD, &v, 4);
}

fn setToolbarHover(b: ?toolbar.Button) void {
    if (b == app.tb.hover) return;
    app.tb.hover = b;
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn toDip(lp: w.LPARAM) struct { x: f32, y: f32 } {
    const scale = 96 / app.dpi;
    return .{ .x = @as(f32, @floatFromInt(w.xParam(lp))) * scale, .y = @as(f32, @floatFromInt(w.yParam(lp))) * scale };
}

// ---------------------------------------------------------------- links & history

fn linkAtCursor(lp: w.LPARAM) ?u32 {
    const d = app.doc orelse return null;
    if (app.laid_w != contentW()) return null;
    const p = toDip(lp);
    const x = p.x - tocW();
    if (p.y < chromeH() or x < 0 or vbarHit(p.x, p.y) != .none) return null; // over chrome, TOC, or vertical scrollbar
    if (app.find_open and findbar.FindBar.contains(findRect(), p.x, p.y)) return null;
    return app.v.linkAt(d, &app.imgs, x, p.y + app.scroll);
}

fn followLink(index: u32) void {
    const d = app.doc orelse return;
    const link = d.links.items[index];
    if (link.broken) return; // the hover pill says why
    switch (link.kind) {
        .anchor => {
            const frag = link.target[@min(1, link.target.len)..];
            if (frag.len == 0) {
                pushHistory();
                scrollTo(0);
            } else if (d.findHeading(frag)) |i| jumpToBlock(@intCast(i));
        },
        .footnote => {
            const note = findFootnote(d, link.target) orelse return;
            if (std.mem.startsWith(u8, link.target, "#fn-")) {
                jumpToBlock(note.block);
            } else if (blk: {
                app.v.ensurePos(&app.res, d, &app.imgs, note.ref_pos);
                break :blk app.v.rangeTop(d, .{ .start = note.ref_pos, .len = 1 });
            }) |r| {
                pushHistory(); // back to the reference
                scrollTo(r.y - chromeH() - (app.client_h - chromeH()) / 3);
                app.expand_hist.clear();
                app.caret_x = null;
                if (app.caret_browsing) {
                    app.caret_pos = note.ref_pos;
                    app.caret_active = true;
                    app.sel_a = note.ref_pos;
                    app.sel_b = note.ref_pos;
                } else {
                    hideCaret();
                }
            }
        },
        .external => {
            const scheme = dm.schemeOf(link.target) orelse return;
            if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "mailto")) {
                var buf: [4096]u16 = undefined;
                if (utf8ToUtf16z(link.target, &buf)) |u| shellOpen(u);
            }
        },
        .markdown, .file => {
            var full: [w.MAX_PATH_W]u16 = undefined;
            const path = resolveLocal(link, &full) orelse return;
            if (link.kind == .markdown) {
                // Copy any `#fragment` before `loadFile` frees the old document's arena
                // (which owns `link.target`).
                var frag_buf: [256]u8 = undefined;
                const raw_frag = fragmentOf(link.target);
                const frag_len = @min(raw_frag.len, frag_buf.len);
                @memcpy(frag_buf[0..frag_len], raw_frag[0..frag_len]);
                pushHistory();
                if (loadFile(path, false)) setAnchor(frag_buf[0..frag_len]);
            } else if (isRisky(path)) {
                if (w.MessageBoxW(app.hwnd, L("This link points to a program or script. Run it?"), L("mdview"), w.MB_YESNO | w.MB_ICONWARNING) == w.IDYES)
                    shellOpen(path);
            } else {
                shellOpen(path);
            }
        },
    }
}

/// The footnote a "#fn-label" or "#fnref-label" link points at.
fn findFootnote(d: *const dm.Doc, target: []const u8) ?dm.Footnote {
    const label = if (std.mem.startsWith(u8, target, "#fn-")) target[4..] else if (std.mem.startsWith(u8, target, "#fnref-")) target[7..] else return null;
    for (d.footnotes.items) |f| if (std.mem.eql(u8, f.label, label)) return f;
    return null;
}

fn resolveImage(src: []const u8, buf: *[w.MAX_PATH_W]u16) ?[:0]const u16 {
    return resolveLocal(.{ .target = src }, buf);
}

fn fragmentOf(target: []const u8) []const u8 {
    const hash = std.mem.indexOfScalar(u8, target, '#') orelse return "";
    return target[hash + 1 ..];
}

/// Absolute path of a local link target, relative to the current document.
fn resolveLocal(link: dm.Link, full: *[w.MAX_PATH_W]u16) ?[:0]const u16 {
    const target = link.target;
    const rel_enc = target[0 .. std.mem.indexOfAny(u8, target, "#?") orelse target.len];
    if (rel_enc.len == 0) return null;
    var rel_buf: [2048]u8 = undefined;
    const rel = percentDecode(rel_enc, &rel_buf);

    var joined: [w.MAX_PATH_W]u16 = undefined;
    var n: usize = 0;
    const absolute = rel.len >= 2 and rel[1] == ':';
    if (!absolute) {
        const slash = std.mem.lastIndexOfScalar(u16, app.path[0..app.path_len], '\\') orelse return null;
        @memcpy(joined[0 .. slash + 1], app.path[0 .. slash + 1]);
        n = slash + 1;
    }
    var rel16: [2048]u16 = undefined;
    const r16 = utf8ToUtf16z(std.mem.trimStart(u8, rel, "/"), &rel16) orelse return null;
    if (n + r16.len + 4 >= joined.len) return null;
    for (r16) |c| {
        joined[n] = if (c == '/') '\\' else c;
        n += 1;
    }
    if (link.wiki and std.mem.indexOfScalar(u16, r16, '.') == null) {
        for (L(".md")) |c| {
            joined[n] = c;
            n += 1;
        }
    }
    joined[n] = 0;
    const fl = w.GetFullPathNameW(joined[0..n :0], full.len, full, null);
    if (fl == 0 or fl >= full.len) return null;
    full[fl] = 0;
    // A wiki link that isn't next to the document: a file of that name anywhere under the
    // opened folder (like Obsidian's vault).
    if (link.wiki and w.GetFileAttributesW(full[0..fl :0]) == w.INVALID_FILE_ATTRIBUTES) {
        const name_start = (std.mem.lastIndexOfScalar(u16, full[0..fl], '\\') orelse 0) + 1;
        var name: [512]u16 = undefined;
        const nl = @min(fl - name_start, name.len);
        @memcpy(name[0..nl], full[name_start..][0..nl]);
        if (app.files.findByName(name[0..nl])) |found| {
            if (found.len < full.len) {
                @memcpy(full[0..found.len], found);
                full[found.len] = 0;
                return full[0..found.len :0];
            }
        }
    }
    return full[0..fl :0];
}

/// Marks links whose local file or heading doesn't exist (one attribute lookup per local link).
fn checkLinks(d: *dm.Doc) void {
    for (d.links.items) |*l| {
        l.broken = switch (l.kind) {
            .external => false,
            .footnote => findFootnote(d, l.target) == null,
            .anchor => l.target.len > 1 and d.findHeading(l.target[1..]) == null,
            .markdown, .file => blk: {
                var full: [w.MAX_PATH_W]u16 = undefined;
                const path = resolveLocal(l.*, &full) orelse break :blk true;
                break :blk w.GetFileAttributesW(path) == w.INVALID_FILE_ATTRIBUTES;
            },
        };
    }
}

// ---------------------------------------------------------------- hover pill

fn setHoverLink(link: ?u32) void {
    if (link == app.hover_link) return;
    app.hover_link = link;
    if (app.pill) |p| d2d.release(p);
    app.pill = null;
    if (link) |i| if (app.doc) |d| {
        app.pill = makePill(d.links.items[i]);
    };
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn makePill(link: dm.Link) ?*d2d.TextLayout {
    const f = app.pill_fmt orelse return null;
    if (link.kind == .footnote and !link.broken) return footnotePill(link, f);
    const note: []const u8 = if (link.broken) switch (link.kind) {
        .anchor => "   \u{2014}  heading not found",
        else => "   \u{2014}  file not found",
    } else switch (link.kind) {
        .file => "   \u{2014}  opens in its default app",
        else => "",
    };
    var msg: [1024]u8 = undefined;
    const t = link.target[0..@min(link.target.len, 900)];
    const s = std.fmt.bufPrint(&msg, "{s}{s}", .{ t, note }) catch return null;
    var buf: [1024]u16 = undefined;
    const n = w.MultiByteToWideChar(w.CP_UTF8, 0, s.ptr, @intCast(s.len), &buf, buf.len);
    if (n <= 0) return null;
    return app.res.dw.createTextLayout(buf[0..@intCast(n)], f, 10000);
}

/// A footnote reference's pill previews the note; the note's back link says where it goes.
fn footnotePill(link: dm.Link, f: *d2d.TextFormat) ?*d2d.TextLayout {
    const d = app.doc orelse return null;
    if (std.mem.startsWith(u8, link.target, "#fnref-"))
        return app.res.dw.createTextLayout(L("Back to the reference"), f, 10000);
    const note = findFootnote(d, link.target) orelse return null;
    if (note.block >= d.blocks.items.len) return null;
    const max = 240;
    var buf: [max + 16]u16 = undefined;
    var n: usize = 0;
    var num: [12]u8 = undefined;
    const idx = for (d.footnotes.items, 1..) |x, k| {
        if (std.mem.eql(u8, x.label, note.label)) break k;
    } else 0;
    for (std.fmt.bufPrint(&num, "{d}.  ", .{idx}) catch "") |c| {
        buf[n] = c;
        n += 1;
    }
    // The note's first paragraph, without its back link; "…" if there is more.
    var tbuf: [max]u16 = undefined;
    var text = std.mem.trim(u16, d.plainText(d.blocks.items[note.block], &tbuf), &.{ ' ', 0x2028 });
    const more = text.len == tbuf.len or (note.block + 1 < d.blocks.items.len and blk: {
        const next = d.blocks.items[note.block + 1];
        break :blk next.kind != .hr and !next.first_in_item;
    });
    if (std.mem.endsWith(u16, text, &.{0x21A9})) text = std.mem.trimEnd(u16, text[0 .. text.len - 1], &.{' '});
    const take = @min(text.len, max - n - 1);
    for (text[0..take]) |c| {
        buf[n] = if (c == 0x2028) ' ' else c;
        n += 1;
    }
    if (more or take < text.len) {
        buf[n] = 0x2026;
        n += 1;
    }
    const lay = app.res.dw.createTextLayout(buf[0..n], f, @max(120, @min(560, contentW() - 44))) orelse return null;
    lay.setWrapping(d2d.WORD_WRAPPING_WRAP); // the pill format doesn't wrap: notes can be long
    return lay;
}

/// Bottom-left status label, like a browser's; hops right if the cursor is under it.
/// A message in the hover pill's place for a few seconds.
fn showNotice(msg: []const u8) void {
    const hwnd = app.hwnd orelse return;
    const f = app.pill_fmt orelse return;
    var buf: [256]u16 = undefined;
    const n = w.MultiByteToWideChar(w.CP_UTF8, 0, msg.ptr, @intCast(msg.len), &buf, buf.len);
    if (n <= 0) return;
    if (app.notice) |old| d2d.release(old);
    app.notice = app.res.dw.createTextLayout(buf[0..@intCast(n)], f, 10000);
    _ = w.SetTimer(hwnd, TIMER_NOTICE, 4000, null);
    _ = w.InvalidateRect(hwnd, null, w.FALSE);
}

fn paintPill(rt: *d2d.HwndRenderTarget) void {
    const lay = app.pill orelse app.notice orelse return;
    const m = lay.metrics();
    const pad_x: f32 = 10;
    const pad_y: f32 = 4;
    const pw = @min(m.width + 2 * pad_x, @max(80, contentW() - 24));
    const ph = m.height + 2 * pad_y;
    var x: f32 = tocW() + 8;
    const y = app.client_h - ph - 8;
    if (app.mouse_y > y - 16 and app.mouse_x < x + pw + 16) x = @max(tocW() + 8, app.client_w - pw - 8 - 18);
    const r: d2d.RectF = .{ .left = x, .top = y, .right = x + pw, .bottom = y + ph };
    rt.fillRoundedRect(r, 4, app.res.brush(.code_bg));
    rt.drawRoundedRect(r, 4, app.res.brush(.rule), 1);
    rt.pushClip(.{ .left = x + pad_x, .top = y, .right = x + pw - pad_x, .bottom = y + ph });
    rt.drawText(x + pad_x, y + pad_y, lay, app.res.brush(.muted));
    rt.popClip();
}

fn setAnchor(fragment: []const u8) void {
    const n = @min(fragment.len, app.anchor.len);
    @memcpy(app.anchor[0..n], fragment[0..n]);
    app.anchor_len = n;
}

fn shellOpen(target: [:0]const u16) void {
    _ = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED | w.COINIT_DISABLE_OLE1DDE);
    _ = w.ShellExecuteW(app.hwnd, L("open"), target, null, null, w.SW_SHOWNORMAL);
}

fn currentPlace() ?view.Place {
    if (app.laid_w == contentW()) return app.v.placeAt(app.scroll + chromeH());
    return app.keep_place;
}

fn pushHistory() void {
    if (app.path_len == 0) return;
    const p = gpa.dupe(u16, app.path[0..app.path_len]) catch return;
    app.back.append(gpa, .{ .path = p, .scroll = app.scroll, .place = currentPlace() }) catch return gpa.free(p);
    for (app.forward.items) |e| gpa.free(e.path);
    app.forward.clearRetainingCapacity();
}

fn navigate(dir: enum { back, forward }) w.LRESULT {
    const from = if (dir == .back) &app.back else &app.forward;
    const to = if (dir == .back) &app.forward else &app.back;
    const e = from.pop() orelse return 0;
    defer gpa.free(e.path);
    if (app.path_len > 0) {
        if (gpa.dupe(u16, app.path[0..app.path_len])) |p| {
            to.append(gpa, .{ .path = p, .scroll = app.scroll, .place = currentPlace() }) catch gpa.free(p);
        } else |_| {}
    }
    app.anchor_len = 0;
    const same = std.mem.eql(u16, e.path, app.path[0..app.path_len]);
    if (same) {
        if (app.laid_w == contentW()) {
            app.scroll = if (e.place) |pl|
                (if (pl.block < app.v.items.len) app.v.items[pl.block].y - pl.off - chromeH() else e.scroll)
            else
                e.scroll;
            clampScroll();
            syncView();
        } else {
            app.keep_place = e.place;
            app.scroll = e.scroll;
        }
        _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
    } else if (loadFile(e.path, false)) {
        // Restore after relayout() builds the loaded document's view; clamping before
        // relayout() would zero app.scroll against the empty view height.
        app.keep_place = e.place;
        app.scroll = e.scroll;
        _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
    }
    return 0;
}

fn extOf(path: []const u16) []const u16 {
    const dot = std.mem.lastIndexOfScalar(u16, path, '.') orelse return &.{};
    const slash = std.mem.lastIndexOfScalar(u16, path, '\\') orelse 0;
    return if (dot > slash) path[dot..] else &.{};
}

fn extIn(path: []const u16, comptime list: []const []const u8) bool {
    const ext = extOf(path);
    inline for (list) |e| {
        const want = L(e);
        if (ext.len == want.len) {
            var eq = true;
            for (ext, want) |a, b| {
                const la = if (a >= 'A' and a <= 'Z') a + 32 else a;
                if (la != b) eq = false;
            }
            if (eq) return true;
        }
    }
    return false;
}

fn isRisky(path: []const u16) bool {
    return extIn(path, &.{ ".exe", ".com", ".bat", ".cmd", ".ps1", ".vbs", ".vbe", ".js", ".jse", ".wsf", ".wsh", ".msi", ".msp", ".scr", ".lnk", ".hta", ".cpl", ".reg", ".pif", ".jar", ".appref-ms", ".url" });
}

fn percentDecode(s: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |v| {
                buf[n] = v;
                i += 3;
                continue;
            } else |_| {}
        }
        buf[n] = s[i];
        i += 1;
    }
    return buf[0..n];
}

fn utf8ToUtf16z(s: []const u8, buf: []u16) ?[:0]const u16 {
    if (s.len == 0) {
        buf[0] = 0;
        return buf[0..0 :0];
    }
    const n = w.MultiByteToWideChar(w.CP_UTF8, 0, s.ptr, @intCast(s.len), buf.ptr, @intCast(buf.len - 1));
    if (n <= 0) return null;
    buf[@intCast(n)] = 0;
    return buf[0..@intCast(n) :0];
}

// ---------------------------------------------------------------- title, theme, timing

fn updateTitle() void {
    const hwnd = app.hwnd orelse return;
    var buf: [600]u16 = undefined;
    var n: usize = 0;
    const shown = if (app.path_len > 0) app.path[0..app.path_len] else app.files.rootPath();
    const name_start = if (std.mem.lastIndexOfScalar(u16, shown, '\\')) |i| i + 1 else 0;
    const name = shown[name_start..];
    const take = @min(name.len, 300);
    @memcpy(buf[0..take], name[0..take]);
    n = take;
    var info: [400]u8 = undefined;
    const s = if (trace and !app.first_paint) traceText(&info) catch return else std.fmt.bufPrint(&info, "{s}mdview  \u{00b7}  {s}  \u{00b7}  start {d:.1} ms, parse {d:.2} ms, layout {d:.1} ms", .{
        if (take > 0) " \u{2014} " else "", app.dialect.name(), app.startup_ms, app.parse_ms, app.layout_ms,
    }) catch return;
    const m = w.MultiByteToWideChar(w.CP_UTF8, 0, s.ptr, @intCast(s.len), buf[n..].ptr, @intCast(buf.len - n - 1));
    n += @intCast(@max(0, m));
    buf[n] = 0;
    _ = w.SetWindowTextW(hwnd, buf[0..n :0]);
}

fn traceText(buf: []u8) ![]const u8 {
    var n: usize = 0;
    n += (try std.fmt.bufPrint(buf[n..], " | ", .{})).len;
    for (marks[0..nmarks]) |m| n += (try std.fmt.bufPrint(buf[n..], "{s} {d:.0}  ", .{ m.name, m.ms })).len;
    n += (try std.fmt.bufPrint(buf[n..], "| paint {d:.1} ms", .{paint_ms})).len;
    return buf[0..n];
}

fn systemDark() bool {
    if (theme_override) |d| return d;
    var v: u32 = 1;
    var size: u32 = 4;
    const rc = w.RegGetValueW(w.HKEY_CURRENT_USER, L("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"), L("AppsUseLightTheme"), w.RRF_RT_REG_DWORD, null, &v, &size);
    return rc == 0 and v == 0;
}

fn applyDarkTitle() void {
    const on: w.BOOL = if (app.dark) w.TRUE else w.FALSE;
    _ = w.DwmSetWindowAttribute(app.hwnd orelse return, w.DWMWA_USE_IMMERSIVE_DARK_MODE, &on, @sizeOf(w.BOOL));
}

fn qpc() i64 {
    var v: i64 = 0;
    _ = w.QueryPerformanceCounter(&v);
    return v;
}

fn msSince(t0: i64) f64 {
    var f: i64 = 1;
    _ = w.QueryPerformanceFrequency(&f);
    return @as(f64, @floatFromInt(qpc() - t0)) * 1000.0 / @as(f64, @floatFromInt(f));
}

fn msSinceProcessStart() f64 {
    var created: w.FILETIME = undefined;
    var dummy: [3]w.FILETIME = undefined;
    if (w.GetProcessTimes(w.GetCurrentProcess(), &created, &dummy[0], &dummy[1], &dummy[2]) == 0) return 0;
    var now: w.FILETIME = undefined;
    w.GetSystemTimePreciseAsFileTime(&now);
    return @as(f64, @floatFromInt(w.filetimeTicks(now) -% w.filetimeTicks(created))) / 10_000.0;
}

// ---------------------------------------------------------------- selection

/// The wide block whose scrollbar is under a client-space point (DIPs).
fn barAtClient(x: f32, y: f32) ?usize {
    if (app.doc == null or app.laid_w != contentW() or y < chromeH() or x < tocW() or vbarHit(x, y) != .none) return null;
    return app.v.barAt(x - tocW(), y + app.scroll);
}

/// Scrolls the wide block (code, table, formula) under a client-space point sideways.
fn scrollWide(x: f32, y: f32, dx: f32) void {
    if (app.doc == null or app.laid_w != contentW() or y < chromeH() or x < tocW()) return;
    const i = app.v.wideAt(x - tocW(), y + app.scroll) orelse return;
    if (app.v.setScrollX(i, app.v.items[i].sx + dx)) _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn inContent(x: f32, y: f32) bool {
    if (app.doc == null or y < chromeH() or x < tocW()) return false;
    if (bannerHit(x, y) != null) return false;
    if (vbarHit(x, y) != .none) return false;
    if (barAtClient(x, y) != null) return false;
    if (app.find_open) {
        const r = findRect();
        if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return false;
    }
    return true;
}

fn cursorId() usize {
    if (app.lb.open) {
        if (app.lb.hover != null or app.lb.pressed != null) return w.IDC_HAND;
        if (app.lb.dragging) return w.IDC_SIZEALL;
        const lk = app.imgs.look(app.lb.img);
        if (lbHit(app.mouse_x, app.mouse_y) == .image and (app.lb.canPanX(app.client_w, lk.w) or app.lb.canPanY(app.client_h, lk.h)))
            return w.IDC_SIZEALL;
        return w.IDC_ARROW;
    }
    if (handCursor()) return w.IDC_HAND;
    return if (app.hover_text) w.IDC_IBEAM else w.IDC_ARROW;
}

fn blockSvgAtClient(x: f32, y: f32) ?u32 {
    const d = app.doc orelse return null;
    if (app.laid_w != contentW() or !inContent(x, y)) return null;
    return app.v.blockSvgAt(d, &app.imgs, x - tocW(), y + app.scroll);
}

fn lbHit(x: f32, y: f32) lightbox.Hit {
    const lk = app.imgs.look(app.lb.img);
    return app.lb.hitTest(app.client_w, app.client_h, lk.w, lk.h, x, y);
}

fn openLightbox(img_idx: u32) void {
    const d = app.doc orelse return;
    if (app.mru_ui.open) closeRecent();
    if (app.find_open) closeFind();
    app.banner_open = false;
    app.banner_hover = null;
    setHoverLink(null);
    if (app.lb.openImage(d, &app.imgs, img_idx, app.client_w, app.client_h)) {
        syncChildEdits();
        if (app.hwnd) |h| {
            _ = w.SetCursor(w.LoadCursorW(null, cursorId()));
            _ = w.InvalidateRect(h, null, w.FALSE);
        }
    }
}

fn closeLightbox() void {
    if (!app.lb.open) return;
    app.lb.close();
    syncChildEdits();
    if (app.hwnd) |h| {
        _ = w.SetCursor(w.LoadCursorW(null, cursorId()));
        _ = w.InvalidateRect(h, null, w.FALSE);
    }
}

fn lbAction(b: lightbox.Button) void {
    const lk = app.imgs.look(app.lb.img);
    switch (b) {
        .close => {
            closeLightbox();
            return;
        },
        .prev => _ = app.lb.step(-1, &app.imgs, app.client_w, app.client_h),
        .next => _ = app.lb.step(1, &app.imgs, app.client_w, app.client_h),
        .zoom_in => app.lb.zoomAt(app.client_w, app.client_h, lk.w, lk.h, app.client_w * 0.5, app.client_h * 0.5, 1.25),
        .zoom_out => app.lb.zoomAt(app.client_w, app.client_h, lk.w, lk.h, app.client_w * 0.5, app.client_h * 0.5, 1.0 / 1.25),
        .zoom_fit => app.lb.resetFit(app.client_w, app.client_h, lk.w, lk.h),
    }
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn onLightboxDown(hwnd: w.HWND, x: f32, y: f32) void {
    switch (lbHit(x, y)) {
        .button => |b| {
            app.lb.pressed = b;
            _ = w.SetCapture(hwnd);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        .hud => {},
        .image => {
            app.lb.dragging = true;
            app.lb.drag_moved = false;
            app.lb.drag_x = x;
            app.lb.drag_y = y;
            _ = w.SetCapture(hwnd);
            _ = w.SetCursor(w.LoadCursorW(null, w.IDC_SIZEALL));
        },
        .backdrop => {
            app.lb.backdrop_down = true;
            _ = w.SetCapture(hwnd);
        },
    }
}

fn onLightboxMove(x: f32, y: f32) void {
    const hwnd = app.hwnd orelse return;
    if (app.lb.dragging) {
        const dx = x - app.lb.drag_x;
        const dy = y - app.lb.drag_y;
        if (@abs(dx) > 0 or @abs(dy) > 0) {
            app.lb.drag_moved = true;
            app.lb.drag_x = x;
            app.lb.drag_y = y;
            const lk = app.imgs.look(app.lb.img);
            app.lb.panBy(app.client_w, app.client_h, lk.w, lk.h, dx, dy);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        }
        return;
    }
    const prev_cursor = cursorId();
    const h: ?lightbox.Button = switch (lbHit(x, y)) {
        .button => |b| b,
        else => null,
    };
    if (h != app.lb.hover) {
        app.lb.hover = h;
        _ = w.InvalidateRect(hwnd, null, w.FALSE);
    }
    const next_cursor = cursorId();
    if (next_cursor != prev_cursor) _ = w.SetCursor(w.LoadCursorW(null, next_cursor));
}

fn onLightboxUp(x: f32, y: f32) void {
    const pressed = app.lb.pressed;
    const was_backdrop = app.lb.backdrop_down;
    const was_drag = app.lb.dragging;
    if (pressed != null or was_backdrop or was_drag) _ = w.ReleaseCapture();
    app.lb.clearInput();
    if (pressed) |b| {
        if (lbHit(x, y) == .button and lbHit(x, y).button == b) {
            lbAction(b);
            return;
        }
    } else if (was_backdrop) {
        if (lbHit(x, y) == .backdrop) {
            closeLightbox();
            return;
        }
    }
    if (app.hwnd) |h| {
        _ = w.SetCursor(w.LoadCursorW(null, cursorId()));
        _ = w.InvalidateRect(h, null, w.FALSE);
    }
}

fn onLightboxKey(vk: u32, ctrl: bool) bool {
    const hwnd = app.hwnd orelse return true;
    const lk = app.imgs.look(app.lb.img);
    const pan_step: f32 = 64;
    if (ctrl and vk == w.VK_F4) {
        _ = w.DestroyWindow(hwnd);
        return true;
    }
    switch (vk) {
        w.VK_ESCAPE => closeLightbox(),
        w.VK_OEM_PLUS, w.VK_ADD => {
            app.lb.zoomAt(app.client_w, app.client_h, lk.w, lk.h, app.client_w * 0.5, app.client_h * 0.5, 1.25);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        w.VK_OEM_MINUS, w.VK_SUBTRACT => {
            app.lb.zoomAt(app.client_w, app.client_h, lk.w, lk.h, app.client_w * 0.5, app.client_h * 0.5, 1.0 / 1.25);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        '0', w.VK_NUMPAD0, w.VK_HOME => {
            app.lb.resetFit(app.client_w, app.client_h, lk.w, lk.h);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        '1', w.VK_NUMPAD1 => {
            app.lb.setNaturalScale(app.client_w, app.client_h, lk.w, lk.h);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        w.VK_PRIOR, w.VK_OEM_4 => {
            if (app.lb.step(-1, &app.imgs, app.client_w, app.client_h)) _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        w.VK_NEXT, w.VK_OEM_6 => {
            if (app.lb.step(1, &app.imgs, app.client_w, app.client_h)) _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        w.VK_LEFT => {
            if (app.lb.canPanX(app.client_w, lk.w)) {
                app.lb.panBy(app.client_w, app.client_h, lk.w, lk.h, pan_step, 0);
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            } else if (app.lb.step(-1, &app.imgs, app.client_w, app.client_h)) {
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
        },
        w.VK_RIGHT => {
            if (app.lb.canPanX(app.client_w, lk.w)) {
                app.lb.panBy(app.client_w, app.client_h, lk.w, lk.h, -pan_step, 0);
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            } else if (app.lb.step(1, &app.imgs, app.client_w, app.client_h)) {
                _ = w.InvalidateRect(hwnd, null, w.FALSE);
            }
        },
        w.VK_UP => if (app.lb.canPanY(app.client_h, lk.h)) {
            app.lb.panBy(app.client_w, app.client_h, lk.w, lk.h, 0, pan_step);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        w.VK_DOWN => if (app.lb.canPanY(app.client_h, lk.h)) {
            app.lb.panBy(app.client_w, app.client_h, lk.w, lk.h, 0, -pan_step);
            _ = w.InvalidateRect(hwnd, null, w.FALSE);
        },
        w.VK_F5 => if (app.path_len > 0) {
            _ = loadFile(app.path[0..app.path_len], true);
        },
        else => {},
    }
    return true;
}

/// Text position under a client-space point (DIPs).
fn posAtClient(x: f32, y: f32) u32 {
    const d = app.doc orelse return 0;
    return app.v.posAt(d, x - tocW(), y + app.scroll);
}

/// Exact text position under a client-space point (null on blank margins, gaps, images, rules, or chrome).
fn textPosAtClient(x: f32, y: f32) ?u32 {
    const d = app.doc orelse return null;
    if (app.laid_w != contentW() or !inContent(x, y)) return null;
    return app.v.textPosAt(d, x - tocW(), y + app.scroll);
}

fn checkboxAtClient(x: f32, y: f32) ?usize {
    const d = app.doc orelse return null;
    if (app.laid_w != contentW() or !inContent(x, y)) return null;
    return app.v.checkboxAt(&app.res, d, x - tocW(), y + app.scroll);
}

fn setPersistWarning(msg: []const u8) void {
    const n = @min(msg.len, app.persist_warn.len);
    @memcpy(app.persist_warn[0..n], msg[0..n]);
    app.persist_warn_len = n;
    refreshWarnings(false);
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn clearPersistWarning() void {
    if (app.persist_warn_len == 0) return;
    app.persist_warn_len = 0;
    refreshWarnings(false);
}

fn revealBlockIfOffscreen(bi: usize) void {
    const d = app.doc orelse return;
    if (bi >= app.v.items.len) return;
    app.v.ensureItem(&app.res, d, &app.imgs, bi);
    const it = app.v.items[bi];
    const view_top = app.scroll + chromeH();
    const view_bot = app.scroll + app.client_h;
    const pad: f32 = 12;
    if (it.y < view_top + pad) {
        scrollTo(it.y - chromeH() - pad);
    } else if (it.y + @min(it.h, lineStep()) > view_bot - pad) {
        scrollTo(it.y - chromeH() - @min(48, (app.client_h - chromeH()) / 4));
    }
}

fn finishCheckboxPatch(block_idx: usize, new_checked: bool, outcome: tasks.PatchOutcome) ?tasks.PatchOutcome {
    switch (outcome) {
        .ok => |ok| {
            const d = app.doc.?;
            d.blocks.items[block_idx].marker.task.checked = new_checked;
            app.file_time = ok.new_mtime;
            clearPersistWarning();
            revealBlockIfOffscreen(block_idx);
            if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
            return outcome;
        },
        .changed_on_disk => {
            _ = loadFile(app.path[0..app.path_len], true);
            setPersistWarning(outcome.errorMessage());
            return null;
        },
        .read_only, .permission_denied, .locked, .not_found, .io_error => {
            setPersistWarning(outcome.errorMessage());
            return null;
        },
    }
}

fn toggleCheckbox(block_idx: usize) void {
    const d = app.doc orelse return;
    if (block_idx >= d.blocks.items.len or app.path_len == 0) return;
    const blk = &d.blocks.items[block_idx];
    if (blk.marker != .task) return;
    if (app.file_utf16) {
        setPersistWarning("Cannot toggle checkbox in a UTF-16 file; re-save as UTF-8.");
        return;
    }
    const task = blk.marker.task;
    const pathz = app.path[0..app.path_len :0];
    const outcome = tasks.patchCheckboxByte(pathz, app.file_size, app.file_time, task.mark_offset, task.checked, null);
    if (finishCheckboxPatch(block_idx, !task.checked, outcome)) |ok_res| {
        app.undo.record(.{
            .block = block_idx,
            .mark_offset = task.mark_offset,
            .old_byte = ok_res.ok.old_byte,
            .new_byte = ok_res.ok.new_byte,
        });
    }
}

fn stepHistory(redo: bool) void {
    const d = app.doc orelse return;
    if (app.path_len == 0) return;
    if (app.file_utf16) {
        setPersistWarning("Cannot modify checkbox in a UTF-16 file; re-save as UTF-8.");
        return;
    }
    const act = (if (redo) app.undo.popRedo() else app.undo.popUndo()) orelse return;
    if (act.block >= d.blocks.items.len or d.blocks.items[act.block].marker != .task or
        d.blocks.items[act.block].marker.task.mark_offset != act.mark_offset)
    {
        app.undo.clear();
        return;
    }
    const expect_checked = (if (redo) act.old_byte else act.new_byte) != ' ';
    const target_byte = if (redo) act.new_byte else act.old_byte;
    const pathz = app.path[0..app.path_len :0];
    const outcome = tasks.patchCheckboxByte(pathz, app.file_size, app.file_time, act.mark_offset, expect_checked, target_byte);
    if (finishCheckboxPatch(act.block, target_byte != ' ', outcome) != null) {
        if (redo) app.undo.pushUndo(act) else app.undo.pushRedo(act);
    } else if (outcome != .changed_on_disk) {
        if (redo) app.undo.pushRedo(act) else app.undo.pushUndo(act);
    }
}

fn linkWillNavigate(maybe_link: ?u32) bool {
    const idx = maybe_link orelse return false;
    const d = app.doc orelse return false;
    if (idx >= d.links.items.len) return false;
    const link = d.links.items[idx];
    if (link.broken) return false;
    return switch (link.kind) {
        .anchor => true,
        .footnote => findFootnote(d, link.target) != null,
        .external => blk: {
            const scheme = dm.schemeOf(link.target) orelse break :blk false;
            break :blk std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "mailto");
        },
        .markdown, .file => true,
    };
}

fn hasCaretOrSelection() bool {
    return app.caret_active or app.sel_a != app.sel_b;
}

fn resetCaretIdleTimer() void {
    if (app.caret_active and !app.caret_browsing) {
        if (app.hwnd) |h| _ = w.SetTimer(h, TIMER_CARET_IDLE, caret_idle_ms, null);
    }
}

fn placeCaret(pos: u32) void {
    app.caret_active = true;
    app.caret_pos = pos;
    app.caret_x = null;
    resetCaretIdleTimer();
}

fn hideCaret() void {
    if (app.hwnd) |h| _ = w.KillTimer(h, TIMER_CARET_IDLE);
    if (!app.caret_active and app.caret_x == null) return;
    app.caret_active = false;
    app.caret_x = null;
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn disableCaretBrowsing() void {
    app.caret_browsing = false;
    hideCaret();
}

fn isPosInView(pos: u32) bool {
    const d = app.doc orelse return false;
    const cr = app.v.caretRect(d, pos) orelse return false;
    const top = app.scroll + chromeH();
    const bot = app.scroll + app.client_h;
    return cr.y + cr.h > top and cr.y < bot;
}

fn isCaretInView() bool {
    return app.caret_active and isPosInView(app.caret_pos);
}

fn toggleCaretBrowsing() void {
    if (app.caret_browsing) {
        disableCaretBrowsing();
        return;
    }
    const d = app.doc orelse return;
    if (app.laid_w != contentW()) relayout();
    app.caret_browsing = true;
    if (app.hwnd) |h| _ = w.KillTimer(h, TIMER_CARET_IDLE);
    app.caret_x = null;
    if (app.caret_active and isPosInView(app.caret_pos)) {
        _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
        return;
    }
    if (app.sel_a != app.sel_b and (isPosInView(app.sel_b) or isPosInView(app.sel_a))) {
        app.caret_active = true;
        app.caret_pos = app.sel_b;
        _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
        return;
    }
    const view_top = app.scroll + chromeH();
    const view_bot = app.scroll + app.client_h;
    const pos = app.v.firstVisibleLineStart(&app.res, d, &app.imgs, view_top, view_bot) orelse d.firstNavPos() orelse {
        app.caret_browsing = false;
        return;
    };
    app.caret_active = true;
    app.caret_pos = pos;
    app.sel_a = pos;
    app.sel_b = pos;
    app.expand_hist.clear();
    if (!isPosInView(pos)) revealCaret(pos);
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn revealCaret(pos: u32) void {
    const d = app.doc orelse return;
    app.v.ensurePos(&app.res, d, &app.imgs, pos);
    _ = app.v.revealCaretX(d, pos);
    const cr = app.v.caretRect(d, pos) orelse return;
    const view_top = app.scroll + chromeH();
    const view_bot = app.scroll + app.client_h;
    const pad: f32 = 8;
    if (cr.y < view_top + pad) {
        scrollTo(cr.y - chromeH() - pad);
    } else if (cr.y + cr.h > view_bot - pad) {
        scrollTo(cr.y + cr.h - app.client_h + pad);
    }
}

fn revealSelectionRange(sp: dm.Span) void {
    const d = app.doc orelse return;
    if (sp.len == 0) {
        revealCaret(sp.start);
        return;
    }
    const rect = app.v.rangeSpanRect(&app.res, d, &app.imgs, sp) orelse return;
    const view_top = app.scroll + chromeH();
    const view_bot = app.scroll + app.client_h;
    const avail_h = @max(1, view_bot - view_top);
    const pad: f32 = 12;
    if (rect.bot <= view_top or rect.top >= view_bot) {
        // Completely off-screen: bring the start comfortably into view.
        scrollTo(rect.top - chromeH() - @min(48, avail_h / 4));
    } else if (rect.bot - rect.top <= avail_h - 2 * pad) {
        if (rect.top < view_top + pad) {
            scrollTo(rect.top - chromeH() - pad);
        } else if (rect.bot > view_bot - pad) {
            scrollTo(rect.bot - app.client_h + pad);
        }
    }
}

const CaretMove = enum { char_left, char_right, word_left, word_right, line_up, line_down, line_home, line_end, doc_start, doc_end };

fn moveCaret(move: CaretMove, extend_sel: bool) void {
    const d = app.doc orelse return;
    if (app.laid_w != contentW()) relayout();
    const raw_cur = if (app.sel_a != app.sel_b) app.sel_b else if (app.caret_active) app.caret_pos else return;
    const cur = d.clampNavPos(raw_cur) orelse return;
    app.expand_hist.clear();

    var new_pos: u32 = cur;
    if (!extend_sel and app.sel_a != app.sel_b and (move == .char_left or move == .char_right)) {
        app.caret_x = null;
        const target = if (move == .char_left) @min(app.sel_a, app.sel_b) else @max(app.sel_a, app.sel_b);
        new_pos = d.clampNavPos(target) orelse cur;
    } else {
        switch (move) {
            .line_up, .line_down => {
                if (app.caret_x == null) {
                    app.v.ensurePos(&app.res, d, &app.imgs, cur);
                    app.caret_x = if (app.v.caretRect(d, cur)) |cr| cr.x else 0;
                }
                new_pos = app.v.moveLine(&app.res, d, &app.imgs, cur, if (move == .line_up) .up else .down, app.caret_x.?);
            },
            .char_left => {
                app.caret_x = null;
                new_pos = d.stepLeft(cur);
            },
            .char_right => {
                app.caret_x = null;
                new_pos = d.stepRight(cur);
            },
            .word_left => {
                app.caret_x = null;
                new_pos = d.stepWordLeft(cur);
            },
            .word_right => {
                app.caret_x = null;
                new_pos = d.stepWordRight(cur);
            },
            .line_home => {
                app.caret_x = null;
                new_pos = app.v.lineEdge(&app.res, d, &app.imgs, cur, .home);
            },
            .line_end => {
                app.caret_x = null;
                new_pos = app.v.lineEdge(&app.res, d, &app.imgs, cur, .end);
            },
            .doc_start => {
                app.caret_x = null;
                new_pos = d.firstNavPos() orelse 0;
            },
            .doc_end => {
                app.caret_x = null;
                new_pos = d.lastNavPos() orelse 0;
            },
        }
    }

    if (extend_sel) {
        app.sel_a = if (app.sel_a != app.sel_b) app.sel_a else cur;
        app.sel_b = new_pos;
    } else {
        app.sel_a = new_pos;
        app.sel_b = new_pos;
    }
    app.caret_active = true;
    app.caret_pos = new_pos;
    resetCaretIdleTimer();
    if (move == .doc_start) {
        scrollTo(0);
    } else if (move == .doc_end) {
        scrollTo(maxScroll());
    } else {
        revealCaret(new_pos);
    }
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn expandSelection() void {
    const d = app.doc orelse return;
    if (app.laid_w != contentW()) relayout();
    const cur: dm.SelRange = if (app.sel_a != app.sel_b)
        .{ .a = app.sel_a, .b = app.sel_b, .caret = app.caret_active }
    else if (app.caret_active)
        .{ .a = app.caret_pos, .b = app.caret_pos, .caret = true }
    else if (app.tracking_mouse or app.hover_text) blk: {
        const pos = textPosAtClient(app.mouse_x, app.mouse_y) orelse return;
        break :blk .{ .a = pos, .b = pos, .caret = false };
    } else return;

    const next = d.expandSelection(cur.lo(), cur.hi()) orelse return;
    app.expand_hist.push(cur);
    app.sel_a = next.start;
    app.sel_b = next.start + next.len;
    app.caret_x = null;
    if (app.caret_browsing or app.caret_active) {
        app.caret_active = true;
        app.caret_pos = app.sel_b;
        resetCaretIdleTimer();
    }
    revealSelectionRange(next);
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn shrinkSelection() void {
    if (app.doc == null) return;
    const prev = app.expand_hist.pop() orelse return;
    if (app.laid_w != contentW()) relayout();
    app.sel_a = prev.a;
    app.sel_b = prev.b;
    app.caret_x = null;
    if (app.caret_browsing or prev.caret) {
        app.caret_active = true;
        app.caret_pos = prev.b;
        resetCaretIdleTimer();
    } else {
        hideCaret();
    }
    if (prev.lo() < prev.hi()) {
        revealSelectionRange(.{ .start = prev.lo(), .len = prev.hi() - prev.lo() });
    } else if (app.caret_active) {
        revealCaret(app.caret_pos);
    }
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn setSelection(a: u32, b: u32) void {
    app.sel_a = a;
    app.sel_b = b;
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn extendSelection(x: f32, y: f32) void {
    const cy = std.math.clamp(y, chromeH(), app.client_h - 1);
    const pos = posAtClient(x, cy);
    if (pos != app.sel_b) setSelection(app.sel_a, pos);
}

fn autoScroll() void {
    if (!app.selecting) {
        _ = w.KillTimer(app.hwnd.?, TIMER_AUTOSCROLL);
        return;
    }
    const dy = if (app.mouse_y < chromeH()) app.mouse_y - chromeH() else if (app.mouse_y > app.client_h) app.mouse_y - app.client_h else 0;
    if (dy == 0) return;
    scrollTo(app.scroll + std.math.clamp(dy, -80, 80));
    extendSelection(app.mouse_x, app.mouse_y);
}

fn utf16ToUtf8Buf(src: []const u16, buf: []u8) []const u8 {
    var out_len: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(src);
    while (it.nextCodepoint() catch null) |cp| {
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch continue;
        if (out_len + n > buf.len) break;
        @memcpy(buf[out_len..][0..n], tmp[0..n]);
        out_len += n;
    }
    return buf[0..out_len];
}

fn setClipboardUtf16(units_z: []const u16) bool {
    const bytes = units_z.len * 2;
    const mem = w.GlobalAlloc(w.GMEM_MOVEABLE, bytes) orelse return false;
    const dst = w.GlobalLock(mem) orelse {
        _ = w.GlobalFree(mem);
        return false;
    };
    @memcpy(@as([*]u8, @ptrCast(dst))[0..bytes], std.mem.sliceAsBytes(units_z));
    _ = w.GlobalUnlock(mem);
    if (w.OpenClipboard(app.hwnd) == 0) {
        _ = w.GlobalFree(mem);
        return false;
    }
    _ = w.EmptyClipboard();
    const ok = w.SetClipboardData(w.CF_UNICODETEXT, mem) != null;
    if (!ok) _ = w.GlobalFree(mem); // else the clipboard owns it
    _ = w.CloseClipboard();
    return ok;
}

fn copyUtf8ToClipboard(text: []const u8) bool {
    if (text.len == 0) return false;
    const need = w.MultiByteToWideChar(w.CP_UTF8, 0, text.ptr, @intCast(text.len), null, 0);
    if (need <= 0) return false;
    const wide = gpa.alloc(u16, @as(usize, @intCast(need)) + 1) catch return false;
    defer gpa.free(wide);
    const wrote = w.MultiByteToWideChar(w.CP_UTF8, 0, text.ptr, @intCast(text.len), wide.ptr, need);
    if (wrote <= 0) return false;
    wide[@intCast(wrote)] = 0;
    return setClipboardUtf16(wide[0 .. @as(usize, @intCast(wrote)) + 1]);
}

fn copySelection() void {
    if (app.doc == null) {
        if (app.error_msg) |em| {
            var pbuf: [1024]u8 = undefined;
            const doc_path = currentDocPathUtf8(&pbuf);
            var msg_buf: [1280]u8 = undefined;
            const out = if (doc_path.len > 0)
                std.fmt.bufPrint(&msg_buf, "{s}: {s}", .{ doc_path, em }) catch em
            else
                em;
            if (copyUtf8ToClipboard(out)) showNotice("Copied error to clipboard");
        }
        return;
    }
    const d = app.doc.?;
    resetCaretIdleTimer();
    const a = @min(app.sel_a, app.sel_b);
    const b = @max(app.sel_a, app.sel_b);
    if (a == b) {
        if (!app.warns.isEmpty() and (app.banner_open or app.banner_hover != null)) {
            if (app.banner_hover) |bh| switch (bh) {
                .row, .row_copy => |idx| {
                    copyWarningRow(idx);
                    return;
                },
                else => {},
            };
            copyWarningsAllOrSingle();
        }
        return;
    }
    var text: std.ArrayList(u16) = .empty;
    defer text.deinit(gpa);
    d.copyText(gpa, a, b, &text) catch return;
    text.append(gpa, 0) catch return;
    _ = setClipboardUtf16(text.items);
}

// ---------------------------------------------------------------- find, filter, search & MRU UI

const EditKind = enum { find, files_filter, search };

/// The find box: top-right of the document area, below the toolbar.
fn findRect() d2d.RectF {
    return findbar.FindBar.barRect(app.client_w, chromeH());
}

fn colorRef(c: d2d.ColorF) u32 {
    const r: u32 = @intFromFloat(@round(c.r * 255));
    const g: u32 = @intFromFloat(@round(c.g * 255));
    const b: u32 = @intFromFloat(@round(c.b * 255));
    return r | (g << 8) | (b << 16);
}

fn invalidateEditBrush() void {
    if (app.edit_brush) |br| _ = w.DeleteObject(br);
    app.edit_brush = null;
    inline for (.{ app.find_edit, app.files_filter_edit, app.search_edit }) |maybe_e| {
        if (maybe_e) |e| _ = w.InvalidateRect(e, null, w.TRUE);
    }
}

fn editControlFor(lp: w.LPARAM) ?EditKind {
    if (app.find_edit) |e| if (lp == @as(isize, @bitCast(@intFromPtr(e)))) return .find;
    if (app.files_filter_edit) |e| if (lp == @as(isize, @bitCast(@intFromPtr(e)))) return .files_filter;
    if (app.search_edit) |e| if (lp == @as(isize, @bitCast(@intFromPtr(e)))) return .search;
    return null;
}

fn ensureEditControl(slot: *?w.HWND, old_proc: *isize, proc: w.WNDPROC) ?w.HWND {
    if (slot.*) |e| return e;
    const hwnd = app.hwnd orelse return null;
    const e = w.CreateWindowExW(0, L("EDIT"), L(""), w.WS_CHILD | w.ES_AUTOHSCROLL, 0, 0, 10, 10, hwnd, null, w.GetModuleHandleW(null), null) orelse return null;
    slot.* = e;
    old_proc.* = w.SetWindowLongPtrW(e, w.GWLP_WNDPROC, @bitCast(@intFromPtr(proc)));
    return e;
}

fn recentPopoverRect() ?d2d.RectF {
    if (!app.mru_ui.open) return null;
    const anchor = toolbar.Toolbar.rect(.recent).left;
    return mrum.Ui.popoverRect(app.client_w, app.client_h, anchor, toolbar.height + 4, &app.recent_folders, &app.recent_files);
}

fn bannerDrawerRect() ?d2d.RectF {
    const dh = bannerDrawerH();
    if (dh <= 0) return null;
    return .{ .left = 0, .top = chromeH(), .right = app.client_w, .bottom = chromeH() + dh };
}

fn rectsOverlap(a: d2d.RectF, b: d2d.RectF) bool {
    return a.left < b.right and a.right > b.left and a.top < b.bottom and a.bottom > b.top;
}

fn occludedByOverlay(r: d2d.RectF) bool {
    if (recentPopoverRect()) |pr| if (rectsOverlap(r, pr)) return true;
    if (bannerDrawerRect()) |br| if (rectsOverlap(r, br)) return true;
    return false;
}

fn wantFindEditRect() ?d2d.RectF {
    if (!app.find_open) return null;
    const r = findRect();
    if (occludedByOverlay(r)) return null;
    return findbar.FindBar.editRect(r);
}

fn wantFilesFilterEditRect() ?d2d.RectF {
    if (tocW() <= 0 or app.side != .files) return null;
    if (!app.files.filter_focused and app.files.filter_len == 0) return null;
    const fb = filesm.Files.filterBoxRect(tocm.width);
    const abs_box: d2d.RectF = .{ .left = fb.left, .top = sideTop() + fb.top, .right = fb.right, .bottom = sideTop() + fb.bottom };
    if (occludedByOverlay(abs_box)) return null;
    const right_edge = if (app.files.filter_len > 0) abs_box.right - 26 else abs_box.right - 6;
    return .{ .left = abs_box.left + 24, .top = abs_box.top, .right = @max(abs_box.left + 40, right_edge), .bottom = abs_box.bottom };
}

fn wantSearchEditRect() ?d2d.RectF {
    if (tocW() <= 0 or app.side != .search) return null;
    if (!app.search.focused and app.search.query_len == 0) return null;
    const ib = searchm.SearchPanel.inputBoxRect(tocm.width);
    const abs_box: d2d.RectF = .{ .left = ib.left, .top = sideTop() + ib.top, .right = ib.right, .bottom = sideTop() + ib.bottom };
    if (occludedByOverlay(abs_box)) return null;
    const right_edge = if (app.search.query_len > 0) abs_box.right - 26 else abs_box.right - 6;
    return .{ .left = abs_box.left + 24, .top = abs_box.top, .right = @max(abs_box.left + 40, right_edge), .bottom = abs_box.bottom };
}

fn isChildVisible(maybe_e: ?w.HWND) bool {
    const e = maybe_e orelse return false;
    if (app.files_filter_edit != null and e == app.files_filter_edit.?) return wantFilesFilterEditRect() != null;
    if (app.search_edit != null and e == app.search_edit.?) return wantSearchEditRect() != null;
    if (app.find_edit != null and e == app.find_edit.?) return wantFindEditRect() != null;
    return false;
}

/// Synchronizes positions, DPI fonts, and visibility of all child EDIT controls.
fn syncChildEdits() void {
    const k = app.dpi / 96;
    const px = struct {
        fn f(v: f32) i32 {
            return @intFromFloat(@round(v));
        }
    }.f;

    const find_font_px = px(15 * k);
    if (app.find_font) |old| _ = w.DeleteObject(old);
    app.find_font = w.CreateFontW(-find_font_px, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, L("Segoe UI"));

    const side_font_px = px(13.5 * k);
    if (app.side_edit_font) |old| _ = w.DeleteObject(old);
    app.side_edit_font = w.CreateFontW(-side_font_px, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, L("Segoe UI"));

    const hide = app.lb.open;
    syncOneEdit(app.find_edit, if (hide) null else wantFindEditRect(), app.find_font, find_font_px + px(8 * k), px(6 * k));
    syncOneEdit(app.files_filter_edit, if (hide) null else wantFilesFilterEditRect(), app.side_edit_font, side_font_px + px(6 * k), px(2 * k));
    syncOneEdit(app.search_edit, if (hide) null else wantSearchEditRect(), app.side_edit_font, side_font_px + px(6 * k), px(2 * k));
}

fn syncOneEdit(maybe_e: ?w.HWND, rect_dip: ?d2d.RectF, font: ?w.HANDLE, h_px: i32, margin_px: i32) void {
    const e = maybe_e orelse return;
    const r = rect_dip orelse {
        if (w.GetFocus() == e) _ = w.SetFocus(app.hwnd);
        _ = w.ShowWindow(e, w.SW_HIDE);
        return;
    };
    const k = app.dpi / 96;
    const px = struct {
        fn f(v: f32) i32 {
            return @intFromFloat(@round(v));
        }
    }.f;
    if (font) |fn_h| _ = w.SendMessageW(e, w.WM_SETFONT, @intFromPtr(fn_h), 1);
    _ = w.SendMessageW(e, w.EM_SETMARGINS, w.EC_LEFTMARGIN | w.EC_RIGHTMARGIN, @as(isize, margin_px) | (@as(isize, margin_px) << 16));
    const cy_px = px(((r.top + r.bottom) * 0.5) * k);
    const w_px = @max(16, px((r.right - r.left) * k));
    _ = w.SetWindowPos(e, null, px(r.left * k), cy_px - @divTrunc(h_px, 2), w_px, h_px, w.SWP_NOZORDER | w.SWP_NOACTIVATE);
    _ = w.ShowWindow(e, w.SW_SHOW);
}

fn openFind() void {
    if (app.doc == null) return;
    if (app.mru_ui.open) closeRecent();
    const e = ensureEditControl(&app.find_edit, &app.find_old_proc, findEditProc) orelse return;
    app.find_open = true;
    syncChildEdits();
    _ = w.SetFocus(e);
    _ = w.SendMessageW(e, w.EM_SETSEL, 0, -1);
    if (app.find_len > 0) runFind();
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn closeFind() void {
    if (!app.find_open) return;
    app.find_open = false;
    app.fb.hover = null;
    app.fb.pressed = null;
    syncChildEdits();
    // Leave the current match selected (Ctrl+C copies it).
    if (app.match_current) |i| if (i < app.matches.items.len) {
        const m = app.matches.items[i];
        app.expand_hist.clear();
        app.caret_x = null;
        app.sel_a = m.start;
        app.sel_b = m.start + m.len;
        if (app.caret_browsing) {
            app.caret_pos = app.sel_b;
            app.caret_active = true;
        }
    };
    _ = w.SetFocus(app.hwnd);
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn openFilesFilter() void {
    if (!app.files.hasRoot() and app.doc == null) return;
    if (app.mru_ui.open) closeRecent();
    if (!app.toc_open) {
        app.toc_open = true;
        saveTocSetting();
        app.laid_w = -1;
    }
    if (app.side != .files) {
        app.side = .files;
        saveSideSetting();
    }
    app.files.ensureIndex(true);
    focusFilesFilter(true);
}

fn focusFilesFilter(select_all: bool) void {
    const e = ensureEditControl(&app.files_filter_edit, &app.files_filter_old_proc, filesFilterEditProc) orelse return;
    app.files.filter_focused = true;
    syncChildEdits();
    _ = w.SetFocus(e);
    if (select_all) _ = w.SendMessageW(e, w.EM_SETSEL, 0, -1);
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn onFilesFilterChange() void {
    const e = app.files_filter_edit orelse return;
    var buf: [256]u16 = undefined;
    const n = w.GetWindowTextW(e, &buf, buf.len);
    const len: usize = @intCast(@max(0, n));
    app.files.setFilter(buf[0..len]);
    syncChildEdits();
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn activateFilesSelection() void {
    if (app.files.filterActive()) {
        const sel = app.files.filter_sel orelse return;
        const path = app.files.filterPathOf(sel) orelse return;
        if (!std.mem.eql(u16, path, app.path[0..app.path_len])) {
            pushHistory();
            _ = loadFile(path, false);
        }
        if (app.hwnd) |h| _ = w.SetFocus(h);
    } else if (app.files.key_sel) |sel| {
        if (sel >= app.files.entries.items.len) return;
        if (app.files.isDir(sel)) {
            app.files.enter(sel);
        } else {
            var buf: [w.MAX_PATH_W]u16 = undefined;
            const path = app.files.pathOf(sel, &buf) orelse return;
            if (!std.mem.eql(u16, path, app.path[0..app.path_len])) {
                pushHistory();
                _ = loadFile(path, false);
            }
            if (app.hwnd) |h| _ = w.SetFocus(h);
        }
    }
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn openFolderSearch() void {
    if (!app.files.hasRoot() and app.doc == null) return;
    if (app.mru_ui.open) closeRecent();
    if (!app.toc_open) {
        app.toc_open = true;
        saveTocSetting();
        app.laid_w = -1;
    }
    if (app.side != .search) {
        app.side = .search;
        saveSideSetting();
    }
    app.files.ensureIndex(true);
    focusSearchInput(true);
}

fn focusSearchInput(pre_fill_from_selection: bool) void {
    const e = ensureEditControl(&app.search_edit, &app.search_old_proc, searchEditProc) orelse return;
    if (pre_fill_from_selection and w.GetFocus() != e) {
        if (extractShortSingleLineSelection()) |sel_z| {
            defer gpa.free(sel_z);
            _ = w.SetWindowTextW(e, sel_z.ptr);
        }
    }
    app.search.focused = true;
    syncChildEdits();
    _ = w.SetFocus(e);
    if (pre_fill_from_selection) _ = w.SendMessageW(e, w.EM_SETSEL, 0, -1);
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn extractShortSingleLineSelection() ?[:0]u16 {
    const d = app.doc orelse return null;
    const a = @min(app.sel_a, app.sel_b);
    const b = @max(app.sel_a, app.sel_b);
    if (a == b or b - a > 200) return null;
    var text: std.ArrayList(u16) = .empty;
    defer text.deinit(gpa);
    d.copyText(gpa, a, b, &text) catch return null;
    const trimmed = std.mem.trim(u16, text.items, &.{ ' ', '\t' });
    if (trimmed.len == 0 or trimmed.len > 120) return null;
    if (std.mem.indexOfAny(u16, trimmed, &.{ '\r', '\n', 0x2028, '\t' }) != null) return null;
    return gpa.dupeSentinel(u16, trimmed, 0) catch null;
}

fn onSearchQueryChange() void {
    const e = app.search_edit orelse return;
    var buf: [256]u16 = undefined;
    const n = w.GetWindowTextW(e, &buf, buf.len);
    const len: usize = @intCast(@max(0, n));
    const take = @min(len, app.search.query.len);
    @memcpy(app.search.query[0..take], buf[0..take]);
    app.search.query_len = take;
    triggerFolderSearch();
    syncChildEdits();
    if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
}

fn triggerFolderSearch() void {
    const hwnd = app.hwnd orelse return;
    if (!app.files.hasRoot()) {
        app.search.cancelSearch();
        app.search.clearResults();
        return;
    }
    app.files.ensureIndex(false);
    const targets = gpa.alloc(searchm.Target, app.files.index.items.len) catch return;
    defer gpa.free(targets);
    for (app.files.index.items, 0..) |idx_e, i| {
        targets[i] = .{ .path = idx_e.path, .rel = idx_e.rel };
    }
    app.search.startSearch(hwnd, targets, app.search.query[0..app.search.query_len]);
}

fn activateSearchSelection() void {
    const row_idx = app.search.selected orelse blk: {
        for (app.search.rows.items, 0..) |r, idx| if (r == .hit) break :blk idx;
        return;
    };
    openSearchRow(row_idx);
}

fn openSearchRow(row_idx: usize) void {
    const tgt = app.search.targetForRow(row_idx) orelse return;
    const before_len = @min(tgt.hl_start, app.search_jump.ctx_before.len);
    const before_start = tgt.hl_start - before_len;
    @memcpy(app.search_jump.ctx_before[0..before_len], tgt.snippet[before_start..][0..before_len]);
    app.search_jump.ctx_before_len = before_len;

    const after_start = @min(tgt.snippet.len, tgt.hl_start + tgt.hl_len);
    const after_len = @min(tgt.snippet.len - after_start, app.search_jump.ctx_after.len);
    @memcpy(app.search_jump.ctx_after[0..after_len], tgt.snippet[after_start..][0..after_len]);
    app.search_jump.ctx_after_len = after_len;

    const trimmed_q = std.mem.trim(u16, app.search.query[0..app.search.query_len], &.{ ' ', '\t', '\r', '\n' });
    const q_len = @min(trimmed_q.len, app.search_jump.query.len);
    @memcpy(app.search_jump.query[0..q_len], trimmed_q[0..q_len]);
    app.search_jump.query_len = q_len;
    app.search_jump.byte_offset = tgt.byte_offset;
    app.search_jump.active = true;

    const same_file = std.mem.eql(u16, tgt.path, app.path[0..app.path_len]);
    if (same_file and app.doc != null) {
        pushHistory();
        if (app.laid_w != contentW()) {
            relayout();
        } else {
            applySearchJump(app.doc.?);
            app.search_jump.active = false;
            clampScroll();
            syncView();
        }
    } else {
        pushHistory();
        if (!loadFile(tgt.path, false)) {
            app.search_jump.active = false;
            return;
        }
    }
    if (app.hwnd) |hwnd| {
        _ = w.SetFocus(hwnd);
        _ = w.InvalidateRect(hwnd, null, w.FALSE);
    }
}

fn applySearchJump(d: *const dm.Doc) void {
    const jmp = app.search_jump;
    const res = d.resolveMatchAtSourceOffset(
        gpa,
        jmp.byte_offset,
        jmp.query[0..jmp.query_len],
        jmp.ctx_before[0..jmp.ctx_before_len],
        jmp.ctx_after[0..jmp.ctx_after_len],
    );
    app.expand_hist.clear();
    app.caret_x = null;
    if (res.span) |m| {
        app.sel_a = m.start;
        app.sel_b = m.start + m.len;
        if (app.caret_browsing) {
            app.caret_pos = app.sel_b;
            app.caret_active = true;
        } else {
            hideCaret();
        }
        app.v.ensurePos(&app.res, d, &app.imgs, m.start);
        _ = app.v.revealX(d, m);
        if (app.v.rangeTop(d, m)) |r| {
            app.scroll = r.y - chromeH() - (app.client_h - chromeH()) / 3;
        } else if (res.block) |bi| {
            if (bi < app.v.items.len) app.scroll = app.v.items[bi].y - theme.margin / 2 - chromeH();
        }
    } else if (res.block) |bi| {
        if (bi < app.v.items.len) app.scroll = app.v.items[bi].y - theme.margin / 2 - chromeH();
        if (app.caret_browsing) {
            if (d.blockStartPos(bi)) |p| {
                app.caret_pos = p;
                app.caret_active = true;
                app.sel_a = p;
                app.sel_b = p;
            }
        } else {
            app.sel_a = 0;
            app.sel_b = 0;
            hideCaret();
        }
    }
    if (res.block) |bi| app.toc.pinBlock(@intCast(bi), app.scroll);
}

fn refreshMruExists() void {
    mrum.refreshExists(&app.recent_folders, true);
    mrum.refreshExists(&app.recent_files, false);
}

fn toggleRecent() void {
    if (app.mru_ui.open) {
        closeRecent();
    } else {
        openRecent();
    }
}

fn openRecent() void {
    refreshMruExists();
    app.mru_ui.open = true;
    app.mru_ui.scroll = 0;
    app.mru_ui.hover = null;
    app.mru_ui.sel = null;
    if (app.hwnd) |hwnd| _ = w.SetFocus(hwnd);
    syncChildEdits();
    if (app.hwnd) |hwnd| _ = w.InvalidateRect(hwnd, null, w.FALSE);
}

fn closeRecent() void {
    if (!app.mru_ui.open) return;
    app.mru_ui.open = false;
    app.mru_ui.hover = null;
    app.mru_ui.sel = null;
    syncChildEdits();
    if (app.hwnd) |hwnd| _ = w.InvalidateRect(hwnd, null, w.FALSE);
}

fn clearRecent() void {
    app.recent_folders.clear(gpa);
    app.recent_files.clear(gpa);
    mrum.saveRegistry(gpa, settings_key, L("RecentFolders"), &app.recent_folders);
    mrum.saveRegistry(gpa, settings_key, L("RecentFiles"), &app.recent_files);
    app.mru_ui.sel = null;
    app.mru_ui.hover = null;
    app.mru_ui.welcome_sel = null;
    app.mru_ui.welcome_hover = null;
    app.mru_ui.scroll = 0;
    if (app.hwnd) |hwnd| _ = w.InvalidateRect(hwnd, null, w.FALSE);
}

fn activateRecentItem(ref: mrum.ItemRef, from_welcome: bool) void {
    const list = switch (ref.kind) {
        .folder => &app.recent_folders,
        .file => &app.recent_files,
    };
    if (ref.index >= list.items.items.len) return;
    var path_buf: [w.MAX_PATH_W]u16 = undefined;
    const raw_path = list.items.items[ref.index].path;
    if (raw_path.len >= path_buf.len) return;
    @memcpy(path_buf[0 .. raw_path.len + 1], raw_path[0 .. raw_path.len + 1]);
    const path = path_buf[0..raw_path.len :0];
    if (!from_welcome) closeRecent();

    switch (ref.kind) {
        .folder => {
            if (!isFolder(path)) {
                refreshMruExists();
                showNotice("Folder no longer exists on disk");
                if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
                return;
            }
            openFolder(path);
        },
        .file => {
            if (w.GetFileAttributesW(path) == w.INVALID_FILE_ATTRIBUTES) {
                refreshMruExists();
                showNotice("File no longer exists on disk");
                if (app.hwnd) |h| _ = w.InvalidateRect(h, null, w.FALSE);
                return;
            }
            if (!std.mem.eql(u16, path, app.path[0..app.path_len])) {
                pushHistory();
                _ = loadFile(path, false);
            }
        },
    }
    if (app.hwnd) |h| _ = w.SetFocus(h);
}

fn findEditProc(h: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    return sideOrFindEditProc(h, msg, wp, lp, .find, app.find_old_proc);
}

fn filesFilterEditProc(h: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    return sideOrFindEditProc(h, msg, wp, lp, .files_filter, app.files_filter_old_proc);
}

fn searchEditProc(h: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    return sideOrFindEditProc(h, msg, wp, lp, .search, app.search_old_proc);
}

fn sideOrFindEditProc(h: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM, kind: EditKind, old_proc: isize) w.LRESULT {
    switch (msg) {
        w.WM_SYSKEYDOWN => {
            if (wp == w.VK_LEFT) return navigate(.back);
            if (wp == w.VK_RIGHT) return navigate(.forward);
            if (wp == w.VK_UP and kind == .files_filter and app.files.hasRoot()) {
                filesClick(.up);
                return 0;
            }
        },
        w.WM_KEYDOWN => {
            const ctrl = w.GetKeyState(w.VK_CONTROL) < 0;
            const shift = w.GetKeyState(w.VK_SHIFT) < 0;
            const alt = w.GetKeyState(w.VK_MENU) < 0;
            if (!alt and ctrl) {
                switch (wp) {
                    w.VK_F4 => {
                        _ = w.DestroyWindow(app.hwnd.?);
                        return 0;
                    },
                    'A' => {
                        _ = w.SendMessageW(h, w.EM_SETSEL, 0, -1);
                        return 0;
                    },
                    'B' => {
                        toggleToc();
                        return 0;
                    },
                    'F' => {
                        if (shift) openFolderSearch() else openFind();
                        return 0;
                    },
                    'P' => {
                        openFilesFilter();
                        return 0;
                    },
                    'R' => {
                        toggleRecent();
                        return 0;
                    },
                    else => {},
                }
            } else if (!ctrl and !alt) {
                switch (kind) {
                    .find => switch (wp) {
                        w.VK_RETURN, w.VK_F3 => {
                            findStep(if (shift) -1 else 1);
                            return 0;
                        },
                        w.VK_ESCAPE => {
                            closeFind();
                            return 0;
                        },
                        else => {},
                    },
                    .files_filter => switch (wp) {
                        w.VK_UP, w.VK_DOWN => {
                            app.files.moveSelection(if (wp == w.VK_UP) -1 else 1, sideH());
                            _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
                            return 0;
                        },
                        w.VK_RETURN => {
                            activateFilesSelection();
                            return 0;
                        },
                        w.VK_ESCAPE => {
                            if (app.files.filter_len > 0) {
                                _ = w.SetWindowTextW(h, L(""));
                            } else {
                                _ = w.SetFocus(app.hwnd);
                            }
                            return 0;
                        },
                        else => {},
                    },
                    .search => switch (wp) {
                        w.VK_UP, w.VK_DOWN => {
                            app.search.moveSelection(if (wp == w.VK_UP) -1 else 1, sideH());
                            _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
                            return 0;
                        },
                        w.VK_RETURN => {
                            activateSearchSelection();
                            return 0;
                        },
                        w.VK_ESCAPE => {
                            if (app.search.query_len > 0) {
                                _ = w.SetWindowTextW(h, L(""));
                            } else {
                                _ = w.SetFocus(app.hwnd);
                            }
                            return 0;
                        },
                        else => {},
                    },
                }
            }
        },
        w.WM_CHAR => if (wp == '\r' or wp == 0x1B or wp == 1 or wp == 2 or wp == 6 or wp == 16 or wp == 18 or wp == 0x17) return 0,
        else => {},
    }
    return w.CallWindowProcW(old_proc, h, msg, wp, lp);
}

/// New query typed: search, and jump to the first match at or after the top of the view.
fn runFind() void {
    const e = app.find_edit orelse return;
    const n = w.GetWindowTextW(e, &app.find_query, app.find_query.len);
    app.find_len = @intCast(@max(0, n));
    refreshMatches();
    app.match_current = null;
    if (app.matches.items.len > 0) {
        const top = posAtClient(tocW() + 1, chromeH() + 1);
        var i: usize = 0;
        while (i < app.matches.items.len and app.matches.items[i].start < top) i += 1;
        app.match_current = if (i < app.matches.items.len) i else 0;
        scrollToMatch();
    }
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

fn refreshMatches() void {
    const d = app.doc orelse return;
    d.findAll(gpa, app.find_query[0..app.find_len], &app.matches) catch {};
    if (app.match_current) |i| if (i >= app.matches.items.len) {
        app.match_current = if (app.matches.items.len > 0) 0 else null;
    };
}

fn findStep(dir: i32) void {
    const n = app.matches.items.len;
    if (n == 0) return;
    const cur: i64 = if (app.match_current) |i| @intCast(i) else -1;
    app.match_current = @intCast(@mod(cur + dir, @as(i64, @intCast(n))));
    scrollToMatch();
    _ = w.InvalidateRect(app.hwnd.?, null, w.FALSE);
}

/// Scrolls so the current match is comfortably in view (about a third down).
fn scrollToMatch() void {
    const d = app.doc orelse return;
    const i = app.match_current orelse return;
    app.v.ensurePos(&app.res, d, &app.imgs, app.matches.items[i].start);
    app.v.revealX(d, app.matches.items[i]);
    const r = app.v.rangeTop(d, app.matches.items[i]) orelse return;
    const view_top = app.scroll + chromeH() + findbar.height + 20;
    const view_bottom = app.scroll + app.client_h - 20;
    if (r.y < view_top or r.y + r.h > view_bottom) scrollTo(r.y - chromeH() - (app.client_h - chromeH()) / 3);
}

fn paintFind(rt: *d2d.HwndRenderTarget) void {
    if (!app.find_open) return;
    app.fb.paint(rt, &app.res, app.pill_fmt, findRect(), app.find_len, app.matches.items.len, app.match_current);
}
