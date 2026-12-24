`timescale 1ns/1ps
// Record setup joined to the tile renderer the way nano_gpu_core joins them:
// one record per begin_record, up to two draws, then one `done` pulse. A
// malformed record raises `bad` with `done` and draws nothing.
module tile_draw_unit (
    input wire clk, input wire reset,
    input wire begin_record, input wire word_valid, input wire word_last, input wire [31:0] word_data,
    input wire [4:0] tile_x, input wire [3:0] tile_y,
    output reg done, output reg bad, output reg busy, output wire fault,
    input wire [1:0] pix_we, input wire pix_write_pair, input wire [9:0] pix_addr,
    input wire [31:0] pix_color, input wire [23:0] pix_depth,
    input wire pix_re, input wire [9:0] pix_raddr,
    output wire pix_rvalid, output wire [31:0] pix_rcolor, output wire [23:0] pix_rdepth,
    output wire tex_cfg_valid, input wire tex_cfg_ready,
    output wire [20:0] tex_cfg_base, output wire [3:0] tex_cfg_width, output wire [3:0] tex_cfg_height,
    output wire [15:0] tex_cfg_pitch, output wire tex_cfg_repeat_u, output wire tex_cfg_repeat_v,
    output wire tex_req_valid, input wire tex_req_ready,
    output wire signed [31:0] tex_req_x, output wire signed [31:0] tex_req_y, output wire [5:0] tex_req_tag,
    input wire tex_rsp_valid, output wire tex_rsp_ready, input wire [15:0] tex_rsp_texel, input wire [5:0] tex_rsp_tag,
    input wire tex_fault
);
    wire finished, draw, setup_bad, more;
    wire [1:0] kind, depth_func;
    wire textured, corner_colors, color_write, depth_test, depth_write, key_enable;
    wire [23:0] color, constant_depth;
    wire [15:0] key_color;
    wire [9:0] window_x0, window_y0, source_x, first_x, second_x;
    wire [10:0] window_x1, window_y1;
    wire [4:0] span_x, span_y;
    wire [8:0] source_y, first_y, second_y;
    wire [44:0] edge_a, edge_b;
    wire edge_we, plane_we;
    wire [1:0] edge_index, plane_slot;
    wire [29:0] edge_value;
    wire [2:0] plane_index;
    wire [53:0] plane_value;
    wire cmd_ready, renderer_busy, renderer_done;
    localparam [1:0] U_IDLE=0, U_SETUP=1, U_START=2, U_DRAW=3;
    reg [1:0] state;
    reg next;
    integer draws=0;
    wire [1:0] blend; wire [4:0] opacity; wire [23:0] added_color; wire adds_color;
    nano_record_setup setup(.pitch_given(),.texture_base(tex_cfg_base),.texture_width(tex_cfg_width),
        .texture_height(tex_cfg_height),.texture_pitch(tex_cfg_pitch),.repeat_u(tex_cfg_repeat_u),
        .repeat_v(tex_cfg_repeat_v),.bad(setup_bad),.*);
    nano_tile_renderer renderer(.in_constant_color(color),.in_point_source_x(source_x),.in_point_source_y(source_y),
        .in_blend(blend),.in_opacity(opacity),.in_added_color(added_color),.in_adds_color(adds_color),.in_kind(kind),.in_textured(textured),.in_corner_colors(corner_colors),.in_color_write(color_write),.in_depth_test(depth_test),.in_depth_write(depth_write),.in_key_enable(key_enable),.in_depth_func(depth_func),.in_constant_depth(constant_depth),.in_key_color(key_color),.in_window_x0(window_x0),.in_window_x1(window_x1),.in_window_y0(window_y0),.in_window_y1(window_y1),.in_span_x(span_x),.in_span_y(span_y),.in_first_x(first_x),.in_first_y(first_y),.in_second_x(second_x),.in_second_y(second_y),.in_edge_a(edge_a),.in_edge_b(edge_b),
        .cmd_valid(state==U_START),.busy(renderer_busy),.done(renderer_done),.tex_flush(1'b0),
        // Drawing stays in attachment set 0; the store port is unused.
        .draw_set(1'b0),.st_re(1'b0),.st_raddr(10'd0),.st_we(2'd0),.st_addr(10'd0),.st_write_pair(1'b0),
        .st_color(32'd0),.st_depth(24'd0),.st_rcolor(),.st_rdepth(),.*);
    always @(posedge clk) begin
        done<=0; next<=0;
        if(reset) begin state<=U_IDLE; bad<=0; busy<=0; end
        else if(begin_record) begin state<=U_SETUP; bad<=0; busy<=1; end
        else case(state)
        U_SETUP: if(finished&&!next) begin
            if(setup_bad||!draw) begin state<=U_IDLE; done<=1; busy<=0; bad<=setup_bad; end
            else state<=U_START;
        end
        U_START: if(cmd_ready) begin state<=U_DRAW; draws=draws+1; end
        U_DRAW: if(renderer_done) begin
            if(more) begin next<=1; state<=U_SETUP; end
            else begin state<=U_IDLE; done<=1; busy<=0; end
        end
        default: begin end
        endcase
    end
endmodule
