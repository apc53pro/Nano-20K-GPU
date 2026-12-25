// RGB565 nearest-neighbour texture unit. The RAM and address multipliers have
// identical native bindings in synthesis and registered behavioural models in
// simulation. One miss owns one bounded external read; hit initiation interval
// is one clock when the output is ready. No external-memory image is stored in
// this module.
module nano_texture_cache (
    input  wire clk,
    input  wire reset,
    input  wire flush,
    input  wire cfg_valid,
    output wire cfg_ready,
    input  wire [22:0] cfg_base,
    input  wire [10:0] cfg_width,
    input  wire [10:0] cfg_height,
    input  wire [22:0] cfg_pitch,
    input  wire cfg_repeat_u,
    input  wire cfg_repeat_v,
    input  wire req_valid,
    output wire req_ready,
    input  wire signed [31:0] req_x,
    input  wire signed [31:0] req_y,
    input  wire [5:0] req_tag,
    output reg  rsp_valid,
    input  wire rsp_ready,
    output reg  [15:0] rsp_texel,
    output reg  [5:0] rsp_tag,
    output reg  fault,
    output wire mem_cmd_valid,
    input  wire mem_cmd_ready,
    output wire mem_cmd_write,
    output wire [22:0] mem_cmd_addr,
    output wire [4:0] mem_cmd_words,
    output wire mem_w_valid,
    input  wire mem_w_ready,
    output wire [31:0] mem_w_data,
    output wire [3:0] mem_w_strb,
    input  wire mem_r_valid,
    output wire mem_r_ready,
    input  wire [31:0] mem_r_data,
    input  wire mem_r_last,
    input  wire mem_done,
    input  wire mem_error
);
    localparam [2:0] RUN = 3'd0, MISS_COMMAND = 3'd1,
        REFILL = 3'd2, WAIT_DONE = 3'd3;
    reg [2:0] state;
    reg configured;
    reg [22:0] base, pitch;
    reg [10:0] width, height;
    reg repeat_u, repeat_v;
    reg [23:0] extent;
    // 128 lines of 16 texels (eight paired words) in two native 512x32 banks.
    reg [127:0] line_valid;
    // Configuration is held by its producer until cfg_ready. First retain the
    // shifted allocation and independent field checks, then check its end in
    // a separate clock. Activation still occurs only on the ready/valid edge.
    localparam [1:0] CFG_IDLE=0, CFG_RANGE=1, CFG_READY=2;
    reg [1:0] cfg_phase;
    reg [20:0] cfg_extent_words;
    reg cfg_fields_ok, cfg_range_ok, cfg_changed;
    // Tags use a second native RAM, read alongside the linear-address latch.
    // A completed refill forwards its tag until that retained miss advances;
    // this avoids an undefined same-address read/write and a replay bubble.
    reg refill_forward;

    reg [2:0] multiply_valid;
    reg [9:0] multiply_x [0:2];
    reg [5:0] multiply_tag [0:2];
    reg linear_valid;
    reg [21:0] linear_address;
    reg [5:0] linear_tag;
    reg lookup_valid;
    reg [9:0] lookup_address;
    reg [6:0] lookup_slot;
    reg [5:0] lookup_tag;
    reg read_pending, read_texel_odd, read_bank;
    reg [5:0] read_tag;

    reg [21:0] miss_line;
    reg [6:0] miss_slot;
    reg [10:0] miss_tag;
    reg [3:0] read_words;
    reg [3:0] received_words;
    reg [3:0] refill_word_index;
    reg done_seen;

    wire output_advance = !rsp_valid || rsp_ready;
    // Line n (texel address >> 4) uses slot n[6:0] ^ n[13:7]: rows of a
    // power-of-two pitch spread over the cache instead of sharing a few
    // slots. The tag n[17:7] and the slot recover n exactly.
    function [6:0] line_slot;
        input [17:0] line;
        begin line_slot = line[6:0] ^ line[13:7]; end
    endfunction
    wire [6:0] linear_slot = line_slot(linear_address[21:4]);
    wire [10:0] linear_line_tag = linear_address[21:11];
    wire [15:0] tag_data;
    wire [10:0] observed_tag = refill_forward ? miss_tag : tag_data[10:0];
    // A completed refill serves the lookup that waited for it; its valid bit
    // follows one clock later, off the completion path.
    wire line_hit = (refill_forward || line_valid[linear_slot]) && observed_tag == linear_line_tag;
    wire advance = state == RUN && output_advance && (!linear_valid || line_hit);
    wire pipeline_empty = !(|multiply_valid) && !linear_valid && !lookup_valid &&
        !read_pending && !rsp_valid;
    assign cfg_ready = state == RUN && pipeline_empty && !flush &&
        (!cfg_valid || cfg_phase == CFG_READY);
    assign req_ready = configured && !fault && !reset && !flush && !cfg_valid && advance;
    wire accepting = req_valid && req_ready;

    function [9:0] coordinate;
        input signed [31:0] value;
        input [10:0] size;
        input repeating;
        begin
            if (repeating) coordinate = value[9:0] & (size[9:0] - 10'd1);
            else if (value < 0) coordinate = 10'd0;
            else if (value >= $signed({21'd0,size})) coordinate = size[9:0] - 10'd1;
            else coordinate = value[9:0];
        end
    endfunction
    function [33:0] allocation_extent;
        input [22:0] stride;
        input [10:0] rows;
        begin
            case (rows)
                11'd1: allocation_extent = {11'd0,stride};
                11'd2: allocation_extent = {10'd0,stride,1'd0};
                11'd4: allocation_extent = {9'd0,stride,2'd0};
                11'd8: allocation_extent = {8'd0,stride,3'd0};
                11'd16: allocation_extent = {7'd0,stride,4'd0};
                11'd32: allocation_extent = {6'd0,stride,5'd0};
                11'd64: allocation_extent = {5'd0,stride,6'd0};
                11'd128: allocation_extent = {4'd0,stride,7'd0};
                11'd256: allocation_extent = {3'd0,stride,8'd0};
                11'd512: allocation_extent = {2'd0,stride,9'd0};
                11'd1024: allocation_extent = {1'd0,stride,10'd0};
                default: allocation_extent = 34'h3ffffffff;
            endcase
        end
    endfunction
    wire [33:0] new_extent = allocation_extent(cfg_pitch,cfg_height);
    wire width_pot = cfg_width != 0 && (cfg_width & (cfg_width-11'd1)) == 0;
    wire height_pot = cfg_height != 0 && (cfg_height & (cfg_height-11'd1)) == 0;
    wire descriptor_fields_ok = width_pot && height_pot && cfg_width <= 1024 &&
        cfg_height <= 1024 && cfg_base >= 23'h258000 && cfg_base[1:0] == 0 &&
        cfg_pitch[1:0] == 0 && cfg_pitch >= ({12'd0,cfg_width} << 1);
    // A valid base is nonzero, so an allocation of 8 MiB or more cannot fit.
    // Retain that full-width rejection before reducing the aligned end check
    // to words. Low address/stride bits are checked above, never truncated
    // into validity. Equality at the final 8-MiB boundary remains accepted.
    wire [21:0] cfg_allocation_end_words =
        {1'b0,cfg_base[22:2]} + {1'b0,cfg_extent_words};
`ifndef SYNTHESIS
    // The producer owns the tuple until the eventual ready/valid edge. A
    // withdrawn request may change immediately; a held request may not.
    reg [69:0] cfg_held_tuple;
    always @(posedge clk) begin
        if(!reset && !flush && cfg_valid && state == RUN && pipeline_empty) begin
            if(cfg_phase == CFG_IDLE)
                cfg_held_tuple <= {cfg_base,cfg_pitch,cfg_width,cfg_height,cfg_repeat_u,cfg_repeat_v};
            else if(cfg_held_tuple !== {cfg_base,cfg_pitch,cfg_width,cfg_height,cfg_repeat_u,cfg_repeat_v})
                $fatal(1,"texture descriptor changed before configuration acceptance");
        end
    end
`endif
    wire [9:0] accepted_x = coordinate(req_x,width,repeat_u);
    wire [9:0] accepted_y = coordinate(req_y,height,repeat_v);
    wire [21:0] pitch_words = pitch[22:1];
    wire signed [35:0] low_product, high_product;
    nano_mult18 low_address_multiplier (
        .clk(clk), .ce(advance), .reset(reset),
        .a($signed({8'd0,accepting ? accepted_y : 10'd0})),
        .b($signed({1'b0,pitch_words[16:0]})), .product(low_product));
    nano_mult18 high_address_multiplier (
        .clk(clk), .ce(advance), .reset(reset),
        .a($signed({8'd0,accepting ? accepted_y : 10'd0})),
        .b($signed({13'd0,pitch_words[21:17]})), .product(high_product));
    // The signed-native operands are nonnegative: Y has ten bits, the low
    // stride limb seventeen and its high limb five. Their exact products need
    // 27 and 15 bits. Trimming provably-zero native outputs avoids creating a
    // fictitious 54-bit address adder solely because DOUT is always 36 bits.
    wire [32:0] address_sum = {6'd0,low_product[26:0]} +
        {1'b0,high_product[14:0],17'd0} + {23'd0,multiply_x[2]};

    // Pair each even/odd texel in one native word. A refill response writes
    // both halves on its acceptance edge. Short final lines still zero-fill
    // their remaining words without reading beyond the declared allocation.
    assign mem_r_ready = state == REFILL && received_words < read_words;
    wire accepting_word = mem_r_valid && mem_r_ready;
    wire refill_padding = state == REFILL && received_words == read_words;
    wire cache_write_enable = (accepting_word || refill_padding) && !reset && !mem_error;
    wire [31:0] cache_write_data = accepting_word ? mem_r_data : 32'd0;
    wire cache_read_enable = state == RUN && output_advance && lookup_valid;
    wire [31:0] cache_data_low, cache_data_high;
    wire [31:0] cache_data = read_bank ? cache_data_high : cache_data_low;
    nano_sdp32 cache_ram_low (
        .wclk(clk), .wce(1'b1), .we(cache_write_enable && !miss_slot[6]),
        .waddr({miss_slot[5:0],refill_word_index[2:0]}), .wdata(cache_write_data),
        .rclk(clk), .rce(1'b1), .re(cache_read_enable),
        .raddr({lookup_slot[5:0],lookup_address[3:1]}),
        .reset_output(reset), .rdata(cache_data_low));
    nano_sdp32 cache_ram_high (
        .wclk(clk), .wce(1'b1), .we(cache_write_enable && miss_slot[6]),
        .waddr({miss_slot[5:0],refill_word_index[2:0]}), .wdata(cache_write_data),
        .rclk(clk), .rce(1'b1), .re(cache_read_enable),
        .raddr({lookup_slot[5:0],lookup_address[3:1]}),
        .reset_output(reset), .rdata(cache_data_high));

    wire [23:0] miss_byte_offset = {1'b0,miss_line,1'b0};
    wire [23:0] remaining_bytes = extent - miss_byte_offset;
    wire [3:0] bounded_read_words = remaining_bytes >= 32 ? 4'd8 : {1'b0,remaining_bytes[4:2]};
    assign mem_cmd_valid = state == MISS_COMMAND && !fault;
    assign mem_cmd_write = 1'b0;
    assign mem_cmd_addr = base + miss_byte_offset[22:0];
    assign mem_cmd_words = {1'b0,bounded_read_words};
    assign mem_w_valid = 1'b0;
    assign mem_w_data = 32'd0;
    assign mem_w_strb = 4'd0;
    wire received_all = received_words + (accepting_word ? 4'd1 : 4'd0) == read_words;
    wire wrong_last = accepting_word && mem_r_last != received_all;
    wire early_done = (state == REFILL || state == WAIT_DONE) && mem_done && !received_all;
    wire last_cache_write = cache_write_enable && refill_word_index == 7;
    wire refill_complete = (last_cache_write || state == WAIT_DONE) && (done_seen || mem_done);
    // Accept an on-edge completion only when that handshake completes the
    // expected payload; a failed refill must not make its line visible.
    wire publish_tag = refill_complete && !reset && !flush && !mem_error &&
        !fault && !wrong_last && !early_done;
    nano_sdp16 tag_ram (
        .wclk(clk), .wce(1'b1), .we(publish_tag),
        .waddr({3'b0,miss_slot}), .wdata({5'b0,miss_tag}),
        .rclk(clk), .rce(1'b1), .re(advance && multiply_valid[2] && !reset && !flush),
        .raddr({3'b0,line_slot(address_sum[21:4])}), .reset_output(reset), .rdata(tag_data));
    integer i;
    always @(posedge clk) begin
        if (reset) begin
            state <= RUN; configured <= 0; base <= 0; pitch <= 0;
            width <= 0; height <= 0; repeat_u <= 0; repeat_v <= 0; extent <= 0;
            cfg_phase <= CFG_IDLE; cfg_extent_words <= 0;
            cfg_fields_ok <= 0; cfg_range_ok <= 0; cfg_changed <= 0;
            line_valid <= 0; refill_forward <= 0; multiply_valid <= 0; linear_valid <= 0;
            lookup_valid <= 0; read_pending <= 0; read_texel_odd <= 0; read_bank <= 0; rsp_valid <= 0;
            lookup_slot <= 0;
            rsp_texel <= 0; rsp_tag <= 0; fault <= 0;
            linear_address <= 0; linear_tag <= 0; lookup_address <= 0; lookup_tag <= 0;
            read_tag <= 0; miss_line <= 0; miss_slot <= 0; miss_tag <= 0;
            read_words <= 0; received_words <= 0; refill_word_index <= 0; done_seen <= 0;
            for (i=0;i<3;i=i+1) begin multiply_x[i] <= 0; multiply_tag[i] <= 0; end
        end else begin
            if (rsp_valid && rsp_ready) rsp_valid <= 0;
            if (output_advance && read_pending) begin
                rsp_valid <= 1;
                rsp_texel <= read_texel_odd ? cache_data[31:16] : cache_data[15:0];
                rsp_tag <= read_tag;
                read_pending <= 0;
            end
            if (flush) begin
                if (state != RUN || !pipeline_empty) fault <= 1;
                else line_valid <= 0;
            end
            // Withdrawing an unaccepted configuration or flushing cancels
            // preparation without changing the active descriptor or tags.
            if (!cfg_valid || flush || state != RUN) cfg_phase <= CFG_IDLE;
            else if (pipeline_empty) begin
                case (cfg_phase)
                CFG_IDLE: begin
                    cfg_extent_words <= new_extent[22:2];
                    cfg_fields_ok <= descriptor_fields_ok && !(|new_extent[33:23]);
                    cfg_changed <= !configured || base != cfg_base || pitch != cfg_pitch ||
                        width != cfg_width || height != cfg_height;
                    cfg_phase <= CFG_RANGE;
                end
                CFG_RANGE: begin
                    cfg_range_ok <= cfg_fields_ok && cfg_allocation_end_words <= 22'h200000;
                    cfg_phase <= CFG_READY;
                end
                CFG_READY: if (cfg_ready) cfg_phase <= CFG_IDLE;
                default: cfg_phase <= CFG_IDLE;
                endcase
            end
            if (cfg_valid && cfg_ready) begin
                if (!cfg_range_ok) fault <= 1;
                else begin
                    if (cfg_changed) line_valid <= 0;
                    base <= cfg_base; pitch <= cfg_pitch; width <= cfg_width;
                    height <= cfg_height; extent <= {1'b0,cfg_extent_words,2'b0};
                    repeat_u <= cfg_repeat_u; repeat_v <= cfg_repeat_v;
                    configured <= 1;
                end
            end
            if (refill_forward) line_valid[miss_slot] <= 1;
            if (state == RUN && output_advance) begin
                if (lookup_valid) begin
                    read_pending <= 1; read_texel_odd <= lookup_address[0];
                    read_bank <= lookup_slot[6];
                    read_tag <= lookup_tag; lookup_valid <= 0;
                end
                if (linear_valid) begin
                    if (line_hit) begin
                        lookup_address <= linear_address[9:0];
                        lookup_slot <= linear_slot;
                        lookup_tag <= linear_tag; lookup_valid <= 1;
                    end else begin
                        miss_line <= {linear_address[21:4],4'd0};
                        miss_slot <= linear_slot; miss_tag <= linear_line_tag;
                        line_valid[linear_slot] <= 0;
                        refill_word_index <= 0; received_words <= 0; done_seen <= 0;
                        state <= MISS_COMMAND;
                    end
                end
            end
            if (advance) begin
                refill_forward <= 0;
                multiply_valid <= {multiply_valid[1:0],accepting};
                for (i=2;i>0;i=i-1) begin
                    multiply_x[i] <= multiply_x[i-1];
                    multiply_tag[i] <= multiply_tag[i-1];
                end
                multiply_x[0] <= accepted_x; multiply_tag[0] <= req_tag;
                linear_valid <= multiply_valid[2];
                if (multiply_valid[2]) begin
                    if (|address_sum[32:22] || {1'b0,address_sum[21:0],1'b0} >= extent)
                        fault <= 1;
                    linear_address <= address_sum[21:0];
                    linear_tag <= multiply_tag[2];
                end
            end
            if (state == MISS_COMMAND && mem_cmd_valid && mem_cmd_ready) begin
                if (remaining_bytes == 0 || miss_byte_offset >= extent || bounded_read_words == 0)
                    fault <= 1;
                read_words <= bounded_read_words;
                state <= REFILL;
            end
            if ((state == REFILL || state == WAIT_DONE) && mem_done) done_seen <= 1;
            if (cache_write_enable) refill_word_index <= refill_word_index + 4'd1;
            if (accepting_word) received_words <= received_words + 4'd1;
            if (wrong_last || early_done) fault <= 1;
            if (last_cache_write && !refill_complete) state <= WAIT_DONE;
            if (refill_complete) begin
                state <= RUN;
                if (publish_tag) refill_forward <= 1;
                else linear_valid <= 0;
            end
            if (mem_error && state != RUN) begin
                // The service's error completes/abandons this transaction.
                // Preserve the sticky error rather than inventing texels.
                fault <= 1; state <= RUN; line_valid <= 0;
                multiply_valid <= 0; linear_valid <= 0; lookup_valid <= 0;
                read_pending <= 0; rsp_valid <= 0;
            end
        end
    end
    // Reserved write-channel signals remain connected at the public boundary
    // so the texture client has the same bus shape as the other GPU clients.
    wire unused_write_ready = mem_w_ready;
endmodule
