const std = @import("std");

/// Wraps `artifact`'s emitted ELF object with a host post-processing step that
/// replaces ASCII whitespace in `.shstrtab` section names with `_`.
///
/// Workaround for `esp-idf-size` failing on section names containing spaces
/// (e.g. `.text.debug.FullPanic((function 'panicFn')).integerOverflow` or
/// generic types parameterized by `[]const u8` / `*const T` / struct literals)
/// until https://github.com/espressif/esp-idf-size/pull/11 reaches ESP-IDF releases.
pub fn addStep(b: *std.Build, artifact: *std.Build.Step.Compile) std.Build.LazyPath {
    const tool = b.addExecutable(.{
        .name = "sanitize_sections",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/sanitize_sections.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run = b.addRunArtifact(tool);
    run.addFileArg(artifact.getEmittedBin());
    return run.addOutputFileArg(artifact.out_filename);
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip();
    const in_path = args.next() orelse return error.InvalidArgs;
    const out_path = args.next() orelse return error.InvalidArgs;

    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(init.io, in_path, init.gpa, .unlimited);
    defer init.gpa.free(bytes);

    if (try sanitizeElfShstrtab(init.gpa, bytes)) |sanitized| {
        defer init.gpa.free(sanitized);
        try cwd.writeFile(init.io, .{ .sub_path = out_path, .data = sanitized });
    } else {
        try cwd.writeFile(init.io, .{ .sub_path = out_path, .data = bytes });
    }
}

/// Sanitizes ASCII whitespace to `_` in ELF section names so GNU ld linker maps
/// remain parseable by `esp-idf-size`:
/// - When `.shstrtab` is dedicated (not referenced by any section's `sh_link`,
///   as on RISC-V), mutates `.shstrtab` in place so no unreferenced `SHT_STRTAB`
///   orphan section is left behind under `-Wl,--orphan-handling=error`.
/// - When `.shstrtab` is shared with `.symtab` (LLVM's merged `.strtab` on Xtensa),
///   appends a dedicated sanitized `.shstrtab` so `.strtab` symbols stay untouched.
fn sanitizeElfShstrtab(gpa: std.mem.Allocator, bytes: []u8) !?[]u8 {
    if (bytes.len < 0x34) return error.InvalidElf;
    if (!std.mem.eql(u8, bytes[0..4], "\x7fELF")) return error.InvalidElf;
    const elf_class = bytes[4];
    const elf_data = bytes[5];
    if (elf_data != 1) return error.UnsupportedElfEndian; // ELFDATA2LSB

    var e_shoff: usize = 0;
    var e_shentsize: usize = 0;
    var raw_shnum: usize = 0;
    var raw_shstrndx: usize = 0;

    switch (elf_class) {
        1 => { // ELFCLASS32
            e_shoff = std.mem.readInt(u32, bytes[0x20..0x24], .little);
            e_shentsize = std.mem.readInt(u16, bytes[0x2e..0x30], .little);
            raw_shnum = std.mem.readInt(u16, bytes[0x30..0x32], .little);
            raw_shstrndx = std.mem.readInt(u16, bytes[0x32..0x34], .little);
            if (e_shoff == 0) return null;
            if (e_shentsize < 0x28) return error.InvalidElf;
        },
        2 => { // ELFCLASS64
            if (bytes.len < 0x40) return error.InvalidElf;
            e_shoff = std.math.cast(usize, std.mem.readInt(u64, bytes[0x28..0x30], .little)) orelse return error.InvalidElf;
            e_shentsize = std.mem.readInt(u16, bytes[0x3a..0x3c], .little);
            raw_shnum = std.mem.readInt(u16, bytes[0x3c..0x3e], .little);
            raw_shstrndx = std.mem.readInt(u16, bytes[0x3e..0x40], .little);
            if (e_shoff == 0) return null;
            if (e_shentsize < 0x40) return error.InvalidElf;
        },
        else => return error.UnsupportedElfClass,
    }

    if (e_shoff > bytes.len or e_shentsize > bytes.len - e_shoff) return error.InvalidElf;

    const shnum: usize = if (raw_shnum == 0) switch (elf_class) {
        1 => std.mem.readInt(u32, bytes[e_shoff + 0x14 ..][0..4], .little),
        2 => std.math.cast(usize, std.mem.readInt(u64, bytes[e_shoff + 0x20 ..][0..8], .little)) orelse return error.InvalidElf,
        else => unreachable,
    } else raw_shnum;

    const shstrndx: usize = if (raw_shstrndx == 0xffff) switch (elf_class) {
        1 => std.mem.readInt(u32, bytes[e_shoff + 0x18 ..][0..4], .little),
        2 => std.mem.readInt(u32, bytes[e_shoff + 0x28 ..][0..4], .little),
        else => unreachable,
    } else raw_shstrndx;

    if (shstrndx == 0 or shstrndx >= shnum) return null;
    const shdr_table_bytes = std.math.mul(usize, shnum, e_shentsize) catch return error.InvalidElf;
    if (shdr_table_bytes > bytes.len - e_shoff) return error.InvalidElf;

    const shstr_hdr = e_shoff + shstrndx * e_shentsize;
    const shstr_off: usize = switch (elf_class) {
        1 => std.mem.readInt(u32, bytes[shstr_hdr + 0x10 ..][0..4], .little),
        2 => std.math.cast(usize, std.mem.readInt(u64, bytes[shstr_hdr + 0x18 ..][0..8], .little)) orelse return error.InvalidElf,
        else => unreachable,
    };
    const shstr_size: usize = switch (elf_class) {
        1 => std.mem.readInt(u32, bytes[shstr_hdr + 0x14 ..][0..4], .little),
        2 => std.math.cast(usize, std.mem.readInt(u64, bytes[shstr_hdr + 0x20 ..][0..8], .little)) orelse return error.InvalidElf,
        else => unreachable,
    };
    if (shstr_off > bytes.len or shstr_size > bytes.len - shstr_off) return error.InvalidElf;

    const old_shstr = bytes[shstr_off .. shstr_off + shstr_size];
    var has_whitespace = false;
    for (0..shnum) |i| {
        const hdr_off = e_shoff + i * e_shentsize;
        const name_off: usize = std.mem.readInt(u32, bytes[hdr_off..][0..4], .little);
        if (name_off >= shstr_size) return error.InvalidElf;
        const nul_pos = std.mem.indexOfScalarPos(u8, old_shstr, name_off, 0) orelse return error.InvalidElf;
        for (old_shstr[name_off..nul_pos]) |c| {
            if (std.ascii.isWhitespace(c)) {
                has_whitespace = true;
                break;
            }
        }
        if (has_whitespace) break;
    }
    if (!has_whitespace) return null;

    var shstr_is_shared = false;
    for (1..shnum) |i| {
        const hdr_off = e_shoff + i * e_shentsize;
        const sh_link: usize = switch (elf_class) {
            1 => std.mem.readInt(u32, bytes[hdr_off + 0x18 ..][0..4], .little),
            2 => std.mem.readInt(u32, bytes[hdr_off + 0x28 ..][0..4], .little),
            else => unreachable,
        };
        if (sh_link == shstrndx) {
            shstr_is_shared = true;
            break;
        }
    }

    if (!shstr_is_shared) {
        const shstr_mut = bytes[shstr_off .. shstr_off + shstr_size];
        for (0..shnum) |i| {
            const hdr_off = e_shoff + i * e_shentsize;
            const name_off: usize = std.mem.readInt(u32, bytes[hdr_off..][0..4], .little);
            const nul_pos = std.mem.indexOfScalarPos(u8, shstr_mut, name_off, 0) orelse unreachable;
            for (shstr_mut[name_off..nul_pos]) |*c| {
                if (std.ascii.isWhitespace(c.*)) c.* = '_';
            }
        }
        return null;
    }

    const shstrtab_label = ".shstrtab\x00";
    const new_shstr_len = try std.math.add(usize, shstr_size, shstrtab_label.len);
    const new_shstr_name_off = std.math.cast(u32, shstr_size) orelse return error.InvalidElf;

    var new_shstr = try gpa.alloc(u8, new_shstr_len);
    defer gpa.free(new_shstr);
    @memcpy(new_shstr[0..shstr_size], old_shstr);
    @memcpy(new_shstr[shstr_size..][0..shstrtab_label.len], shstrtab_label);

    for (0..shnum) |i| {
        const hdr_off = e_shoff + i * e_shentsize;
        const name_off: usize = std.mem.readInt(u32, bytes[hdr_off..][0..4], .little);
        const nul_pos = std.mem.indexOfScalarPos(u8, new_shstr[0..shstr_size], name_off, 0) orelse unreachable;
        for (new_shstr[name_off..nul_pos]) |*c| {
            if (std.ascii.isWhitespace(c.*)) c.* = '_';
        }
    }

    const align_bytes: usize = if (elf_class == 1) 4 else 8;
    const new_shstr_off = bytes.len;
    const after_shstr = try std.math.add(usize, new_shstr_off, new_shstr_len);
    const new_shoff = std.mem.alignForward(usize, after_shstr, align_bytes);
    const new_shnum = try std.math.add(usize, shnum, 1);
    const new_shstrndx = shnum;
    const new_shdr_bytes = try std.math.mul(usize, new_shnum, e_shentsize);
    const out_len = try std.math.add(usize, new_shoff, new_shdr_bytes);

    if (elf_class == 1) {
        _ = std.math.cast(u32, out_len) orelse return error.InvalidElf;
    }

    var out = try gpa.alloc(u8, out_len);
    errdefer gpa.free(out);

    @memcpy(out[0..bytes.len], bytes);
    @memcpy(out[new_shstr_off..after_shstr], new_shstr);
    @memset(out[after_shstr..out_len], 0);
    @memcpy(out[new_shoff .. new_shoff + shdr_table_bytes], bytes[e_shoff .. e_shoff + shdr_table_bytes]);

    const added_shdr = out[new_shoff + shdr_table_bytes ..][0..e_shentsize];
    std.mem.writeInt(u32, added_shdr[0x00..0x04], new_shstr_name_off, .little);
    std.mem.writeInt(u32, added_shdr[0x04..0x08], 3, .little); // SHT_STRTAB
    switch (elf_class) {
        1 => {
            std.mem.writeInt(u32, added_shdr[0x10..0x14], @intCast(new_shstr_off), .little);
            std.mem.writeInt(u32, added_shdr[0x14..0x18], @intCast(new_shstr_len), .little);
            std.mem.writeInt(u32, added_shdr[0x20..0x24], 1, .little);
            std.mem.writeInt(u32, out[0x20..0x24], @intCast(new_shoff), .little);
            if (new_shnum >= 0xff00) {
                std.mem.writeInt(u16, out[0x30..0x32], 0, .little);
                std.mem.writeInt(u16, out[0x32..0x34], 0xffff, .little);
                std.mem.writeInt(u32, out[new_shoff + 0x14 ..][0..4], @intCast(new_shnum), .little);
                std.mem.writeInt(u32, out[new_shoff + 0x18 ..][0..4], @intCast(new_shstrndx), .little);
            } else {
                std.mem.writeInt(u16, out[0x30..0x32], @intCast(new_shnum), .little);
                std.mem.writeInt(u16, out[0x32..0x34], @intCast(new_shstrndx), .little);
            }
        },
        2 => {
            std.mem.writeInt(u64, added_shdr[0x18..0x20], @intCast(new_shstr_off), .little);
            std.mem.writeInt(u64, added_shdr[0x20..0x28], @intCast(new_shstr_len), .little);
            std.mem.writeInt(u64, added_shdr[0x30..0x38], 1, .little);
            std.mem.writeInt(u64, out[0x28..0x30], @intCast(new_shoff), .little);
            if (new_shnum >= 0xff00) {
                std.mem.writeInt(u16, out[0x3c..0x3e], 0, .little);
                std.mem.writeInt(u16, out[0x3e..0x40], 0xffff, .little);
                std.mem.writeInt(u64, out[new_shoff + 0x20 ..][0..8], @intCast(new_shnum), .little);
                std.mem.writeInt(u32, out[new_shoff + 0x28 ..][0..4], @intCast(new_shstrndx), .little);
            } else {
                std.mem.writeInt(u16, out[0x3c..0x3e], @intCast(new_shnum), .little);
                std.mem.writeInt(u16, out[0x3e..0x40], @intCast(new_shstrndx), .little);
            }
        },
        else => unreachable,
    }

    return out;
}

test "sanitizeElfShstrtab isolates sanitized .shstrtab from shared .strtab" {
    // Simulates LLVM's merged .strtab/.shstrtab layout where symbol names (like RISC-V
    // `.L0 ` relaxation labels and Zig `FullPanic` suffix strings) share section 1.
    const merged_strtab = "\x00.strtab\x00.L0 \x00.text.debug.FullPanic((function 'panicFn')).integerOverflow\x00";
    const sec_name_off: u32 = 14; // ".text.debug.FullPanic..."

    const str_off: u32 = 0x34;
    const e_shoff: u32 = std.mem.alignForward(u32, str_off + merged_strtab.len, 4);
    const shentsize: u16 = 0x28;
    const shnum: u16 = 3;

    var buf: [512]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1; // ELFCLASS32
    buf[5] = 1; // ELFDATA2LSB
    std.mem.writeInt(u32, buf[0x20..0x24], e_shoff, .little);
    std.mem.writeInt(u16, buf[0x2e..0x30], shentsize, .little);
    std.mem.writeInt(u16, buf[0x30..0x32], shnum, .little);
    std.mem.writeInt(u16, buf[0x32..0x34], 1, .little); // merged .strtab is section 1

    @memcpy(buf[str_off .. str_off + merged_strtab.len], merged_strtab);

    // Section 1 (.strtab shared as shstrtab)
    const sh1 = e_shoff + 1 * shentsize;
    std.mem.writeInt(u32, buf[sh1 + 0x00 ..][0..4], 1, .little);
    std.mem.writeInt(u32, buf[sh1 + 0x04 ..][0..4], 3, .little);
    std.mem.writeInt(u32, buf[sh1 + 0x10 ..][0..4], str_off, .little);
    std.mem.writeInt(u32, buf[sh1 + 0x14 ..][0..4], merged_strtab.len, .little);

    // Section 2 (.symtab linking to section 1 via sh_link = 1)
    const sh2 = e_shoff + 2 * shentsize;
    std.mem.writeInt(u32, buf[sh2 + 0x00 ..][0..4], 1, .little);
    std.mem.writeInt(u32, buf[sh2 + 0x04 ..][0..4], 2, .little); // SHT_SYMTAB
    std.mem.writeInt(u32, buf[sh2 + 0x18 ..][0..4], 1, .little); // sh_link = 1

    // Section 3 (.text.debug.FullPanic...)
    const sh3_in = e_shoff + 3 * shentsize;
    std.mem.writeInt(u32, buf[sh3_in + 0x00 ..][0..4], sec_name_off, .little);
    std.mem.writeInt(u32, buf[sh3_in + 0x04 ..][0..4], 1, .little);

    const shnum_shared: u16 = 4;
    std.mem.writeInt(u16, buf[0x30..0x32], shnum_shared, .little);

    const total_len = e_shoff + @as(u32, shnum_shared) * shentsize;
    const out = (try sanitizeElfShstrtab(std.testing.allocator, buf[0..total_len])).?;
    defer std.testing.allocator.free(out);

    // Original section 1 (.strtab) must remain 100% untouched (preserving `.L0 ` and symbol suffixes).
    try std.testing.expectEqualStrings(merged_strtab, out[str_off .. str_off + merged_strtab.len]);

    // New e_shstrndx (section 4) must expose sanitized section names.
    const new_shoff = std.mem.readInt(u32, out[0x20..0x24], .little);
    const new_shnum = std.mem.readInt(u16, out[0x30..0x32], .little);
    const new_shstrndx = std.mem.readInt(u16, out[0x32..0x34], .little);
    try std.testing.expectEqual(@as(u16, 5), new_shnum);
    try std.testing.expectEqual(@as(u16, 4), new_shstrndx);

    const sh4 = new_shoff + @as(u32, new_shstrndx) * shentsize;
    const new_shstr_off = std.mem.readInt(u32, out[sh4 + 0x10 ..][0..4], .little);
    const new_shstr_size = std.mem.readInt(u32, out[sh4 + 0x14 ..][0..4], .little);
    const new_shstr = out[new_shstr_off .. new_shstr_off + new_shstr_size];
    const nul = std.mem.indexOfScalarPos(u8, new_shstr, sec_name_off, 0).?;
    try std.testing.expectEqualStrings(
        ".text.debug.FullPanic((function_'panicFn')).integerOverflow",
        new_shstr[sec_name_off..nul],
    );

    // Running again on an already-sanitized object must be a no-op (returns null).
    try std.testing.expectEqual(@as(?[]u8, null), try sanitizeElfShstrtab(std.testing.allocator, out));
}

test "sanitizeElfShstrtab mutates dedicated .shstrtab in place without orphan section" {
    const shstrtab_in = "\x00.shstrtab\x00.strtab\x00.text.debug.FullPanic((function 'panicFn')).integerOverflow\x00";
    const strtab_in = "\x00.L0 \x00debug.FullPanic((function 'panicFn')).integerOverflow\x00";

    const shstr_off: u32 = 0x34;
    const str_off: u32 = shstr_off + shstrtab_in.len;
    const e_shoff: u32 = std.mem.alignForward(u32, str_off + strtab_in.len, 4);
    const shentsize: u16 = 0x28;
    const shnum: u16 = 4;

    var buf: [512]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1; // ELFCLASS32
    buf[5] = 1; // ELFDATA2LSB
    std.mem.writeInt(u32, buf[0x20..0x24], e_shoff, .little);
    std.mem.writeInt(u16, buf[0x2e..0x30], shentsize, .little);
    std.mem.writeInt(u16, buf[0x30..0x32], shnum, .little);
    std.mem.writeInt(u16, buf[0x32..0x34], 1, .little); // dedicated .shstrtab is section 1

    @memcpy(buf[shstr_off .. shstr_off + shstrtab_in.len], shstrtab_in);
    @memcpy(buf[str_off .. str_off + strtab_in.len], strtab_in);

    // Section 1 (.shstrtab)
    const sh1 = e_shoff + 1 * shentsize;
    std.mem.writeInt(u32, buf[sh1 + 0x00 ..][0..4], 1, .little);
    std.mem.writeInt(u32, buf[sh1 + 0x04 ..][0..4], 3, .little);
    std.mem.writeInt(u32, buf[sh1 + 0x10 ..][0..4], shstr_off, .little);
    std.mem.writeInt(u32, buf[sh1 + 0x14 ..][0..4], shstrtab_in.len, .little);

    // Section 2 (.strtab)
    const sh2 = e_shoff + 2 * shentsize;
    std.mem.writeInt(u32, buf[sh2 + 0x00 ..][0..4], 11, .little);
    std.mem.writeInt(u32, buf[sh2 + 0x04 ..][0..4], 3, .little);
    std.mem.writeInt(u32, buf[sh2 + 0x10 ..][0..4], str_off, .little);
    std.mem.writeInt(u32, buf[sh2 + 0x14 ..][0..4], strtab_in.len, .little);

    // Section 3 (.symtab linking to section 2, NOT section 1)
    const sh3 = e_shoff + 3 * shentsize;
    std.mem.writeInt(u32, buf[sh3 + 0x00 ..][0..4], 19, .little);
    std.mem.writeInt(u32, buf[sh3 + 0x04 ..][0..4], 2, .little);
    std.mem.writeInt(u32, buf[sh3 + 0x18 ..][0..4], 2, .little); // sh_link = 2

    const total_len = e_shoff + @as(u32, shnum) * shentsize;
    try std.testing.expectEqual(@as(?[]u8, null), try sanitizeElfShstrtab(std.testing.allocator, buf[0..total_len]));

    // Section count & e_shstrndx unchanged (no orphan .shstrtab added).
    try std.testing.expectEqual(shnum, std.mem.readInt(u16, buf[0x30..0x32], .little));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, buf[0x32..0x34], .little));
    try std.testing.expectEqualStrings(
        "\x00.shstrtab\x00.strtab\x00.text.debug.FullPanic((function_'panicFn')).integerOverflow\x00",
        buf[shstr_off .. shstr_off + shstrtab_in.len],
    );
    // Separate .strtab (including `.L0 `) remains untouched.
    try std.testing.expectEqualStrings(strtab_in, buf[str_off .. str_off + strtab_in.len]);
}
