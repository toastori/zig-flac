const std = @import("std");
const Reader = std.Io.Reader;

pub const CodecError = error{
    NotRiffFile,
    NotWaveFile,
    IncompleteStream,
    /// First subchunk is not `"fmt "`
    InvalidSubchunkHeader,
    /// Data Length cannot divide by `channels * bytes_per_sample`
    InvalidDataLen,
    /// Non PCM format
    UnsupportCodec,
    /// 0 or >32 bits
    UnsupportBitDepth,
    UnsupportFormat,
    /// Either not aligned or missing
    DataNotFound,
    /// Unmatch to `sample_rate * channels * bit_depth / 8`
    BitRateUnmatch,
};

pub const Format = struct {
    sample_cnt: u32 = undefined,
    sample_rate: u32 = undefined,
    bit_depth: u16 = undefined,
    channels: u16 = undefined,
    bytes_per_sample: u8 = undefined,
};

/// Read WAV file header and place reader at start of WAV stream \
/// Assume file pointer is at the start of the file \
/// \
/// return: \
/// - `EofError` while reading file (possibly)
pub fn getFormat(reader: *Reader) (Reader.Error || CodecError)!Format {
    var wav_fmt: Format = .{};
    // Format header
    if (!std.mem.eql(u8, try reader.takeArray(4), "RIFF"))
        return CodecError.NotRiffFile;
    try reader.discardAll(4); //Chunk Size
    if (!std.mem.eql(u8, try reader.takeArray(4), "WAVE"))
        return CodecError.NotWaveFile;
    // Format info
    while (!std.mem.eql(u8, try reader.take(4), "fmt ")) {
        const bytes = try reader.takeInt(u32, .little);
        try reader.discardAll(bytes);
    }
    try reader.discardAll(4); // fmt size
    const Codec = enum(u16) { PCM = 1, PCM_EXTEND = 0xfffe };
    const codec: Codec = switch (try reader.takeInt(u16, .little)) {
        1, 0xfffe => |c| @enumFromInt(c),
        else => return CodecError.UnsupportCodec,
    };
    // Data spec
    wav_fmt.channels = try reader.takeInt(u16, .little);
    wav_fmt.sample_rate = try reader.takeInt(u32, .little);
    const byte_rate: u32 = try reader.takeInt(u32, .little);
    const block_align = try reader.takeInt(u16, .little);
    wav_fmt.bit_depth = switch (try reader.takeInt(u16, .little)) {
        4...32 => |d| d,
        else => return CodecError.UnsupportBitDepth,
    };
    wav_fmt.bytes_per_sample = @intCast(@divExact(block_align, wav_fmt.channels));
    if (byte_rate != wav_fmt.sample_rate * wav_fmt.channels * wav_fmt.bytes_per_sample)
        return CodecError.BitRateUnmatch;
    if (codec == .PCM_EXTEND) {
        // Extension block size(2)
        try reader.discardAll(2);
        // Valid Bits per Sample(2)
        wav_fmt.bit_depth = try reader.takeInt(u16, .little);
        // Channel Mask(4)
        // Subformat(16)
        try reader.discardAll(4 + 16);
    }
    // Skip unknown subchunks until "data"
    // 4 bytes tag always follow u32le length of subchunk
    while (!std.mem.eql(
        u8,
        reader.takeArray(4) catch return CodecError.DataNotFound,
        "data",
    )) {
        try reader.discardAll(try reader.takeInt(u32, .little));
    }

    const data_len: u32 = try reader.takeInt(u32, .little);
    if (data_len % block_align != 0)
        return CodecError.InvalidDataLen;

    wav_fmt.sample_cnt = data_len / (wav_fmt.channels * (wav_fmt.bit_depth / 8));

    return wav_fmt;
}
