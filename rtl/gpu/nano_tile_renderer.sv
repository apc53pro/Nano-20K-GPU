// Functional tiled rasterizer for compact draw records.
// All attachment state uses native Gowin-compatible synchronous RAM ports.
// nano_record_setup supplies a clipped, nonempty window, live drawing state,
// edge values at the window's first pixel and the plane words. An aligned
// rectangle can accept two covered samples per edge after setup.
// Textured fragments use a 64-context native-RAM pipeline with ordered
// retirement. The RTL simulator supplies the authoritative cycle count.
`ifdef GPU_OPACITY
 `define GPU_BLEND
`endif
`ifdef GPU_ADDITIVE
 `define GPU_BLEND
`endif
`ifdef GPU_DARKEN
 `define GPU_BLEND
`endif
`ifdef GPU_BLEND
 `define GPU_EFFECTS
`endif
`ifdef GPU_ADDED
 `define GPU_EFFECTS
`endif
module nano_tile_renderer (
    input wire clk, input wire reset,
    // Drawing state, stable while a draw is active.
    input wire [1:0] in_kind, input wire in_textured, input wire in_corner_colors,
    input wire in_color_write, input wire in_depth_test, input wire in_depth_write,
    input wire in_key_enable, input wire [1:0] in_depth_func,
    input wire [23:0] in_constant_color, input wire [23:0] in_constant_depth, input wire [15:0] in_key_color,
    input wire [9:0] in_window_x0, input wire [10:0] in_window_x1,
    input wire [9:0] in_window_y0, input wire [10:0] in_window_y1,
    input wire [4:0] in_span_x, input wire [4:0] in_span_y,
    input wire [9:0] in_point_source_x, input wire [8:0] in_point_source_y,
    input wire [9:0] in_first_x, input wire [8:0] in_first_y,
    input wire [9:0] in_second_x, input wire [8:0] in_second_y,
    input wire [1:0] in_blend, input wire [4:0] in_opacity, input wire [23:0] in_added_color, input wire in_adds_color,
    input wire [44:0] in_edge_a, input wire [44:0] in_edge_b,
    input wire edge_we, input wire [1:0] edge_index, input wire [29:0] edge_value,
    input wire plane_we, input wire [2:0] plane_index, input wire [1:0] plane_slot,
    input wire [53:0] plane_value,
    input wire cmd_valid, output wire cmd_ready,
    output wire busy, output reg done, output wire fault,
    // External attachment port: pix_we[0] writes color, pix_we[1] depth.
    // A pair write uses pix_addr[9:1], both RGB565 halfwords and the same
    // depth for both pixels. A single write takes color from the low half.
    input wire [1:0] pix_we, input wire [9:0] pix_addr,
    input wire pix_write_pair,
    input wire [31:0] pix_color, input wire [23:0] pix_depth,
    input wire pix_re, input wire [9:0] pix_raddr,
    // Color reads always return even/odd pixels in low/high halfwords;
    // depth remains selected by the parity of the accepted read address.
    output reg pix_rvalid, output wire [31:0] pix_rcolor,
    output wire [23:0] pix_rdepth,
    // Two attachment sets. Drawing and the pix_* port use draw_set; the
    // store port (st_*) reads and clears the other set, so the core writes a
    // finished tile back to SDRAM while the next one renders. The core flips
    // draw_set only between tiles, while this renderer is idle.
    input wire draw_set,
    input wire st_re, input wire [9:0] st_raddr,
    input wire [1:0] st_we, input wire [9:0] st_addr, input wire st_write_pair,
    input wire [31:0] st_color, input wire [23:0] st_depth,
    output wire [31:0] st_rcolor, output wire [23:0] st_rdepth,
    input wire tex_flush,
    output wire tex_cfg_valid, input wire tex_cfg_ready,
    output wire tex_req_valid, input wire tex_req_ready,
    output wire signed [31:0] tex_req_x, output wire signed [31:0] tex_req_y,
    output wire [5:0] tex_req_tag,
    input wire tex_rsp_valid, output wire tex_rsp_ready,
    input wire [15:0] tex_rsp_texel, input wire [5:0] tex_rsp_tag,
    input wire tex_fault
);
`ifdef GPU_PREFETCH
    // The draw being rendered. The record setup works on the next one meanwhile:
    // its edge values wait in edge_next_value and its planes in the other half of
    // the plane memories, until this renderer accepts the command.
    wire accept_draw=cmd_valid&&cmd_ready;
    reg [1:0] kind;
    reg textured;
    reg corner_colors;
    reg color_write;
    reg depth_test;
    reg depth_write;
    reg key_enable;
    reg [1:0] depth_func;
    reg [23:0] constant_color;
    reg [23:0] constant_depth;
    reg [15:0] key_color;
    reg [9:0] window_x0;
    reg [10:0] window_x1;
    reg [9:0] window_y0;
    reg [10:0] window_y1;
    reg [4:0] span_x;
    reg [4:0] span_y;
    reg [9:0] point_source_x;
    reg [8:0] point_source_y;
    reg [9:0] first_x;
    reg [8:0] first_y;
    reg [9:0] second_x;
    reg [8:0] second_y;
    reg [1:0] blend;
    reg [4:0] opacity;
    reg [23:0] added_color;
    reg adds_color;
    reg [44:0] edge_a;
    reg [44:0] edge_b;
    always @(posedge clk) if(accept_draw) begin
        kind<=in_kind;
        textured<=in_textured;
        corner_colors<=in_corner_colors;
        color_write<=in_color_write;
        depth_test<=in_depth_test;
        depth_write<=in_depth_write;
        key_enable<=in_key_enable;
        depth_func<=in_depth_func;
        constant_color<=in_constant_color;
        constant_depth<=in_constant_depth;
        key_color<=in_key_color;
        window_x0<=in_window_x0;
        window_x1<=in_window_x1;
        window_y0<=in_window_y0;
        window_y1<=in_window_y1;
        span_x<=in_span_x;
        span_y<=in_span_y;
        point_source_x<=in_point_source_x;
        point_source_y<=in_point_source_y;
        first_x<=in_first_x;
        first_y<=in_first_y;
        second_x<=in_second_x;
        second_y<=in_second_y;
        blend<=in_blend;
        opacity<=in_opacity;
        added_color<=in_added_color;
        adds_color<=in_adds_color;
        edge_a<=in_edge_a;
        edge_b<=in_edge_b;
    end
    reg plane_bank;
    always @(posedge clk) if(reset) plane_bank<=0; else if(accept_draw) plane_bank<=!plane_bank;
    wire plane_write_bank=!plane_bank;
    reg [29:0] edge_waiting [0:2];
    always @(posedge clk) if(edge_we) edge_waiting[edge_index]<=edge_value;
`else
    wire [1:0] kind=in_kind;
    wire textured=in_textured;
    wire corner_colors=in_corner_colors;
    wire color_write=in_color_write;
    wire depth_test=in_depth_test;
    wire depth_write=in_depth_write;
    wire key_enable=in_key_enable;
    wire [1:0] depth_func=in_depth_func;
    wire [23:0] constant_color=in_constant_color;
    wire [23:0] constant_depth=in_constant_depth;
    wire [15:0] key_color=in_key_color;
    wire [9:0] window_x0=in_window_x0;
    wire [10:0] window_x1=in_window_x1;
    wire [9:0] window_y0=in_window_y0;
    wire [10:0] window_y1=in_window_y1;
    wire [4:0] span_x=in_span_x;
    wire [4:0] span_y=in_span_y;
    wire [9:0] point_source_x=in_point_source_x;
    wire [8:0] point_source_y=in_point_source_y;
    wire [9:0] first_x=in_first_x;
    wire [8:0] first_y=in_first_y;
    wire [9:0] second_x=in_second_x;
    wire [8:0] second_y=in_second_y;
    wire [1:0] blend=in_blend;
    wire [4:0] opacity=in_opacity;
    wire [23:0] added_color=in_added_color;
    wire adds_color=in_adds_color;
    wire [44:0] edge_a=in_edge_a;
    wire [44:0] edge_b=in_edge_b;
    wire plane_bank=1'b0, plane_write_bank=1'b0;
`endif
    localparam [3:0] IDLE=0, START=1, SEED_CAPTURE=2, CONFIG=3, RASTER=8,
        ROW_SKIP=9, RASTER_SKIP4=10, DRAIN=11, FAILED=12;
    reg [3:0] state /*verilator public_flat_rd*/;
    reg sticky_fault;
    assign fault=sticky_fault;
    wire need_texture /*verilator public_flat_rd*/=textured&&(color_write||key_enable);
    reg signed [10:0] x;
    reg signed [9:0] y;
    wire signed [10:0] x0=$signed({1'b0,window_x0}), x1=$signed(window_x1);
    wire signed [9:0] y0=$signed(window_y0), y1=$signed(window_y1[9:0]);
    // Every window spans at most 32 candidates per axis. Store the candidates
    // remaining after the current sample.
    reg [4:0] remaining_x,remaining_y;
    reg signed [11:0] source_x, source_y;
    wire signed [11:0] source_start_x=$signed({2'b0,point_source_x})+x0-$signed({2'b0,first_x});
    reg signed [10:0] line_end_x; reg signed [9:0] line_end_y;
    reg signed [11:0] line_dx, line_dy, line_error;
    reg line_sx, line_sy;                    // 1: step up
    // The low four bits of an edge value never change while stepping.
    reg signed [29:0] edge_row [0:2], edge_current [0:2];
    // Planes keep only the bits a covered pixel can need: it lies inside the
    // triangle, so its value lies between the corner values even when the
    // stepping wraps outside. Order: z, r, g, b, q, u, v.
    function automatic integer plane_bits(input integer p);
        plane_bits=p==0?42:((p<4||p==7)?28:(p==4?40:45));
    endfunction
`ifdef GPU_ADDED
    localparam integer PLANES=8, FACTOR_BITS=32;
`else
    localparam integer PLANES=7, FACTOR_BITS=24;
`endif
    wire signed [53:0] plane_current [0:PLANES-1];
    reg plane_load_row, plane_load;
    // Saturate before narrowing. The old generic quantizer built a 49-bit
    // rounded integer and comparison even though only D24 or RGB8 can escape.
    // Negative fixed-point values clamp to zero; nonnegative upper bits or a
    // rounded carry saturate. Guard/sticky/LSB implements exact ties-to-even.
    function automatic [23:0] quantize_depth;
        input signed [41:0] value;
        reg [24:0] rounded;
        begin
            rounded={1'b0,value[39:16]}+
                (value[15]&&((|value[14:0])||value[16]));
            if(value[41]) quantize_depth=0;
            else if(value[40]||rounded[24]) quantize_depth=24'hffffff;
            else quantize_depth=rounded[23:0];
        end
    endfunction
    function automatic [15:0] pack_color;
        input [23:0] rgb;
        begin pack_color={rgb[7:3],rgb[15:10],rgb[23:19]}; end
    endfunction
    function automatic [7:0] quantize_color;
        input signed [27:0] value;
        reg [8:0] rounded;
        begin
            rounded={1'b0,value[23:16]}+
                (value[15]&&((|value[14:0])||value[16]));
            if(value[27]) quantize_color=0;
            else if((|value[26:24])||rounded[8]) quantize_color=8'hff;
            else quantize_color=rounded[7:0];
        end
    endfunction
    function automatic depth_pass;
        input [23:0] incoming,stored;
        begin
            case(depth_func)
            0:depth_pass=incoming<stored;
            1:depth_pass=incoming<=stored;
            default:depth_pass=1'b1;
            endcase
        end
    endfunction
    // Coverage. Edge coefficients already have the winding applied; a zero
    // edge value is inside on top and left edges.
    wire [2:0] rises, inclusive, edge_inside;
    generate for(genvar e=0;e<3;e=e+1) begin:edge_rules
        wire signed [14:0] a=edge_a[15*e +:15], b=edge_b[15*e +:15];
        wire a_zero=a==0;
        assign rises[e]=!a[14]&&!a_zero;
        assign inclusive[e]=rises[e]||(a_zero&&!b[14]&&(|b));
        assign edge_inside[e]=!edge_current[e][29]&&(inclusive[e]||(|edge_current[e]));
    end endgenerate
    // Rectangles and sprites raster only inside their window. Lines keep the
    // test registered, updated with every position change, which keeps four
    // comparators off the raster-advance path.
    reg line_inside;
    wire inside_sample /*verilator public_flat_rd*/=(kind==0)?(&edge_inside):((kind==2)?line_inside:1'b1);
    // Row exit. An edge that never rises to the right and fails here fails
    // for the rest of the row. ROW_SKIP takes the row step one clock later,
    // after the dy coefficient read; worthwhile with two samples remaining.
    wire row_exit /*verilator public_flat_rd*/=(state==RASTER)&&(kind==0)&&(|remaining_x[4:1])&&
        (|(~edge_inside&~rises));
    // An even x and a nonzero lookahead count guarantee the second sample is
    // in the same clipped row.
`ifdef GPU_BLEND
    wire blending=|blend;
`else
    wire blending=1'b0;
`endif
    wire rectangle_pair=(kind==1)&&!x[0]&&(|remaining_x)&&!blending;
    wire [9:0] sample_addr={y[4:0],x[4:0]};
    wire [23:0] sample_depth=(kind==0)?quantize_depth(plane_current[0][41:0]):constant_depth;
    wire [7:0] sample_r=quantize_color(plane_current[1][27:0]);
    wire [7:0] sample_g=quantize_color(plane_current[2][27:0]);
    wire [7:0] sample_b=quantize_color(plane_current[3][27:0]);
    wire [23:0] sample_color=corner_colors?{sample_b,sample_g,sample_r}:constant_color;
`ifdef GPU_ADDED
    wire [7:0] sample_amount=adds_color?quantize_color(plane_current[7][27:0]):8'd0;
    wire [FACTOR_BITS-1:0] sample_factor={sample_amount,sample_color};
`else
    wire [FACTOR_BITS-1:0] sample_factor=sample_color;
`endif

    reg pending,pending_pair;
    reg [9:0] pending_addr;
    reg [23:0] pending_depth;
    reg [15:0] pending_color;
    wire fragment_ready /*verilator public_flat_rd*/,fragment_busy,fragment_fault,fragment_retired;
    wire fragment_color_write,fragment_depth_write;
    wire [9:0] fragment_address;
    wire [23:0] fragment_depth;
    wire [15:0] fragment_color;
    wire [31:0] set_color [0:1], set_depth_even [0:1], set_depth_odd [0:1];
    wire [31:0] ram_color=set_color[draw_set];
    wire [31:0] ram_depth_even=set_depth_even[draw_set], ram_depth_odd=set_depth_odd[draw_set];
    reg depth_read_odd;
    wire [23:0] stored_depth=depth_read_odd?ram_depth_odd[23:0]:ram_depth_even[23:0];
    // The depth test runs on all four RAM outputs at once, so the set and
    // parity selects follow the comparators instead of sitting between the
    // RAM outputs and their carry chains (63 MHz timing). Same results.
    wire [1:0] set_even_pass, set_odd_pass;
    // Written out rather than calling depth_pass: a continuous assignment
    // re-evaluates on its operands, and the function reads depth_func
    // implicitly.
    for(genvar set=0;set<2;set=set+1) begin:depth_compare
        wire [23:0] even=set_depth_even[set][23:0], odd=set_depth_odd[set][23:0];
        assign set_even_pass[set]=depth_func==0?pending_depth<even:(depth_func==1?pending_depth<=even:1'b1);
        assign set_odd_pass[set]=depth_func==0?pending_depth<odd:(depth_func==1?pending_depth<=odd:1'b1);
    end
    wire stored_pass=depth_read_odd?set_odd_pass[draw_set]:set_even_pass[draw_set];
    wire fast_commit=pending&&(!depth_test||stored_pass)&&!fault&&!reset;
    wire pair_odd_commit=pending&&pending_pair&&
        (!depth_test||set_odd_pass[draw_set])&&!fault&&!reset;
`ifndef SYNTHESIS
    always @(posedge clk) if(!reset&&pending&&(stored_pass!==depth_pass(pending_depth,stored_depth)||
        set_odd_pass[draw_set]!==depth_pass(pending_depth,ram_depth_odd[23:0])))
        $fatal(1,"parallel depth test differs");
`endif
    wire ext_write=(state==IDLE)&&(|pix_we)&&!fault&&!reset;
    wire drawn_color=(fast_commit&&color_write)||(fragment_color_write&&!fault&&!reset);
    wire color_primary_we=(ext_write&&pix_we[0])||(drawn_color&&!blending);
    wire depth_primary_we=(ext_write&&pix_we[1])||(fast_commit&&depth_write)||(fragment_depth_write&&!fault&&!reset);
    wire color_odd_extra=pair_odd_commit&&color_write;
    wire depth_odd_extra=pair_odd_commit&&depth_write;
    wire color_we=color_primary_we||color_odd_extra;
    wire depth_we=depth_primary_we||depth_odd_extra;
    wire [9:0] write_addr=ext_write?pix_addr:(fragment_retired?fragment_address:pending_addr);
    wire [15:0] write_color=ext_write?pix_color[15:0]:(fragment_retired?fragment_color:pending_color);
    wire [23:0] write_depth=ext_write?pix_depth:(fragment_retired?fragment_depth:pending_depth);
    wire sample_re=(state==RASTER)&&inside_sample&&depth_test&&(!need_texture||fragment_ready)&&!fault&&!reset;
    wire external_re=(state==IDLE)&&pix_re&&!fault&&!reset;
    wire [9:0] read_addr=external_re?pix_raddr:sample_addr;
    wire pair_write=ext_write&&pix_write_pair;
    wire write_even=pair_write||!write_addr[0];
    wire write_odd=pair_write||write_addr[0];
    // The paired rectangle shares the primary address and constant values.
    // Each pixel's depth outcome independently enables its color bank.
    // Blending: read the stored color of a finished pixel, mix, write it back.
    // result = (new*A + old*B + 128) >> 8 per RGB565 channel, factors 0..256.
    // A draw covers a pixel once and DRAIN empties this pipeline, so no pixel
    // is read while an earlier result for it is still on its way.
    wire blend_out, blend_busy;
    wire [9:0] blend_address;
    wire [15:0] blend_color;
`ifdef GPU_BLEND
 `ifdef GPU_OPACITY
    localparam HAS_OPACITY=1;
 `else
    localparam HAS_OPACITY=0;
 `endif
 `ifdef GPU_ADDITIVE
    localparam HAS_ADDITIVE=1;
 `else
    localparam HAS_ADDITIVE=0;
 `endif
 `ifdef GPU_DARKEN
    localparam HAS_DARKEN=1;
 `else
    localparam HAS_DARKEN=0;
 `endif
    wire blend_in=blending&&drawn_color;
    reg [4:0] blend_valid;
    reg [9:0] blend_at [0:4];
    reg [15:0] blend_new, blend_result;
    assign blend_busy=|blend_valid; assign blend_out=blend_valid[4]&&!fault&&!reset;
    assign blend_address=blend_at[4]; assign blend_color=blend_result;
    wire [15:0] blend_old=blend_at[0][0]?ram_color[31:16]:ram_color[15:0];
    wire additive=HAS_ADDITIVE&&(blend==2||!(HAS_OPACITY||HAS_DARKEN));
    wire darken=HAS_DARKEN&&(blend==3||!(HAS_OPACITY||HAS_ADDITIVE));
    wire [8:0] weight={opacity,4'd0};
    wire [8:0] new_weight=darken?9'd0:weight;
    wire [5:0] new_channel [0:2], old_channel [0:2];
    wire [7:0] new_wide [0:2];
    assign new_channel[0]={1'b0,blend_new[4:0]}; assign new_channel[1]=blend_new[10:5]; assign new_channel[2]={1'b0,blend_new[15:11]};
    assign old_channel[0]={1'b0,blend_old[4:0]}; assign old_channel[1]=blend_old[10:5]; assign old_channel[2]={1'b0,blend_old[15:11]};
    assign new_wide[0]={blend_new[4:0],blend_new[4:2]}; assign new_wide[1]={blend_new[10:5],blend_new[10:9]};
    assign new_wide[2]={blend_new[15:11],blend_new[15:13]};
    wire [15:0] mixed;
    generate for(genvar c=0;c<3;c=c+1) begin:mix
        localparam integer N=c==1?6:5, AT=c==0?0:(c==1?5:11);
        wire [35:0] new_product, old_product;
        if(HAS_OPACITY||HAS_ADDITIVE) begin:new_side
            nano_mult18 m(.clk(clk),.ce(1'b1),.reset(reset),.a({12'd0,new_channel[c]}),.b({9'd0,new_weight}),.product(new_product));
        end else begin:no_new assign new_product=0; end
        if(HAS_OPACITY||HAS_DARKEN) begin:old_side
            wire [8:0] old_weight=additive?9'd256:(darken?{1'b0,new_wide[c]}+{8'd0,new_wide[c][7]}:9'd256-weight);
            nano_mult18 m(.clk(clk),.ce(1'b1),.reset(reset),.a({12'd0,old_channel[c]}),.b({9'd0,old_weight}),.product(old_product));
        end else begin:kept
            reg [5:0] k0,k1,k2;
            always @(posedge clk) begin k0<=old_channel[c]; k1<=k0; k2<=k1; end
            assign old_product={22'd0,k2,8'd0};
        end
        wire [15:0] sum=new_product[15:0]+old_product[15:0]+16'd128;
        wire over=HAS_ADDITIVE&&(|sum[15:8+N]);
        assign mixed[AT +:N]=sum[8 +:N]|{N{over}};
    end endgenerate
    always @(posedge clk) begin
        if(reset||fault) blend_valid<=0; else blend_valid<={blend_valid[3:0],blend_in};
        blend_at[0]<=write_addr; for(integer j=1;j<5;j=j+1) blend_at[j]<=blend_at[j-1];
        blend_new<=write_color; blend_result<=mixed;
    end
    wire color_re=external_re||blend_in;
    wire [9:0] color_raddr=state==IDLE?pix_raddr:write_addr;
`else
    assign blend_out=0; assign blend_busy=0; assign blend_address=0; assign blend_color=0;
    wire color_re=external_re;
    wire [9:0] color_raddr=read_addr;
`endif
    wire color_even_we=(color_primary_we&&write_even)||(blend_out&&!blend_address[0]);
    wire color_odd_we=(color_primary_we&&write_odd)||color_odd_extra||(blend_out&&blend_address[0]);
    wire [8:0] color_waddr=blend_out?blend_address[9:1]:write_addr[9:1];
    wire [15:0] color_even_data=blend_out?blend_color:pair_write?pix_color[15:0]:write_color;
    wire [15:0] color_odd_data=blend_out?blend_color:pair_write?pix_color[31:16]:write_color;
    wire depth_re=external_re||sample_re;
    always @(posedge clk)
        if(reset)depth_read_odd<=0;
        else if(depth_re)depth_read_odd<=read_addr[0];
    // Store side: color pairs or single depth pixels, as the core's former
    // external port read and cleared them, on the set that is not drawing.
    wire st_write=(|st_we)&&!reset;
    wire st_write_even=st_write_pair||!st_addr[0];
    wire st_write_odd=st_write_pair||st_addr[0];
    wire [15:0] st_color_odd=st_write_pair?st_color[31:16]:st_color[15:0];
    reg st_read_odd;
    always @(posedge clk)
        if(reset)st_read_odd<=0;
        else if(st_re)st_read_odd<=st_raddr[0];
    // Each attachment bank owns one pixel parity. Thus reading the next
    // pixel while committing the preceding one never introduces a same-word
    // collision: equal bank/address still means the same original pixel.
    // Pair clearing and paired rectangles can use both ports together.
    // Every bank writes whole words. The SDPB x32 byte enables (ADA[3:0])
    // are not used: on the board a write enabling only the low half also
    // wrote the high half (2026-12-04), although the vendor model says not.
    generate for(genvar set=0;set<2;set=set+1) begin:attachment
        wire drawing=draw_set==set;
        wire [15:0] color_even_out, color_odd_out;
        nano_sdp16 color_even_ram(.wclk(clk),.wce(1'b1),
            .we(drawing?color_even_we:(st_write&&st_we[0]&&st_write_even)),
            .waddr({1'b0,drawing?color_waddr:st_addr[9:1]}),
            .wdata(drawing?color_even_data:st_color[15:0]),
            .rclk(clk),.rce(1'b1),.re(drawing?color_re:st_re),
            .raddr({1'b0,drawing?color_raddr[9:1]:st_raddr[9:1]}),.reset_output(reset),.rdata(color_even_out));
        nano_sdp16 color_odd_ram(.wclk(clk),.wce(1'b1),
            .we(drawing?color_odd_we:(st_write&&st_we[0]&&st_write_odd)),
            .waddr({1'b0,drawing?color_waddr:st_addr[9:1]}),
            .wdata(drawing?color_odd_data:st_color_odd),
            .rclk(clk),.rce(1'b1),.re(drawing?color_re:st_re),
            .raddr({1'b0,drawing?color_raddr[9:1]:st_raddr[9:1]}),.reset_output(reset),.rdata(color_odd_out));
        assign set_color[set]={color_odd_out,color_even_out};
        nano_sdp32 depth_even_ram(.wclk(clk),.wce(1'b1),
            .we(drawing?(depth_primary_we&&write_even):(st_write&&st_we[1]&&st_write_even)),
            .waddr(drawing?write_addr[9:1]:st_addr[9:1]),
            .wdata(drawing?{8'b0,write_depth}:{8'b0,st_depth}),
            .rclk(clk),.rce(1'b1),.re(drawing?(depth_re&&!read_addr[0]):(st_re&&!st_raddr[0])),
            .raddr(drawing?read_addr[9:1]:st_raddr[9:1]),
            .reset_output(reset),.rdata(set_depth_even[set]));
        nano_sdp32 depth_odd_ram(.wclk(clk),.wce(1'b1),
            .we(drawing?((depth_primary_we&&write_odd)||depth_odd_extra):(st_write&&st_we[1]&&st_write_odd)),
            .waddr(drawing?write_addr[9:1]:st_addr[9:1]),
            .wdata(drawing?{8'b0,write_depth}:{8'b0,st_depth}),
            .rclk(clk),.rce(1'b1),
            .re(drawing?((depth_re&&read_addr[0])||(sample_re&&rectangle_pair)):(st_re&&st_raddr[0])),
            .raddr(drawing?read_addr[9:1]:st_raddr[9:1]),
            .reset_output(reset),.rdata(set_depth_odd[set]));
    end endgenerate
    assign st_rcolor=set_color[!draw_set];
    assign st_rdepth=st_read_odd?set_depth_odd[!draw_set][23:0]:set_depth_even[!draw_set][23:0];
    assign pix_rcolor=ram_color;
    assign pix_rdepth=stored_depth;
    assign busy=(state!=IDLE)&&(state!=FAILED)&&!fault;
    assign cmd_ready=(state==IDLE)&&!fault;

    assign tex_cfg_valid=(state==CONFIG)&&!fault&&!reset;
    // Valid reconstructed texels are signed16; sprite sources are signed12.
    // The standalone fragment interface retains its full signed32 default.
    nano_fragment_pipeline #(.COORD_BITS(16),.PLANE_BITS(45),.FACTOR_BITS(FACTOR_BITS)) fragments(.clk(clk),.reset(reset),
        .color_write(color_write),.depth_test(depth_test),.depth_write(depth_write),.depth_func(depth_func),
        .key_enable(key_enable),.key_color(key_color),
        .in_valid(state==RASTER&&inside_sample&&need_texture&&!fault&&!reset),.in_ready(fragment_ready),
        .in_address(sample_addr),.in_depth(sample_depth),
        .in_factor(sample_factor),.added_color(added_color),
        .in_u(plane_current[5][44:0]),.in_v(plane_current[6][44:0]),.in_q(plane_current[4][44:0]),
        .in_sprite(kind==3),.in_source_x({{20{source_x[11]}},source_x}),
        .in_source_y({{20{source_y[11]}},source_y}),.stored_depth(stored_depth),
        .busy(fragment_busy),.fault(fragment_fault),.retired(fragment_retired),
        .commit_color_write(fragment_color_write),.commit_depth_write(fragment_depth_write),
        .commit_address(fragment_address),.commit_depth(fragment_depth),.commit_color(fragment_color),
        .tex_req_valid(tex_req_valid),.tex_req_ready(tex_req_ready),.tex_req_x(tex_req_x),.tex_req_y(tex_req_y),
        .tex_req_tag(tex_req_tag),.tex_rsp_valid(tex_rsp_valid),.tex_rsp_ready(tex_rsp_ready),
        .tex_rsp_texel(tex_rsp_texel),.tex_rsp_tag(tex_rsp_tag));

    // Plane words: native RAM, one address per slot. Slot 3 holds four x
    // steps, so uncovered samples advance by four without a shifter.
    wire raster_step_x=|remaining_x;
    wire raster_step_y=|remaining_y;
    wire step_from_row=state!=RASTER_SKIP4&&(state!=RASTER||!raster_step_x);
    wire step_in_y=(state==ROW_SKIP)||((state==RASTER)&&!raster_step_x);
    wire advance_raster=(state==RASTER)&&(!inside_sample||!need_texture||fragment_ready);
    // One rising edge still negative four samples ahead proves this sample
    // and the next four uncovered.
    wire [2:0] fails_after_four;
    generate for(genvar e=0;e<3;e=e+1) begin:skip_lookahead
        wire signed [14:0] a=edge_a[15*e +:15];
        wire signed [24:0] ahead=$signed({edge_current[e][29],edge_current[e][29:6]})+$signed({{10{a[14]}},a});
        assign fails_after_four[e]=rises[e]&&ahead[24];
    end endgenerate
    wire uncovered_batch=(state==RASTER)&&(kind==0)&&(remaining_x>=5'd5)&&!row_exit&&(|fails_after_four);
    wire signed [29:0] edge_next [0:2];
    generate for(genvar e=0;e<3;e=e+1) begin:edge_steppers
        wire signed [29:0] a=step_from_row?edge_row[e]:edge_current[e];
        wire signed [14:0] coefficient=step_in_y?edge_b[15*e +:15]:edge_a[15*e +:15];
        wire signed [16:0] b=state==RASTER_SKIP4?{coefficient,2'b00}:{{2{coefficient[14]}},coefficient};
        wire signed [25:0] sum=$signed(a[29:4])+{{9{b[16]}},b};
        assign edge_next[e]={sum,a[3:0]};
    end endgenerate
    // A native RAM read completes after its active edge, so fetch the word
    // the *next* accepted candidate needs. Row ends prefetch dx; penultimate
    // samples prefetch dy. A one-pixel-wide window always uses dy.
    wire first_step_y=!(|span_x);
    reg [1:0] coefficient_read_address;
    always @* begin
        coefficient_read_address=step_in_y?2:1;
        case(state)
        START: coefficient_read_address=0;
        SEED_CAPTURE,CONFIG,ROW_SKIP: coefficient_read_address=first_step_y?2:1;
        RASTER: if(row_exit) coefficient_read_address=2;
            else if(uncovered_batch) coefficient_read_address=3;
            else if(advance_raster)
                coefficient_read_address=(raster_step_x?(remaining_x==1):first_step_y)?2:1;
        RASTER_SKIP4: coefficient_read_address=(remaining_x==5'd4)?2:1;
        default: begin end
        endcase
    end
    generate for(genvar c=0;c<PLANES;c=c+1) begin:planes
        localparam integer BITS=plane_bits(c);
        `ifdef GPU_PREFETCH
        wire write_bank=plane_we&&plane_index==c&&!fault&&!reset;
`else
        wire write_bank=plane_we&&plane_index==c&&(state==IDLE)&&!fault&&!reset;
`endif
        wire read_bank=(kind==0)&&(state!=IDLE)&&(state!=FAILED);
        wire [31:0] data_lo,data_hi;
        nano_sdp32 low_bank(.wclk(clk),.wce(1'b1),.we(write_bank),.waddr({6'd0,plane_write_bank,plane_slot}),.wdata(plane_value[31:0]),
            .rclk(clk),.rce(1'b1),.re(read_bank),.raddr({6'd0,plane_bank,coefficient_read_address}),
            .reset_output(reset),.rdata(data_lo));
        if(BITS>32) begin:wide
            nano_sdp32 high_bank(.wclk(clk),.wce(1'b1),.we(write_bank),.waddr({6'd0,plane_write_bank,plane_slot}),.wdata({10'd0,plane_value[53:32]}),
                .rclk(clk),.rce(1'b1),.re(read_bank),.raddr({6'd0,plane_bank,coefficient_read_address}),
                .reset_output(reset),.rdata(data_hi));
        end else begin:narrow assign data_hi=0; end
        wire [63:0] data={data_hi,data_lo};
        reg signed [BITS-1:0] row, current;
        wire signed [BITS-1:0] base=(state==SEED_CAPTURE)?{BITS{1'b0}}:(step_from_row?row:current);
        wire signed [BITS-1:0] sum=base+$signed(data[BITS-1:0]);
        always @(posedge clk) begin
            if(plane_load) current<=sum;
            if(plane_load_row) row<=sum;
        end
        assign plane_current[c]=54'(current);
    end endgenerate
    // The final candidate's unused sum may load; nothing reads it.
    wire raster_advance=(advance_raster&&!row_exit)||state==RASTER_SKIP4||state==ROW_SKIP;
    always @* begin
        plane_load=state==SEED_CAPTURE||raster_advance;
        plane_load_row=state==SEED_CAPTURE||(raster_advance&&step_from_row);
    end

    // Lines walk from their left (then upper) end.
    wire signed [10:0] a_x=$signed({1'b0,first_x}), b_x=$signed({1'b0,second_x});
    wire signed [9:0] a_y=$signed({1'b0,first_y}), b_y=$signed({1'b0,second_y});
    wire swap_line=(b_x<a_x)||((b_x==a_x)&&(b_y<a_y));
    wire signed [10:0] start_x=swap_line?b_x:a_x, last_x=swap_line?a_x:b_x;
    wire signed [9:0] start_y=swap_line?b_y:a_y, last_y=swap_line?a_y:b_y;
    wire signed [12:0] line_twice_error={line_error,1'b0};
    wire line_step_x=line_twice_error>=$signed({line_dy[11],line_dy});
    wire line_step_y=line_twice_error<=$signed({line_dx[11],line_dx});
    wire signed [10:0] line_next_x=line_step_x?(line_sx?x+11'sd1:x-11'sd1):x;
    wire signed [9:0] line_next_y=line_step_y?(line_sy?y+10'sd1:y-10'sd1):y;
    task automatic advance_candidate(input use_pair);
        reg [2:0] stride;
        reg signed [11:0] next_error;
        begin
            if(kind==2) begin
                if(x==line_end_x&&y==line_end_y) state<=DRAIN;
                else begin
                    next_error=line_error;
                    if(line_step_x) next_error=next_error+line_dy;
                    if(line_step_y) next_error=next_error+line_dx;
                    x<=line_next_x; y<=line_next_y;
                    line_inside<=line_next_x>=x0&&line_next_x<x1&&line_next_y>=y0&&line_next_y<y1;
                    line_error<=next_error; state<=RASTER;
                end
            end else if(state!=ROW_SKIP&&raster_step_x&&(!use_pair||(|remaining_x[4:1]))) begin
                stride=state==RASTER_SKIP4?3'd4:(use_pair?3'd2:3'd1);
                x<=x+$signed({8'd0,stride});
                source_x<=source_x+12'sd1;
                remaining_x<=remaining_x-{2'd0,stride};
                for(integer j=0;j<3;j=j+1) edge_current[j]<=edge_next[j];
                state<=RASTER;
            end else if(raster_step_y) begin
                x<=x0; y<=y+10'sd1; source_x<=source_start_x; source_y<=source_y+12'sd1;
                remaining_x<=span_x;remaining_y<=remaining_y-5'd1;
                for(integer j=0;j<3;j=j+1) begin edge_row[j]<=edge_next[j]; edge_current[j]<=edge_next[j]; end
                state<=RASTER;
            end else state<=DRAIN;
        end
    endtask

    always @(posedge clk) begin
        if(reset) begin
            state<=IDLE; done<=0; sticky_fault<=0; pending<=0; pix_rvalid<=0;
            x<=0;y<=0; remaining_x<=0;remaining_y<=0; source_x<=0;source_y<=0;
            line_end_x<=0;line_end_y<=0;line_dx<=0;line_dy<=0;line_sx<=0;line_sy<=0;line_error<=0;line_inside<=0;
            pending_pair<=0;pending_addr<=0;pending_depth<=0;pending_color<=0;
        end else begin
            done<=0; pending<=0; pix_rvalid<=external_re;
`ifdef GPU_PREFETCH
            if(state==START) for(integer j=0;j<3;j=j+1) begin edge_row[j]<=edge_waiting[j]; edge_current[j]<=edge_waiting[j]; end
`else
            if(edge_we) begin edge_row[edge_index]<=edge_value; edge_current[edge_index]<=edge_value; end
`endif
            if(fault) state<=FAILED;
            else if((tex_flush&&busy)||tex_fault||fragment_fault) begin sticky_fault<=1;state<=FAILED;end
            else case(state)
            IDLE: if(cmd_valid) state<=START;
            START: begin
                x<=kind==2?start_x:x0; y<=kind==2?start_y:y0;
                remaining_x<=span_x; remaining_y<=span_y;
                source_x<=source_start_x;
                source_y<=$signed({3'b0,point_source_y})+y0-$signed({3'b0,first_y});
                line_end_x<=last_x; line_end_y<=last_y;
                line_dx<=last_x-start_x;             // sorted: never negative
                line_dy<=(last_y>=start_y)?start_y-last_y:last_y-start_y;
                line_sx<=start_x<last_x; line_sy<=start_y<last_y;
                state<=SEED_CAPTURE;
            end
            SEED_CAPTURE: begin
                line_error<=line_dx+line_dy;
                line_inside<=x>=x0&&x<x1&&y>=y0&&y<y1;
                state<=textured?CONFIG:RASTER;
            end
            CONFIG: if(tex_cfg_ready) state<=RASTER;
            RASTER, RASTER_SKIP4, ROW_SKIP: begin
                if(advance_raster&&inside_sample&&!need_texture)begin
                    pending<=1;pending_pair<=rectangle_pair;
                    pending_addr<=sample_addr;pending_depth<=sample_depth;
                    pending_color<=pack_color(sample_color);
                end
                // Keep a single raster update for scalar, pair and skip
                // clocks, including the line and next-row arithmetic.
                if(advance_raster||state==RASTER_SKIP4||state==ROW_SKIP)begin
                    advance_candidate(inside_sample&&!need_texture&&rectangle_pair);
                    if(row_exit) state<=raster_step_y ? ROW_SKIP : DRAIN;
                    else if(uncovered_batch) state<=RASTER_SKIP4;
                end
            end
            DRAIN: if(!fragment_busy&&!pending&&!blend_busy)begin state<=IDLE;done<=1;end
            FAILED: begin end
            default: begin state<=FAILED;sticky_fault<=1;end
            endcase
        end
    end
endmodule
