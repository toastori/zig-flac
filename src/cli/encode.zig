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
pub fn main(gpa: Allocator, io: Io, input_subpath: []const u8, config: args.Config, diag: *[]const u8) MainError!void {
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

    var flac_enc: flac.Encoder = undefined;
    flac_enc.init(gpa, format.bit_depth, format.channels, format.sample_rate, config.comp_level) catch |e| {
        diag.* = @errorName(e);
        return MainError.FlacEncoderError;
    };
    defer flac_enc.deinit();

    flac_enc.changeCompression(.{
        .block_size = config.blocksize,
        .prediction = if (config.pred_order_max) |pred| @fromBackingInt(pred) else null,
        .stereo_decorrelation = config.mid_side,
        .compute_waste_bits = config.waste_bits,
        .max_rice_order = config.rice_part_order_max,
        .max_rice_param = config.rice_parm_order_max,
    }) catch |e| switch (e) {
        error.WrongState => @panic("wrong encoder state at encodeStart()"),
        error.InvalidBlockSize => |err| {
            diag.* = @errorName(err);
            return MainError.FlacEncoderError;
        },
    };

    flac_enc.encodeStart(writer, &seekFn, &writer_out) catch |e| return switch (e) {
        error.WrongState => @panic("wrong encoder state at encodeStart()"),
        else => |err| err,
    };
    encode(gpa, reader, &flac_enc, format) catch |e| return switch (e) {
        error.InvalidBuffer => |err| {
            diag.* = @errorName(err);

        },
        Reader.Error.EndOfStream => {
            diag.* = @errorName(wav.CodecError.IncompleteStream);
            return MainError.WavDecoderError;
        },
        error.WrongState => @panic("wrong encoder state at processWav()"),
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
    const READ_COUNT: usize = flac_enc.cfg.compression.block_size;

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
