//! Human-readable formatting shared by the CLI and the UI.

const std = @import("std");

/// Byte counts in binary units, matching what Finder-adjacent tools show for
/// disk usage: "1.4 GiB", "912 KiB", "0 B".
pub fn bytes(value: u64, buf: []u8) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
    if (value < 1024) {
        return std.fmt.bufPrint(buf, "{d} B", .{value}) catch "?";
    }
    var scaled: f64 = @floatFromInt(value);
    var unit: usize = 0;
    while (scaled >= 1024 and unit + 1 < units.len) : (unit += 1) {
        scaled /= 1024;
    }
    // One decimal below 100 keeps columns narrow without losing resolution.
    const precision: usize = if (scaled < 10) 2 else if (scaled < 100) 1 else 0;
    return switch (precision) {
        2 => std.fmt.bufPrint(buf, "{d:.2} {s}", .{ scaled, units[unit] }),
        1 => std.fmt.bufPrint(buf, "{d:.1} {s}", .{ scaled, units[unit] }),
        else => std.fmt.bufPrint(buf, "{d:.0} {s}", .{ scaled, units[unit] }),
    } catch "?";
}

pub fn percent(part: u64, whole: u64, buf: []u8) []const u8 {
    if (whole == 0) return "0.0%";
    const value = @as(f64, @floatFromInt(part)) * 100.0 / @as(f64, @floatFromInt(whole));
    return std.fmt.bufPrint(buf, "{d:.1}%", .{value}) catch "?";
}

pub fn count(value: u64, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch "?";
}

/// Lowercased extension including the dot, or "" when there is none.
///
/// Dotfiles have no extension: ".zshrc" is a name, not a suffix. A trailing dot
/// is likewise not an extension.
pub fn extensionOf(name: []const u8, buf: []u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0 or dot + 1 == name.len) return "";
    const ext = name[dot..];
    if (ext.len > buf.len) return "";
    for (ext, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..ext.len];
}

test "byte formatting" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0 B", bytes(0, &buf));
    try std.testing.expectEqualStrings("512 B", bytes(512, &buf));
    try std.testing.expectEqualStrings("1.00 KiB", bytes(1024, &buf));
    try std.testing.expectEqualStrings("1.50 KiB", bytes(1536, &buf));
    try std.testing.expectEqualStrings("10.0 KiB", bytes(10240, &buf));
    try std.testing.expectEqualStrings("1.00 MiB", bytes(1024 * 1024, &buf));
    try std.testing.expectEqualStrings("1.00 GiB", bytes(1024 * 1024 * 1024, &buf));
}

test "percent formatting" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("50.0%", percent(1, 2, &buf));
    try std.testing.expectEqualStrings("100.0%", percent(7, 7, &buf));
    try std.testing.expectEqualStrings("0.0%", percent(3, 0, &buf));
}

test "extension extraction" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(".txt", extensionOf("notes.txt", &buf));
    try std.testing.expectEqualStrings(".png", extensionOf("Photo.PNG", &buf));
    try std.testing.expectEqualStrings(".gz", extensionOf("archive.tar.gz", &buf));
    try std.testing.expectEqualStrings("", extensionOf("Makefile", &buf));
    // A leading dot names the file; it is not a suffix.
    try std.testing.expectEqualStrings("", extensionOf(".zshrc", &buf));
    try std.testing.expectEqualStrings("", extensionOf("trailing.", &buf));
}
