const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Writer = std.Io.Writer;

const fixed = @import("fixed.zig");
const flac_type = @import("type.zig");
const rice = @import("rice.zig");
const simd = @import("simd.zig");
const pcm = @import("pcm.zig");
const Channel = flac_type.Channel;
const FrameWriter = @import("frame_writer.zig");
const Md5 = @import("md5.zig").Md5;
const SampleVariant = flac_type.SampleVariant;
const Encoder = @This();

// -- struct Encoder

fmt:        Format,
cfg:        Config,
alloc_stat: AllocStatus,
/// callback to seek file / change write pointer position,
/// callee handles buffer flush
seek_callback: ?SeekFn     = null,
callback_ctx : ?*anyopaque = null,

// Internal states
state:  State,
arena:  ArenaAllocator,
md5:    Md5,
writer: *Writer,

frame_counter:   u36,
samples_filled:  u16,
samples_written: u64,
frame_size_max:  u24,
frame_size_min:  u24,

frame_ctx: [1]FrameCtx,

const AllocStatus = struct {
    has_wide:   bool = false,
    block_size: u16  = 0,
    channels:   u4   = 0,
};
/// Audio format of the encoding stream
const Format = struct {
    bit_depth:   u6,
    sample_rate: u20,
    channels:    u4,
};
/// Encoder settings that affect encoding and compression performance
const Config = struct {
    /// Samples per flac encoded frame (except last frame which might be smaller)
    block_size:           u16,
    /// Level of linear prediction used for compression
    prediction:           Prediction,
    /// Enable stereo decorrelation (ignored for non stereo audio)
    stereo_decorrelation: bool,
    /// Enable check and eliminate waste bits
    compute_waste_bits:   bool       = true,
    /// Encoder calculate and write md5 checksum
    do_md5:               bool       = true,
    /// Rice partition order: value [0, 15] ([0, 8] for subset)
    max_rice_order:       u4,
    /// Rice parameter limit: value [0, 30] ([0, 14] for rice1 only)
    max_rice_param:       u5         = rice.MAX_PARAM,

    pub const Prediction = enum(u8) {
        fixed = 0,
        none  = 0xFF,
        _,

        /// - Lax within range [1, 32]
        /// - Subset within range [1, 12] for sampling rates <= 48k
        fn linear(self: Prediction) u8 {
            return switch (@backingInt(self)) {
                1...32 => |i| i,
                else => unreachable,
            };
        }
    };

    pub const level: [3]Config = .{
        .{ .block_size = 1152, .prediction = .fixed, .stereo_decorrelation = false, .max_rice_order = 3  },
        .{ .block_size = 4096, .prediction = .fixed, .stereo_decorrelation = true,  .max_rice_order = 6  },
        .{ .block_size = 4096, .prediction = .fixed, .stereo_decorrelation = true,  .max_rice_order = 8  },
    };
};
/// Tracking the state of the encoder,
/// use for state checking and hinting reallocation
const State = packed struct {
    init:    bool = false,
};
// For seek_callback
pub const SeekResult  = enum(u8) { ok, err, unsupported };
pub const SeekFn  = *const fn (enc: *Encoder, abs_byte_offset: u64,  ctx: *anyopaque) SeekResult;
/// struct to hold one time allocation buffers needed for encoding a frame
const FrameCtx = struct {
    // One time allocation
    fwriter_buf:  []u64                                                   = undefined,
    /// Raw samples. channel 1~8, or stereo [left right mid side(32bits)]
    samples:      [8][*]align(simd.VEC_ALIGN32) i32                       = undefined,
    /// Wide raw value samples for 32-bits stereo's side channel
    samples64:    [*]align(simd.VEC_ALIGN64) i64                          = undefined,
    /// Residuals. channel 1~8, or stereo: [left right mid side]
    residuals:    [8][*]align(simd.VEC_ALIGN32) i32                       = undefined,
    // Rice calculation
    rice_sum_buf: *[rice.ORDER_MAX + 1][rice.PART_MAX]u64                 = undefined,
    rice_max_buf: *[rice.ORDER_MAX + 1][rice.PART_MAX]u64                 = undefined,
    rice_params:  [*][rice.ORDER_MAX + 1][rice.PART_MAX]rice.Config.Param = undefined,
};

pub const StateError = error { WrongState };
pub const FormatError = error { UnsupportedBitDepth, UnsupportedChannels, UnsupportedSampleRate };
pub const BlockSizeError = error { InvalidBlockSize };

/// Check encoder's support for the audio format
pub fn isFormatSupported(bit_depth: u16, channels: u16, sample_rate: u32) FormatError!void {
    if (!isBitDepthSupported(bit_depth))     return FormatError.UnsupportedBitDepth;
    if (!isChannelSupported(channels))       return FormatError.UnsupportedChannels;
    if (!isSampleRateSupported(sample_rate)) return FormatError.UnsupportedSampleRate;
}
/// Check encoder's support for the audio bit_depth
pub fn isBitDepthSupported(bit_depth: u16) bool {
    return bit_depth == 16 or bit_depth == 24 or bit_depth == 32;
}
/// Check encoder's support for the audio channels count
pub fn isChannelSupported(channels: u16) bool {
    return channels != 0 and channels <= 8;
}
/// Check encoder's support for the audio sample_rate
pub fn isSampleRateSupported(sample_rate: u32) bool {
    return sample_rate < (1 << 20);
}

/// Apply basic initial settings to an Encoder
pub fn init(gpa: Allocator, compression_level: u8) Encoder {
    return .{
        // place holder values
        .fmt        = .{ .bit_depth = 16, .channels = 2, .sample_rate = 44100 },
        .cfg        = Config.level[compression_level],
        .alloc_stat = .{},

        .seek_callback = null,
        .callback_ctx  = null,

        .arena  = .init(gpa),
        .md5    = .init(.{}),
        .writer = undefined,

        .state           = .{},
        .frame_counter   = 0,
        .samples_filled  = 0,
        .samples_written = 0,
        .frame_size_max  = 0,
        .frame_size_min  = std.math.maxInt(u24),

        .frame_ctx       = undefined,
    };
}

/// Destroy any allocation, if any
pub fn deinit(self: *Encoder) void {
    self.state = .{};
    self.alloc_stat = .{};
    self.arena.deinit();
}

pub const SetFormatOption = struct {
    /// Leave this field null if not changing it
    bit_depth:   ?u6  = null,
    /// Leave this field null if not changing it
    channels:    ?u4  = null,
    /// Leave this field null if not changing it
    sample_rate: ?u20 = null,
};
/// Change encoder's accepting audio format \
/// Checks if format is supported by FLAC, and if reallocation is needed
///
/// expect to call before encodeStart (or after encodeFinish)
pub fn setFormat(self: *Encoder, format: SetFormatOption) (FormatError || StateError)!void {
    if (self.state.init != false) return StateError.WrongState;

    if (format.bit_depth) |bit_depth| {
        if (!isBitDepthSupported(bit_depth))     return FormatError.UnsupportedBitDepth;
        self.fmt.bit_depth = bit_depth;
    }
    if (format.channels) |channels| {
        if (!isChannelSupported(channels))       return FormatError.UnsupportedChannels;
        self.fmt.channels = @intCast(channels);
    }
    if (format.sample_rate) |sample_rate| {
        if (!isSampleRateSupported(sample_rate)) return FormatError.UnsupportedSampleRate;
        self.fmt.sample_rate = @intCast(sample_rate);
    }
}

pub const SetConfigOption = struct {
    /// Samples per flac encoded frame (except last frame which might be smaller)
    block_size:           ?u16               = null,
    /// Level of linear prediction used for compression
    prediction:           ?Config.Prediction = null,
    /// Enable stereo decorrelation (ignored for non stereo audio)
    stereo_decorrelation: ?bool              = null,
    /// Enable check and eliminate waste bits
    compute_waste_bits:   ?bool              = null,
    /// Encoder calculate and write md5 checksum
    do_md5:               ?bool              = null,
    /// Rice partition order: value [0, 15] ([0, 8] for subset)
    max_rice_order:       ?u4                = null,
    /// Rice parameter limit: value [0, 30] ([0, 14] for rice1 only)
    max_rice_param:       ?u5                = null,
};
/// Change encoder's compression setting \
/// Checks if block_size is non zero, and if reallocation is needed
///
/// expect to call before encodeStart (or after encodeFinish)
pub fn setConfig(self: *Encoder, config: SetConfigOption) (BlockSizeError || StateError)!void {
    if (self.state.init != false) return StateError.WrongState;
    if (config.block_size) |block_size| {
        if (block_size == 0) return BlockSizeError.InvalidBlockSize;
        self.cfg.block_size = block_size;
    }
    if (config.prediction) |prediction| {
        self.cfg.prediction = prediction;
    }
    if (config.stereo_decorrelation) |stereo_decorrelation| {
        self.cfg.stereo_decorrelation = stereo_decorrelation;
    }
    if (config.compute_waste_bits) |compute_waste_bits| {
        self.cfg.compute_waste_bits = compute_waste_bits;
    }
    if (config.do_md5) |do_md5| {
        self.cfg.do_md5 = do_md5;
    }
    if (config.max_rice_order) |max_rice_order| {
        self.cfg.max_rice_order = max_rice_order;
    }
    if (config.max_rice_param) |max_rice_param| {
        self.cfg.max_rice_param = max_rice_param;
    }
}
/// Change encoder's compression setting to preset \
///
/// expect to call before encodeStart (or after encodeFinish)
pub fn setConfigLevel(self: *Encoder, level: usize) (error {InvalidLevel} || StateError)!void {
    if (self.state.init != false) return StateError.WrongState;
    if (level >= Config.level.len) return error.InvalidLevel;
    self.cfg = Config.level[level];
}

/// Encoder will reset internal states and counters for flac encoding \
///
/// expect writer points to the start of the file
pub fn encodeStart(
    self: *Encoder,
    writer: *Writer,
    seek_callback: ?SeekFn,
    callback_ctx: ?*anyopaque,
) (Allocator.Error || Writer.Error || StateError)!void {
    if (self.state.init != false) return StateError.WrongState;

    if (needRealloc(self.fmt, self.cfg, self.alloc_stat)) {
        try allocFrameCtx(&self.arena, &self.frame_ctx, &self.alloc_stat, self.fmt, self.cfg);
    }
    self.md5             = .init(.{});
    self.frame_counter   = 0;
    self.samples_filled  = 0;
    self.samples_written = 0;
    self.frame_size_max  = 0;
    self.frame_size_min  = std.math.maxInt(u24);

    self.writer        = writer;
    self.seek_callback = seek_callback;
    self.callback_ctx  = callback_ctx;

    self.state.init    = true;
    errdefer self.state.init = false;

    // Write Header anyways
    try self.writeHeader(false, false);
    // Write VorbisComment
    try self.writeVorbisComment(true);
}

// TODO
pub fn processInterleaved(self: *Encoder, buffer: []const i32) void {
    _ = self;
    _ = buffer;
    @panic("TODO: processInterleaved");
}

/// Fill samples from WAV style interleaved samples, in raw bytes \
/// expects samples are aligned to bytes rounded up from their bit_depth by 8: \
/// 1 byte for 1~8bits, 2 bytes for 9~16bits, 3 bytes for 17~24bits, 4 bytes for 25~32 bits
///
/// Require `buffer` to be samples aligned
/// (`buffer.len = channels * samples_count * bytes_per_sample`) \
/// otherwise return `error.InvalidBuffer`
///
/// `samples_count` does not need to matches block size
pub fn processPcm(
    self: *Encoder,
    buffer: []const u8,
) (error { InvalidBuffer } || Writer.Error || StateError)!void {
    if (self.state.init != true) return error.WrongState;

    const bytes_per_sample = @divCeil(self.fmt.bit_depth, 8);

    // Validate buffer length
    if (buffer.len % (bytes_per_sample * self.fmt.channels) != 0) {
        return error.InvalidBuffer;
    }
    // Filling samples, then start encoding when filled to block_size
    var samples_left: usize = @divExact(buffer.len, (bytes_per_sample * self.fmt.channels));
    var buffer_start: usize = 0;
    while (samples_left != 0) {
        const samples_take: usize = @min(samples_left, self.cfg.block_size - self.samples_filled);
        // Fill samples
        pcm.samplesFromInterleaveRaw(
            buffer[buffer_start..][0..samples_take * bytes_per_sample * self.fmt.channels],
            &self.frame_ctx[0].samples,
            self.samples_filled,
            bytes_per_sample,
            self.fmt.bit_depth,
            self.fmt.channels,
            @intCast(samples_take),
        );
        // Samples are filled, start encoding frame
        if (self.cfg.block_size == samples_take + self.samples_filled) {
            const frame_size = try writeFrame(
                self.frame_ctx[0],
                self.fmt,
                self.cfg,
                self.writer,
                self.frame_counter,
                self.cfg.block_size,
            );

            self.frame_size_max = @max(frame_size, self.frame_size_max);
            self.frame_size_min = @min(frame_size, self.frame_size_min);
            self.samples_written += self.cfg.block_size;

            self.frame_counter += 1;
            self.samples_filled = 0;
        } else {
            self.samples_filled += @intCast(samples_take);
        }

        samples_left -= samples_take;
        buffer_start += samples_take * bytes_per_sample * self.fmt.channels;
    }
    // Update Md5 (if nothing goes wrong)
    if (self.cfg.do_md5) self.md5.update(buffer);
}

/// Finish the file, flush remaining samples, and write header (if stream seekable)
///
/// Handles the final buffer flush
pub fn encodeFinish(self: *Encoder) (Writer.Error || StateError)!void {
    if (self.state.init != true) return error.WrongState;
    const frame_size = try writeFrame(
        self.frame_ctx[0],
        self.fmt,
        self.cfg,
        self.writer,
        self.frame_counter,
        self.samples_filled,
    );
    self.frame_size_max = @max(frame_size, self.frame_size_max);
    self.frame_size_min = @min(frame_size, self.frame_size_min);
    self.samples_written += self.samples_filled;

    // Write Header if seekable
    if (self.seek_callback != null and self.callback_ctx != null) {
        switch (self.seek_callback.?(self, 0, self.callback_ctx.?)) {
            .ok => try writeHeader(self, true, false),
            else => {},
        }
    }

    try self.writer.flush();
    self.state.init = false;
}

const MetadataType = enum(u7) {
    stream_info = 0, // Implemented
    padding = 1,
    application = 2,
    seek_table = 3,
    vorbis_comment = 4, // Implemented (partially)
    cue_sheet = 5,
    picture = 6,
    forbidden = 127,
};
fn metadataHeader(metadata_type: MetadataType, last_metadata: bool) u8 {
    return (@as(u8, @intFromBool(last_metadata)) << 7) | @backingInt(metadata_type);
}
/// Write magical numbers and Streaminfo (BlockType 0)
/// Expect call at start of the FLAC file
fn writeHeader(self: *Encoder, stream_seekable: bool, last_metadata: bool) Writer.Error!void {
    // Write Signature
    try self.writer.writeAll("fLaC");
    // Write Streaminfo Block Header
    try self.writer.writeByte(metadataHeader(.stream_info, last_metadata));
    // bytes of metadata block
    try self.writer.writeInt(u24, 34, .big);
    { // Write Streaminfo Metadata
        // block sizes
        try self.writer.writeInt(u16, self.cfg.block_size, .big); // min (16 bits)
        try self.writer.writeInt(u16, self.cfg.block_size, .big); // max (16 bits)
        // frame sizes
        if (stream_seekable) {
            try self.writer.writeInt(u24, self.frame_size_min, .big); // min (24 bits)
            try self.writer.writeInt(u24, self.frame_size_max, .big); // max (24 bits)
        } else {
            try self.writer.splatByteAll(0, 6);
        }

        try self.writer.writeInt(u64, (
            @as(u64, self.fmt.sample_rate) << 3 << 5 << 36 | // sample rate (20 bits)
            @as(u64, self.fmt.channels - 1)     << 5 << 36 | // channels    ( 3 bits)
            @as(u64, self.fmt.bit_depth - 1)         << 36 | // bit depth   ( 5 bits)
            @as(u64, self.samples_written)                   // samples cnt (36 bits)
        ), .big);                                            // sum = 64 bits

        if (stream_seekable and self.cfg.do_md5) {
            try self.writer.writeAll(&self.md5.finalResult()); // Md5 Checksum (128 bits)
        } else {
            try self.writer.splatByteAll(0, 16);
        }
    }
}
/// Write Vendor and Vorbis Comments (BlockType 4)
fn writeVorbisComment(self: Encoder, last_metadata: bool) Writer.Error!void {
    const vendor: []const u8 = "toastori FLAC 0.0.2";
    // Write VorbisComment Block Header
    try self.writer.writeByte(metadataHeader(.vorbis_comment, last_metadata));
    // vendor len + vendor_len len(4) + tags_len len(4)
    try self.writer.writeInt(u24, @intCast(4 + vendor.len + 4), .big);
    // Write vendor string
    try self.writer.writeInt(u32, @intCast(vendor.len), .little);
    try self.writer.writeAll(vendor);
    // Write comments
    // tags len (4 bytes) (no tag now)
    try self.writer.writeInt(u32, 0, .little);
}


/// Write a frame
///
/// return bytes written for the frame
fn writeFrame(
    ctx: FrameCtx,
    fmt: Format,
    cfg: Config,
    writer: *Writer,
    frame_id: u36,
    samples_cnt: u16
) Writer.Error!u24 {
    std.debug.assert(samples_cnt != 0);
    var fwriter: FrameWriter = .init(writer, ctx.fwriter_buf);

    const subframe_type = processChannels(ctx, fmt, cfg, samples_cnt);

    { // Write header start
        const channels: Channel = switch (subframe_type) {
            .indep => .indep(fmt.channels),
            .stereo_auto => |stereo| stereo.ch_type,
        };
        fwriter.writeHeader(frame_id, fmt.bit_depth, channels, samples_cnt, fmt.sample_rate, true);
    }

    // Write independent channels
    if (subframe_type == .indep) { // Indep Channels
        for (0..fmt.channels) |ch| writeSubframe(&fwriter, subframe_type.indep[ch], fmt.bit_depth);
    } else { // Stereo ever considering decorrelation
        const stereo_auto = subframe_type.stereo_auto;
        const ch_type = stereo_auto.ch_type; // l..r l.s. .ms. ..sr -> lmsr (sequence)
        if (ch_type == Channel.indep(2) or ch_type == .l_s) {
            writeSubframe(&fwriter, stereo_auto.left , fmt.bit_depth);   // left
        }
        if (ch_type == .m_s) {
            writeSubframe(&fwriter, stereo_auto.mid  , fmt.bit_depth);   // mid
        }
        if (ch_type != Channel.indep(2)) {
            writeSubframe(&fwriter, stereo_auto.side , fmt.bit_depth+1); // side
        }
        if (ch_type == Channel.indep(2) or ch_type == .s_r) {
            writeSubframe(&fwriter, stereo_auto.right, fmt.bit_depth);   // right
        }
    }

    // Close subframe (and return bytes written)
    return fwriter.flush();
}

const SubframeType = union(enum) {
    indep: [8]Encoding,
    stereo_auto: struct {
        ch_type: Channel,

        left: Encoding,
        right: Encoding,
        mid: Encoding,
        side: Encoding,
    },

    pub const Encoding = union(enum) {
        constant: struct {
            waste_bits: u6,
            sample: i64,
        },
        verbatim: struct {
            waste_bits: u6,
            samples: SampleT,
        },
        fixed: struct {
            waste_bits: u6,
            order: u8,
            residuals: []const i32,
            warmup_samples: [4]i64,
            rice_config: rice.Config,
        },
        // linear: struct {
        //     order: u8,
        //     rice_order: u8 = undefined,
        //     partition_order: u8 = undefined,
        //     residuals: []isize,
        // },

        pub const SampleT = union(enum) { normal: []const i32, wide: []const i64 };
    };
};
/// Decide encoding of each channels, and ch_type for stereo audio
fn processChannels(
    ctx: FrameCtx,
    fmt: Format,
    cfg: Config,
    samples_cnt: u16,
) SubframeType {
    if (fmt.channels == 2 and cfg.stereo_decorrelation) {
        var result: SubframeType = .{ .stereo_auto = undefined };
        var frame_size_l: u64 = undefined;
        var frame_size_r: u64 = undefined;
        var frame_size_m: u64 = undefined;
        var frame_size_s: u64 = undefined;

        // Generate Mid and Side Channels
        if (fmt.bit_depth == 32) {
            for (
                ctx.samples[@backingInt(StereoChannel.left )][0..samples_cnt],
                ctx.samples[@backingInt(StereoChannel.right)][0..samples_cnt],
                ctx.samples[@backingInt(StereoChannel.mid  )][0..samples_cnt],
                ctx.samples64[0..samples_cnt], // Side
            ) |left, right, *mid, *side| {
                mid.* = @intCast((@as(i64, left) + @as(i64, right)) >> 1);
                side.* = @as(i64, left) - @as(i64, right);
            }
        } else {
            for (
                ctx.samples[@backingInt(StereoChannel.left )][0..samples_cnt],
                ctx.samples[@backingInt(StereoChannel.right)][0..samples_cnt],
                ctx.samples[@backingInt(StereoChannel.mid  )][0..samples_cnt],
                ctx.samples[@backingInt(StereoChannel.side )][0..samples_cnt],
            ) |left, right, *mid, *side| {
                mid.* = (left + right) >> 1;
                side.* = left - right;
            }
        }

        // Evaulate each channels
        { // Left
            const samples = ctx.samples[@backingInt(StereoChannel.left)][0..samples_cnt];
            const waste_bits = calcWasteBits(.normal, samples, samples, fmt.bit_depth);
            frame_size_l, result.stereo_auto.left = chooseSubframeEncoding(
                .normal,
                samples,
                ctx.residuals[@backingInt(StereoChannel.left)][0..samples_cnt],
                ctx.rice_sum_buf,
                ctx.rice_max_buf,
                &ctx.rice_params[@backingInt(StereoChannel.left)],
                cfg.max_rice_order,
                cfg.max_rice_param,
                fmt.bit_depth,
                waste_bits,
            );
        }
        { // Right
            const samples = ctx.samples[@backingInt(StereoChannel.right)][0..samples_cnt];
            const waste_bits = calcWasteBits(.normal, samples, samples, fmt.bit_depth);
            frame_size_r, result.stereo_auto.right = chooseSubframeEncoding(
                .normal,
                samples,
                ctx.residuals[@backingInt(StereoChannel.right)][0..samples_cnt],
                ctx.rice_sum_buf,
                ctx.rice_max_buf,
                &ctx.rice_params[@backingInt(StereoChannel.right)],
                cfg.max_rice_order,
                cfg.max_rice_param,
                fmt.bit_depth,
                waste_bits,
            );
        }
        { // Mid
            const samples = ctx.samples[@backingInt(StereoChannel.mid)][0..samples_cnt];
            const waste_bits = calcWasteBits(.normal, samples, samples, fmt.bit_depth);
            frame_size_m, result.stereo_auto.mid = chooseSubframeEncoding(
                .normal,
                samples,
                ctx.residuals[@backingInt(StereoChannel.mid)][0..samples_cnt],
                ctx.rice_sum_buf,
                ctx.rice_max_buf,
                &ctx.rice_params[@backingInt(StereoChannel.mid)],
                cfg.max_rice_order,
                cfg.max_rice_param,
                fmt.bit_depth,
                waste_bits,
            );
        }
        { // Side
            const channel_side = @backingInt(StereoChannel.side);
            const waste_bits = switch (fmt.bit_depth) {
                32 => calcWasteBits(
                    .wide,
                    ctx.samples64[0..samples_cnt],
                    ctx.samples[channel_side][0..samples_cnt],
                    fmt.bit_depth + 1,
                ),
                else => calcWasteBits(
                    .normal,
                    ctx.samples[channel_side][0..samples_cnt],
                    ctx.samples[channel_side][0..samples_cnt],
                    fmt.bit_depth + 1,
                ),
            };
            frame_size_s, result.stereo_auto.side =
                if (fmt.bit_depth == 32 and waste_bits == 0) chooseSubframeEncoding(
                    .wide,
                    ctx.samples64[0..samples_cnt],
                    ctx.residuals[channel_side][0..samples_cnt],
                    ctx.rice_sum_buf,
                    ctx.rice_max_buf,
                    &ctx.rice_params[channel_side],
                    cfg.max_rice_order,
                    cfg.max_rice_param,
                    fmt.bit_depth + 1,
                    0,
                )
                else chooseSubframeEncoding(
                    .normal,
                    ctx.samples[channel_side][0..samples_cnt],
                    ctx.residuals[channel_side][0..samples_cnt],
                    ctx.rice_sum_buf,
                    ctx.rice_max_buf,
                    &ctx.rice_params[channel_side],
                    cfg.max_rice_order,
                    cfg.max_rice_param,
                    fmt.bit_depth + 1,
                    waste_bits,
                );
        }

        // Choose stereo decorrelation format
        const sum: [4]u64 = .{ // match the order as ChType
            frame_size_l + frame_size_r, // left right
            frame_size_l + frame_size_s, // left side
            frame_size_s + frame_size_r, // side right
            frame_size_m + frame_size_s, // mid  side
        };
        result.stereo_auto.ch_type = switch (std.mem.indexOfMin(u64, &sum)) {
            0 => .indep(2),
            1...3 => |int| @enumFromInt(int + 7),
            else => unreachable,
        };
        return result;
    } else {
        var result: SubframeType = .{ .indep = undefined };
        for (0..fmt.channels) |ch| {
            const samples = ctx.samples[ch][0..samples_cnt];
            const residuals = ctx.residuals[ch][0..samples_cnt];
            const waste_bits = calcWasteBits(.normal, samples, samples, fmt.bit_depth);
            _, result.indep[ch] = chooseSubframeEncoding(
                .normal,
                samples,
                residuals,
                ctx.rice_sum_buf,
                ctx.rice_max_buf,
                &ctx.rice_params[ch],
                cfg.max_rice_order,
                cfg.max_rice_param,
                fmt.bit_depth,
                waste_bits,
            );
        }
        return result;
    }
}

/// Write subframe of a channel (any kind: single, mid, side)
fn writeSubframe(
    fwriter: *FrameWriter,
    subframe_type: SubframeType.Encoding,
    bit_depth: u6,
) void {
    switch (subframe_type) {
        .constant => |c| {
            const bps = bit_depth - c.waste_bits;
            fwriter.writeConstantSubframe(c.sample, bps, c.waste_bits);
        },
        .verbatim => |v| {
            const bps = bit_depth - v.waste_bits;
            switch (v.samples) {
                .normal => |samples| fwriter.writeVerbatimSubframe(i32, samples, bps, v.waste_bits),
                .wide => |samples| fwriter.writeVerbatimSubframe(i64, samples, bps, v.waste_bits),
            }
        },
        .fixed => |f| {
            const bps = bit_depth - f.waste_bits;
            fwriter.writeFixedSubframe(f.warmup_samples, f.residuals, f.order, f.rice_config, bps, f.waste_bits);
        },
        // else => unreachable, // TODO
    }
}

/// Calculate waste_bits and store the reduced version
fn calcWasteBits(comptime sv: SampleVariant, samples: []sv.T(), wasted_dest: []i32, bps: u6) u6 {
    var or_all: sv.T() = 0;
    for (samples) |s| {
        or_all |= s;
    }
    const waste_bits = if (or_all == 0) bps else @ctz(or_all);

    if (waste_bits != 0 and waste_bits != bps) {
        for (samples, wasted_dest) |s, *dest| {
            dest.* = @intCast(s >> @intCast(waste_bits));
        }
    }

    return @intCast(waste_bits);
}

/// Evaluate best encoding for a subframe
///
/// return `.{ bit_size, SubframeEncoding }`
fn chooseSubframeEncoding(
    comptime sv: SampleVariant,
    samples: []align(simd.VEC_ALIGN_OF(sv.T())) sv.T(),
    residuals_dst: []align(simd.VEC_ALIGN32) i32,
    rice_sum_buf: *[rice.ORDER_MAX + 1][rice.PART_MAX]u64,
    rice_max_buf: *[rice.ORDER_MAX + 1][rice.PART_MAX]u64,
    rice_params: *[rice.ORDER_MAX + 1][rice.PART_MAX]rice.Config.Param,
    rice_order_max: u4,
    rice_param_max: u5,
    bit_depth: u6,
    waste_bits: u6,
) struct { u64, SubframeType.Encoding } {
    const bps = bit_depth - waste_bits;
    // -- Constant -- (First priority)
    if (bps == 0) {
        return .{ bps, .{ .constant = .{ .waste_bits = waste_bits, .sample = 0 } } };
    }
    if (std.mem.allEqual(sv.T(), samples[1..], samples[0])) {
        return .{ bps, .{ .constant = .{ .waste_bits = waste_bits, .sample = samples[0] } } };
    }

    // -- Verbatim as default
    var subframe_type: SubframeType.Encoding = .{ .verbatim = .{
        .waste_bits = waste_bits,
        .samples = switch (sv) {
            .normal => .{ .normal = samples },
            .wide => .{ .wide = samples },
        },
    } };
    var bit_size: u64 = samples.len * bps;

    // -- Verbatim -- (Least priority)
    if (samples.len <= fixed.MAX_ORDER) return .{ bit_size, subframe_type };

    { // -- Fixed Prediction --
        const best_fixed_order = if (bps < 28 and sv == .normal)
            fixed.bestOrder(sv, false, samples) orelse unreachable
        else
            fixed.bestOrder(sv, true, samples) orelse return .{ bit_size, subframe_type };

        // Prepare residuals
        fixed.calcResiduals(sv, samples, residuals_dst, best_fixed_order);

        const fixed_size, const rice_config = rice.calcParams(
            residuals_dst,
            rice_order_max,
            rice_param_max,
            rice_sum_buf,
            rice_max_buf,
            rice_params,
            bps,
            best_fixed_order,
        );
        if (fixed_size < bit_size) {
            bit_size = fixed_size;
            subframe_type = .{ .fixed = .{
                .order = best_fixed_order,
                .residuals = residuals_dst,
                .rice_config = rice_config,
                .waste_bits = waste_bits,
                .warmup_samples = warmup_samples: {
                    var warmup_samples: [4]i64 = undefined;
                    for (0..4) |i| warmup_samples[i] = samples[i];
                    break :warmup_samples warmup_samples;
                },
            } };
        }
    }

    return .{ bit_size, subframe_type };
}

/// Check if the encoder need to reallocate its buffers
fn needRealloc(fmt: Format, cfg: Config, alloc_stat: AllocStatus) bool {
    if (fmt.channels == 2 and cfg.stereo_decorrelation and
        fmt.bit_depth == 32 and !alloc_stat.has_wide) return true;
    if (cfg.block_size > alloc_stat.block_size)       return true;
    if ((fmt.channels == 2 and cfg.stereo_decorrelation and alloc_stat.channels < 4) or
        (fmt.channels > alloc_stat.channels))         return true;
    return false;
}

/// Allocate one time allocated buffers used internally conditionally
fn allocFrameCtx(
    arena: *ArenaAllocator, ctx: []FrameCtx, alloc_stat: *AllocStatus, fmt: Format, cfg: Config
) Allocator.Error!void {
    _ = arena.reset(.free_all);
    const alloc = arena.allocator();
    errdefer {
        alloc_stat.* = .{};
        _ = arena.reset(.free_all);
    }

    // increase block_size to the multiple of vector length
    const alloc_32 = @as(usize, @divCeil(cfg.block_size, simd.LEN32)) * simd.LEN32;
    const alloc_64 = @as(usize, @divCeil(cfg.block_size, simd.LEN64)) * simd.LEN64;
    const alloc_ch = switch (cfg.stereo_decorrelation and fmt.channels == 2) {
        true => @max(fmt.channels, 4),
        else => fmt.channels,
    };


    for (ctx) |*c| {
        // frame writer buffer (allocate large enough so no checks during encoding)
        c.fwriter_buf = try alloc.alloc(u64, @divCeil(
            maxFrameBytes(fmt.bit_depth, fmt.channels, cfg.block_size, cfg.stereo_decorrelation,), 8
        ));

        c.rice_sum_buf = try alloc.create(@TypeOf(c.rice_sum_buf.*));
        c.rice_max_buf = try alloc.create(@TypeOf(c.rice_max_buf.*));
        c.rice_params  = (try alloc.alloc(@typeInfo(@TypeOf(c.rice_params)).pointer.child, alloc_ch)).ptr;

        // 32 bits raw samples buffers
        const s_buf = try alloc.alignedAlloc(i32, simd.ALIGNMENT32, alloc_32 * alloc_ch);
        for (0..alloc_ch) |i| c.samples[i]   = @alignCast(s_buf[alloc_32 * i..].ptr);

        // 32 bits residuals buffers
        const r_buf = try alloc.alignedAlloc(i32, simd.ALIGNMENT32, alloc_32 * alloc_ch);
        for (0..alloc_ch) |i| c.residuals[i] = @alignCast(r_buf[alloc_32 * i..].ptr);

        // 64 bits side samples buffer
        if (fmt.bit_depth == 32 and fmt.channels == 2 and cfg.stereo_decorrelation) {
            c.samples64 = (try alloc.alignedAlloc(i64, simd.ALIGNMENT64, alloc_64)).ptr;
        }
    }

    alloc_stat.* = .{
        .has_wide   = fmt.bit_depth == 32 and fmt.channels == 2 and cfg.stereo_decorrelation,
        .block_size = @min(alloc_32, alloc_64, 65535),
        .channels   = alloc_ch,
    };
}

/// Calculate guarenteed enough frame_writer buffer size for the encoder setting
fn maxFrameBytes(bit_depth: u6, channels: u4, block_size: u16, stereo_decorrelation: bool) usize {
    // header
    // 4 half bytes + frame_no + unusual blocksize + unusual samplerate + crc8
    const header_max: usize = 2 + 7 + 2 + 2 + 1;
    const subframe_header_max: usize = 8;
    // data (estimate verbatim as max, plus 1 more channel as free space)
    const bps: usize = if (channels == 2 and stereo_decorrelation) bit_depth + 1 else bit_depth;
    const byte_per_sample: usize = @divCeil(bps, 8);
    const data_estimate = (@as(usize, block_size) * byte_per_sample + (32768/8)) * (channels);
    // footer (crc16)
    const footer = 2;
    return header_max + subframe_header_max * channels + data_estimate + footer;
}

const StereoChannel = enum(u2) { left = 0, right = 1, mid = 2, side = 3 };
