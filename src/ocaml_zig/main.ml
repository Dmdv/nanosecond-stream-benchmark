external get_time_ns : unit -> int = "caml_zig_get_time_ns" [@@noalloc]
external fast_sum_64 : bytes -> int -> int = "caml_zig_fast_sum_64" [@@noalloc]
external socketpair_init : unit -> int * int = "caml_zig_socketpair_init"
external sock_write : int -> bytes -> int -> int -> int = "caml_zig_sock_write" [@@noalloc]
external sock_read : int -> bytes -> int -> int -> int = "caml_zig_sock_read" [@@noalloc]
external sock_close : int -> unit = "caml_zig_sock_close" [@@noalloc]
external fast_memmove : bytes -> int -> int -> int -> unit = "caml_zig_fast_memmove" [@@noalloc]
external read_u32 : bytes -> int -> int = "caml_zig_read_u32" [@@noalloc]
external read_u64 : bytes -> int -> int = "caml_zig_read_u64" [@@noalloc]
external write_packet_header : bytes -> int -> int -> int -> int -> unit = "caml_zig_write_packet_header" [@@noalloc]
external pin_to_p_cores : int -> unit = "caml_zig_pin_to_p_cores"

let magic = 0xAA55AA55
let payload_len = 64
let packet_size = 76
let buffer_capacity = 65536
let socket_packets = 2_000_000
let memory_packets = 10_000_000

type ring_buffer = {
  storage : bytes;
  mutable read_pos : int;
  mutable write_pos : int;
}

let create_ring_buffer () = {
  storage = Bytes.create buffer_capacity;
  read_pos = 0;
  write_pos = 0;
}

let available rb = rb.write_pos - rb.read_pos
let remaining_capacity rb = buffer_capacity - rb.write_pos

let compact rb =
  if rb.read_pos > 0 then begin
    let unread = rb.write_pos - rb.read_pos in
    if unread > 0 then
      fast_memmove rb.storage 0 rb.read_pos unread;
    rb.read_pos <- 0;
    rb.write_pos <- unread
  end

type parsed_packet = {
  mutable client_ts : int;
}

let parsed_pkt = { client_ts = 0 }

let try_parse_packet rb out =
  let avail = rb.write_pos - rb.read_pos in
  if avail < packet_size then false
  else begin
    let r = rb.read_pos in
    let m = read_u32 rb.storage r in
    if m <> magic then begin
      rb.read_pos <- rb.read_pos + 1;
      false
    end else begin
      let sum = fast_sum_64 rb.storage (r + 8) in
      let expected = read_u32 rb.storage (r + 72) in
      if sum <> expected then begin
        rb.read_pos <- rb.read_pos + 1;
        false
      end else begin
        out.client_ts <- read_u64 rb.storage (r + 8);
        rb.read_pos <- rb.read_pos + packet_size;
        true
      end
    end
  end

let run_socket_benchmark () =
  pin_to_p_cores 1;
  let (rfd, wfd) = socketpair_init () in
  let latencies = Array.make socket_packets 0 in

  let start_time = get_time_ns () in

  let sender_domain = Domain.spawn (fun () ->
    pin_to_p_cores 1;
    let chunk_packets = 100 in
    let chunk_size = chunk_packets * packet_size in
    let chunk_buf = Bytes.create chunk_size in
    let rec send_loop p =
      if p < socket_packets then begin
        let now = get_time_ns () in
        for i = 0 to chunk_packets - 1 do
          write_packet_header chunk_buf (i * packet_size) magic payload_len now
        done;
        let rec write_loop written =
          if written < chunk_size then begin
            let n = sock_write wfd chunk_buf written (chunk_size - written) in
            if n > 0 then write_loop (written + n)
            else write_loop written
          end
        in
        write_loop 0;
        send_loop (p + chunk_packets)
      end
    in
    send_loop 0;
    sock_close wfd
  ) in

  let rb = create_ring_buffer () in
  let total_received = ref 0 in

  while !total_received < socket_packets do
    if remaining_capacity rb < 8192 then compact rb;

    let cap = remaining_capacity rb in
    if cap > 0 then begin
      let n = sock_read rfd rb.storage rb.write_pos cap in
      if n > 0 then rb.write_pos <- rb.write_pos + n
      else if n <= 0 && available rb < packet_size then ()
    end;

    let now = get_time_ns () in
    let rec drain () =
      if !total_received < socket_packets && try_parse_packet rb parsed_pkt then begin
        let lat = if now >= parsed_pkt.client_ts then now - parsed_pkt.client_ts else 0 in
        latencies.(!total_received) <- lat;
        total_received := !total_received + 1;
        drain ()
      end
    in
    drain ()
  done;

  Domain.join sender_domain;
  sock_close rfd;

  let end_time = get_time_ns () in
  let duration_sec = float_of_int (end_time - start_time) /. 1_000_000_000.0 in
  let mbytes = (float_of_int (!total_received * packet_size)) /. (1024.0 *. 1024.0) in

  Array.sort compare latencies;
  let p50 = latencies.(!total_received * 50 / 100) in
  let p90 = latencies.(!total_received * 90 / 100) in
  let p99 = latencies.(!total_received * 99 / 100) in
  let p999 = latencies.(!total_received * 999 / 1000) in

  Printf.printf "--- OCaml 5 + Zig FFI (@Vector SIMD) Socket Streaming Benchmark ---\n";
  Printf.printf "Packets:         %d / %d\n" !total_received socket_packets;
  Printf.printf "Duration:        %.7f s\n" duration_sec;
  Printf.printf "Throughput:      %.2f pkts/s (%.2f MB/s)\n"
    (float_of_int !total_received /. duration_sec)
    (mbytes /. duration_sec);
  Printf.printf "Latency p50:     %d ns\n" p50;
  Printf.printf "Latency p90:     %d ns\n" p90;
  Printf.printf "Latency p99:     %d ns\n" p99;
  Printf.printf "Latency p99.9:   %d ns\n" p999

let run_memory_benchmark () =
  let batch_packets = 100 in
  let batch_size = batch_packets * packet_size in
  let sample_chunk = Bytes.create batch_size in
  for i = 0 to batch_packets - 1 do
    write_packet_header sample_chunk (i * packet_size) magic payload_len 123456789
  done;

  let rb = create_ring_buffer () in
  let parsed_count = ref 0 in

  let start_time = get_time_ns () in

  let p = ref 0 in
  while !p < memory_packets do
    if remaining_capacity rb < batch_size then compact rb;

    Bytes.blit sample_chunk 0 rb.storage rb.write_pos batch_size;
    rb.write_pos <- rb.write_pos + batch_size;

    let rec drain () =
      if !parsed_count < memory_packets && try_parse_packet rb parsed_pkt then begin
        parsed_count := !parsed_count + 1;
        drain ()
      end
    in
    drain ();
    p := !p + batch_packets
  done;

  let end_time = get_time_ns () in
  let duration_sec = float_of_int (end_time - start_time) /. 1_000_000_000.0 in
  let gbytes = (float_of_int (!parsed_count * packet_size)) /. (1024.0 *. 1024.0 *. 1024.0) in

  Printf.printf "\n--- OCaml 5 + Zig FFI (@Vector SIMD) Pure Memory Parsing Benchmark ---\n";
  Printf.printf "Packets:         %d\n" !parsed_count;
  Printf.printf "Duration:        %.7f s\n" duration_sec;
  Printf.printf "Parsing Speed:   %.2f pkts/s (%.2f GB/s)\n"
    (float_of_int !parsed_count /. duration_sec)
    (gbytes /. duration_sec);
  Printf.printf "Avg per packet:  %.2f ns\n"
    ((duration_sec *. 1e9) /. float_of_int !parsed_count)

let () =
  Printf.printf "=== Running OCaml 5 + Zig FFI Benchmark ===\n";
  run_socket_benchmark ();
  run_memory_benchmark ()
