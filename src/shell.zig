//! Per-user Explorer integration (HKCU, no admin): `mdview --register` / `--unregister`.
//! Windows won't let an app make itself the default; this adds mdview to "Open with"
//! for the Markdown extensions so you can pick it once and tick "Always", and an
//! "Open in mdview" command for folders (on a folder, and on the background inside one).

const std = @import("std");
const w = @import("win32.zig");
const L = w.L;

const progid = "mdview.markdown";
const exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx" };
const classes = "Software\\Classes\\";

fn setStr(key: w.WSTR, name: ?w.WSTR, value: []const u16) bool {
    // value must be followed by a NUL in memory; size includes it.
    return w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, name, w.REG_SZ, value.ptr, @intCast((value.len + 1) * 2)) == 0;
}

pub fn register() u8 {
    @setEvalBranchQuota(20000);
    var exe: [1024]u16 = undefined;
    const n = w.GetModuleFileNameW(null, &exe, exe.len);
    if (n == 0 or n >= exe.len) return fail("Could not determine mdview.exe's location.");

    var cmd: [1100]u16 = undefined;
    var dir_cmd: [1100]u16 = undefined;
    var icon: [1100]u16 = undefined;
    const cmd_s = join(&cmd, &.{ L("\""), exe[0..n], L("\" \"%1\"") });
    const dir_cmd_s = join(&dir_cmd, &.{ L("\""), exe[0..n], L("\" \"%V\"") }); // %V: the folder
    const icon_s = join(&icon, &.{ L("\""), exe[0..n], L("\",0") });

    var ok = true;
    ok = ok and setStr(L(classes ++ progid), null, L("Markdown document"));
    ok = ok and setStr(L(classes ++ progid ++ "\\DefaultIcon"), null, icon_s);
    ok = ok and setStr(L(classes ++ progid ++ "\\shell\\open\\command"), null, cmd_s);
    ok = ok and setStr(L(classes ++ "Applications\\mdview.exe\\shell\\open\\command"), null, cmd_s);
    inline for (exts) |ext| {
        ok = ok and w.RegSetKeyValueW(w.HKEY_CURRENT_USER, L(classes ++ ext ++ "\\OpenWithProgids"), L(progid), w.REG_NONE, null, 0) == 0;
        ok = ok and setStr(L(classes ++ "Applications\\mdview.exe\\SupportedTypes"), L(ext), L(""));
    }
    // Folders: right-click a folder, or the empty space inside one.
    inline for (.{ "Directory\\shell\\mdview", "Directory\\Background\\shell\\mdview" }) |verb| {
        ok = ok and setStr(L(classes ++ verb), null, L("Open in mdview"));
        ok = ok and setStr(L(classes ++ verb), L("Icon"), icon_s);
        ok = ok and setStr(L(classes ++ verb ++ "\\command"), null, dir_cmd_s);
    }
    if (!ok) return fail("Writing the registry entries failed.");
    w.SHChangeNotify(w.SHCNE_ASSOCCHANGED, 0, null, null);
    _ = w.MessageBoxW(null, L("mdview is registered for Markdown files, and folders have an \"Open in mdview\" command.\n\n" ++
        "To make it the default: right-click a .md file \u{2192} Open with \u{2192} Choose another app \u{2192} mdview, and tick \"Always use this app\".\n\n" ++
        "Run --register again if you move mdview.exe."), L("mdview"), w.MB_OK | w.MB_ICONINFORMATION);
    return 0;
}

pub fn unregister() u8 {
    @setEvalBranchQuota(20000);
    _ = w.RegDeleteTreeW(w.HKEY_CURRENT_USER, L(classes ++ progid));
    _ = w.RegDeleteTreeW(w.HKEY_CURRENT_USER, L(classes ++ "Applications\\mdview.exe"));
    _ = w.RegDeleteTreeW(w.HKEY_CURRENT_USER, L(classes ++ "Directory\\shell\\mdview"));
    _ = w.RegDeleteTreeW(w.HKEY_CURRENT_USER, L(classes ++ "Directory\\Background\\shell\\mdview"));
    inline for (exts) |ext| {
        _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, L(classes ++ ext ++ "\\OpenWithProgids"), L(progid));
    }
    w.SHChangeNotify(w.SHCNE_ASSOCCHANGED, 0, null, null);
    _ = w.MessageBoxW(null, L("mdview's file associations and folder command were removed."), L("mdview"), w.MB_OK | w.MB_ICONINFORMATION);
    return 0;
}

fn fail(comptime msg: []const u8) u8 {
    _ = w.MessageBoxW(null, L(msg), L("mdview"), w.MB_OK | w.MB_ICONWARNING);
    return 1;
}

/// Concatenates into `buf`, NUL-terminates, returns the slice without the NUL.
fn join(buf: []u16, parts: []const []const u16) []const u16 {
    var n: usize = 0;
    for (parts) |p| {
        @memcpy(buf[n..][0..p.len], p);
        n += p.len;
    }
    buf[n] = 0;
    return buf[0..n];
}
