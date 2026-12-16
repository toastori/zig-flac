const std = @import("std");
const builtin = @import("builtin");
const option = @import("option");

const flac = @import("flac");

const args = @import("cli/args.zig");
const encode = @import("cli/encode.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    // Args
    const config = (args.parseArgs(init.minimal.args, arena, io) catch std.process.exit(1)) orelse return;

    var stderr_buf: [1024]u8 = undefined;
    var stderr_w = std.Io.File.stderr().writer(io, &stderr_buf);
    const stderr = &stderr_w.interface;
    defer stderr.flush() catch std.process.exit(1);

    var diag: []const u8 = "this text should not be printed";

    var flac_enc: flac.Encoder = .init(gpa, config.comp_level);
    defer flac_enc.deinit();

    flac_enc.setConfig(.{
        .block_size = config.blocksize,
        .prediction = if (config.pred_order_max) |pred| @fromBackingInt(pred) else null,
        .stereo_decorrelation = config.mid_side,
        .compute_waste_bits = config.waste_bits,
        .max_rice_order = config.rice_part_order_max,
        .max_rice_param = config.rice_parm_order_max,
    }) catch |e| switch (e) {
        error.WrongState => @panic("wrong encoder state at encodeStart()"),
        error.InvalidBlockSize => @panic("cli uncatched blocksize error"),
    };

    for (config.input_files.items) |input| {
        encode.main(gpa, io, &flac_enc, input, config, &diag) catch |e| switch(e) {
            error.InputError, error.OutputError =>
                try stderr.print("{s}: {s}\n", .{ input, diag }),
            error.OutputExistError =>
                try stderr.print("{s}: the output file already exist, try -f/--force to overwrite\n", .{ input }),
            error.FlacEncoderError =>
                try stderr.print("{s}: flac encoder reported {s}\n", .{ input, diag }),
            error.WavDecoderError =>
                try stderr.print("{s}: wav decoder reported {s}\n", .{ input, diag }),
            else => |err| try stderr.print("{s}: {s}", .{ input, @errorName(err) }),
        };
    }
}
