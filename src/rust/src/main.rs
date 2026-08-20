use std::arch::aarch64::*;
use std::os::unix::io::AsRawFd;
use std::os::unix::net::UnixStream;
use std::ptr;
use std::thread;
use std::time::Instant;

const MAGIC: u32 = 0xAA55AA55;
const PAYLOAD_LEN: usize = 64;
const PACKET_SIZE: usize = 4 + 4 + PAYLOAD_LEN + 4; // 76 bytes
const BUFFER_CAPACITY: usize = 65536; // 64 KB
const SOCKET_PACKETS: usize = 2_000_000;
const MEMORY_PACKETS: usize = 10_000_000;

#[inline(always)]
fn pin_to_p_cores(affinity_tag: i32) {
    #[cfg(target_os = "macos")]
    unsafe {
        extern "C" {
            fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: i32) -> i32;
            fn mach_thread_self() -> u32;
            fn thread_policy_set(
                thread: u32,
                flavor: u32,
                policy_info: *const i32,
                count: u32,
            ) -> i32;
        }
        const QOS_CLASS_USER_INTERACTIVE: u32 = 0x21;
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

        const THREAD_AFFINITY_POLICY: u32 = 4;
        let tag = affinity_tag;
        thread_policy_set(mach_thread_self(), THREAD_AFFINITY_POLICY, &tag, 1);
    }
}

#[derive(Debug, Clone, Copy)]
pub struct PacketView {
    pub magic: u32,
    pub payload_len: u32,
    pub checksum: u32,
    pub client_timestamp: u64,
}

// Hardware ARM NEON SIMD checksum matching C++ line-for-line
#[inline(always)]
pub unsafe fn fast_sum_64(ptr: *const u8) -> u32 {
    let v0 = vld1q_u8(ptr);
    let v1 = vld1q_u8(ptr.add(16));
    let v2 = vld1q_u8(ptr.add(32));
    let v3 = vld1q_u8(ptr.add(48));

    let s0 = vpaddlq_u8(v0);
    let s1 = vpadalq_u8(s0, v1);
    let s2 = vpadalq_u8(s1, v2);
    let s3 = vpadalq_u8(s2, v3);

    vaddlvq_u16(s3) as u32
}

#[repr(align(64))]
pub struct FastRingBuffer {
    pub storage: [u8; BUFFER_CAPACITY],
    pub read_pos: usize,
    pub write_pos: usize,
}

impl FastRingBuffer {
    #[inline(always)]
    pub fn new() -> Self {
        Self {
            storage: [0u8; BUFFER_CAPACITY],
            read_pos: 0,
            write_pos: 0,
        }
    }

    #[inline(always)]
    pub fn available(&self) -> usize {
        self.write_pos - self.read_pos
    }

    #[inline(always)]
    pub fn remaining_capacity(&self) -> usize {
        BUFFER_CAPACITY - self.write_pos
    }

    #[inline(always)]
    pub fn compact(&mut self) {
        if self.read_pos > 0 {
            let unread = self.write_pos - self.read_pos;
            if unread > 0 {
                unsafe {
                    ptr::copy(
                        self.storage.as_ptr().add(self.read_pos),
                        self.storage.as_mut_ptr(),
                        unread,
                    );
                }
            }
            self.read_pos = 0;
            self.write_pos = unread;
        }
    }

    #[inline(always)]
    pub fn advance_write(&mut self, n: usize) {
        self.write_pos += n;
    }

    #[inline(always)]
    pub fn try_parse_packet(&mut self, out: &mut PacketView) -> bool {
        let avail = self.write_pos - self.read_pos;
        if avail < PACKET_SIZE {
            return false;
        }

        unsafe {
            let ptr = self.storage.as_ptr().add(self.read_pos);
            let magic = ptr::read_unaligned(ptr as *const u32);
            if magic != MAGIC {
                self.read_pos += 1;
                return false;
            }

            let payload_len = ptr::read_unaligned(ptr.add(4) as *const u32) as usize;
            let total_size = 8 + payload_len + 4;
            if avail < total_size {
                return false;
            }

            let payload_ptr = ptr.add(8);
            let sum = fast_sum_64(payload_ptr);

            let expected_checksum = ptr::read_unaligned(ptr.add(8 + PAYLOAD_LEN) as *const u32);
            if sum != expected_checksum {
                self.read_pos += 1;
                return false;
            }

            let client_timestamp = ptr::read_unaligned(payload_ptr as *const u64);

            out.magic = magic;
            out.payload_len = payload_len as u32;
            out.checksum = expected_checksum;
            out.client_timestamp = client_timestamp;

            self.read_pos += total_size;
            true
        }
    }
}

#[inline(always)]
fn generate_packet(dst: *mut u8, timestamp: u64) {
    unsafe {
        ptr::write_unaligned(dst as *mut u32, MAGIC);
        ptr::write_unaligned(dst.add(4) as *mut u32, PAYLOAD_LEN as u32);
        ptr::write_unaligned(dst.add(8) as *mut u64, timestamp);
        for i in 8..PAYLOAD_LEN {
            *dst.add(8 + i) = (i & 0xFF) as u8;
        }
        let sum = fast_sum_64(dst.add(8));
        ptr::write_unaligned(dst.add(8 + PAYLOAD_LEN) as *mut u32, sum);
    }
}

fn run_socket_benchmark() {
    let (reader_stream, writer_stream) = UnixStream::pair().expect("Failed to create UnixStream pair");

    unsafe {
        let buf_size: libc::c_int = 1024 * 1024;
        libc::setsockopt(
            reader_stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_RCVBUF,
            &buf_size as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        libc::setsockopt(
            writer_stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_SNDBUF,
            &buf_size as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }

    let global_start = Instant::now();
    pin_to_p_cores(1);
    let mut latencies = Vec::with_capacity(SOCKET_PACKETS);

    let sender = thread::spawn(move || {
        pin_to_p_cores(1);
        const CHUNK_PACKETS: usize = 100;
        const CHUNK_SIZE: usize = CHUNK_PACKETS * PACKET_SIZE;
        
        #[repr(align(64))]
        struct AlignedChunk([u8; CHUNK_SIZE]);
        let mut chunk_buf = AlignedChunk([0u8; CHUNK_SIZE]);
        let fd = writer_stream.as_raw_fd();

        let mut p = 0;
        while p < SOCKET_PACKETS {
            let now = global_start.elapsed().as_nanos() as u64;
            for i in 0..CHUNK_PACKETS {
                unsafe {
                    generate_packet(chunk_buf.0.as_mut_ptr().add(i * PACKET_SIZE), now);
                }
            }
            let mut written = 0;
            while written < CHUNK_SIZE {
                let n = unsafe {
                    libc::write(
                        fd,
                        chunk_buf.0.as_ptr().add(written) as *const libc::c_void,
                        CHUNK_SIZE - written,
                    )
                };
                if n <= 0 {
                    break;
                }
                written += n as usize;
            }
            p += CHUNK_PACKETS;
        }
    });

    let mut ring_buf = FastRingBuffer::new();
    let mut pkt = PacketView {
        magic: 0,
        payload_len: 0,
        checksum: 0,
        client_timestamp: 0,
    };
    let mut total_received = 0;
    let rfd = reader_stream.as_raw_fd();

    let bench_start = Instant::now();

    while total_received < SOCKET_PACKETS {
        if ring_buf.remaining_capacity() < 8192 {
            ring_buf.compact();
        }

        let cap = ring_buf.remaining_capacity();
        let write_ptr = unsafe { ring_buf.storage.as_mut_ptr().add(ring_buf.write_pos) };
        let n = unsafe { libc::read(rfd, write_ptr as *mut libc::c_void, cap) };
        if n <= 0 {
            break;
        }
        ring_buf.advance_write(n as usize);

        let now = global_start.elapsed().as_nanos() as u64;
        while ring_buf.try_parse_packet(&mut pkt) {
            let lat = if now >= pkt.client_timestamp {
                now - pkt.client_timestamp
            } else {
                0
            };
            latencies.push(lat);
            total_received += 1;
        }
    }

    sender.join().unwrap();

    let duration_sec = bench_start.elapsed().as_secs_f64();
    let mbytes = (total_received * PACKET_SIZE) as f64 / (1024.0 * 1024.0);

    latencies.sort_unstable();
    let p50 = latencies[total_received * 50 / 100];
    let p90 = latencies[total_received * 90 / 100];
    let p99 = latencies[total_received * 99 / 100];
    let p999 = latencies[total_received * 999 / 1000];

    println!("--- Rust Fully Optimized Socket Streaming Benchmark ---");
    println!("Packets:         {} / {}", total_received, SOCKET_PACKETS);
    println!("Duration:        {:.7} s", duration_sec);
    println!(
        "Throughput:      {:.2} pkts/s ({:.2} MB/s)",
        total_received as f64 / duration_sec,
        mbytes / duration_sec
    );
    println!("Latency p50:     {} ns", p50);
    println!("Latency p90:     {} ns", p90);
    println!("Latency p99:     {} ns", p99);
    println!("Latency p99.9:   {} ns", p999);
}

fn run_memory_benchmark() {
    const BATCH_PACKETS: usize = 100;
    const BATCH_SIZE: usize = BATCH_PACKETS * PACKET_SIZE;
    
    #[repr(align(64))]
    struct AlignedBatch([u8; BATCH_SIZE]);
    let mut sample_chunk = AlignedBatch([0u8; BATCH_SIZE]);

    for i in 0..BATCH_PACKETS {
        unsafe {
            generate_packet(sample_chunk.0.as_mut_ptr().add(i * PACKET_SIZE), 123456789);
        }
    }

    let mut ring_buf = FastRingBuffer::new();
    let mut pkt = PacketView {
        magic: 0,
        payload_len: 0,
        checksum: 0,
        client_timestamp: 0,
    };
    let mut parsed_count = 0;

    let start_time = Instant::now();

    let mut p = 0;
    while p < MEMORY_PACKETS {
        if ring_buf.remaining_capacity() < BATCH_SIZE {
            ring_buf.compact();
        }

        unsafe {
            ptr::copy_nonoverlapping(
                sample_chunk.0.as_ptr(),
                ring_buf.storage.as_mut_ptr().add(ring_buf.write_pos),
                BATCH_SIZE,
            );
        }
        ring_buf.advance_write(BATCH_SIZE);

        while ring_buf.try_parse_packet(&mut pkt) {
            parsed_count += 1;
        }

        p += BATCH_PACKETS;
    }

    let duration_sec = start_time.elapsed().as_secs_f64();
    let gbytes = (parsed_count * PACKET_SIZE) as f64 / (1024.0 * 1024.0 * 1024.0);

    println!("\n--- Rust Fully Optimized Pure Memory Parsing Benchmark ---");
    println!("Packets:         {}", parsed_count);
    println!("Duration:        {:.7} s", duration_sec);
    println!(
        "Parsing Speed:   {:.2} pkts/s ({:.2} GB/s)",
        parsed_count as f64 / duration_sec,
        gbytes / duration_sec
    );
    println!(
        "Avg per packet:  {:.2} ns",
        (duration_sec * 1e9) / parsed_count as f64
    );
}

fn main() {
    println!("=== Running Rust Fully Optimized Fast Socket & RingBuffer Benchmark ===");
    run_socket_benchmark();
    run_memory_benchmark();
}
