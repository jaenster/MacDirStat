//! Minimal RGBA8 PNG writer.
//!
//! Used to dump a treemap to a file so the rendering can be inspected without
//! launching the UI. Deflate is emitted as stored blocks: no compression, but
//! no dependency and a handful of lines. Files are large; that is fine for a
//! debugging artefact.

const std = @import("std");
const extensions = @import("extensions.zig");

const Rgba = extensions.Rgba;
const signature = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };

pub fn encode(
    allocator: std.mem.Allocator,
    pixels: []const Rgba,
    width: u32,
    height: u32,
) ![]u8 {
    std.debug.assert(pixels.len >= @as(usize, width) * @as(usize, height));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type: truecolour with alpha
    ihdr[10] = 0; // deflate
    ihdr[11] = 0; // adaptive filtering
    ihdr[12] = 0; // no interlace
    try writeChunk(allocator, &out, "IHDR", &ihdr);

    // Scanlines, each prefixed with filter type 0 (none).
    const stride = @as(usize, width) * 4;
    var raw = try allocator.alloc(u8, (stride + 1) * height);
    defer allocator.free(raw);
    var row: u32 = 0;
    while (row < height) : (row += 1) {
        const dst = raw[row * (stride + 1) ..];
        dst[0] = 0;
        const src = pixels[row * width ..][0..width];
        @memcpy(dst[1 .. 1 + stride], std.mem.sliceAsBytes(src));
    }

    const idat = try deflateStored(allocator, raw);
    defer allocator.free(idat);
    try writeChunk(allocator, &out, "IDAT", idat);
    try writeChunk(allocator, &out, "IEND", &.{});

    return out.toOwnedSlice(allocator);
}

fn writeChunk(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    comptime tag: []const u8,
    data: []const u8,
) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(allocator, &len);
    try out.appendSlice(allocator, tag);
    try out.appendSlice(allocator, data);

    var hasher = std.hash.Crc32.init();
    hasher.update(tag);
    hasher.update(data);
    var crc: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc, hasher.final(), .big);
    try out.appendSlice(allocator, &crc);
}

/// zlib stream made only of stored deflate blocks.
fn deflateStored(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, &[_]u8{ 0x78, 0x01 }); // zlib header, no preset dict

    const max_block = 65535;
    var offset: usize = 0;
    while (true) {
        const remaining = data.len - offset;
        const take = @min(remaining, max_block);
        const final: u8 = if (offset + take >= data.len) 1 else 0;
        try out.append(allocator, final);
        var header: [4]u8 = undefined;
        std.mem.writeInt(u16, header[0..2], @intCast(take), .little);
        std.mem.writeInt(u16, header[2..4], @as(u16, @truncate(~take)), .little);
        try out.appendSlice(allocator, &header);
        try out.appendSlice(allocator, data[offset .. offset + take]);
        offset += take;
        if (final == 1) break;
    }

    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(data), .big);
    try out.appendSlice(allocator, &adler);

    return out.toOwnedSlice(allocator);
}

test "encodes a decodable PNG header" {
    const allocator = std.testing.allocator;
    const pixels = [_]Rgba{
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
        .{ .r = 255, .g = 255, .b = 255 },
    };
    const png = try encode(allocator, &pixels, 2, 2);
    defer allocator.free(png);

    try std.testing.expect(png.len > 8);
    try std.testing.expectEqualSlices(u8, &signature, png[0..8]);
    // IHDR length, tag, then the dimensions we asked for.
    try std.testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, png[8..12], .big));
    try std.testing.expectEqualStrings("IHDR", png[12..16]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[20..24], .big));
    try std.testing.expectEqualStrings("IEND", png[png.len - 8 .. png.len - 4]);
}
