#include <iostream>
#include <vector>
#include <chrono>
#include <thread>
#include <numeric>
#include <algorithm>
#include <cstring>
#include <cstdint>
#include <span>
#include <sys/socket.h>
#include <unistd.h>
#include <fcntl.h>
#include <arm_neon.h>
#include <pthread.h>
#ifdef __APPLE__
#include <mach/mach.h>
#include <mach/thread_policy.h>
#endif

inline void pin_to_p_cores(int affinity_tag = 1) noexcept {
#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    thread_affinity_policy_data_t policy = { affinity_tag };
    thread_policy_set(mach_thread_self(), THREAD_AFFINITY_POLICY, (thread_policy_t)&policy, THREAD_AFFINITY_POLICY_COUNT);
#elif defined(__linux__)
    cpu_set_t cpuset;
    CPU_ZERO(&cpuset);
    CPU_SET(affinity_tag, &cpuset);
    pthread_setaffinity_np(pthread_self(), sizeof(cpu_set_t), &cpuset);
#endif
}

constexpr uint32_t MAGIC = 0xAA55AA55;
constexpr size_t PAYLOAD_LEN = 64;
constexpr size_t PACKET_SIZE = 4 + 4 + PAYLOAD_LEN + 4; // 76 bytes
constexpr size_t BUFFER_CAPACITY = 65536; // 64 KB
constexpr size_t SOCKET_PACKETS = 2'000'000;
constexpr size_t MEMORY_PACKETS = 10'000'000;

[[gnu::always_inline]] inline uint64_t get_time_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()
    ).count();
}

struct PacketView {
    uint32_t magic;
    uint32_t payload_len;
    uint32_t checksum;
    uint64_t client_timestamp;
};

// ARM NEON Hardware SIMD Vectorized Sum (4x 128-bit vector lanes)
[[gnu::always_inline]] inline uint32_t fast_sum_64(const uint8_t* __restrict ptr) noexcept {
    uint8x16_t v0 = vld1q_u8(ptr);
    uint8x16_t v1 = vld1q_u8(ptr + 16);
    uint8x16_t v2 = vld1q_u8(ptr + 32);
    uint8x16_t v3 = vld1q_u8(ptr + 48);

    uint16x8_t s0 = vpaddlq_u8(v0);
    uint16x8_t s1 = vpadalq_u8(s0, v1);
    uint16x8_t s2 = vpadalq_u8(s1, v2);
    uint16x8_t s3 = vpadalq_u8(s2, v3);

    return vaddlvq_u16(s3);
}

class FastRingBuffer {
public:
    alignas(64) uint8_t storage[BUFFER_CAPACITY];
    size_t read_pos = 0;
    size_t write_pos = 0;

    [[nodiscard]] [[gnu::always_inline]] inline size_t available() const noexcept {
        return write_pos - read_pos;
    }

    [[nodiscard]] [[gnu::always_inline]] inline size_t remaining_capacity() const noexcept {
        return BUFFER_CAPACITY - write_pos;
    }

    [[gnu::always_inline]] inline void compact() noexcept {
        if (read_pos > 0) [[likely]] {
            size_t unread = write_pos - read_pos;
            if (unread > 0) [[likely]] {
                std::memmove(storage, storage + read_pos, unread);
            }
            read_pos = 0;
            write_pos = unread;
        }
    }

    [[gnu::always_inline]] inline uint8_t* get_write_ptr() noexcept {
        return storage + write_pos;
    }

    [[gnu::always_inline]] inline void advance_write(size_t n) noexcept {
        write_pos += n;
    }

    [[gnu::always_inline]] inline bool try_parse_packet(PacketView& out) noexcept {
        size_t avail = write_pos - read_pos;
        if (avail < PACKET_SIZE) [[unlikely]] return false;

        const uint8_t* __restrict ptr = storage + read_pos;
        
        uint32_t magic;
        std::memcpy(&magic, ptr, 4);
        if (magic != MAGIC) [[unlikely]] {
            read_pos += 1;
            return false;
        }

        uint32_t payload_len;
        std::memcpy(&payload_len, ptr + 4, 4);
        size_t total_size = 8 + payload_len + 4;

        if (avail < total_size) [[unlikely]] return false;

        // Hardware SIMD Checksum
        uint32_t sum = fast_sum_64(ptr + 8);

        uint32_t expected_checksum;
        std::memcpy(&expected_checksum, ptr + 8 + PAYLOAD_LEN, 4);

        if (sum != expected_checksum) [[unlikely]] {
            read_pos += 1;
            return false;
        }

        out.magic = magic;
        out.payload_len = payload_len;
        out.checksum = expected_checksum;
        std::memcpy(&out.client_timestamp, ptr + 8, 8);

        read_pos += total_size;
        return true;
    }
};

void generate_packet(uint8_t* dst, uint64_t timestamp) noexcept {
    uint32_t magic = MAGIC;
    uint32_t len = static_cast<uint32_t>(PAYLOAD_LEN);
    std::memcpy(dst, &magic, 4);
    std::memcpy(dst + 4, &len, 4);
    std::memcpy(dst + 8, &timestamp, 8);
    for (size_t i = 8; i < PAYLOAD_LEN; ++i) {
        dst[8 + i] = static_cast<uint8_t>(i & 0xFF);
    }
    uint32_t sum = fast_sum_64(dst + 8);
    std::memcpy(dst + 8 + PAYLOAD_LEN, &sum, 4);
}

void run_socket_benchmark() {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return;
    }

    int buf_size = 1024 * 1024; // 1 MB
    setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &buf_size, sizeof(buf_size));
    setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &buf_size, sizeof(buf_size));

    std::vector<uint64_t> latencies;
    latencies.reserve(SOCKET_PACKETS);

    auto start_time = std::chrono::steady_clock::now();
    pin_to_p_cores(1);

    std::thread sender([sv]() {
        pin_to_p_cores(1);
        constexpr size_t CHUNK_PACKETS = 100;
        constexpr size_t CHUNK_SIZE = CHUNK_PACKETS * PACKET_SIZE;
        alignas(64) uint8_t chunk_buf[CHUNK_SIZE];

        for (size_t p = 0; p < SOCKET_PACKETS; p += CHUNK_PACKETS) {
            uint64_t now = get_time_ns();
            for (size_t i = 0; i < CHUNK_PACKETS; ++i) {
                generate_packet(chunk_buf + i * PACKET_SIZE, now);
            }
            size_t written = 0;
            while (written < CHUNK_SIZE) {
                ssize_t n = write(sv[1], chunk_buf + written, CHUNK_SIZE - written);
                if (n <= 0) break;
                written += static_cast<size_t>(n);
            }
        }
        close(sv[1]);
    });

    FastRingBuffer ring_buf;
    PacketView pkt;
    size_t total_received = 0;

    while (total_received < SOCKET_PACKETS) {
        if (ring_buf.remaining_capacity() < 8192) {
            ring_buf.compact();
        }

        ssize_t n = read(sv[0], ring_buf.get_write_ptr(), ring_buf.remaining_capacity());
        if (n <= 0) break;
        ring_buf.advance_write(static_cast<size_t>(n));

        uint64_t now = get_time_ns();
        while (ring_buf.try_parse_packet(pkt)) {
            uint64_t lat = (now >= pkt.client_timestamp) ? (now - pkt.client_timestamp) : 0;
            latencies.push_back(lat);
            ++total_received;
        }
    }

    sender.join();
    close(sv[0]);

    auto end_time = std::chrono::steady_clock::now();
    double duration_sec = std::chrono::duration<double>(end_time - start_time).count();
    double mbytes = (total_received * PACKET_SIZE) / (1024.0 * 1024.0);

    std::sort(latencies.begin(), latencies.end());
    uint64_t p50 = latencies[total_received * 50 / 100];
    uint64_t p90 = latencies[total_received * 90 / 100];
    uint64_t p99 = latencies[total_received * 99 / 100];
    uint64_t p999 = latencies[total_received * 999 / 1000];

    std::cout << "--- C++23 Optimized Socket Streaming Benchmark ---" << std::endl;
    std::cout << "Packets:         " << total_received << " / " << SOCKET_PACKETS << std::endl;
    std::cout << "Duration:        " << duration_sec << " s" << std::endl;
    std::cout << "Throughput:      " << (total_received / duration_sec) << " pkts/s (" 
              << (mbytes / duration_sec) << " MB/s)" << std::endl;
    std::cout << "Latency p50:     " << p50 << " ns" << std::endl;
    std::cout << "Latency p90:     " << p90 << " ns" << std::endl;
    std::cout << "Latency p99:     " << p99 << " ns" << std::endl;
    std::cout << "Latency p99.9:   " << p999 << " ns" << std::endl;
}

void run_memory_benchmark() {
    constexpr size_t BATCH_PACKETS = 100;
    constexpr size_t BATCH_SIZE = BATCH_PACKETS * PACKET_SIZE;
    alignas(64) uint8_t sample_chunk[BATCH_SIZE];

    for (size_t i = 0; i < BATCH_PACKETS; ++i) {
        generate_packet(sample_chunk + i * PACKET_SIZE, 123456789);
    }

    FastRingBuffer ring_buf;
    PacketView pkt;
    size_t parsed_count = 0;

    auto start_time = std::chrono::steady_clock::now();

    for (size_t p = 0; p < MEMORY_PACKETS; p += BATCH_PACKETS) {
        if (ring_buf.remaining_capacity() < BATCH_SIZE) {
            ring_buf.compact();
        }

        std::memcpy(ring_buf.get_write_ptr(), sample_chunk, BATCH_SIZE);
        ring_buf.advance_write(BATCH_SIZE);

        while (ring_buf.try_parse_packet(pkt)) {
            ++parsed_count;
        }
    }

    auto end_time = std::chrono::steady_clock::now();
    double duration_sec = std::chrono::duration<double>(end_time - start_time).count();
    double gbytes = (parsed_count * PACKET_SIZE) / (1024.0 * 1024.0 * 1024.0);

    std::cout << "\n--- C++23 Optimized Pure Memory Parsing Benchmark ---" << std::endl;
    std::cout << "Packets:         " << parsed_count << std::endl;
    std::cout << "Duration:        " << duration_sec << " s" << std::endl;
    std::cout << "Parsing Speed:   " << (parsed_count / duration_sec) << " pkts/s (" 
              << (gbytes / duration_sec) << " GB/s)" << std::endl;
    std::cout << "Avg per packet:  " << (duration_sec * 1e9 / parsed_count) << " ns" << std::endl;
}

int main() {
    std::cout << "=== Running C++23 Optimized Fast Socket & RingBuffer Benchmark ===" << std::endl;
    run_socket_benchmark();
    run_memory_benchmark();
    return 0;
}
