// Functional command-to-pixel RTL core. The initial implementation serializes
// tile transfers; it is the actual circuit simulated by Verilator and synthesized.
// External SDRAM is accessed only through nano_sdram_service's physical pins.
module nano_gpu_core #(
    parameter integer POWERUP_CYCLES = 10080,
    parameter integer REFRESH_INTERVAL = 1575,
    parameter integer SDRAM_CAS_LATENCY = 3,
    parameter integer SDRAM_T_RP = 3,
    parameter integer SDRAM_T_RCD = 3,
    parameter integer SDRAM_T_RFC = 9,
    parameter integer SDRAM_T_MRD = 3,
    parameter integer SDRAM_T_WR = 3,
    parameter integer SDRAM_T_RAS = 6,
    parameter integer SDRAM_T_RC = 9,
    parameter integer SDRAM_READ_TO_WRITE = 2,
    parameter integer SDRAM_WRITE_TO_READ = 2,
    parameter integer CORE_HZ = 100800000,
    parameter integer HOST_DIVIDER_METADATA = 4,
    parameter integer PIXEL_DIVIDER = 4,
    parameter integer EXTERNAL_PIXEL_TICK = 0
)(
    input wire clk, input wire reset, input wire host_clk, input wire abort_request,
    input wire pixel_advance,
    input wire host_wr_valid, input wire [7:0] host_wr_data,
    output wire host_wr_ready, output wire host_wr_ready_base,
    input wire host_rd_req, input wire [6:0] host_reg_addr,
    output wire [7:0] host_rd_data, output wire host_rd_valid,
    input wire [31:0] sd_dq_in,
    output wire sd_clk, output wire sd_cke, output wire sd_cs_n,
    output wire sd_ras_n, output wire sd_cas_n, output wire sd_we_n,
    output wire [1:0] sd_ba, output wire [10:0] sd_addr,
    output wire [31:0] sd_dq_out, output wire sd_dq_oe, output wire [3:0] sd_dqm,
    output wire [15:0] video_rgb565, output wire video_hsync,
    output wire video_vsync, output wire video_de,
    output wire [9:0] video_x, output wire [8:0] video_y,
    output reg video_pixel_ce,
    output wire busy, output wire ready, output wire fault,
    output reg [7:0] fault_code
);
    localparam [22:0] COLOR_BYTES=23'd614400, DEPTH_BASE=23'h12c000,
        HEAP_BASE=23'h258000;
    localparam [31:0] MEMORY_BYTES=32'h00800000;
    localparam [7:0] S_BOOT_WAIT=0, S_BOOT_CMD=1, S_BOOT_DATA=2, S_BOOT_DONE=3,
        S_IDLE=4, S_CAPTURE_REQ=5, S_CAPTURE_WAIT=6, S_EXECUTE=7,
        S_UPLOAD_PREP=8, S_UPLOAD_CMD=9, S_UPLOAD_NEXT=10,
        S_UPLOAD_EMIT=11, S_UPLOAD_WORD=12, S_UPLOAD_DONE=13,
        S_DESC_CMD=14, S_DESC_DATA=15, S_DESC_DONE=16,
        S_ENTRY_CMD=17, S_ENTRY_DATA=18, S_ENTRY_DONE=19,
        S_TILE_INIT=20, S_LOAD_CMD=21, S_LOAD_DATA=22, S_LOAD_DONE=23,
        S_PASS_DRAIN=24, S_REF_BUFFER=25,
        S_REF_CMD=28, S_REF_DATA=29, S_REF_DONE=30,
        S_RECORD_CMD=31, S_RECORD_DATA=32, S_RECORD_DONE=33,
        S_DRAW_START=34, S_DRAW_WAIT=35,
        S_STORE_CMD=36,
        S_REPLY=44, S_REPLY_RAM_REQ=45, S_REPLY_RAM_WAIT=46,
        S_READ_CMD=47, S_READ_DATA=48, S_READ_BYTES=49, S_READ_DONE=50,
        S_COPY_VALIDATE=51, S_COPY_INIT_ADDR=52,
        S_COPY_READ_CMD=53, S_COPY_READ_DATA=54, S_COPY_READ_DONE=55,
        S_COPY_PREFETCH=56, S_COPY_FLUSH=57, S_COPY_WRITE_CMD=58,
        S_COPY_WRITE_DATA=59, S_COPY_WRITE_DONE=60,
        S_FAULT=61, S_RECOVER=62,
        S_UPLOAD_STAGE_LOW=63, S_UPLOAD_STAGE_HIGH=64,
        S_UPLOAD_RAM_LOW=65, S_UPLOAD_RAM_HIGH=66,
        S_UPLOAD_STAGE_MASK=71, S_UPLOAD_RAM_MASK=72,
        S_UPLOAD_HEADER_REQ=73, S_UPLOAD_HEADER_WAIT=74,
        S_UPLOAD_CODE=75, S_UPLOAD_CODE_REQ=76, S_UPLOAD_CODE_WAIT=77,
        S_COPY_INIT_PREP=78, S_SETUP=79;
    // The executor (state) runs commands; a DRAW_PASS hands its tiles to a
    // second controller (pstate) and retires. While that pass runs, only a
    // WRITE_HEAP marked "during a pass" and one PRESENT execute; everything
    // else, and the swap, waits for it. completed_sequence holds at the last
    // command before the pass until it ends.
    reg [7:0] state /*verilator public_flat_rd*/;
    reg [7:0] pstate; reg [4:0] pbeat;
    wire pass_busy=pstate!=S_IDLE;
    reg [31:0] retired_sequence;
    reg upload_overlap, present_id;
    reg initialized, front_id, sealed, depth_valid, pass_active, copy_active;
    // Overlapped PRESENT. The command is accepted at once and its target
    // sealed; the swap still happens at vertical blank. Meanwhile only
    // WRITE_HEAP commands execute; every other command waits for the swap
    // and for the PRESENT reply, which is sent when the executor is next idle
    // so replies stay in command order. reply_token holds the PRESENT token
    // until then (no reply is started while the swap is pending).
    reg present_wait, present_reply_due, present_reply;
    reg [31:0] present_sequence;
    reg [1:0] color_valid;
    reg [31:0] epoch, completed_sequence, fence_token, present_token;
    // 48 physical bits span >64 days at the board clock; the wire slot is u64.
    reg [47:0] cycle_counter;
    localparam integer PIXEL_PHASE_BITS = $clog2(PIXEL_DIVIDER);
    reg [PIXEL_PHASE_BITS-1:0] pixel_phase;
    wire pixel_tick = EXTERNAL_PIXEL_TICK ? pixel_advance : &pixel_phase;
    reg abort_sync1, abort_sync2, abort_previous, abort_pending, fault_pending;
    reg foreground_quiet;
    reg renderer_reset, host_abort;
    // A second copy of renderer_reset for the texture cache, which sits far
    // from the controller; syn_preserve keeps synthesis from merging the two,
    // so placement can put each near its loads (board core timing).
    reg texture_reset /* synthesis syn_preserve=1 */;
    reg [5:0] pending_memory;

    wire [5:0] mem_cmd_ready, mem_w_ready, mem_r_valid, mem_r_last, mem_done, mem_error;
    wire [191:0] mem_r_data;
    reg [5:0] mem_cmd_valid, mem_cmd_write, mem_w_valid, mem_r_ready;
    // Tile stores (client 3) do not wait for each burst: the SDRAM service
    // releases its command slot early, so the next row's burst is requested
    // while the previous one finishes. At most two client-3 transactions are
    // in flight; this count replaces its single pending_memory bit. A tile
    // LOAD waits for it to reach zero, so mem_done[3] in S_LOAD_DONE is the
    // load's own, and a pass completes only after its stores (S_PASS_DRAIN).
    reg [1:0] mem3_outstanding;
    wire [1:0] mem3_next = mem3_outstanding + {1'b0, mem_cmd_valid[3] && mem_cmd_ready[3]} -
        {1'b0, mem_done[3]};
    // COPY keeps one read at a time but can have writes in both slots.
    // Count the physical completions, including after payload acceptance.
    reg [1:0] mem5_outstanding;
    wire [1:0] mem5_next = mem5_outstanding + {1'b0, mem_cmd_valid[5] && mem_cmd_ready[5]} -
        {1'b0, mem_done[5]};
    reg [137:0] mem_cmd_addr;
    reg [29:0] mem_cmd_words;
    reg [191:0] mem_w_data;
    reg [23:0] mem_w_strb;
    wire memory_initialized;
    // Recovery first registers that all foreground command ports are quiet.
    // A transaction accepted on that entry edge is recorded by pending_memory
    // before a later edge may reset its client. This keeps the SDRAM arbiter's
    // combinational ready path out of the controller's recovery decision.

    wire host_cmd_valid, payload_valid, response_ready, host_recovering;
    wire [15:0] host_cmd_opcode;
    wire [31:0] host_cmd_sequence;
    wire [10:0] host_cmd_length;
    wire [7:0] payload_data, host_fault;
    wire abort_arrived=abort_sync2&&!abort_previous;
    wire runtime_fault=!abort_pending&&state!=S_RECOVER&&!host_abort&&
        ((|mem_error)||host_fault!=0||tile_fault||tex_fault);
    assign ready = initialized && !host_recovering;
    assign fault = fault_pending || state == S_FAULT;
    // A PRESENT waiting for its swap or reply keeps the core busy, as before.
    assign busy = !ready || state != S_IDLE || pass_busy || host_cmd_valid || present_wait || present_reply_due;
    reg host_cmd_pop, payload_req, response_valid;
    reg [9:0] payload_offset;
    reg [7:0] response_data;
    reg [511:0] status_snapshot, capabilities;
    // Native packet metadata stays immutable at the queue head until the
    // command retires and cmd_pop is consumed. No duplicate header FF bank is
    // needed; recovery abandons the command before flushing its lease.
    wire [15:0] opcode = host_cmd_opcode;
    wire [31:0] command_sequence = host_cmd_sequence;
    wire [10:0] payload_length = host_cmd_length;
    // The native host packet bank retains the complete payload until command
    // retirement. Decode one u32 at a time instead of copying a 56-byte prefix.
    reg [31:0] packet_word;
    wire [31:0] capture_word_data = {payload_data,packet_word[31:8]};
    reg capture_invalid, copy_command_invalid;
    reg [5:0] capture_index, capture_length;

    wire scan_cmd_valid, scan_cmd_write, scan_r_ready;
    wire [22:0] scan_cmd_addr;
    wire [4:0] scan_cmd_words;
    wire [31:0] scanout_underflows;
    wire vblank_pulse;
    wire tex_cmd_valid, tex_cmd_write, tex_w_valid, tex_r_ready;
    wire [22:0] tex_cmd_addr;
    wire [4:0] tex_cmd_words;
    wire [31:0] tex_w_data;
    wire [3:0] tex_w_strb;
    wire tex_cfg_valid, tex_cfg_ready, tex_cfg_repeat_u, tex_cfg_repeat_v;
    wire [22:0] tex_cfg_base, tex_cfg_pitch;
    wire [10:0] tex_cfg_width, tex_cfg_height;
    wire tex_req_valid, tex_req_ready, tex_rsp_valid, tex_rsp_ready, tex_fault;
    wire signed [31:0] tex_req_x, tex_req_y;
    wire [5:0] tex_req_tag, tex_rsp_tag;
    wire [15:0] tex_rsp_texel;
    reg tex_flush;

    reg tile_cmd_valid, tile_pix_re, tile_pix_write_pair;
    reg [1:0] tile_pix_we; // {depth, color}
    reg last_reference;
    // Compact record reader and triangle setup (nano_record_setup).
    reg [4:0] record_words;                  // still to request
    reg reference_reserved;                  // a reserved bit was set
    reg record_begin, setup_next;
    wire [4:0] record_burst=record_words>5'd16 ? 5'd16 : record_words;
    wire setup_finished, setup_draw, setup_bad, setup_more;
    wire [1:0] draw_kind, draw_depth_func;
    wire draw_textured, draw_corner_colors, draw_color_write, draw_depth_test, draw_depth_write, draw_key_enable;
    wire [23:0] draw_color, draw_constant_depth;
    wire [15:0] draw_key_color, draw_pitch;
    wire [20:0] draw_texture_base;
    wire [3:0] draw_texture_width, draw_texture_height;
    wire draw_pitch_given, draw_repeat_u, draw_repeat_v, draw_adds_color;
    wire [1:0] draw_blend; wire [4:0] draw_opacity; wire [23:0] draw_added_color;
    wire [9:0] draw_x0, draw_y0; wire [10:0] draw_x1, draw_y1;
    wire [4:0] draw_span_x, draw_span_y;
    wire [9:0] draw_source_x, draw_first_x, draw_second_x;
    wire [8:0] draw_source_y, draw_first_y, draw_second_y;
    wire [44:0] draw_edge_a, draw_edge_b;
    wire draw_edge_we, draw_plane_we;
    wire [1:0] draw_edge_index, draw_plane_slot;
    wire [2:0] draw_plane_index;
    wire [29:0] draw_edge_value;
    wire [53:0] draw_plane_value;
    wire tile_cmd_ready, tile_busy, tile_done, tile_fault, tile_pix_rvalid;
    reg [9:0] tile_pix_addr, tile_pix_raddr;
    reg [31:0] tile_pix_color;
    reg [23:0] tile_pix_depth;
    wire [31:0] tile_pix_rcolor;
    wire [23:0] tile_pix_rdepth;

    reg descriptor_invalid;
    reg target_id, clear_color_enable, clear_depth_enable, depth_discard;
    // Load-flag bit 3: tiles without references keep their SDRAM contents
    // (no clear, load or store). depth_keep is the depth validity at pass
    // start, which untouched tiles retain.
    reg skip_empty, depth_keep;
    reg [15:0] clear_color;
    reg [23:0] clear_depth;
    reg [22:0] table_address, list_address, record_address;
    reg [20:0] reference_count, reference_index, references_seen;
    wire [20:0] next_reference_index=reference_index+21'd1;
    wire next_reference_is_last=next_reference_index==reference_count;
    wire reference_window_end=reference_index[3:0]==4'd15;
    // A one- or two-reference list keeps individual reads. The small
    // saving from a two-word window can be lost to memory contention.
    wire batch_references=(|reference_count[20:2])||(&reference_count[1:0]);
    // Each batched request starts on a 16-reference boundary in the list.
    // A different upper count means at least 16 remain. Otherwise the
    // final request is bounded by the validated count's low nibble.
    wire [4:0] reference_words=(reference_count[20:4]!=reference_index[20:4]) ?
        5'd16 : {1'b0,reference_count[3:0]};
    wire reference_from_buffer=pstate==S_REF_BUFFER;
    wire reference_active_word=(pstate==S_REF_DATA&&mem_r_valid[2]&&pbeat==0)||reference_from_buffer;
    wire prefetch_reference=batch_references&&!reference_window_end&&
        (reference_from_buffer ? !next_reference_is_last : mem_done[2]&&!last_reference);
    reg [4:0] tile_x_index;
    reg [3:0] tile_y_index;
    wire [9:0] tile_origin_x = {tile_x_index,5'b0};
    wire [8:0] tile_origin_y = {tile_y_index,5'b0};
    reg [8:0] tile_index;
    reg [8:0] clear_pair_index;
    reg [4:0] beat;
    reg [4:0] row;
    // Tile attachment transfers walk rows; each row moves one 16-word
    // color request and one aligned 32-word depth request as enabled.
    // A constant store writes clear values for a tile without draws and
    // never reads tile RAM. A color word moves both RGB565 pixels together.
    reg transfer_depth;
    reg xfer_color, xfer_depth, store_constant;
    wire xfer_last = row==31 && (transfer_depth || !xfer_depth);
    // Two tile attachment sets (nano_tile_renderer draw_set). The executor
    // draws the next tile in draw_set while the store engine below writes the
    // finished one back from the other set. After a tile with draws, every
    // cleared attachment of its set holds its clear value again
    // (tile_ram_clear), so later tiles on that set skip TILE_INIT.
    reg draw_set;
    reg [1:0] tile_ram_clear;
    // Store engine: the former STORE states, with their own counters, so a
    // tile's write-back overlaps the next tile's entry, clear and draws. It
    // owns SDRAM client 3 while busy; a tile LOAD waits for it. Each color
    // pair or depth pixel it reads is rewritten with its clear value on the
    // next edge: depth when read for its own store, or with color when depth
    // is discarded. A constant store writes clear values without tile RAM.
    localparam [1:0] ST_IDLE=0, ST_CMD=1, ST_PREFETCH=2, ST_WORD=3;
    reg [1:0] st_state;
    reg st_set, st_constant, st_transfer_depth, st_xfer_color, st_xfer_depth;
    reg [4:0] st_row, st_beat, st_tile_x;
    reg [3:0] st_tile_y;
    reg st_clear_valid, st_clear_pair;
    reg [1:0] st_clear_we;
    reg [9:0] st_clear_addr;
    reg st_re;
    reg [9:0] st_raddr;
    wire [31:0] st_rcolor;
    wire [23:0] st_rdepth;
    wire st_busy = st_state != ST_IDLE;
    wire st_clear_color = !st_transfer_depth && clear_color_enable;
    wire st_clear_depth = clear_depth_enable && (st_transfer_depth || depth_discard);
    wire st_xfer_last = st_row==31 && (st_transfer_depth || !st_xfer_depth);
    wire st_row_word_last = st_beat=={st_transfer_depth,4'hf};
    wire [9:0] st_pixel_address = {st_row,st_transfer_depth ? st_beat : {st_beat[3:0],1'b0}};
    wire row_depth_request = (transfer_depth && pstate==S_LOAD_CMD) ||
        (st_transfer_depth && st_state==ST_CMD);
    reg [31:0] packed_word;
    reg [22:0] boot_address;

    reg [22:0] upload_address;
    reg [10:0] upload_length, upload_cursor;
    reg [6:0] upload_chunk, upload_fill;
    reg [1:0] upload_prefix;
    reg [4:0] upload_words;
    // Sole upload representation: one descriptor byte for four little-endian
    // words, then zero/signed8/signed16/raw32 payloads. The command capture
    // register packet_word becomes the decoded-word shift register. Uploads
    // reuse read_cursor as the encoded-body cursor, read_lane as the decoded
    // byte index and capture_index as the literal-byte counter; those clients
    // cannot execute concurrently. No second word buffer or decoder instance.
    reg [7:0] upload_descriptor;
    wire [1:0] upload_code = upload_descriptor[1:0];
    wire [1:0] upload_literal_last = upload_code==3 ? 2'd3 :
        (upload_code==2 ? 2'd1 : 2'd0);
    wire [3:0] upload_group_offset = upload_cursor[3:0] + upload_fill[3:0];
    reg [3:0] packed_mask;
    wire [22:0] upload_current = upload_address + {12'd0,upload_cursor};
    wire [10:0] upload_remaining = upload_length - upload_cursor;
    wire [6:0] upload_room = 7'd64 - {5'd0,upload_current[1:0]};
    wire [6:0] upload_next_chunk = upload_remaining > {4'd0,upload_room} ?
        upload_room : upload_remaining[6:0];
    wire [6:0] upload_rounded_bytes = {5'd0,upload_current[1:0]} + upload_next_chunk + 7'd3;
    wire [1:0] upload_lane = (upload_prefix + upload_fill) & 2'b11;
    // Finish fetching a bounded host chunk before reserving the shared SDRAM
    // service. Slow byte reads must never hold its sole transaction owner and
    // starve the independent display FIFO. One native bank stores the sixteen
    // u32 payload words as pairs of u16. Their four-bit masks occupy unused
    // native words32..47, avoiding a duplicated64-bit register/mux bank.
    reg upload_ram_we, upload_ram_re;
    reg [9:0] upload_ram_waddr, upload_ram_raddr;
    reg [15:0] upload_ram_wdata;
    wire [15:0] upload_ram_rdata;

    reg [22:0] read_address;
    reg [9:0] read_length, read_cursor;
    reg [22:0] read_next_address;
    reg [7:0] read_words_remaining;
    reg [4:0] read_burst_words;
    reg [31:0] read_word_hold;
    reg [1:0] read_lane;
    // The upload path also reuses read_length for the encoded body extent.
    // Literal sign extension is generated one emitted byte at a time, keeping
    // the shared 32-bit capture register on its existing shift datapath.
    wire upload_encoded_available = read_cursor < read_length;
    wire upload_final_byte = upload_remaining == {4'd0,upload_fill} + 11'd1;
    wire [7:0] upload_decoded_byte = upload_code==0 ? 8'd0 :
        upload_code==1 ? (read_lane==0 ? packet_word[31:24] : {8{packet_word[31]}}) :
        upload_code==2 ? (read_lane==0 ? packet_word[23:16] :
            (read_lane==1 ? packet_word[31:24] : {8{packet_word[31]}})) : packet_word[7:0];
    // Full request bounds are checked before these narrowed transfer counters
    // are used. A read of 1..512 bytes spans at most 129 aligned u32 words.
    wire [9:0] read_initial_rounded = read_length + {8'd0,read_address[1:0]} + 10'd3;
    wire [7:0] read_initial_words = read_initial_rounded[9:2];
    wire [7:0] read_words_after_burst = read_words_remaining - {3'd0,read_burst_words};
    reg read_first, read_done_hold;
    reg [10:0] reply_index, reply_length;
    reg [31:0] reply_token;
    reg reply_caps;
    reg [47:0] reply_cycle_snapshot;
    reg [31:0] reply_underflow_snapshot;
    reg [7:0] reply_flags_snapshot, reply_host_fault_snapshot;
    reg reply_has_snapshot, reply_has_readback;
    wire [10:0] reply_payload_bytes = reply_length - 11'd16;
    reg [7:0] reply_data_hold;
    reg reply_ram_we, reply_ram_re;
    reg [9:0] reply_ram_waddr, reply_ram_raddr;
    reg [15:0] reply_ram_wdata;
    wire [15:0] reply_ram_rdata;

    reg copy_source_kind, copy_source_id, copy_target_id;
    reg copy_reverse;
    reg copy_previous_valid;
    reg [22:0] copy_base, copy_pitch;
    reg [10:0] copy_image_width, copy_image_height;
    reg [22:0] copy_source_row, copy_destination_row;
    // The host clips. Capture keeps the low bits of each coordinate and size
    // and flags any value too large for them; a nonempty copy must then lie
    // entirely inside its source and the 640x480 destination (fault 4).
    // Zero-area copies remain no-ops, whatever their coordinates.
    reg copy_range_bad, copy_empty;
    reg [10:0] copy_count_x, copy_count_y, copy_row_number;
    reg [10:0] copy_address_steps;
    // Row walker: base + steps*pitch. A heap source walks its full height to
    // check the extent and latches the first copied row on the way.
    reg [23:0] copy_extent_address;
    // Burst row copy. Each row is read as whole 32-bit source words in bursts
    // of up to 16, realigned on arrival into destination-aligned words held
    // in one 512x32 native row RAM, then written back in bursts of up to 16
    // with per-word half strobes. The whole row is read before any of it is
    // written, so a same-row overlap cannot read already-written pixels.
    reg [9:0] copy_word, copy_burst_end, copy_comp;
    reg [31:0] copy_prev;
    reg copy_ram_we, copy_ram_re;
    reg [8:0] copy_ram_waddr, copy_ram_raddr;
    reg [31:0] copy_ram_wdata;
    wire [31:0] copy_ram_rdata;
    wire copy_src_off = copy_source_row[1], copy_dst_off = copy_destination_row[1];
    // A one-pixel source/destination phase difference pairs each source
    // word's low half with the previous word's high half.
    wire copy_shifted = copy_src_off != copy_dst_off;
    wire [11:0] copy_src_span = {1'b0,copy_count_x} + {11'd0,copy_src_off} + 12'd1;
    wire [11:0] copy_dst_span = {1'b0,copy_count_x} + {11'd0,copy_dst_off} + 12'd1;
    wire [9:0] copy_src_words = copy_src_span[10:1];
    wire [9:0] copy_dst_words = copy_dst_span[10:1];
    wire [9:0] copy_read_left = copy_src_words - copy_word;
    wire [9:0] copy_write_left = copy_dst_words - copy_word;
    wire [4:0] copy_read_burst = copy_read_left > 10'd16 ? 5'd16 : copy_read_left[4:0];
    wire [4:0] copy_write_burst = copy_write_left > 10'd16 ? 5'd16 : copy_write_left[4:0];
    wire [31:0] copy_read_word = mem_r_data[5*32 +:32];
    wire [31:0] copy_composed = copy_shifted ? {copy_read_word[15:0],copy_prev[31:16]} : copy_read_word;
    // With source phase 1 and destination phase 0, the first source word only
    // supplies the high half for destination word zero.
    wire copy_skip_compose = copy_src_off && !copy_dst_off && copy_word==0;
    // Destination word w holds row pixels 2w-dst_off (low) and +1 (high).
    // The 12-bit wrap of -1 for word zero falls outside the row by compare.
    wire [11:0] copy_low_pixel = {1'b0,copy_word,1'b0} - {11'd0,copy_dst_off};
    wire copy_low_valid = copy_low_pixel < {1'b0,copy_count_x};
    wire copy_high_valid = (copy_low_pixel + 12'd1) < {1'b0,copy_count_x};

    // Origins and sizes as captured; copy_range_bad covers any value that
    // does not fit these widths.
    reg [10:0] copy_first_source_x, copy_first_source_y;
    reg [9:0] copy_first_destination_x;
    reg [8:0] copy_first_destination_y;
    wire [11:0] copy_source_end_x = {1'b0,copy_first_source_x} + {1'b0,copy_count_x};
    wire [11:0] copy_source_end_y = {1'b0,copy_first_source_y} + {1'b0,copy_count_y};
    wire [11:0] copy_destination_end_x = {2'b0,copy_first_destination_x} + {1'b0,copy_count_x};
    wire [11:0] copy_destination_end_y = {3'b0,copy_first_destination_y} + {1'b0,copy_count_y};
    wire copy_outside = copy_range_bad ||
        copy_source_end_x > {1'b0,copy_image_width} || copy_source_end_y > {1'b0,copy_image_height} ||
        copy_destination_end_x > 12'd640 || copy_destination_end_y > 12'd480;
    wire [10:0] copy_source_start_y = copy_first_source_y + copy_row_number;
    // A heap source walks its whole height (extent check); a framebuffer
    // source stops at the first copied row.
    wire [10:0] copy_walk_limit = copy_source_kind ? copy_image_height : copy_source_start_y;
    wire copy_should_reverse = !copy_source_kind && copy_source_id==copy_target_id &&
        {2'd0,copy_first_destination_y}>copy_first_source_y;
    wire [8:0] copy_last_destination_y = copy_first_destination_y + copy_count_y - 11'd1;
    wire [8:0] copy_destination_start_y = copy_should_reverse ? copy_last_destination_y : copy_first_destination_y;
    // S_COPY_INIT_PREP registers the direction and starting destination row,
    // so the overlap compare/row select and the y*640+x address arithmetic
    // fall in separate core periods.
    reg [8:0] copy_destination_start_y_r;
    wire [18:0] copy_destination_start_pixel = global_pixel(copy_first_destination_x,copy_destination_start_y_r);
    wire [21:0] pass_reference_total = {1'b0,references_seen} + {1'b0,reference_count};

    integer i;
    function automatic [22:0] color_base(input id);
        color_base = id ? COLOR_BYTES : 23'd0;
    endfunction
    function automatic [22:0] global_pixel(input [9:0] x, input [8:0] y);
        global_pixel = ({14'd0,y} << 9) + ({14'd0,y} << 7) + {13'd0,x};
    endfunction
    function automatic valid_heap(input [31:0] address, input [32:0] length, input aligned);
        // Any accepted range starts above zero, so neither its address nor its
        // length can reach 8 MiB. Reject high bits before the 24-bit sum: two
        // 23-bit operands cannot overflow this checked addition.
        valid_heap = !(|address[31:23]) && address[22:0] >= HEAP_BASE && !(|length[32:23]) &&
                     {1'b0,address[22:0]}+{1'b0,length[22:0]} <= 24'h800000 &&
                     (!aligned || address[1:0] == 0);
    endfunction
    function automatic [7:0] reply_snapshot_byte(input [5:0] index);
        reg [511:0] held_status;
        begin
            // Ordered query execution blocks all foreground state changes.
            // Capture the independently advancing counters and status flags;
            // the remaining fields are stable until this reply retires.
            // Abort/fault abandons an incomplete reply before reusing state.
            held_status=status_snapshot;
            held_status[8 +:8]=reply_flags_snapshot;
            held_status[128 +:64]=reply_cycle_snapshot;
            held_status[192 +:64]={32'd0,reply_underflow_snapshot};
            held_status[448 +:8]=reply_host_fault_snapshot;
            // Serialize each source independently before selecting eight bits;
            // immutable capabilities never need a duplicated snapshot bank.
            if(reply_caps) reply_snapshot_byte=capabilities[{index,3'b0} +:8];
            else reply_snapshot_byte=held_status[{index,3'b0} +:8];
        end
    endfunction
    function automatic [7:0] reply_byte(input [10:0] index);
        reg [31:0] word_value;
        begin
            word_value=0;
            if (index<4) word_value=32'h5550474e;
            else if(index<8) word_value={(present_reply ? 16'd7 : opcode)|16'h8000,8'd4,8'd0};
            else if(index<12) word_value={21'd0,reply_payload_bytes};
            else if(index<16) word_value=present_reply ? present_sequence : command_sequence;
            else if(index<20) word_value=epoch;
            else if(index<24) word_value=0;
            else if(index<28) word_value=reply_token;
            else if(reply_has_readback && index<32) word_value=read_address;
            else if(reply_has_readback && index<36) word_value={22'd0,read_length};
            if(reply_has_snapshot && index>=28 && index<92)
                reply_byte=reply_snapshot_byte(index-11'd28);
            else reply_byte=word_value[(index[1:0])*8 +:8];
        end
    endfunction
    task automatic complete_command;
        begin
            retired_sequence<=command_sequence;
            host_cmd_pop<=1;
            state<=S_IDLE;
        end
    endtask
    task automatic raise_fault(input [7:0] code);
        begin
            if(!fault_pending) fault_code<=code;
            fault_pending<=1;
            if(pass_active) begin color_valid[target_id]<=0; depth_valid<=0; end
            if(copy_active) color_valid[copy_target_id]<=0;
            sealed<=0; present_wait<=0; present_reply_due<=0;
        end
    endtask
    task automatic start_reply(input [31:0] token, input snapshot, input readback);
        begin
            reply_token<=token; reply_has_snapshot<=snapshot; reply_has_readback<=readback;
            reply_length<=readback ? 11'd36+{1'b0,read_length} : (snapshot ? 11'd92 : 11'd28);
            reply_index<=0; state<=S_REPLY;
        end
    endtask
    // After a reference draws (or setup rejects it), fetch the next one or
    // store the tile.
    task automatic finish_reference;
        begin
            if(last_reference) begin
                row<=0; pbeat<=0; transfer_depth<=0; store_constant<=0;
                xfer_color<=1; xfer_depth<=!depth_discard; pstate<=S_STORE_CMD;
            end
            else begin
                reference_index<=next_reference_index;
                pstate<=batch_references&&!reference_window_end ? S_REF_BUFFER : S_REF_CMD;
            end
        end
    endtask
    // Advance to the next enabled burst of a tile attachment transfer.
    task automatic next_transfer;
        begin
            if(!transfer_depth && xfer_depth) transfer_depth<=1;
            else begin row<=row+1; transfer_depth<=!xfer_color; end
        end
    endtask
    task automatic next_tile;
        begin
            // The pass completes once its last tile stores have reached SDRAM.
            if(tile_index==299) pstate<=S_PASS_DRAIN;
            else begin
                tile_index<=tile_index+1;
                if(tile_x_index==19) begin tile_x_index<=0; tile_y_index<=tile_y_index+1; end
                else tile_x_index<=tile_x_index+1;
                pstate<=S_ENTRY_CMD;
            end
        end
    endtask

    always @* begin
        status_snapshot=0; capabilities=0;
        status_snapshot[8 +:8]={4'b0,fault,sealed,busy,ready};
        status_snapshot[16 +:32]=epoch; status_snapshot[48 +:32]=completed_sequence;
        status_snapshot[80 +:32]=fence_token; status_snapshot[112 +:8]={7'd0,front_id};
        status_snapshot[120 +:8]={5'd0,depth_valid,color_valid};
        status_snapshot[128 +:64]=cycle_counter;
        status_snapshot[192 +:64]={32'd0,scanout_underflows};
        status_snapshot[256 +:32]={24'd0,fault_code};
        status_snapshot[288 +:32]=present_token;
        status_snapshot[448 +:8]=host_fault;
        capabilities[0 +:32]=32'h20080400;
        capabilities[32 +:32]=MEMORY_BYTES;
        capabilities[64 +:32]={9'd0,HEAP_BASE};
        capabilities[96 +:32]=1024; capabilities[128 +:32]=100;
        capabilities[160 +:32]=1048576; capabilities[192 +:32]=CORE_HZ;
        capabilities[224 +:32]=HOST_DIVIDER_METADATA; capabilities[256 +:32]=PIXEL_DIVIDER;
        capabilities[288 +:32]=256; capabilities[320 +:32]=2;
        capabilities[352 +:32]=1024; capabilities[384 +:32]=2048;
        capabilities[416 +:32]=640; capabilities[448 +:32]=480;
        // Feature bit 8: kind-4 vertex triangles (GPU triangle setup).
        capabilities[480 +:32]=32'h1ff;
    end

    wire [22:0] current_row_pixel = global_pixel(tile_origin_x,tile_origin_y+{4'd0,row});
    wire [22:0] store_address = transfer_depth ? DEPTH_BASE+(current_row_pixel<<2) :
        color_base(target_id)+(current_row_pixel<<1);
    wire [9:0] store_pixel_address = {row,transfer_depth ? pbeat : {pbeat[3:0],1'b0}};
    wire [22:0] st_row_pixel = global_pixel({st_tile_x,5'b0},{st_tile_y,5'b0}+{4'd0,st_row});
    wire [22:0] st_store_address = st_transfer_depth ? DEPTH_BASE+(st_row_pixel<<2) :
        color_base(target_id)+(st_row_pixel<<1);

    always @* begin
        mem_cmd_valid=0; mem_cmd_write=0; mem_cmd_addr=0; mem_cmd_words=0;
        mem_w_valid=0; mem_w_data=0; mem_w_strb=0; mem_r_ready=0;
        mem_cmd_valid[0]=scan_cmd_valid; mem_cmd_write[0]=scan_cmd_write;
        mem_cmd_addr[0 +:23]=scan_cmd_addr; mem_cmd_words[0 +:5]=scan_cmd_words;
        mem_r_ready[0]=scan_r_ready;
        mem_cmd_valid[4]=tex_cmd_valid; mem_cmd_write[4]=tex_cmd_write;
        mem_cmd_addr[4*23 +:23]=tex_cmd_addr; mem_cmd_words[4*5 +:5]=tex_cmd_words;
        mem_w_valid[4]=tex_w_valid; mem_w_data[4*32 +:32]=tex_w_data; mem_w_strb[4*4 +:4]=tex_w_strb;
        mem_r_ready[4]=tex_r_ready;
        payload_req=0; payload_offset=0; response_valid=0; response_data=0;
        tile_cmd_valid=0; tile_pix_we=0; tile_pix_write_pair=0; tile_pix_addr={clear_pair_index,1'b0};
        tile_pix_color={clear_color,clear_color}; tile_pix_depth=clear_depth;
        tile_pix_re=0; tile_pix_raddr=store_pixel_address;
        reply_ram_we=0; reply_ram_re=0; reply_ram_waddr=read_cursor;
        reply_ram_raddr=reply_index-36; reply_ram_wdata={8'd0,read_word_hold[read_lane*8 +:8]};
        copy_ram_we=0; copy_ram_re=0; copy_ram_waddr=copy_comp[8:0];
        copy_ram_raddr=copy_word[8:0]; copy_ram_wdata=copy_composed;
        upload_ram_we=0; upload_ram_re=0;
        upload_ram_waddr={5'd0,beat[3:0],1'b0};
        upload_ram_raddr={5'd0,beat[3:0],1'b0};
        upload_ram_wdata=packed_word[15:0];
        case(state)
        S_BOOT_CMD: begin
            mem_cmd_valid[3]=1; mem_cmd_write[3]=1;
            mem_cmd_addr[3*23 +:23]=boot_address; mem_cmd_words[3*5 +:5]=16;
        end
        S_BOOT_DATA: begin
            mem_w_valid[3]=1; mem_w_data[3*32 +:32]=boot_address>=DEPTH_BASE ? 32'h00ffffff : 0;
            mem_w_strb[3*4 +:4]=15;
        end
        S_CAPTURE_REQ: begin payload_req=1; payload_offset={4'd0,capture_index}; end
        S_UPLOAD_CMD: begin
            mem_cmd_valid[1]=1; mem_cmd_write[1]=1;
            mem_cmd_addr[23 +:23]=upload_current[22:0]&23'h7ffffc; mem_cmd_words[5 +:5]=upload_words;
        end
        S_UPLOAD_HEADER_REQ,S_UPLOAD_CODE_REQ: begin
            // Never address bytes beyond the published packet lease. A
            // truncated encoding faults instead of waiting for missing data.
            payload_req=upload_encoded_available;
            payload_offset=10'd8+read_cursor;
        end
        S_UPLOAD_STAGE_LOW: upload_ram_we=1;
        S_UPLOAD_STAGE_HIGH: begin
            upload_ram_we=1; upload_ram_waddr={5'd0,beat[3:0],1'b1};
            upload_ram_wdata=packed_word[31:16];
        end
        S_UPLOAD_STAGE_MASK: begin
            upload_ram_we=1; upload_ram_waddr={6'd2,beat[3:0]};
            upload_ram_wdata={12'd0,packed_mask};
        end
        S_UPLOAD_RAM_LOW: upload_ram_re=1;
        S_UPLOAD_RAM_HIGH: begin upload_ram_re=1; upload_ram_raddr={5'd0,beat[3:0],1'b1}; end
        S_UPLOAD_RAM_MASK: begin upload_ram_re=1; upload_ram_raddr={6'd2,beat[3:0]}; end
        S_UPLOAD_WORD: begin
            mem_w_valid[1]=1;
            mem_w_data[32 +:32]=packed_word;
            mem_w_strb[4 +:4]=upload_ram_rdata[3:0];
            // A successful handoff frees the read port to prefetch the next
            // low half. Until then the native mask and packed word remain stable.
            if(mem_w_ready[1] && beat+1!=upload_words) begin
                upload_ram_re=1;
                upload_ram_raddr={5'd0,(beat[3:0]+4'd1),1'b0};
            end
        end
        S_DESC_CMD: begin
            mem_cmd_valid[2]=1; mem_cmd_addr[46 +:23]=upload_address; mem_cmd_words[10 +:5]=8;
        end
        S_DESC_DATA: mem_r_ready[2]=1;
        S_REPLY: begin
            response_valid=1;
            response_data=(reply_has_readback && reply_index>=36) ? reply_data_hold : reply_byte(reply_index);
        end
        S_REPLY_RAM_REQ: reply_ram_re=1;
        S_READ_CMD: begin
            mem_cmd_valid[2]=1; mem_cmd_addr[46 +:23]=read_next_address;
            mem_cmd_words[10 +:5]=read_burst_words;
        end
        S_READ_DATA: mem_r_ready[2]=1;
        S_READ_BYTES: reply_ram_we=read_cursor<read_length;
        S_COPY_READ_CMD: begin
            mem_cmd_valid[5]=1;
            mem_cmd_addr[115 +:23]={copy_source_row[22:2],2'b00}+{11'd0,copy_word,2'b00};
            mem_cmd_words[25 +:5]=copy_read_burst;
        end
        S_COPY_READ_DATA: begin
            mem_r_ready[5]=1; copy_ram_we=mem_r_valid[5] && !copy_skip_compose;
        end
        // Odd phase-shifted rows end with one high half from the last word.
        S_COPY_FLUSH: begin copy_ram_we=1; copy_ram_wdata={16'd0,copy_prev[31:16]}; end
        S_COPY_WRITE_CMD: begin
            mem_cmd_valid[5]=1; mem_cmd_write[5]=1;
            mem_cmd_addr[115 +:23]={copy_destination_row[22:2],2'b00}+{11'd0,copy_word,2'b00};
            mem_cmd_words[25 +:5]=copy_write_burst;
        end
        S_COPY_PREFETCH: copy_ram_re=1;
        S_COPY_WRITE_DATA: begin
            // The RAM output holds word copy_word; prefetch the next one as
            // this one is accepted, so the burst fills at one word per edge.
            mem_w_valid[5]=1; mem_w_data[160 +:32]=copy_ram_rdata;
            mem_w_strb[20 +:4]={copy_high_valid,copy_high_valid,copy_low_valid,copy_low_valid};
            if(mem_w_ready[5]) begin copy_ram_re=1; copy_ram_raddr=copy_word[8:0]+9'd1; end
        end
        default: begin end
        endcase
        case(pstate)
        S_ENTRY_CMD: begin
            mem_cmd_valid[2]=1; mem_cmd_addr[46 +:23]=table_address+{11'd0,tile_index,3'b0}; mem_cmd_words[10 +:5]=2;
        end
        S_REF_CMD: begin
            mem_cmd_valid[2]=1; mem_cmd_addr[46 +:23]=list_address+{reference_index,2'b0};
            mem_cmd_words[10 +:5]=batch_references ? reference_words : 5'd1;
        end
        S_REF_DATA: begin
            mem_r_ready[2]=1;
            copy_ram_we=mem_r_valid[2]&&pbeat!=0&&!reset&&!fault_pending&&!abort_pending&&!foreground_quiet;
            copy_ram_waddr={5'd0,pbeat}; copy_ram_wdata=mem_r_data[64 +:32];
        end
        S_REF_DONE,S_REF_BUFFER: begin
            // Prefetch one held pointer for the next draw. The first was
            // consumed on arrival, so a singleton takes the same path.
            copy_ram_re=prefetch_reference&&!fault_pending&&!abort_pending&&!foreground_quiet;
            copy_ram_raddr={5'd0,next_reference_index[3:0]};
        end
        S_RECORD_CMD: begin
            mem_cmd_valid[2]=1; mem_cmd_addr[46 +:23]=record_address;
            mem_cmd_words[10 +:5]=record_burst;
        end
        S_ENTRY_DATA: mem_r_ready[2]=1;
        S_RECORD_DATA: mem_r_ready[2]=1;
        S_TILE_INIT: begin
            tile_pix_we={clear_depth_enable,clear_color_enable};
            tile_pix_write_pair=1;
        end
        S_LOAD_CMD: begin
            // Only after earlier tile stores complete: S_LOAD_DONE then
            // waits for this load's own completion.
            mem_cmd_valid[3]=mem3_outstanding==0 && !st_busy; mem_cmd_addr[69 +:23]=store_address;
            mem_cmd_words[15 +:5]=16;
        end
        S_LOAD_DATA: begin
            mem_r_ready[3]=1;
            tile_pix_write_pair=!transfer_depth;
            tile_pix_color=mem_r_data[96 +:32];
            tile_pix_depth=mem_r_data[96 +:24];
            tile_pix_addr=store_pixel_address;
            if(mem_r_valid[3]) tile_pix_we=transfer_depth ? 2'b10 : 2'b01;
        end
        S_DRAW_START: tile_cmd_valid=1;
        default: begin end
        endcase
        // Store engine. Client 3 is otherwise idle while it runs: LOAD waits
        // for it and BOOT precedes every pass. The tile RAM output holds a
        // color pair or one selected depth pixel until the next read, so a
        // stalled SDRAM fill simply withholds the following read enable.
        st_re=0; st_raddr=st_pixel_address;
        case(st_state)
        ST_CMD: begin
            mem_cmd_valid[3]=1; mem_cmd_write[3]=1; mem_cmd_addr[69 +:23]=st_store_address;
            mem_cmd_words[15 +:5]=16;
        end
        ST_PREFETCH: st_re=1;
        ST_WORD: begin
            mem_w_valid[3]=1; mem_w_strb[12 +:4]=15;
            if(st_constant) mem_w_data[96 +:32]=st_transfer_depth ? {8'd0,clear_depth} : {clear_color,clear_color};
            else mem_w_data[96 +:32]=st_transfer_depth ? {8'd0,st_rdepth} : st_rcolor;
            if(!st_constant && mem_w_ready[3] && !st_row_word_last) begin
                st_re=1;
                st_raddr=st_pixel_address+(st_transfer_depth ? 10'd1 : 10'd2);
            end
        end
        default: begin end
        endcase
        // Stop issuing foreground work during recovery, but continue the
        // accepted payload/response handshakes so native transactions drain.
        if(abort_pending || fault_pending) begin
            mem_cmd_valid[1]=0; mem_cmd_valid[2]=0; mem_cmd_valid[3]=0; mem_cmd_valid[5]=0;
            tile_cmd_valid=0;
        end
        if(foreground_quiet) begin
            mem_cmd_valid[5:1]=0;
            tile_cmd_valid=0;
        end
    end

    wire [31:0] active_reference_pointer=reference_from_buffer ? copy_ram_rdata : mem_r_data[64 +:32];

    // One retained word separates the SDRAM service from the record reader.
    // Recovery cancels its valid bit, so a word accepted on the abort or
    // fault edge cannot leak into a later draw.
    reg record_load_valid, record_load_last;
    reg [31:0] record_load_data;
    wire record_load_accept = pstate==S_RECORD_DATA && mem_r_valid[2] && mem_r_ready[2] &&
        !reset && !renderer_reset && !abort_pending && !fault_pending && !foreground_quiet;
    always @(posedge clk) begin
        if(reset || renderer_reset) record_load_valid<=0;
        else record_load_valid<=record_load_accept;
        if(record_load_accept) begin
            record_load_last<=mem_r_last[2] && record_words==0;
            record_load_data<=mem_r_data[2*32 +:32];
        end
    end

    always @(posedge clk) begin
        if(reset) begin
            pstate<=S_IDLE; pbeat<=0; upload_overlap<=0; present_id<=0;
            state<=S_BOOT_WAIT; initialized<=0; front_id<=0; sealed<=0; color_valid<=0; depth_valid<=0;
            pass_active<=0; copy_active<=0; epoch<=1; completed_sequence<=0; retired_sequence<=0; fence_token<=0; present_token<=0;
            cycle_counter<=0; pixel_phase<=0; video_pixel_ce<=0;
            abort_sync1<=0; abort_sync2<=0; abort_previous<=0; abort_pending<=0; fault_pending<=0; fault_code<=0;
            foreground_quiet<=0;
            renderer_reset<=0; texture_reset<=0; host_abort<=0; host_cmd_pop<=0; tex_flush<=0; pending_memory<=0;
            mem3_outstanding<=0; mem5_outstanding<=0;
            capture_index<=0; capture_length<=0;
            packet_word<=0; capture_invalid<=0; copy_command_invalid<=0; copy_range_bad<=0; copy_empty<=0;
            target_id<=1; clear_color_enable<=1; clear_depth_enable<=1; depth_discard<=0;
            skip_empty<=0; depth_keep<=0;
            clear_color<=0; clear_depth<=24'hffffff;
            xfer_color<=0; xfer_depth<=0; store_constant<=0;
            tile_ram_clear<=0; draw_set<=0;
            st_state<=ST_IDLE; st_set<=0; st_constant<=0; st_transfer_depth<=0;
            st_xfer_color<=0; st_xfer_depth<=0; st_row<=0; st_beat<=0; st_tile_x<=0; st_tile_y<=0;
            st_clear_valid<=0; st_clear_pair<=0; st_clear_we<=0; st_clear_addr<=0;
            descriptor_invalid<=0; last_reference<=0;
            record_words<=0; record_begin<=0; reference_reserved<=0; setup_next<=0;
            table_address<=0; list_address<=0; record_address<=0; reference_count<=0; reference_index<=0; references_seen<=0;
            tile_x_index<=0; tile_y_index<=0; tile_index<=0; clear_pair_index<=0; beat<=0; row<=0; transfer_depth<=0;
            packed_word<=0; packed_mask<=0; boot_address<=0;
            upload_address<=0; upload_length<=0; upload_cursor<=0; upload_chunk<=0; upload_fill<=0; upload_prefix<=0; upload_words<=0;
            upload_descriptor<=0;
            read_address<=0; read_length<=0; read_cursor<=0; read_next_address<=0;
            read_words_remaining<=0; read_burst_words<=0; read_word_hold<=0; read_lane<=0; read_first<=0; read_done_hold<=0;
            reply_index<=0; reply_length<=0; reply_token<=0; reply_caps<=0;
            present_wait<=0; present_reply_due<=0; present_reply<=0; present_sequence<=0;
            reply_cycle_snapshot<=0; reply_underflow_snapshot<=0;
            reply_flags_snapshot<=0; reply_host_fault_snapshot<=0;
            reply_has_snapshot<=0; reply_has_readback<=0; reply_data_hold<=0;
            copy_source_kind<=0; copy_source_id<=0; copy_target_id<=0;
            copy_base<=0; copy_pitch<=0; copy_image_width<=0; copy_image_height<=0;
            copy_reverse<=0; copy_previous_valid<=0; copy_source_row<=0; copy_destination_row<=0;
            copy_destination_start_y_r<=0;
            copy_first_source_x<=0; copy_first_source_y<=0;
            copy_first_destination_x<=0; copy_first_destination_y<=0;
            copy_count_x<=0; copy_count_y<=0; copy_row_number<=0;
            copy_word<=0; copy_burst_end<=0; copy_comp<=0; copy_prev<=0;
            copy_address_steps<=0; copy_extent_address<=0;
        end else begin
            cycle_counter<=cycle_counter+1;
            if(!pass_busy) completed_sequence<=retired_sequence;
            pixel_phase<=pixel_phase+1; video_pixel_ce<=pixel_tick;
            renderer_reset<=0; texture_reset<=0; host_abort<=0; host_cmd_pop<=0; tex_flush<=0;
            st_clear_valid<=st_re && !st_constant && (st_clear_color || st_clear_depth);
            st_clear_addr<=st_raddr; st_clear_we<={st_clear_depth,st_clear_color};
            st_clear_pair<=!st_transfer_depth;
            record_begin<=0; setup_next<=0;
            abort_sync1<=abort_request; abort_sync2<=abort_sync1; abort_previous<=abort_sync2;
            if(abort_arrived) begin
                abort_pending<=1;
                if(pass_active) begin color_valid[target_id]<=0; depth_valid<=0; end
                if(copy_active) color_valid[copy_target_id]<=0;
                sealed<=0; present_wait<=0; present_reply_due<=0;
            end
            for(i=0;i<6;i=i+1) begin
                if(mem_done[i]) pending_memory[i]<=0;
                if(mem_cmd_valid[i] && mem_cmd_ready[i]) pending_memory[i]<=1;
            end
            mem3_outstanding<=mem3_next;
            pending_memory[3]<=mem3_next!=0;
            mem5_outstanding<=mem5_next;
            pending_memory[5]<=mem5_next!=0;
            if(mem_done[2]) read_done_hold<=1;
            // Abort lets the active primitive finish before stopping texture
            // fetches. A fault may cancel that work once accepted memory has
            // drained. Keep quiet asserted through the renderer reset and the
            // host-link flush, so an unaccepted cache miss cannot sneak out.
            if(fault_pending || (abort_pending && !tile_busy)) foreground_quiet<=1;
            if(runtime_fault)
                raise_fault(host_fault!=0 ? 8'd1 : ((|mem_error) ? 8'd8 : 8'd6));
            if(reference_active_word&&!abort_pending&&!fault_pending&&!foreground_quiet)begin
                // Validate the full pointer only when it becomes the next
                // reference. An earlier draw or setup can fault before it.
                record_address<=active_reference_pointer[22:0];
                record_words<=active_reference_pointer[28:24]; record_begin<=1;
                reference_reserved<=active_reference_pointer[23] || (|active_reference_pointer[31:29]);
                last_reference<=next_reference_is_last;
            end
            // The range check works on the registered reference: straight from
            // memory it was the core's slowest path. A bad reference may have
            // started one read by now, whose data the fault discards.
            if(record_begin&&!abort_pending&&!fault_pending&&!foreground_quiet&&
               (reference_reserved || record_words==0 ||
                !valid_heap({9'd0,record_address},{26'd0,record_words,2'b0},1))) raise_fault(3);
            // Store engine: every attachment streams one SDRAM word per
            // accepted edge, and the next burst is requested as soon as this
            // one is staged (its completion arrives later, mem3_outstanding).
            // It keeps feeding a granted burst through recovery, while new
            // commands are withheld, and is reset when recovery begins.
            case(st_state)
            ST_CMD: if(mem_cmd_ready[3]) begin
                st_beat<=0; st_state<=st_constant ? ST_WORD : ST_PREFETCH;
            end
            ST_PREFETCH: st_state<=ST_WORD;
            ST_WORD: if(mem_w_ready[3]) begin
                if(st_row_word_last) begin
                    if(st_xfer_last) begin
                        // Every burst is staged: the set may be drawn again.
                        if(!st_constant) tile_ram_clear[st_set]<=1;
                        st_state<=ST_IDLE;
                    end else begin
                        if(!st_transfer_depth && st_xfer_depth) st_transfer_depth<=1;
                        else begin st_row<=st_row+1; st_transfer_depth<=!st_xfer_color; end
                        st_state<=ST_CMD;
                    end
                end else st_beat<=st_beat+1;
            end
            default: begin end
            endcase
            if(abort_pending && !tile_busy && foreground_quiet && pending_memory[5:1]==0) begin
                state<=S_RECOVER; pstate<=S_IDLE; renderer_reset<=1; texture_reset<=1; host_abort<=1; st_state<=ST_IDLE;
                abort_pending<=0; fault_pending<=0; fault_code<=0;
                completed_sequence<=0; retired_sequence<=0; fence_token<=0; present_token<=0;
                pass_active<=0; copy_active<=0; sealed<=0;
                present_wait<=0; present_reply_due<=0; present_reply<=0;
                if(epoch==32'hffffffff) begin fault_pending<=1; fault_code<=8'hff; state<=S_FAULT; host_abort<=0; end
                else epoch<=epoch+1;
            end else if(fault_pending && foreground_quiet && pending_memory[5:1]==0) begin
                state<=S_FAULT; pstate<=S_IDLE; renderer_reset<=1; texture_reset<=1; st_state<=ST_IDLE;
            end else begin
                // The pending PRESENT swaps at vertical blank whatever the
                // executor is doing, once its pass has ended: only WRITE_HEAP can
                // run meanwhile, and it does not touch reply_token.
                if(present_wait && !pass_busy && vblank_pulse && !fault_pending && !abort_pending) begin
                    front_id<=present_id; present_token<=reply_token; sealed<=0;
                    present_wait<=0; present_reply_due<=1;
                end
                case(state)
                S_BOOT_WAIT: if(memory_initialized) begin boot_address<=0; state<=S_BOOT_CMD; end
                S_BOOT_CMD: if(mem_cmd_ready[3]) begin beat<=0; state<=S_BOOT_DATA; end
                S_BOOT_DATA: if(mem_w_ready[3]) begin if(beat==15) state<=S_BOOT_DONE; else beat<=beat+1; end
                S_BOOT_DONE: if(mem_done[3]) begin
                    if(boot_address+64==HEAP_BASE) begin initialized<=1; color_valid<=3; depth_valid<=1; state<=S_IDLE; end
                    else begin boot_address<=boot_address+64; state<=S_BOOT_CMD; end
                end
                S_IDLE: if(present_reply_due) begin
                    // The swapped PRESENT's reply precedes every later reply.
                    present_reply_due<=0; present_reply<=1; start_reply(reply_token,0,0);
                end else if(initialized && !host_recovering && host_cmd_valid && !host_cmd_pop &&
                        (host_cmd_opcode==3 || (!present_wait && (!pass_busy || host_cmd_opcode==7)))) begin
                    capture_index<=0; capture_invalid<=0; copy_command_invalid<=0;
                    copy_range_bad<=0; copy_empty<=0;
                    case(host_cmd_opcode)
                    1,2: begin capture_length<=0; if(host_cmd_length!=0) raise_fault(2); else state<=S_EXECUTE; end
                    3: begin capture_length<=8; if(host_cmd_length<=8 || host_cmd_length>1024) raise_fault(2); else state<=S_CAPTURE_REQ; end
                    4,6: begin capture_length<=4; if(host_cmd_length!=4) raise_fault(2); else state<=S_CAPTURE_REQ; end
                    5: begin capture_length<=56; if(host_cmd_length!=56) raise_fault(2); else state<=S_CAPTURE_REQ; end
                    7: begin capture_length<=8; if(host_cmd_length!=8) raise_fault(2); else state<=S_CAPTURE_REQ; end
                    8: begin capture_length<=12; if(host_cmd_length!=12) raise_fault(2); else state<=S_CAPTURE_REQ; end
                    default: raise_fault(2);
                    endcase
                end
                S_CAPTURE_REQ: state<=S_CAPTURE_WAIT;
                S_CAPTURE_WAIT: if(payload_valid) begin
                    packet_word<=capture_word_data;
                    if(capture_index[1:0]==3) case(opcode)
                    3: case(capture_index[5:2])
                        0: begin
                            upload_address<=capture_word_data[22:0];
                            if(!valid_heap(capture_word_data,33'd1,0)) capture_invalid<=1;
                        end
                        1: begin
                            upload_length<=capture_word_data[10:0];
                            upload_overlap<=capture_word_data[31];
                            if(capture_word_data[30:0]==0 || capture_word_data[30:0]>956 ||
                               {1'b0,upload_address}+{13'd0,capture_word_data[10:0]}>24'h800000) capture_invalid<=1;
                        end
                        default: capture_invalid<=1;
                    endcase
                    4: begin
                        upload_address<=capture_word_data[22:0];
                        if(!valid_heap(capture_word_data,33'd32,1)) capture_invalid<=1;
                    end
                    7: if(capture_index[5:2]==0) begin
                        present_id<=capture_word_data[0];
                        if(|capture_word_data[31:1]) capture_invalid<=1;
                    end
                    8: case(capture_index[5:2])
                        0: begin
                            read_address<=capture_word_data[22:0];
                            if(|capture_word_data[31:23]) capture_invalid<=1;
                        end
                        1: begin
                            read_length<=capture_word_data[9:0];
                            if(capture_word_data==0 || capture_word_data>512 ||
                               {1'b0,read_address}+{14'd0,capture_word_data[9:0]}>24'h800000) capture_invalid<=1;
                        end
                        default: begin end // token is the final packet_word
                    endcase
                    5: case(capture_index[5:2])
                        0: begin
                            copy_source_kind<=capture_word_data[0];
                            if(|capture_word_data[31:1]) copy_command_invalid<=1;
                        end
                        1: begin
                            copy_source_id<=capture_word_data[0];
                            if((|capture_word_data[31:1]) || (copy_source_kind && capture_word_data!=0)) copy_command_invalid<=1;
                        end
                        2: begin
                            copy_target_id<=capture_word_data[0];
                            if(|capture_word_data[31:1]) copy_command_invalid<=1;
                        end
                        // Origins and sizes keep their low bits; larger values make
                        // a nonempty copy fault in S_COPY_VALIDATE.
                        3: begin copy_first_source_x<=capture_word_data[10:0]; if(|capture_word_data[31:11]) copy_range_bad<=1; end
                        4: begin copy_first_source_y<=capture_word_data[10:0]; if(|capture_word_data[31:11]) copy_range_bad<=1; end
                        5: begin copy_first_destination_x<=capture_word_data[9:0]; if(|capture_word_data[31:10]) copy_range_bad<=1; end
                        6: begin copy_first_destination_y<=capture_word_data[8:0]; if(|capture_word_data[31:9]) copy_range_bad<=1; end
                        7: begin
                            copy_count_x<=capture_word_data[10:0];
                            if(capture_word_data[31]) copy_command_invalid<=1;
                            if(|capture_word_data[30:11]) copy_range_bad<=1;
                            if(capture_word_data==0) copy_empty<=1;
                        end
                        8: begin
                            copy_count_y<=capture_word_data[10:0];
                            if(capture_word_data[31]) copy_command_invalid<=1;
                            if(|capture_word_data[30:11]) copy_range_bad<=1;
                            if(capture_word_data==0) copy_empty<=1;
                        end
                        9: begin
                            copy_base<=copy_source_kind ? capture_word_data[22:0] : color_base(copy_source_id);
                            if(copy_source_kind) begin
                                if(!valid_heap(capture_word_data,33'd1,1)) capture_invalid<=1;
                            end else if(capture_word_data!=0) copy_command_invalid<=1;
                        end
                        10: begin
                            copy_image_width<=copy_source_kind ? capture_word_data[10:0] : 11'd640;
                            if(copy_source_kind) begin
                                if(capture_word_data==0 || capture_word_data>1024) capture_invalid<=1;
                            end else if(capture_word_data!=0) copy_command_invalid<=1;
                        end
                        11: begin
                            copy_image_height<=copy_source_kind ? capture_word_data[10:0] : 11'd480;
                            if(copy_source_kind) begin
                                if(capture_word_data==0 || capture_word_data>1024) capture_invalid<=1;
                            end else if(capture_word_data!=0) copy_command_invalid<=1;
                        end
                        12: begin
                            copy_pitch<=copy_source_kind ? capture_word_data[22:0] : 23'd1280;
                            if(copy_source_kind) begin
                                if(capture_word_data[1:0]!=0 || (|capture_word_data[31:23]) ||
                                   capture_word_data[22:0] < {11'd0,copy_image_width,1'b0}) capture_invalid<=1;
                            end else if(capture_word_data!=0) copy_command_invalid<=1;
                        end
                        13: if(capture_word_data!=0) copy_command_invalid<=1;
                        default: begin end
                    endcase
                    default: begin end
                    endcase
                    if(capture_index+1==capture_length) state<=S_EXECUTE;
                    else begin capture_index<=capture_index+1; state<=S_CAPTURE_REQ; end
                end
                S_EXECUTE: case(opcode)
                    1: begin reply_caps<=1; start_reply(0,1,0); end
                    2: begin
                        reply_caps<=0; reply_cycle_snapshot<=cycle_counter;
                        reply_underflow_snapshot<=scanout_underflows;
                        reply_flags_snapshot<=status_snapshot[8 +:8];
                        reply_host_fault_snapshot<=host_fault;
                        start_reply(0,1,0);
                    end
                    3: if(capture_invalid) raise_fault(3);
                       else if(!pass_busy || upload_overlap) begin
                           upload_cursor<=0; read_cursor<=0; read_lane<=0;
                           read_length<=payload_length-11'd8;
                           upload_descriptor<=0; state<=S_UPLOAD_PREP;
                       end
                    4: if(capture_invalid) raise_fault(3);
                       else begin tex_flush<=1; state<=S_DESC_CMD; end
                    6: begin fence_token<=packet_word; start_reply(packet_word,0,0); end
                    7: if(capture_invalid || present_id==front_id || sealed ||
                          !(color_valid[present_id] || (pass_active && present_id==target_id))) raise_fault(4);
                       else begin
                           sealed<=1; present_wait<=1; present_sequence<=command_sequence;
                           reply_token<=packet_word; complete_command();
                       end
                    8: if(capture_invalid) raise_fault(3);
                       else begin
                           read_cursor<=0; read_next_address<=read_address&23'h7ffffc;
                           read_words_remaining<=read_initial_words;
                           read_burst_words<=read_initial_words>8'd16 ? 5'd16 : read_initial_words[4:0];
                           read_first<=1; state<=S_READ_CMD;
                       end
                    5: if(copy_command_invalid || copy_target_id==front_id || sealed) raise_fault(4);
                       else begin
                           copy_previous_valid<=color_valid[copy_target_id];
                           copy_extent_address<={1'b0,copy_base};
                           state<=S_COPY_VALIDATE;
                       end
                    default: raise_fault(2);
                endcase
                S_UPLOAD_PREP: begin
                    upload_prefix<=upload_current[1:0];
                    upload_chunk<=upload_next_chunk;
                    upload_words<=upload_rounded_bytes[6:2];
                    upload_fill<=0; beat<=0; packed_word<=0; packed_mask<=0;
                    state<=S_UPLOAD_NEXT;
                end
                S_UPLOAD_CMD: if(mem_cmd_ready[1]) state<=S_UPLOAD_RAM_LOW;
                S_UPLOAD_NEXT: begin
                    if(read_lane!=0) state<=S_UPLOAD_EMIT;
                    else if(upload_group_offset==0) state<=S_UPLOAD_HEADER_REQ;
                    else state<=S_UPLOAD_CODE;
                end
                S_UPLOAD_HEADER_REQ: begin
                    if(!upload_encoded_available) raise_fault(3);
                    else state<=S_UPLOAD_HEADER_WAIT;
                end
                S_UPLOAD_HEADER_WAIT: if(payload_valid) begin
                    upload_descriptor<=payload_data; read_cursor<=read_cursor+1;
                    state<=S_UPLOAD_CODE;
                end
                S_UPLOAD_CODE: begin
                    capture_index<=0;
                    if(upload_code==0) state<=S_UPLOAD_EMIT;
                    else state<=S_UPLOAD_CODE_REQ;
                end
                S_UPLOAD_CODE_REQ: begin
                    if(!upload_encoded_available) raise_fault(3);
                    else state<=S_UPLOAD_CODE_WAIT;
                end
                S_UPLOAD_CODE_WAIT: if(payload_valid) begin
                    packet_word<=capture_word_data; read_cursor<=read_cursor+1;
                    if(capture_index[1:0]==upload_literal_last) begin
                        state<=S_UPLOAD_EMIT;
                    end else begin capture_index<=capture_index+1; state<=S_UPLOAD_CODE_REQ; end
                end
                S_UPLOAD_EMIT: begin
                    packed_word[upload_lane*8 +:8]<=upload_decoded_byte;
                    if(upload_code==3) packet_word<={8'd0,packet_word[31:8]};
                    packed_mask[upload_lane]<=1;
                    read_lane<=read_lane+1;
                    upload_fill<=upload_fill+1;
                    if(read_lane==3) upload_descriptor<={2'b0,upload_descriptor[7:2]};
                    // Malformed streams may have written earlier complete
                    // chunks. The current chunk is not submitted on failure.
                    // Only decoded_length bytes escape a partial final word;
                    // its unused high bytes are ignored, never memory writes.
                    if(upload_final_byte &&
                       (read_cursor!=read_length || upload_descriptor[7:2]!=0)) raise_fault(3);
                    if(upload_lane==3 || upload_fill+1==upload_chunk) state<=S_UPLOAD_STAGE_LOW;
                    else state<=read_lane==3 ? S_UPLOAD_NEXT : S_UPLOAD_EMIT;
                end
                S_UPLOAD_STAGE_LOW: state<=S_UPLOAD_STAGE_HIGH;
                S_UPLOAD_STAGE_HIGH: state<=S_UPLOAD_STAGE_MASK;
                S_UPLOAD_STAGE_MASK: begin
                    packed_word<=0; packed_mask<=0; beat<=beat+1;
                    if(upload_fill==upload_chunk) begin beat<=0; state<=S_UPLOAD_CMD; end
                    else state<=S_UPLOAD_NEXT;
                end
                S_UPLOAD_RAM_LOW: state<=S_UPLOAD_RAM_HIGH;
                S_UPLOAD_RAM_HIGH: begin packed_word[15:0]<=upload_ram_rdata; state<=S_UPLOAD_RAM_MASK; end
                S_UPLOAD_RAM_MASK: begin packed_word[31:16]<=upload_ram_rdata; state<=S_UPLOAD_WORD; end
                S_UPLOAD_WORD: if(mem_w_ready[1]) begin
                    if(beat+1==upload_words) state<=S_UPLOAD_DONE;
                    else begin beat<=beat+1; state<=S_UPLOAD_RAM_HIGH; end
                end
                S_UPLOAD_DONE: if(mem_done[1]) begin
                    upload_cursor<=upload_cursor+upload_chunk;
                    if(upload_cursor+upload_chunk==upload_length) complete_command(); else state<=S_UPLOAD_PREP;
                end
                S_DESC_CMD: if(mem_cmd_ready[2]) begin beat<=0; descriptor_invalid<=0; state<=S_DESC_DATA; end
                S_DESC_DATA: if(mem_r_valid[2]) begin
                    // Validate each full u32 on arrival, retaining only decoded
                    // pass fields. No attachment is mutated before DONE checks
                    // all words and ownership/LOAD validity below.
                    case(beat)
                    0: if(mem_r_data[64 +:32]!=32'h3153504e) descriptor_invalid<=1;
                    1: begin target_id<=mem_r_data[64]; if(mem_r_data[64 +:32]>1) descriptor_invalid<=1; end
                    2: begin
                        clear_color_enable<=mem_r_data[64]; clear_depth_enable<=mem_r_data[65];
                        depth_discard<=mem_r_data[66]; skip_empty<=mem_r_data[67];
                        if(mem_r_data[64 +:32]>15) descriptor_invalid<=1;
                    end
                    3: begin clear_color<=mem_r_data[64 +:16]; if(|mem_r_data[80 +:16]) descriptor_invalid<=1; end
                    4: begin clear_depth<=mem_r_data[64 +:24]; if(|mem_r_data[88 +:8]) descriptor_invalid<=1; end
                    5: begin
                        table_address<=mem_r_data[64 +:23];
                        if(!valid_heap(mem_r_data[64 +:32],33'd2400,1)) descriptor_invalid<=1;
                    end
                    6: if(mem_r_data[64 +:32]!=300) descriptor_invalid<=1;
                    7: if(mem_r_data[64 +:32]!=0) descriptor_invalid<=1;
                    default: descriptor_invalid<=1;
                    endcase
                    beat<=beat+1; if(mem_r_last[2]) state<=S_DESC_DONE;
                end
                S_DESC_DONE: if(mem_done[2]) begin
                    if(descriptor_invalid || target_id==front_id || sealed) raise_fault(6);
                    // SKIP keeps untouched tiles, so the target color must
                    // already be valid, exactly as for a color LOAD.
                    else if(((!clear_color_enable || skip_empty) && !color_valid[target_id]) ||
                            (!clear_depth_enable && !depth_valid)) raise_fault(5);
                    else begin
                        depth_keep<=depth_valid;
                        color_valid[target_id]<=0; depth_valid<=0; pass_active<=1; tile_ram_clear<=0;
                        tile_index<=0; tile_x_index<=0; tile_y_index<=0; references_seen<=0; pstate<=S_ENTRY_CMD;
                        complete_command();
                    end
                end
                S_REPLY: if(response_ready) begin
                    // A deferred PRESENT reply has no current command to retire.
                    if(reply_index+1==reply_length) begin
                        if(present_reply) begin present_reply<=0; state<=S_IDLE; end
                        else complete_command();
                    end
                    else begin
                        reply_index<=reply_index+1;
                        if(reply_has_readback && reply_index+1>=36) state<=S_REPLY_RAM_REQ;
                    end
                end
                S_REPLY_RAM_REQ: state<=S_REPLY_RAM_WAIT;
                S_REPLY_RAM_WAIT: begin reply_data_hold<=reply_ram_rdata[7:0]; state<=S_REPLY; end
                S_READ_CMD: if(mem_cmd_ready[2]) begin beat<=0; read_done_hold<=0; state<=S_READ_DATA; end
                S_READ_DATA: if(mem_r_valid[2]) begin
                    read_word_hold<=mem_r_data[64 +:32]; read_lane<=read_first ? read_address[1:0] : 0;
                    read_first<=0; beat<=beat+1; state<=S_READ_BYTES;
                end
                S_READ_BYTES: begin
                    if(read_cursor<read_length) read_cursor<=read_cursor+1;
                    if(read_lane==3 || read_cursor+1==read_length) begin
                        if(beat==read_burst_words) state<=S_READ_DONE; else state<=S_READ_DATA;
                    end else read_lane<=read_lane+1;
                end
                S_READ_DONE: if(mem_done[2] || read_done_hold) begin
                    if(read_words_remaining==read_burst_words) start_reply(packet_word,0,1);
                    else begin
                        read_words_remaining<=read_words_after_burst;
                        read_next_address<=read_next_address+{16'd0,read_burst_words,2'b0};
                        read_burst_words<=read_words_after_burst>8'd16 ? 5'd16 : read_words_after_burst[4:0];
                        state<=S_READ_CMD;
                    end
                end
                S_COPY_VALIDATE: begin
                    if(copy_source_kind && capture_invalid) raise_fault(3);
                    else if(!copy_source_kind && !color_valid[copy_source_id]) raise_fault(4);
                    else if(!copy_empty && copy_outside) raise_fault(4);
                    // An empty framebuffer copy is done; an empty heap copy
                    // still walks its image for the extent check.
                    else if(copy_empty && !copy_source_kind) complete_command();
                    else begin copy_address_steps<=0; state<=S_COPY_INIT_PREP; end
                end
                S_COPY_INIT_PREP: begin
                    copy_reverse<=copy_should_reverse;
                    copy_destination_start_y_r<=copy_destination_start_y;
                    state<=S_COPY_INIT_ADDR;
                end
                // One walk serves both the heap extent check and the first
                // source row: copy_extent_address = base + (steps-1)*pitch.
                S_COPY_INIT_ADDR: begin
                    if(copy_address_steps==0) begin
                        copy_row_number<=copy_reverse ? copy_count_y-11'd1 : 0;
                        copy_destination_row<=color_base(copy_target_id)+{3'd0,copy_destination_start_pixel,1'b0};
                        copy_address_steps<=1;
                    end else begin
                        if(copy_address_steps-11'd1 == copy_source_start_y)
                            copy_source_row<=copy_extent_address[22:0]+{11'd0,copy_first_source_x,1'b0};
                        if(copy_address_steps-11'd1 != copy_walk_limit) begin
                            copy_extent_address<=copy_extent_address+{1'b0,copy_pitch};
                            copy_address_steps<=copy_address_steps+1;
                            if(copy_source_kind && copy_extent_address+{1'b0,copy_pitch}>24'h800000) raise_fault(3);
                        end else if(copy_empty) complete_command();
                        else begin
                            copy_word<=0; copy_comp<=0; copy_active<=1;
                            color_valid[copy_target_id]<=0; state<=S_COPY_READ_CMD;
                        end
                    end
                end
                S_COPY_READ_CMD: if(mem_cmd_ready[5]) begin
                    copy_burst_end<=copy_word+{5'd0,copy_read_burst}; state<=S_COPY_READ_DATA;
                end
                S_COPY_READ_DATA: if(mem_r_valid[5]) begin
                    copy_prev<=copy_read_word; copy_word<=copy_word+1;
                    if(!copy_skip_compose) copy_comp<=copy_comp+1;
                    if(copy_word+1==copy_burst_end) state<=S_COPY_READ_DONE;
                end
                S_COPY_READ_DONE: if(mem_done[5]) begin
                    if(copy_word!=copy_src_words) state<=S_COPY_READ_CMD;
                    else begin
                        copy_word<=0;
                        state<=copy_comp!=copy_dst_words ? S_COPY_FLUSH : S_COPY_WRITE_CMD;
                    end
                end
                S_COPY_FLUSH: state<=S_COPY_WRITE_CMD;
                S_COPY_WRITE_CMD: if(mem_cmd_ready[5]) begin
                    copy_burst_end<=copy_word+{5'd0,copy_write_burst}; state<=S_COPY_PREFETCH;
                end
                S_COPY_PREFETCH: state<=S_COPY_WRITE_DATA;
                S_COPY_WRITE_DATA: if(mem_w_ready[5]) begin
                    copy_word<=copy_word+1;
                    if(copy_word+1==copy_burst_end)
                        state<=copy_burst_end==copy_dst_words ? S_COPY_WRITE_DONE : S_COPY_WRITE_CMD;
                end
                // Drain the row's physical writes before reading another
                // source row or publishing a valid target. Keep accepting
                // the data of any already granted burst during recovery.
                S_COPY_WRITE_DONE: if(mem5_next==0&&!abort_arrived&&!abort_pending&&
                    !runtime_fault&&!fault_pending&&!foreground_quiet) begin
                    if((!copy_reverse && copy_row_number+1==copy_count_y) || (copy_reverse && copy_row_number==0)) begin
                        color_valid[copy_target_id]<=copy_previous_valid ||
                            (copy_first_destination_x==0 && copy_first_destination_y==0 && copy_count_x==640 && copy_count_y==480);
                        copy_active<=0; complete_command();
                    end else begin
                        copy_row_number<=copy_reverse ? copy_row_number-1 : copy_row_number+1;
                        copy_source_row<=copy_reverse ? copy_source_row-copy_pitch : copy_source_row+copy_pitch;
                        copy_destination_row<=copy_reverse ? copy_destination_row-1280 : copy_destination_row+1280;
                        copy_word<=0; copy_comp<=0; state<=S_COPY_READ_CMD;
                    end
                end
                S_RECOVER: if(!host_abort && !host_recovering) begin
                    foreground_quiet<=0;
                    if(initialized) state<=S_IDLE; else state<=S_BOOT_WAIT;
                end
                S_FAULT: begin end
                default: raise_fault(9);
                endcase
                // The running pass. After the executor's case, so a pass fault
                // wins over a command retiring on the same edge.
                case(pstate)
                S_ENTRY_CMD: if(mem_cmd_ready[2]) begin pbeat<=0; pstate<=S_ENTRY_DATA; end
                S_ENTRY_DATA: if(mem_r_valid[2]) begin
                    if(pbeat==0) list_address<=mem_r_data[64 +:23]; else reference_count<=mem_r_data[64 +:21];
                    if((pbeat==0 && |mem_r_data[64+23 +:9]) || (pbeat==1 && |mem_r_data[64+21 +:11])) raise_fault(6);
                    pbeat<=pbeat+1; if(mem_r_last[2]) pstate<=S_ENTRY_DONE;
                end
                S_ENTRY_DONE: if(mem_done[2]) begin
                    if((reference_count==0 && list_address!=0) || reference_count>21'd1048576 || pass_reference_total>22'd1048576 ||
                       (reference_count!=0 && !valid_heap({9'd0,list_address},{10'd0,reference_count,2'b0},1))) raise_fault(7);
                    else begin
                        references_seen<=pass_reference_total[20:0]; reference_index<=0; clear_pair_index<=0;
                        row<=0; pbeat<=0;
                        if(reference_count==0 && skip_empty) next_tile();
                        else if(reference_count==0) begin
                            // No draws: a loaded attachment is already correct
                            // in SDRAM. Only stored clears are written, as
                            // constants, without touching tile RAM.
                            store_constant<=1; xfer_color<=clear_color_enable;
                            xfer_depth<=clear_depth_enable && !depth_discard;
                            transfer_depth<=!clear_color_enable;
                            if(clear_color_enable || (clear_depth_enable && !depth_discard)) pstate<=S_STORE_CMD;
                            else next_tile();
                        end else begin
                            // Loaded attachments burst-load; cleared ones need
                            // TILE_INIT only until a store has cleared them.
                            store_constant<=0;
                            xfer_color<=!clear_color_enable; xfer_depth<=!clear_depth_enable;
                            transfer_depth<=clear_color_enable;
                            if((clear_color_enable || clear_depth_enable) && !tile_ram_clear[draw_set]) pstate<=S_TILE_INIT;
                            else if(clear_color_enable && clear_depth_enable) pstate<=S_REF_CMD;
                            else pstate<=S_LOAD_CMD;
                        end
                    end
                end
                S_TILE_INIT: begin
                    if(clear_pair_index==511) begin
                        if(clear_color_enable && clear_depth_enable) pstate<=S_REF_CMD; else pstate<=S_LOAD_CMD;
                    end else clear_pair_index<=clear_pair_index+1'b1;
                end
                // Only this LOAD's own handshake: while the store engine owns
                // client 3, its accepted commands must not advance the load.
                S_LOAD_CMD: if(mem_cmd_ready[3] && mem3_outstanding==0 && !st_busy) begin pbeat<=0; pstate<=S_LOAD_DATA; end
                S_LOAD_DATA: if(mem_r_valid[3]) begin
                    pbeat<=pbeat+1;
                    if(mem_r_last[3]) pstate<=S_LOAD_DONE;
                end
                S_LOAD_DONE: if(mem_done[3]) begin
                    if(xfer_last) pstate<=S_REF_CMD;
                    else begin next_transfer(); pstate<=S_LOAD_CMD; end
                end
                S_REF_CMD: if(mem_cmd_ready[2]) begin pbeat<=0; pstate<=S_REF_DATA; end
                S_REF_DATA: if(mem_r_valid[2]) begin
                    pbeat<=pbeat+1;
                    if(mem_r_last[2]) pstate<=S_REF_DONE;
                end
                S_REF_DONE: if(mem_done[2]) pstate<=S_RECORD_CMD;
                S_REF_BUFFER: pstate<=S_RECORD_CMD;
                S_RECORD_CMD: if(mem_cmd_ready[2]) begin
                    record_address<=record_address+23'd64; record_words<=record_words-record_burst;
                    pstate<=S_RECORD_DATA;
                end
                S_RECORD_DATA: if(mem_r_valid[2] && mem_r_last[2]) pstate<=S_RECORD_DONE;
                S_RECORD_DONE: if(mem_done[2]) pstate<=record_words!=0 ? S_RECORD_CMD : S_SETUP;
                S_SETUP: if(setup_finished && !setup_next) begin
                    if(setup_bad) raise_fault(6);
                    else if(setup_draw) pstate<=S_DRAW_START;
                    else finish_reference();
                end
`ifdef GPU_PREFETCH
                // The renderer keeps its own copy of the draw, so the next
                // triangle or reference is prepared while it works.
                S_DRAW_START: if(tile_cmd_ready) begin
                    if(setup_more) begin setup_next<=1; pstate<=S_SETUP; end
                    else finish_reference();
                end
`else
                S_DRAW_START: if(tile_cmd_ready) pstate<=S_DRAW_WAIT;
`endif
                S_DRAW_WAIT: if(tile_done || !tile_busy) begin
                    if(setup_more) begin setup_next<=1; pstate<=S_SETUP; end
                    else finish_reference();
                end
                // Hand the finished tile to the store engine once it is free,
                // and draw the next tile in the other attachment set.
                S_STORE_CMD: if(!st_busy && !tile_busy) begin
                    st_state<=ST_CMD; st_set<=draw_set; st_constant<=store_constant;
                    st_transfer_depth<=transfer_depth; st_xfer_color<=xfer_color; st_xfer_depth<=xfer_depth;
                    st_row<=0; st_beat<=0; st_tile_x<=tile_x_index; st_tile_y<=tile_y_index;
                    if(!store_constant) draw_set<=!draw_set;
                    next_tile();
                end
                S_PASS_DRAIN: if(mem3_outstanding==0 && !st_busy) begin
                    color_valid[target_id]<=1; depth_valid<=!depth_discard && (!skip_empty || depth_keep); pass_active<=0;
                    pstate<=S_IDLE;
                end
                default: begin end
                endcase
            end
        end
    end

`ifndef SYNTHESIS
    // Check the storage optimization against a full execution-time snapshot in
    // simulation. This checker is absent from the synthesized circuit.
    reg [511:0] checked_status_snapshot;
    always @(posedge clk) begin
        if(reset) checked_status_snapshot<=0;
        else begin
            if(state==S_EXECUTE && opcode==2) checked_status_snapshot<=status_snapshot;
            if(state==S_REPLY && reply_has_snapshot && !reply_caps &&
               reply_index>=28 && reply_index<92 && response_ready &&
               !abort_pending && !fault_pending && host_fault==0 && !host_recovering)
                if(response_data !== checked_status_snapshot[(reply_index-28)*8 +:8])
                    $fatal(1,"GET_STATUS reply lost its execution-time snapshot");
        end
    end
`endif

    nano_host_link host_link (
        .clk(clk),.reset(reset),.host_clk(host_clk),.core_abort(host_abort),
        .host_wr_valid(host_wr_valid),.host_wr_data(host_wr_data),.host_wr_ready(host_wr_ready),.host_wr_ready_base(host_wr_ready_base),
        .host_rd_req(host_rd_req),.host_reg_addr(host_reg_addr),.host_rd_data(host_rd_data),.host_rd_valid(host_rd_valid),
        .status_snapshot(status_snapshot),.capabilities(capabilities),
        .cmd_valid(host_cmd_valid),.cmd_opcode(host_cmd_opcode),.cmd_sequence(host_cmd_sequence),.cmd_payload_length(host_cmd_length),
        .cmd_pop(host_cmd_pop),.payload_req(payload_req),.payload_offset(payload_offset),.payload_valid(payload_valid),.payload_data(payload_data),
        .response_valid(response_valid),.response_ready(response_ready),.response_data(response_data),.fault(host_fault),.recovering(host_recovering));
    nano_sdram_service #(.POWERUP_CYCLES(POWERUP_CYCLES),.REFRESH_INTERVAL(REFRESH_INTERVAL),
        .CAS_LATENCY(SDRAM_CAS_LATENCY),.T_RP(SDRAM_T_RP),.T_RCD(SDRAM_T_RCD),
        .T_RFC(SDRAM_T_RFC),.T_MRD(SDRAM_T_MRD),.T_WR(SDRAM_T_WR),
        .T_RAS(SDRAM_T_RAS),.T_RC(SDRAM_T_RC),
        .READ_TO_WRITE(SDRAM_READ_TO_WRITE),.WRITE_TO_READ(SDRAM_WRITE_TO_READ)) memory_service (
        .clk(clk),.reset(reset),.initialized(memory_initialized),
        .cmd_valid(mem_cmd_valid),.cmd_ready(mem_cmd_ready),.cmd_write(mem_cmd_write),.cmd_addr(mem_cmd_addr),.cmd_words(mem_cmd_words),
        .cmd_depth_row32(row_depth_request),
        .w_valid(mem_w_valid),.w_ready(mem_w_ready),.w_data(mem_w_data),.w_strb(mem_w_strb),
        .r_valid(mem_r_valid),.r_ready(mem_r_ready),.r_data(mem_r_data),.r_last(mem_r_last),.done(mem_done),.error(mem_error),
        .sd_clk(sd_clk),.sd_cke(sd_cke),.sd_cs_n(sd_cs_n),.sd_ras_n(sd_ras_n),.sd_cas_n(sd_cas_n),.sd_we_n(sd_we_n),
        .sd_ba(sd_ba),.sd_addr(sd_addr),.sd_dq_in(sd_dq_in),.sd_dq_out(sd_dq_out),.sd_dq_oe(sd_dq_oe),.sd_dqm(sd_dqm));
    nano_scanout scanout (
        .clk(clk),.reset(reset),.pixel_ce(pixel_tick),.memory_ready(initialized),.front_id(front_id),
        .pixel(video_rgb565),.hsync(video_hsync),.vsync(video_vsync),.de(video_de),.x(video_x),.y(video_y),
        .vblank_pulse(vblank_pulse),.underflows(scanout_underflows),
        .mem_cmd_valid(scan_cmd_valid),.mem_cmd_ready(mem_cmd_ready[0]),.mem_cmd_write(scan_cmd_write),
        .mem_cmd_addr(scan_cmd_addr),.mem_cmd_words(scan_cmd_words),.mem_w_valid(),.mem_w_ready(mem_w_ready[0]),.mem_w_data(),.mem_w_strb(),
        .mem_r_valid(mem_r_valid[0]),.mem_r_ready(scan_r_ready),.mem_r_data(mem_r_data[0 +:32]),.mem_r_last(mem_r_last[0]),
        .mem_done(mem_done[0]),.mem_error(mem_error[0]));
    nano_texture_cache texture_cache (
        .clk(clk),.reset(reset||texture_reset),.flush(tex_flush),
        .cfg_valid(tex_cfg_valid),.cfg_ready(tex_cfg_ready),.cfg_base(tex_cfg_base),.cfg_width(tex_cfg_width),.cfg_height(tex_cfg_height),
        .cfg_pitch(tex_cfg_pitch),.cfg_repeat_u(tex_cfg_repeat_u),.cfg_repeat_v(tex_cfg_repeat_v),
        .req_valid(tex_req_valid),.req_ready(tex_req_ready),.req_x(tex_req_x),.req_y(tex_req_y),.req_tag(tex_req_tag),
        .rsp_valid(tex_rsp_valid),.rsp_ready(tex_rsp_ready),.rsp_texel(tex_rsp_texel),.rsp_tag(tex_rsp_tag),.fault(tex_fault),
        .mem_cmd_valid(tex_cmd_valid),.mem_cmd_ready(mem_cmd_ready[4]),.mem_cmd_write(tex_cmd_write),.mem_cmd_addr(tex_cmd_addr),.mem_cmd_words(tex_cmd_words),
        .mem_w_valid(tex_w_valid),.mem_w_ready(mem_w_ready[4]),.mem_w_data(tex_w_data),.mem_w_strb(tex_w_strb),
        .mem_r_valid(mem_r_valid[4]),.mem_r_ready(tex_r_ready),.mem_r_data(mem_r_data[128 +:32]),.mem_r_last(mem_r_last[4]),.mem_done(mem_done[4]),.mem_error(mem_error[4]));
    nano_record_setup record_setup (
        .clk(clk),.reset(reset||renderer_reset),.begin_record(record_begin),
        .word_valid(record_load_valid),.word_last(record_load_last),.word_data(record_load_data),
        .tile_x(tile_x_index),.tile_y(tile_y_index),.next(setup_next),
        .finished(setup_finished),.draw(setup_draw),.bad(setup_bad),.more(setup_more),
        .kind(draw_kind),.textured(draw_textured),.corner_colors(draw_corner_colors),
        .color_write(draw_color_write),.depth_test(draw_depth_test),.depth_write(draw_depth_write),
        .key_enable(draw_key_enable),.depth_func(draw_depth_func),.color(draw_color),
        .constant_depth(draw_constant_depth),.key_color(draw_key_color),
        .texture_base(draw_texture_base),.texture_width(draw_texture_width),.texture_height(draw_texture_height),
        .texture_pitch(draw_pitch),.pitch_given(draw_pitch_given),.repeat_u(draw_repeat_u),.repeat_v(draw_repeat_v),
        .window_x0(draw_x0),.window_x1(draw_x1),.window_y0(draw_y0),.window_y1(draw_y1),
        .span_x(draw_span_x),.span_y(draw_span_y),.source_x(draw_source_x),.source_y(draw_source_y),
        .first_x(draw_first_x),.first_y(draw_first_y),.second_x(draw_second_x),.second_y(draw_second_y),
        .blend(draw_blend),.opacity(draw_opacity),.added_color(draw_added_color),.adds_color(draw_adds_color),
        .edge_a(draw_edge_a),.edge_b(draw_edge_b),.edge_we(draw_edge_we),.edge_index(draw_edge_index),.edge_value(draw_edge_value),
        .plane_we(draw_plane_we),.plane_index(draw_plane_index),.plane_slot(draw_plane_slot),.plane_value(draw_plane_value));
    // Sizes above 2^10 decode to zero, which the texture unit rejects.
`ifdef GPU_PREFETCH
    reg [47:0] texture_held;
    always @(posedge clk) if(tile_cmd_valid&&tile_cmd_ready)
        texture_held<={draw_repeat_u,draw_repeat_v,draw_pitch_given,draw_pitch,draw_texture_height,draw_texture_width,draw_texture_base};
`else
    wire [47:0] texture_held={draw_repeat_u,draw_repeat_v,draw_pitch_given,draw_pitch,draw_texture_height,draw_texture_width,draw_texture_base};
`endif
    assign tex_cfg_base={texture_held[20:0],2'b0};
    assign tex_cfg_width=11'd1<<texture_held[24:21];
    assign tex_cfg_height=11'd1<<texture_held[28:25];
    assign tex_cfg_pitch=texture_held[45] ? {5'd0,texture_held[44:29],2'b0} : {11'd0,tex_cfg_width,1'b0};
    assign tex_cfg_repeat_v=texture_held[46];
    assign tex_cfg_repeat_u=texture_held[47];
`ifndef SYNTHESIS
    always @(posedge clk) if(texture_reset!==renderer_reset&&!reset)
        $fatal(1,"texture reset copy differs");
`endif
    nano_tile_renderer tile_renderer (
        .clk(clk),.reset(reset||renderer_reset),
        .in_kind(draw_kind),.in_textured(draw_textured),.in_corner_colors(draw_corner_colors),
        .in_color_write(draw_color_write),.in_depth_test(draw_depth_test),.in_depth_write(draw_depth_write),
        .in_key_enable(draw_key_enable),.in_depth_func(draw_depth_func),.in_constant_color(draw_color),
        .in_constant_depth(draw_constant_depth),.in_key_color(draw_key_color),
        .in_window_x0(draw_x0),.in_window_x1(draw_x1),.in_window_y0(draw_y0),.in_window_y1(draw_y1),
        .in_span_x(draw_span_x),.in_span_y(draw_span_y),.in_point_source_x(draw_source_x),.in_point_source_y(draw_source_y),
        .in_first_x(draw_first_x),.in_first_y(draw_first_y),.in_second_x(draw_second_x),.in_second_y(draw_second_y),
        .in_blend(draw_blend),.in_opacity(draw_opacity),.in_added_color(draw_added_color),.in_adds_color(draw_adds_color),
        .in_edge_a(draw_edge_a),.in_edge_b(draw_edge_b),.edge_we(draw_edge_we),.edge_index(draw_edge_index),.edge_value(draw_edge_value),
        .plane_we(draw_plane_we),.plane_index(draw_plane_index),.plane_slot(draw_plane_slot),.plane_value(draw_plane_value),
        .cmd_valid(tile_cmd_valid),.cmd_ready(tile_cmd_ready),
        .busy(tile_busy),.done(tile_done),.fault(tile_fault),
        .pix_we(tile_pix_we),.pix_write_pair(tile_pix_write_pair),
        .pix_addr(tile_pix_addr),.pix_color(tile_pix_color),.pix_depth(tile_pix_depth),
        .pix_re(tile_pix_re),.pix_raddr(tile_pix_raddr),.pix_rvalid(tile_pix_rvalid),.pix_rcolor(tile_pix_rcolor),.pix_rdepth(tile_pix_rdepth),
        .draw_set(draw_set),.st_re(st_re),.st_raddr(st_raddr),
        .st_we(st_clear_valid ? st_clear_we : 2'b00),.st_addr(st_clear_addr),.st_write_pair(st_clear_pair),
        .st_color({clear_color,clear_color}),.st_depth(clear_depth),.st_rcolor(st_rcolor),.st_rdepth(st_rdepth),
        .tex_flush(tex_flush),.tex_cfg_valid(tex_cfg_valid),.tex_cfg_ready(tex_cfg_ready),
        .tex_req_valid(tex_req_valid),.tex_req_ready(tex_req_ready),.tex_req_x(tex_req_x),.tex_req_y(tex_req_y),.tex_req_tag(tex_req_tag),
        .tex_rsp_valid(tex_rsp_valid),.tex_rsp_ready(tex_rsp_ready),.tex_rsp_texel(tex_rsp_texel),.tex_rsp_tag(tex_rsp_tag),.tex_fault(tex_fault));
    nano_sdp16 reply_ram (.wclk(clk),.wce(1'b1),.we(reply_ram_we),.waddr(reply_ram_waddr),.wdata(reply_ram_wdata),
        .rclk(clk),.rce(1'b1),.re(reply_ram_re),.raddr(reply_ram_raddr),.reset_output(reset),.rdata(reply_ram_rdata));
    nano_sdp32 copy_row_ram (.wclk(clk),.wce(1'b1),.we(copy_ram_we),.waddr(copy_ram_waddr),.wdata(copy_ram_wdata),
        .rclk(clk),.rce(1'b1),.re(copy_ram_re),.raddr(copy_ram_raddr),.reset_output(reset),.rdata(copy_ram_rdata));
    nano_sdp16 upload_ram (.wclk(clk),.wce(1'b1),.we(upload_ram_we),.waddr(upload_ram_waddr),.wdata(upload_ram_wdata),
        .rclk(clk),.rce(1'b1),.re(upload_ram_re),.raddr(upload_ram_raddr),.reset_output(reset),.rdata(upload_ram_rdata));
endmodule
