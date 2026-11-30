//! Custom Direct2D vertical scrollbar for the document view.

const std = @import("std");
const d2d = @import("d2d.zig");
const theme = @import("theme.zig");
const w = @import("win32.zig");

/// Width of the clickable scrollbar lane along the window's right edge (DIPs).
pub const width: f32 = 14;
const pad_y: f32 = 4;
const min_thumb: f32 = 28;
const thumb_w_idle: f32 = 6;
const thumb_w_hot: f32 = 8;

pub const Hit = enum { none, thumb, track_up, track_down };
pub const Active = enum { none, drag, track_up, track_down };

pub const Geometry = struct {
    lane: d2d.RectF,
    track: d2d.RectF,
    thumb: d2d.RectF,
    max_scroll: f32,
    travel: f32,
};

/// Computes the vertical scrollbar geometry in client DIPs, or null when the document fits.
pub fn geometry(top: f32, client_w: f32, client_h: f32, doc_h: f32, scroll: f32) ?Geometry {
    if (client_w <= width or client_h <= top + 2 * pad_y) return null;
    const max_scroll = doc_h - client_h;
    if (!(max_scroll > 0)) return null;

    const lane: d2d.RectF = .{ .left = client_w - width, .top = top, .right = client_w, .bottom = client_h };
    const track_top = top + pad_y;
    const track_bot = client_h - pad_y;
    const track_len = track_bot - track_top;
    if (!(track_len > 0)) return null;

    const thumb_len = std.math.clamp(track_len * (client_h / doc_h), @min(min_thumb, track_len), track_len);
    const travel = @max(0, track_len - thumb_len);
    const frac = std.math.clamp(scroll / max_scroll, 0, 1);
    const ty = track_top + travel * frac;

    return .{
        .lane = lane,
        .track = .{ .left = lane.left, .top = track_top, .right = lane.right, .bottom = track_bot },
        .thumb = .{ .left = lane.left, .top = ty, .right = lane.right, .bottom = ty + thumb_len },
        .max_scroll = max_scroll,
        .travel = travel,
    };
}

/// Hit-tests a client-space point (DIPs) against the scrollbar lane, thumb, and track halves.
pub fn hit(maybe_g: ?Geometry, x: f32, y: f32) Hit {
    const g = maybe_g orelse return .none;
    if (x < g.lane.left or x > g.lane.right or y < g.lane.top or y >= g.lane.bottom) return .none;
    if (y < g.thumb.top) return .track_up;
    if (y < g.thumb.bottom) return .thumb;
    return .track_down;
}

/// Maps a pointer y position during a thumb drag back to document scroll offset.
pub fn scrollForDrag(g: Geometry, mouse_y: f32, grab_off: f32) f32 {
    if (g.travel <= 0) return 0;
    const thumb_top = mouse_y - grab_off;
    const t = std.math.clamp((thumb_top - g.track.top) / g.travel, 0, 1);
    return t * g.max_scroll;
}

/// Draws the vertical scrollbar track (when hovered/active) and rounded pill thumb.
pub fn paint(
    rt: *d2d.HwndRenderTarget,
    brush: *d2d.SolidColorBrush,
    pal: *const theme.Palette,
    g: Geometry,
    hover: Hit,
    active: Active,
) void {
    const fg = pal.get(.text);
    const hot = hover != .none or active != .none;
    if (hot) {
        brush.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 0.05 });
        rt.fillRect(g.lane, brush);
        if (active == .track_up) {
            brush.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 0.06 });
            rt.fillRect(.{ .left = g.lane.left, .top = g.lane.top, .right = g.lane.right, .bottom = g.thumb.top }, brush);
        } else if (active == .track_down) {
            brush.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 0.06 });
            rt.fillRect(.{ .left = g.lane.left, .top = g.thumb.bottom, .right = g.lane.right, .bottom = g.lane.bottom }, brush);
        }
        brush.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 0.10 });
        rt.fillRect(.{ .left = g.lane.left, .top = g.lane.top, .right = g.lane.left + 1, .bottom = g.lane.bottom }, brush);
    }

    const tw: f32 = if (hot) thumb_w_hot else thumb_w_idle;
    const inset: f32 = (width - tw) / 2;
    const r: d2d.RectF = .{
        .left = g.lane.left + inset,
        .top = g.thumb.top,
        .right = g.lane.right - inset,
        .bottom = g.thumb.bottom,
    };
    const alpha: f32 = if (active == .drag)
        0.65
    else if (hover == .thumb)
        0.48
    else if (hot)
        0.34
    else
        0.24;
    brush.setColor(.{ .r = fg.r, .g = fg.g, .b = fg.b, .a = alpha });
    rt.fillRoundedRect(r, tw / 2, brush);
}

test "geometry hidden when content fits or viewport too small" {
    try std.testing.expect(geometry(36, 800, 600, 600, 0) == null);
    try std.testing.expect(geometry(36, 800, 600, 400, 0) == null);
    try std.testing.expect(geometry(36, 12, 600, 2000, 0) == null);
    try std.testing.expect(geometry(36, 800, 40, 2000, 0) == null);
}

test "geometry thumb size, clamping, and hit-testing" {
    const g0 = geometry(36, 800, 636, 1272, 0).?;
    try std.testing.expectEqual(@as(f32, 786), g0.lane.left);
    try std.testing.expectEqual(@as(f32, 800), g0.lane.right);
    try std.testing.expectEqual(@as(f32, 36), g0.lane.top);
    try std.testing.expectEqual(@as(f32, 636), g0.lane.bottom);
    try std.testing.expectApproxEqAbs(@as(f32, 40), g0.thumb.top, 0.01);
    // track_len = 592, client_h/doc_h = 0.5 => thumb_len = 296
    try std.testing.expectApproxEqAbs(@as(f32, 336), g0.thumb.bottom, 0.01);
    try std.testing.expectEqual(Hit.none, hit(g0, 785, 100));
    try std.testing.expectEqual(Hit.none, hit(g0, 790, 35));
    try std.testing.expectEqual(Hit.track_up, hit(g0, 790, 38));
    try std.testing.expectEqual(Hit.thumb, hit(g0, 790, 100));
    try std.testing.expectEqual(Hit.track_down, hit(g0, 790, 500));

    // Scrolled to bottom
    const gb = geometry(36, 800, 636, 1272, 636).?;
    try std.testing.expectApproxEqAbs(@as(f32, 632), gb.thumb.bottom, 0.01);
    try std.testing.expectEqual(Hit.thumb, hit(gb, 800, 600));
}

test "drag mapping and minimum thumb height" {
    const g = geometry(36, 800, 636, 100_000, 0).?;
    try std.testing.expectApproxEqAbs(min_thumb, g.thumb.bottom - g.thumb.top, 0.01);
    try std.testing.expectEqual(@as(f32, 0), scrollForDrag(g, 0, 10));
    try std.testing.expectEqual(g.max_scroll, scrollForDrag(g, 1000, 10));
    const mid_y = g.track.top + g.travel / 2 + 10;
    try std.testing.expectApproxEqAbs(g.max_scroll / 2, scrollForDrag(g, mid_y, 10), 0.1);

    // Out-of-range scroll and NaN safety
    const clamped = geometry(36, 800, 636, 1272, 9999).?;
    try std.testing.expectApproxEqAbs(clamped.track.bottom, clamped.thumb.bottom, 0.01);
    try std.testing.expect(geometry(36, 800, 636, std.math.nan(f32), 0) == null);
}

test "paint renders onto HwndRenderTarget in GPU and software modes" {
    var d2f: ?*d2d.Factory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);

    const hwnd = w.CreateWindowExW(0, w.L("STATIC"), w.L(""), 0, 0, 0, 400, 300, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w.DestroyWindow(hwnd);

    const g = geometry(36, 400, 300, 1200, 150).?;
    for ([_]u32{ 0, 1 }) |rt_type| {
        var rt: ?*d2d.HwndRenderTarget = null;
        const hr = d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = rt_type, .dpi_x = 96, .dpi_y = 96 }, &.{
            .hwnd = hwnd,
            .size = .{ .width = 400, .height = 300 },
        }, &rt);
        try std.testing.expect(d2d.succeeded(hr));
        defer d2d.release(rt.?);

        const brush = rt.?.createBrush(.{ .r = 0, .g = 0, .b = 0 }) orelse return error.TestUnexpectedResult;
        defer d2d.release(brush);

        for ([_]*const theme.Palette{ &theme.light, &theme.dark }) |pal| {
            rt.?.beginDraw();
            rt.?.clear(pal.get(.bg));
            paint(rt.?, brush, pal, g, .none, .none);
            paint(rt.?, brush, pal, g, .thumb, .none);
            paint(rt.?, brush, pal, g, .thumb, .drag);
            paint(rt.?, brush, pal, g, .track_up, .track_up);
            paint(rt.?, brush, pal, g, .track_down, .track_down);
            try std.testing.expect(d2d.succeeded(rt.?.endDraw()));
        }
    }
}
