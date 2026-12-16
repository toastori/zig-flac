const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;

const args = @import("args.zig");
const file_utils = @import("file_utils.zig");
const flac = @import("flac");
const wav = @import("wav.zig");

pub const MainError = error { FlacEncoderError, WavDecoderError } ||
    file_utils.OpenError ||
    Allocator.Error ||
    Reader.Error ||
    Writer.Error;
pub fn main(
    gpa: Allocator, io: Io, flac_enc: *flac.Encoder,
    input_subpath: []const u8, config: args.Config, diag: *[]const u8
) MainError!void {
    var reader_buf: [1024]u8 = undefined;
    var writer_buf: [1024]u8 = undefined;

    const files = try file_utils.open(io, input_subpath, config, diag);
    defer files.close(io);

    var reader_in = files.in.reader(io, &reader_buf);
    var writer_out = files.out.writer(io, &writer_buf);
    const reader = &reader_in.interface;
    const writer = &writer_out.interface;

    const format = wav.getFormat(reader) catch |e| {
        diag.* = @errorName(e);
        return MainError.WavDecoderError;
    };
    flac.Encoder.isFormatSupported(format.bit_depth, format.channels, format.sample_rate) catch |e| {
        diag.* = @errorName(e);
        return MainError.FlacEncoderError;
    };
    flac_enc.setFormat(.{
        .bit_depth   = @intCast(format.bit_depth),
        .channels    = @intCast(format.channels),
        .sample_rate = @intCast(format.sample_rate),
    }) catch unreachable;

    flac_enc.encodeStart(writer, &seekFn, &writer_out) catch |e| return switch (e) {
        error.WrongState => @panic("wrong encoder state at encodeStart()"),
        else => |err| err,
    };
    encode(gpa, reader, flac_enc, format) catch |e| return switch (e) {
        error.WrongState => @panic("wrong encoder state at processWav()"),
        error.InvalidBuffer => |err| {
            diag.* = @errorName(err);
            return MainError.InputError;
        },
        Reader.Error.EndOfStream => {
            diag.* = @errorName(wav.CodecError.IncompleteStream);
            return MainError.WavDecoderError;
        },
        else => |err| err,
    };
    flac_enc.encodeFinish() catch |e| return switch (e) {
        error.WrongState => @panic("wrong encoder state at encodeFinish()"),
        else => |err| err,
    };
}

/// Encoding frames and samples
fn encode(
    gpa: Allocator,
    reader: *Reader,
    flac_enc: *flac.Encoder,
    format: wav.Format,
) !void {
    const READ_COUNT: usize = flac_enc.cfg.block_size;

    const bytes_per_sample = format.bytes_per_sample;
    const channels = format.channels;

    const wav_buf: []u8 = try gpa.alloc(u8, READ_COUNT * channels * bytes_per_sample);
    defer gpa.free(wav_buf);

    var read_remain: usize = format.sample_cnt;
    while (read_remain > 0) {
        const read_amount: usize = @min(READ_COUNT, read_remain);
        read_remain -= read_amount;

        const read_sample = wav_buf[0..read_amount * channels * bytes_per_sample];
        try reader.readSliceAll(read_sample);

        try flac_enc.processWav(read_sample, bytes_per_sample);
    }
}

fn seekFn(_: *flac.Encoder, offset: u64, ctx: *anyopaque) flac.Encoder.SeekResult {
    const file_writer: *Io.File.Writer = @alignCast(@ptrCast(ctx));

    file_writer.seekTo(offset) catch |err| return switch (err) {
        error.Unseekable => flac.Encoder.SeekResult.unsupported,
        else => flac.Encoder.SeekResult.err,
    };
    return .ok;
}
