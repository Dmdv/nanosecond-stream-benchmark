let magic = 0xAA55AA55
let payload_len = 64
let packet_size = 76
let buffer_capacity = 65536
let socket_packets = 2_000_000
let memory_packets = 10_000_000

let get_time_ns () =
  int_of_float (Unix.gettimeofday () *. 1_000_000_000.0)

let std_sum_64 (b : bytes) (off : int) : int =
  let s = ref 0 in
  for i = 0 to 63 do
    s := !s + Char.code (Bytes.unsafe_get b (off + i))
  done;
  !s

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
      Bytes.blit rb.storage rb.read_pos rb.storage 0 unread;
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
    let m = (Int32.to_int (Bytes.get_int32_le rb.storage r)) land 0xFFFFFFFF in
    if m <> magic then begin
      rb.read_pos <- rb.read_pos + 1;
      false
    end else begin
      let sum = std_sum_64 rb.storage (r + 8) in
      let expected = (Int32.to_int (Bytes.get_int32_le rb.storage (r + 72))) land 0xFFFFFFFF in
      if sum <> expected then begin
        rb.read_pos <- rb.read_pos + 1;
        false
      end else begin
        out.client_ts <- Int64.to_int (Bytes.get_int64_le rb.storage (r + 8));
        rb.read_pos <- rb.read_pos + packet_size;
        true
      end
    end
  end

let generate_packet (dst : bytes) (off : int) (ts : int) =
  Bytes.set_int32_le dst off (Int32.of_int magic);
  Bytes.set_int32_le dst (off + 4) (Int32.of_int payload_len);
  Bytes.set_int64_le dst (off + 8) (Int64.of_int ts);
  for i = 8 to payload_len - 1 do
    Bytes.set_uint8 dst (off + 8 + i) (i land 0xFF)
  done;
  let sum = std_sum_64 dst (off + 8) in
  Bytes.set_int32_le dst (off + 72) (Int32.of_int sum)

let run_socket_benchmark () =
  let (rfd, wfd) = Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  let buf_size = 1024 * 1024 in
  Unix.setsockopt_int rfd Unix.SO_RCVBUF buf_size;
  Unix.setsockopt_int wfd Unix.SO_SNDBUF buf_size;

  let latencies = Array.make socket_packets 0 in
  let start_time = get_time_ns () in

  let sender_domain = Domain.spawn (fun () ->
    let chunk_packets = 100 in
    let chunk_size = chunk_packets * packet_size in
    let chunk_buf = Bytes.create chunk_size in
    let rec send_loop p =
      if p < socket_packets then begin
        let now = get_time_ns () in
        for i = 0 to chunk_packets - 1 do
          generate_packet chunk_buf (i * packet_size) now
        done;
        let rec write_loop written =
          if written < chunk_size then begin
            let n = Unix.write wfd chunk_buf written (chunk_size - written) in
            write_loop (written + n)
          end
        in
        write_loop 0;
        send_loop (p + chunk_packets)
      end
    in
    send_loop 0;
    Unix.close wfd
  ) in

  let rb = create_ring_buffer () in
  let total_received = ref 0 in

  while !total_received < socket_packets do
    if remaining_capacity rb < 8192 then compact rb;

    let cap = remaining_capacity rb in
    if cap > 0 then begin
      let n = Unix.read rfd rb.storage rb.write_pos cap in
      if n > 0 then rb.write_pos <- rb.write_pos + n
      else if n = 0 && available rb < packet_size then ()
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
  Unix.close rfd;

  let end_time = get_time_ns () in
  let duration_sec = float_of_int (end_time - start_time) /. 1_000_000_000.0 in
  let mbytes = (float_of_int (!total_received * packet_size)) /. (1024.0 *. 1024.0) in

  Array.sort compare latencies;
  let p50 = latencies.(!total_received * 50 / 100) in
  let p90 = latencies.(!total_received * 90 / 100) in
  let p99 = latencies.(!total_received * 99 / 100) in
  let p999 = latencies.(!total_received * 999 / 1000) in

  Printf.printf "--- OCaml 5 Standard Socket Streaming Benchmark ---\n";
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
    generate_packet sample_chunk (i * packet_size) 123456789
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

  Printf.printf "\n--- OCaml 5 Standard Pure Memory Parsing Benchmark ---\n";
  Printf.printf "Packets:         %d\n" !parsed_count;
  Printf.printf "Duration:        %.7f s\n" duration_sec;
  Printf.printf "Parsing Speed:   %.2f pkts/s (%.2f GB/s)\n"
    (float_of_int !parsed_count /. duration_sec)
    (gbytes /. duration_sec);
  Printf.printf "Avg per packet:  %.2f ns\n"
    ((duration_sec *. 1e9) /. float_of_int !parsed_count)

let () =
  Printf.printf "=== Running OCaml 5 Standard Benchmark ===\n";
  run_socket_benchmark ();
  run_memory_benchmark ()
