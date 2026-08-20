const std = @import("std");
const builtin = @import("builtin");

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
    @cInclude("fcntl.h");
    @cInclude("time.h");
});

extern fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;
extern fn mach_thread_self() c_uint;
extern fn thread_policy_set(thread: c_uint, flavor: c_uint, policy_info: [*]const c_int, count: c_uint) c_int;

pub fn pinToPCores(affinity_tag: c_int) void {
    if (comptime builtin.os.tag == .macos) {
        const QOS_CLASS_USER_INTERACTIVE: c_uint = 0x21;
        _ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        const policy: [1]c_int = .{affinity_tag};
        const THREAD_AFFINITY_POLICY: c_uint = 4;
        _ = thread_policy_set(
            mach_thread_self(),
            THREAD_AFFINITY_POLICY,
            &policy,
            1,
        );
    }
}

const MAGIC: u32 = 0xAA55AA55;
const PAYLOAD_LEN: usize = 64;
const PACKET_SIZE: usize = 4 + 4 + PAYLOAD_LEN + 4; // 76 bytes
const BUFFER_CAPACITY: usize = 65536; // 64 KB
const SOCKET_PACKETS: usize = 2_000_000;
const MEMORY_PACKETS: usize = 10_000_000;

fn getTimeNs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

// Native Hardware SIMD Vectorized Sum on Apple Silicon / ARM NEON
pub inline fn fastSum64(ptr: [*]const u8) u32 {
    const V = @Vector(16, u8);
    const v0: V = ptr[0..16].*;
    const v1: V = ptr[16..32].*;
    const v2: V = ptr[32..48].*;
    const v3: V = ptr[48..64].*;

    const V16 = @Vector(16, u16);
    const s0: V16 = @as(V16, v0) + @as(V16, v1);
    const s1: V16 = @as(V16, v2) + @as(V16, v3);
    const s_total: V16 = s0 + s1;

    return @reduce(.Add, s_total);
}

const PacketView = struct {
    magic: u32,
    payload_len: u32,
    checksum: u32,
    client_timestamp: u64,
};

const FastRingBuffer = struct {
    storage: [BUFFER_CAPACITY]u8 align(64) = undefined,
    read_pos: usize = 0,
    write_pos: usize = 0,

    pub inline fn available(self: *const FastRingBuffer) usize {
        return self.write_pos - self.read_pos;
    }

    pub inline fn remainingCapacity(self: *const FastRingBuffer) usize {
        return BUFFER_CAPACITY - self.write_pos;
    }

    pub inline fn compact(self: *FastRingBuffer) void {
        if (self.read_pos > 0) {
            const unread = self.write_pos - self.read_pos;
            if (unread > 0) {
                @memmove(self.storage[0..unread], self.storage[self.read_pos..self.write_pos]);
            }
            self.read_pos = 0;
            self.write_pos = unread;
        }
    }

    pub inline fn advanceWrite(self: *FastRingBuffer, n: usize) void {
        self.write_pos += n;
    }

    pub inline fn tryParsePacket(self: *FastRingBuffer, out: *PacketView) bool {
        const avail = self.write_pos - self.read_pos;
        if (avail < PACKET_SIZE) return false;

        const ptr: [*]const u8 = self.storage[self.read_pos..].ptr;
        const magic = @as(*const align(1) u32, @ptrCast(ptr)).*;
        if (magic != MAGIC) {
            self.read_pos += 1;
            return false;
        }

        const payload_len = @as(*const align(1) u32, @ptrCast(ptr + 4)).*;
        const total_size: usize = 8 + payload_len + 4;
        if (avail < total_size) return false;

        const payload_ptr = ptr + 8;
        const sum = fastSum64(payload_ptr);

        const expected_checksum = @as(*const align(1) u32, @ptrCast(ptr + 8 + PAYLOAD_LEN)).*;
        if (sum != expected_checksum) {
            self.read_pos += 1;
            return false;
        }

        out.magic = magic;
        out.payload_len = payload_len;
        out.checksum = expected_checksum;
        out.client_timestamp = @as(*const align(1) u64, @ptrCast(payload_ptr)).*;

        self.read_pos += total_size;
        return true;
    }
};

inline fn generatePacket(dst: [*]u8, timestamp: u64) void {
    @as(*align(1) u32, @ptrCast(dst)).* = MAGIC;
    @as(*align(1) u32, @ptrCast(dst + 4)).* = @as(u32, @intCast(PAYLOAD_LEN));
    @as(*align(1) u64, @ptrCast(dst + 8)).* = timestamp;
    
    const payload = dst + 8;
    var i: usize = 8;
    while (i < PAYLOAD_LEN) : (i += 1) {
        payload[i] = @as(u8, @intCast(i & 0xFF));
    }

    const sum = fastSum64(payload);
    @as(*align(1) u32, @ptrCast(dst + 8 + PAYLOAD_LEN)).* = sum;
}

fn senderThread(fd: c_int) void {
    pinToPCores(1);
    const CHUNK_PACKETS: usize = 100;
    const CHUNK_SIZE: usize = CHUNK_PACKETS * PACKET_SIZE;
    var chunk_buf: [CHUNK_SIZE]u8 align(64) = undefined;

    var p: usize = 0;
    while (p < SOCKET_PACKETS) : (p += CHUNK_PACKETS) {
        const now = getTimeNs();
        var i: usize = 0;
        while (i < CHUNK_PACKETS) : (i += 1) {
            generatePacket(chunk_buf[i * PACKET_SIZE .. (i + 1) * PACKET_SIZE].ptr, now);
        }
        var written: usize = 0;
        while (written < CHUNK_SIZE) {
            const n = c.write(fd, @as(?*const anyopaque, @ptrCast(chunk_buf[written..CHUNK_SIZE].ptr)), CHUNK_SIZE - written);
            if (n <= 0) continue;
            written += @as(usize, @intCast(n));
        }
        p += CHUNK_PACKETS;
    }
    _ = c.close(fd);
}

fn runSocketBenchmark(allocator: std.mem.Allocator) !void {
    pinToPCores(1);
    var sv: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sv) != 0) {
        return error.SocketPairFailed;
    }

    const buf_size: c_int = 1024 * 1024;
    _ = c.setsockopt(sv[0], c.SOL_SOCKET, c.SO_RCVBUF, &buf_size, @sizeOf(c_int));
    _ = c.setsockopt(sv[1], c.SOL_SOCKET, c.SO_SNDBUF, &buf_size, @sizeOf(c_int));

    const latencies = try allocator.alloc(u64, SOCKET_PACKETS);
    defer allocator.free(latencies);

    const start_time = getTimeNs();

    const sender = try std.Thread.spawn(.{}, senderThread, .{sv[1]});

    var ring_buf = FastRingBuffer{};
    var pkt: PacketView = undefined;
    var total_received: usize = 0;

    while (total_received < SOCKET_PACKETS) {
        if (ring_buf.remainingCapacity() < 8192) {
            ring_buf.compact();
        }

        const cap = ring_buf.remainingCapacity();
        if (cap > 0) {
            const n = c.read(sv[0], ring_buf.storage[ring_buf.write_pos..BUFFER_CAPACITY].ptr, cap);
            if (n > 0) {
                ring_buf.advanceWrite(@as(usize, @intCast(n)));
            } else if (n == 0 and ring_buf.available() == 0) {
                break;
            }
        }

        const now = getTimeNs();
        while (ring_buf.tryParsePacket(&pkt)) {
            const lat = if (now >= pkt.client_timestamp) (now - pkt.client_timestamp) else 0;
            latencies[total_received] = lat;
            total_received += 1;
        }
    }

    sender.join();
    _ = c.close(sv[0]);

    const end_time = getTimeNs();
    const duration_sec = @as(f64, @floatFromInt(end_time - start_time)) / 1_000_000_000.0;
    const mbytes = @as(f64, @floatFromInt(total_received * PACKET_SIZE)) / (1024.0 * 1024.0);

    std.mem.sort(u64, latencies[0..total_received], {}, std.sort.asc(u64));
    const p50 = latencies[total_received * 50 / 100];
    const p90 = latencies[total_received * 90 / 100];
    const p99 = latencies[total_received * 99 / 100];
    const p999 = latencies[total_received * 999 / 1000];

    std.debug.print("--- Zig 0.16 Fully Optimized Socket Streaming Benchmark ---\n", .{});
    std.debug.print("Packets:         {d} / {d}\n", .{ total_received, SOCKET_PACKETS });
    std.debug.print("Duration:        {d:.7} s\n", .{duration_sec});
    std.debug.print("Throughput:      {d:.2} pkts/s ({d:.2} MB/s)\n", .{
        @as(f64, @floatFromInt(total_received)) / duration_sec,
        mbytes / duration_sec,
    });
    std.debug.print("Latency p50:     {d} ns\n", .{p50});
    std.debug.print("Latency p90:     {d} ns\n", .{p90});
    std.debug.print("Latency p99:     {d} ns\n", .{p99});
    std.debug.print("Latency p99.9:   {d} ns\n", .{p999});
}

fn runMemoryBenchmark() !void {
    const BATCH_PACKETS: usize = 100;
    const BATCH_SIZE: usize = BATCH_PACKETS * PACKET_SIZE;
    var sample_chunk: [BATCH_SIZE]u8 align(64) = undefined;

    var i: usize = 0;
    while (i < BATCH_PACKETS) : (i += 1) {
        generatePacket(sample_chunk[i * PACKET_SIZE .. (i + 1) * PACKET_SIZE].ptr, 123456789);
    }

    var ring_buf = FastRingBuffer{};
    var pkt: PacketView = undefined;
    var parsed_count: usize = 0;

    const start_time = getTimeNs();

    var p: usize = 0;
    while (p < MEMORY_PACKETS) : (p += BATCH_PACKETS) {
        if (ring_buf.remainingCapacity() < BATCH_SIZE) {
            ring_buf.compact();
        }

        @memcpy(ring_buf.storage[ring_buf.write_pos .. ring_buf.write_pos + BATCH_SIZE], sample_chunk[0..BATCH_SIZE]);
        ring_buf.advanceWrite(BATCH_SIZE);

        while (ring_buf.tryParsePacket(&pkt)) {
            parsed_count += 1;
        }
    }

    const end_time = getTimeNs();
    const duration_sec = @as(f64, @floatFromInt(end_time - start_time)) / 1_000_000_000.0;
    const gbytes = @as(f64, @floatFromInt(parsed_count * PACKET_SIZE)) / (1024.0 * 1024.0 * 1024.0);

    std.debug.print("\n--- Zig 0.16 Fully Optimized Pure Memory Parsing Benchmark ---\n", .{});
    std.debug.print("Packets:         {d}\n", .{parsed_count});
    std.debug.print("Duration:        {d:.7} s\n", .{duration_sec});
    std.debug.print("Parsing Speed:   {d:.2} pkts/s ({d:.2} GB/s)\n", .{
        @as(f64, @floatFromInt(parsed_count)) / duration_sec,
        gbytes / duration_sec,
    });
    std.debug.print("Avg per packet:  {d:.2} ns\n", .{(duration_sec * 1e9) / @as(f64, @floatFromInt(parsed_count))});
}

pub fn main() !void {
    const allocator = std.heap.c_allocator;
    std.debug.print("=== Running Zig Fully Optimized Fast Socket & RingBuffer Benchmark ===\n", .{});
    try runSocketBenchmark(allocator);
    try runMemoryBenchmark();
}
