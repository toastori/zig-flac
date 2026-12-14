const std = @import("std");
const builtin = @import("builtin");
const option = @import("option");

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

    for (config.input_files.items) |input| {
        encode.main(gpa, io, input, config, &diag) catch |e| switch(e) {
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
