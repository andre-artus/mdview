//! Hand-written declarations for the parts of md4c.h / entity.h we use.

pub const BLOCK = enum(c_int) {
    doc = 0, quote, ul, ol, li, hr, h, code, html, p, table, thead, tbody, tr, th, td, _,
};
pub const SPAN = enum(c_int) {
    em, strong, a, img, code, del, latexmath, latexmath_display, wikilink, u, _,
};
pub const TEXT = enum(c_int) {
    normal = 0, nullchar, br, softbr, entity, code, html, latexmath, _,
};
pub const ALIGN = enum(c_int) { default = 0, left, center, right, _ };

pub const Attribute = extern struct {
    text: ?[*]const u8,
    size: c_uint,
    substr_types: ?[*]const c_int,
    substr_offsets: ?[*]const c_uint,

    pub fn slice(a: Attribute) []const u8 {
        return if (a.text) |t| t[0..a.size] else "";
    }
};

pub const UlDetail = extern struct { is_tight: c_int, mark: u8 };
pub const OlDetail = extern struct { start: c_uint, is_tight: c_int, mark_delimiter: u8 };
pub const LiDetail = extern struct { is_task: c_int, task_mark: u8, task_mark_offset: c_uint };
pub const HDetail = extern struct { level: c_uint };
pub const CodeDetail = extern struct { info: Attribute, lang: Attribute, fence_char: u8 };
pub const TableDetail = extern struct { col_count: c_uint, head_row_count: c_uint, body_row_count: c_uint };
pub const TdDetail = extern struct { alignment: ALIGN };
pub const ADetail = extern struct { href: Attribute, title: Attribute, is_autolink: c_int };
pub const ImgDetail = extern struct { src: Attribute, title: Attribute };
pub const WikilinkDetail = extern struct { target: Attribute };

pub const FLAG_COLLAPSEWHITESPACE: c_uint = 0x0001;
pub const FLAG_PERMISSIVEATXHEADERS: c_uint = 0x0002;
pub const FLAG_PERMISSIVEURLAUTOLINKS: c_uint = 0x0004;
pub const FLAG_PERMISSIVEEMAILAUTOLINKS: c_uint = 0x0008;
pub const FLAG_NOINDENTEDCODEBLOCKS: c_uint = 0x0010;
pub const FLAG_NOHTMLBLOCKS: c_uint = 0x0020;
pub const FLAG_NOHTMLSPANS: c_uint = 0x0040;
pub const FLAG_TABLES: c_uint = 0x0100;
pub const FLAG_STRIKETHROUGH: c_uint = 0x0200;
pub const FLAG_PERMISSIVEWWWAUTOLINKS: c_uint = 0x0400;
pub const FLAG_TASKLISTS: c_uint = 0x0800;
pub const FLAG_LATEXMATHSPANS: c_uint = 0x1000;
pub const FLAG_WIKILINKS: c_uint = 0x2000;
pub const FLAG_UNDERLINE: c_uint = 0x4000;
pub const FLAG_HARD_SOFT_BREAKS: c_uint = 0x8000;
pub const FLAG_PERMISSIVEAUTOLINKS = FLAG_PERMISSIVEEMAILAUTOLINKS | FLAG_PERMISSIVEURLAUTOLINKS | FLAG_PERMISSIVEWWWAUTOLINKS;
pub const DIALECT_GITHUB = FLAG_PERMISSIVEAUTOLINKS | FLAG_TABLES | FLAG_STRIKETHROUGH | FLAG_TASKLISTS;

pub const Parser = extern struct {
    abi_version: c_uint = 0,
    flags: c_uint,
    enter_block: *const fn (BLOCK, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    leave_block: *const fn (BLOCK, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    enter_span: *const fn (SPAN, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    leave_span: *const fn (SPAN, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    text: *const fn (TEXT, [*]const u8, c_uint, ?*anyopaque) callconv(.c) c_int,
    debug_log: ?*const fn ([*:0]const u8, ?*anyopaque) callconv(.c) void = null,
    syntax: ?*const fn () callconv(.c) void = null,
};

pub extern fn md_parse(text: [*]const u8, size: c_uint, parser: *const Parser, userdata: ?*anyopaque) c_int;

pub const Entity = extern struct { name: [*:0]const u8, codepoints: [2]c_uint };
pub extern fn entity_lookup(name: [*]const u8, name_size: usize) ?*const Entity;
