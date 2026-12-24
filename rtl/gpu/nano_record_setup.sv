// Compact draw record reader and per-tile triangle setup.
//
// docs/hardware/compact-records.md defines the record. The core streams one
// record's words here; header state becomes live wires for the tile renderer
// and the value words wait in one native RAM. For the current tile this block
// then works out the clipped window, the winding, three edges evaluated at the
// window's first pixel and up to seven planes, writing results straight into
// the idle renderer. A strip of two triangles runs the same program again on
// `next`, with corners 1..3; both triangles share every plane.
//
// One signed 44x16 multiplier, one accumulator and one radix-four divider do
// all arithmetic. An issue at clock t loads operands at t+1, the product at
// t+2 and the accumulator at t+3, where its action reads the settled result.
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
module nano_record_setup (
    input wire clk, input wire reset,
    input wire begin_record,              // pulse before the first word
    input wire word_valid, input wire word_last, input wire [31:0] word_data,
    input wire [4:0] tile_x, input wire [3:0] tile_y,
    input wire next,                      // continue with the second triangle
    output reg finished, output reg draw, output reg bad, output wire more,
    // Drawing state, stable from `finished` until the next record.
    output reg [1:0] kind, output reg textured, output reg corner_colors,
    output reg color_write, output reg depth_test, output reg depth_write,
    output reg key_enable, output reg [1:0] depth_func,
    output reg [23:0] color, output reg [23:0] constant_depth,
    output reg [15:0] key_color,
    output reg [20:0] texture_base, output reg [3:0] texture_width, output reg [3:0] texture_height,
    output reg [15:0] texture_pitch, output reg pitch_given,
    output reg repeat_u, output reg repeat_v,
    // Effects word: 23:0 added color, 28:24 opacity 0..16, 30:29 blend
    // (0 replace, 1 opacity, 2 additive, 3 darken).
    output reg [1:0] blend, output reg [4:0] opacity, output reg [23:0] added_color, output reg adds_color,
    // Clipped window: first pixel and end (exclusive).
    output reg [9:0] window_x0, output reg [10:0] window_x1,
    output reg [9:0] window_y0, output reg [10:0] window_y1,
    output wire [4:0] span_x, output wire [4:0] span_y,      // pixels - 1
    // Whole-pixel points of lines and sprites.
    output wire [9:0] source_x, output wire [8:0] source_y,
    output wire [9:0] first_x, output wire [8:0] first_y,
    output wire [9:0] second_x, output wire [8:0] second_y,
    // Edge coefficients (inside is positive) and values at the window start.
    output wire [44:0] edge_a, output wire [44:0] edge_b,
    output reg edge_we, output reg [1:0] edge_index, output wire [29:0] edge_value,
    // Plane words: slot 0 seed, 1 step x, 2 step y, 3 four steps in x.
    output reg plane_we, output reg [2:0] plane_index, output reg [1:0] plane_slot,
    output wire [53:0] plane_value
);
    // ---------------------------------------------------------------- reader
    localparam [2:0] W_HEAD=0, W_SCISSOR0=1, W_SCISSOR1=2, W_TEXTURE=3, W_KEY=4, W_POINT=5, W_VALUE=6, W_EFFECT=7;
    reg effects;
    reg [2:0] wanted;
    reg [1:0] points_left;
    reg first_point, second_point;
    reg two, scissored, has_depth, cull;
    reg malformed, loaded, points_ready, align_points;
    reg [4:0] value_count, values_expected;
    reg [27:0] v [0:3];                   // {y[13:0], x[13:0]}
    reg [9:0] scissor_x0, scissor_x1;
    reg [8:0] scissor_y0, scissor_y1;
    wire [2:0] after_scissor=textured?W_TEXTURE:W_POINT;
    wire header_quad=word_data[26], header_textured=word_data[27];
    wire [4:0] header_depth_words=!word_data[31]?5'd0:((|word_data[25:24])?5'd1:
        (header_textured?5'd3:(header_quad?5'd4:5'd3)));
    wire [4:0] header_color_words=!word_data[30]?5'd0:(header_quad?5'd4:5'd3);
    wire [4:0] header_plane_words=(header_textured&&word_data[25:24]==0)?5'd9:5'd0;
    wire take_point=word_valid&&wanted==W_POINT;
    wire value_we=word_valid&&wanted==W_VALUE;
    reg rotate_points, take_second;       // program: ring step, strip step
    always @(posedge clk) begin
        if(reset||begin_record) begin
            wanted<=W_HEAD; malformed<=0; loaded<=0; points_ready<=0; align_points<=0;
            value_count<=0; first_point<=1; second_point<=0;
            effects<=0; blend<=0; opacity<=5'd16; added_color<=0; adds_color<=0;
        end else begin
            align_points<=0;
            if(align_points) points_ready<=1;
            if(word_valid) begin
                if(word_last) loaded<=1;
                case(wanted)
                W_HEAD: begin
                    color<=word_data[23:0]; kind<=word_data[25:24]; two<=word_data[26];
                    textured<=word_data[27]; pitch_given<=word_data[28]; scissored<=word_data[29];
                    corner_colors<=word_data[30]; has_depth<=word_data[31];
                    points_left<=(word_data[25:24]==0)?{1'b1,word_data[26]}:{&word_data[25:24],!(&word_data[25:24])};
                    values_expected<=header_depth_words+header_color_words+header_plane_words;
                    malformed<=((|word_data[25:24])&&(word_data[26]||word_data[30]))||
                        (word_data[25]!=word_data[24]&&word_data[27])||
                        ((&word_data[25:24])&&!word_data[27])||(word_data[28]&&!word_data[27]);
                    wanted<=word_data[29]?W_SCISSOR0:(word_data[27]?W_TEXTURE:W_POINT);
                end
                W_SCISSOR0: begin
                    scissor_x0<=word_data[9:0]; scissor_y0<=word_data[24:16]; wanted<=W_SCISSOR1;
                    if((|word_data[15:10])||(|word_data[31:25])) malformed<=1;
                end
                W_SCISSOR1: begin
                    scissor_x1<=word_data[9:0]; scissor_y1<=word_data[24:16]; wanted<=after_scissor;
                    if((|word_data[15:10])||(|word_data[31:25])) malformed<=1;
                end
                W_TEXTURE: begin
                    texture_base<=word_data[20:0]; texture_width<=word_data[24:21]; texture_height<=word_data[28:25];
                    repeat_u<=word_data[29]; repeat_v<=word_data[30];
                    if(word_data[31]) malformed<=1;
                    wanted<=pitch_given?W_KEY:W_POINT;
                end
                W_KEY: begin key_color<=word_data[15:0]; texture_pitch<=word_data[31:16]; wanted<=W_POINT; end
                W_POINT: begin
                    first_point<=0; second_point<=first_point;
                    if(first_point) begin
                        color_write<=word_data[14]; depth_test<=word_data[15]; depth_write<=word_data[30];
                        key_enable<=word_data[31];
                        if((word_data[15]||word_data[30])&&!has_depth) malformed<=1;
                    end else if(second_point) begin
                        depth_func<=word_data[15:14]; cull<=word_data[30];
`ifdef GPU_EFFECTS
                        effects<=word_data[31];
                        if(&word_data[15:14]) malformed<=1;
`else
                        if((&word_data[15:14])||word_data[31]) malformed<=1;
`endif
                    end else if((|word_data[15:14])||(|word_data[31:30])) malformed<=1;
                    points_left<=points_left-2'd1;
                    if(points_left==0) begin
                        wanted<=(second_point?word_data[31]:effects)?W_EFFECT:W_VALUE;
                        // Four points fill the ring; fewer move down once more.
                        if(two) points_ready<=1; else align_points<=1;
                    end
                end
                W_EFFECT: begin
`ifdef GPU_EFFECTS
                    wanted<=W_VALUE;
                    if(word_data[31]||word_data[28:24]>5'd16) malformed<=1;
 `ifdef GPU_BLEND
                    blend<=word_data[30:29]; opacity<=word_data[28:24];
 `endif
 `ifdef GPU_ADDED
                    added_color<=word_data[23:0]; adds_color<=textured&&corner_colors&&(|word_data[23:0]);
 `endif
`endif
                end
                default: begin
                    value_count<=value_count+5'd1;
                    if(value_count==0) constant_depth<=word_data[31:8];
                end
                endcase
            end
        end
        if(take_point||align_points||rotate_points||take_second) begin
            v[0]<=v[1]; v[1]<=v[2]; v[2]<=rotate_points?v[0]:v[3];
        end
        if(take_point) v[3]<={word_data[29:16],word_data[13:0]};
    end
    assign source_x=v[0][13:4]; assign source_y=v[0][26:18];
    assign first_x=v[1][13:4]; assign first_y=v[1][26:18];
    assign second_x=v[2][13:4]; assign second_y=v[2][26:18];

    reg [4:0] value_pointer, value_address;
    reg value_re;
    wire [31:0] value_word;
    nano_sdp32 values(.wclk(clk),.wce(1'b1),.we(value_we),.waddr({4'd0,value_count}),.wdata(word_data),
        .rclk(clk),.rce(1'b1),.re(value_re),.raddr({4'd0,value_address}),.reset_output(1'b0),.rdata(value_word));

    // --------------------------------------------------------------- program
    localparam [2:0] P_WAIT=0, P_OUTLINE=1, P_EDGES=2, P_SETTLE=3, P_PLANE=4, P_CORNER=5, P_DRAIN=6, P_STOP=7;
    reg [2:0] phase;
    reg [4:0] step;
    reg [1:0] ring;
    reg pass, reject;
    // Planes: 0 z, 1..3 r g b, 4 q, 5 u, 6 v, 7 amount of added color.
`ifdef GPU_ADDED
    localparam integer JOB_BITS=4;
`else
    localparam integer JOB_BITS=3;
`endif
    localparam [JOB_BITS-1:0] JOB_END=JOB_BITS==4?8:7;
    reg [JOB_BITS-1:0] job;
    assign more=two&&!pass&&kind==0;

    // Current and following corner of the ring.
    wire [13:0] cx=v[0][13:0], nx=v[1][13:0];
    wire [13:0] cy=v[0][27:14], ny=v[1][27:14];
    // Raw differences: edge x coefficient (y difference) and y coefficient.
    wire signed [14:0] raw_a=$signed({1'b0,cy})-$signed({1'b0,ny});
    wire signed [14:0] raw_b=$signed({1'b0,nx})-$signed({1'b0,cx});
    reg negative;
    reg shift_edges, load_edges;
    reg signed [14:0] ea [0:2], eb [0:2];
    // Edges are stored with the winding already applied.
    wire signed [14:0] edge_in_a=$signed({1'b0,negative?ny:cy})-$signed({1'b0,negative?cy:ny});
    wire signed [14:0] edge_in_b=$signed({1'b0,negative?cx:nx})-$signed({1'b0,negative?nx:cx});
    always @(posedge clk) if(shift_edges) begin
        ea[0]<=ea[1]; ea[1]<=ea[2]; ea[2]<=load_edges?edge_in_a:ea[0];
        eb[0]<=eb[1]; eb[1]<=eb[2]; eb[2]<=load_edges?edge_in_b:eb[0];
    end
    assign edge_a={ea[2],ea[1],ea[0]}; assign edge_b={eb[2],eb[1],eb[0]};

    // Pixels whose centers lie in the closed outline: ceil((v-8)/16) up to,
    // not including, floor((v-8)/16)+1.
    wire [9:0] low_x=cx[13:4]+{9'd0,cx[3]&&(|cx[2:0])};
    wire [10:0] high_x={1'b0,cx[13:4]}+{10'd0,cx[3]};
    wire [9:0] low_y=cy[13:4]+{9'd0,cy[3]&&(|cy[2:0])};
    wire [10:0] high_y={1'b0,cy[13:4]}+{10'd0,cy[3]};
    // The same four comparisons first grow the outline's box and then
    // intersect it with the tile and the scissor.
    localparam [1:0] B_HOLD=0, B_GROW=1, B_TILE=2, B_SCISSOR=3;
    reg [1:0] box_op; reg box_first;
    wire [9:0] box_x0=box_op[1]?(box_op[0]?scissor_x0:{tile_x,5'd0}):low_x;
    wire [10:0] box_x1=box_op[1]?(box_op[0]?{1'b0,scissor_x1}:{{1'b0,tile_x}+6'd1,5'd0}):high_x;
    wire [9:0] box_y0=box_op[1]?(box_op[0]?{1'b0,scissor_y0}:{1'b0,tile_y,5'd0}):low_y;
    wire [10:0] box_y1=box_op[1]?(box_op[0]?{2'b0,scissor_y1}:{1'b0,{1'b0,tile_y}+5'd1,5'd0}):high_y;
    always @(posedge clk) if(box_op!=B_HOLD) begin
        if(box_first||((box_x0<window_x0)^box_op[1])) window_x0<=box_x0;
        if(box_first||((box_x1>window_x1)^box_op[1])) window_x1<=box_x1;
        if(box_first||((box_y0<window_y0)^box_op[1])) window_y0<=box_y0;
        if(box_first||((box_y1>window_y1)^box_op[1])) window_y1<=box_y1;
    end
    wire window_empty=({1'b0,window_x0}>=window_x1)||({1'b0,window_y0}>=window_y1);
    assign span_x=window_x1[4:0]-window_x0[4:0]-5'd1;
    assign span_y=window_y1[4:0]-window_y0[4:0]-5'd1;

    wire signed [15:0] sample_x=$signed({2'b0,window_x0,4'b1000})-$signed({2'b0,cx});
    wire signed [15:0] sample_y=$signed({2'b0,window_y0,4'b1000})-$signed({2'b0,cy});
    reg signed [15:0] anchor_x, anchor_y;     // from the strip's corner 2
    reg take_anchor;
    always @(posedge clk) if(take_anchor) begin anchor_x<=sample_x; anchor_y<=sample_y; end

    // ------------------------------------------------------------ arithmetic
    localparam [2:0] OP_NONE=0, OP_SET=1, OP_SETNEG=2, OP_ADD=3, OP_SUB=4, OP_ABS=5, OP_SHIFT_ADD=6;
    localparam [2:0] A_SAMPLE=0, A_SPAN=1, A_RAW=2, A_VALUE=3, A_QUOTIENT=4, A_HOLD=5, A_ONE=6;
    localparam [1:0] M_EDGE=0, M_ANCHOR=1, M_POWER=2;
    // Actions on the settled accumulator.
    localparam integer ACT_EDGE=0, ACT_TEST=1, ACT_AREA=2, ACT_PLANE=3, ACT_HOLD=4, ACT_SIGN=5, ACT_DIVIDE=6;
    reg [2:0] op, op_q1, op_q2, a_source;
    reg [1:0] m_source, slot, slot_q1, slot_q2, slot_q3;
    reg m_y;                                 // y half of an edge or anchor
    reg [3:0] power;
    reg [6:0] act, act_q1, act_q2, act_q3;
    reg [2:0] tag_q1, tag_q2, tag_q3;        // edge or plane number
    wire [2:0] tag=phase==P_EDGES?{1'b0,ring}:job[2:0];
    reg scaled;                              // value word is mantissa and shift
    reg sign_x, sign_y;
    reg signed [43:0] mul_a_q; reg signed [15:0] mul_b_q;
    reg signed [59:0] product;
    reg signed [57:0] acc;
    reg [47:0] hold;
    reg [42:0] quotient;
`ifdef GPU_ADDED
    wire amount_job=job==7;
    wire last_color_job=adds_color?amount_job:job==3;
`else
    wire amount_job=1'b0;
    wire last_color_job=job==3;
`endif
    wire color_job=(job==1)||(job==2)||(job==3)||amount_job;
    wire [7:0] color_byte=amount_job?value_word[31:24]:job[1]?(job[0]?value_word[23:16]:value_word[15:8]):value_word[7:0];
    reg [43:0] mul_a;
    always @* begin
        case(a_source)
        A_SAMPLE: mul_a=m_y?{{28{sample_y[15]}},sample_y}:{{28{sample_x[15]}},sample_x};
        A_SPAN: mul_a={35'd0,m_y?span_y:span_x,4'd0};
        A_RAW: mul_a=m_y?{{29{raw_a[14]}},raw_a}:{{29{raw_b[14]}},raw_b};
        A_VALUE: mul_a=color_job?{28'd0,color_byte,8'd0}:
            {{12{scaled&&value_word[31]}},value_word[31:4],value_word[3:0]&{4{!scaled}}};
        A_QUOTIENT: mul_a={1'b0,quotient};
        A_HOLD: mul_a=hold[43:0];
        default: mul_a=44'd1;
        endcase
    end
    reg [15:0] mul_b;
    always @* begin
        case(m_source)
        M_EDGE: mul_b=m_y?{eb[2][14],eb[2]}:{ea[2][14],ea[2]};
        M_ANCHOR: mul_b=m_y?anchor_y:anchor_x;
        default: mul_b={2'd0,14'd1<<power};      // powers 14 and 15 read as zero
        endcase
    end
    wire [3:0] value_shift=value_word[3:0];
    wire value_shift_ok=value_shift<4'd12;

    reg [57:0] add_x, add_y; reg add_carry;
    wire [57:0] product58=product[57:0];
    always @* begin
        add_x=acc; add_y=product58; add_carry=0;
        case(op_q2)
        OP_SET: add_x=0;
        OP_SETNEG: begin add_x=0; add_y=~product58; add_carry=1; end
        OP_SUB: begin add_y=~product58; add_carry=1; end
        OP_ABS: begin add_x=0; add_y=acc^{58{acc[57]}}; add_carry=acc[57]; end
        OP_SHIFT_ADD: add_x={{4{acc[57]}},acc[57:4]};
        default: begin end
        endcase
    end
    wire [57:0] add_sum=add_x+add_y+{57'd0,add_carry};
    assign edge_value=acc[29:0];
    assign plane_value=acc[53:0];
    always @* begin
        edge_we=act_q3[ACT_EDGE]; edge_index=tag_q3[1:0];
        plane_we=act_q3[ACT_PLANE]; plane_index=tag_q3; plane_slot=slot_q3;
    end

    // Divider: |N| * 4096 / |area|, rounded to nearest and saturated.
    reg div_busy, saturate;
    reg [5:0] div_count;
    reg [28:0] area; reg [30:0] area_times_three;
    reg [41:0] numerator; reg [28:0] remainder;
    reg divide_y;
    wire divide=divide_y||act_q3[ACT_DIVIDE];
    wire [47:0] divide_source=divide_y?hold:acc[47:0];
    wire [28:0] high_digit_remainder={3'b0,divide_source[47:22]};
    wire skip_high_digits=high_digit_remainder<area;
    wire [43:0] rounded={1'b0,quotient}+44'd1;
    wire last_divide_bit=div_count==43;
    wire [30:0] shifted_remainder={remainder,numerator[41:40]};
    wire [31:0] minus_one={1'b0,shifted_remainder}-{3'b0,area};
    wire [31:0] minus_two={1'b0,shifted_remainder}-{2'b0,area,1'b0};
    wire [31:0] minus_three={1'b0,shifted_remainder}-{1'b0,area_times_three};
    wire take_three=!minus_three[31], take_two=!minus_two[31], take_one=!minus_one[31];
    wire [1:0] quotient_digit={take_two,take_three||(take_one&&!take_two)};
    wire [28:0] digit_remainder=take_three?minus_three[28:0]:take_two?minus_two[28:0]:
        take_one?minus_one[28:0]:shifted_remainder[28:0];

    // ---------------------------------------------------------- issue table
    wire [1:0] edge_step=step[1:0];
    wire coefficient_positive=m_y?(!eb[2][14]&&(|eb[2])):(!ea[2][14]&&(|ea[2]));
    wire [1:0] anchor_ring=pass?2'd1:2'd2;
    always @* begin
        op=OP_NONE; act=0; slot=0; a_source=A_ONE; m_source=M_POWER; m_y=0; power=0; scaled=0;
        value_re=0; value_address=value_pointer; divide_y=0;
        rotate_points=0; take_second=0; shift_edges=0; load_edges=0; take_anchor=0;
        box_op=B_HOLD; box_first=0;
        case(phase)
        P_OUTLINE: case(step)
            0,1,2: begin
                box_op=B_GROW; box_first=step==0||(kind!=0&&step==1);
                rotate_points=1; shift_edges=1; load_edges=1;
            end
            // Twice the area = B0*A2 - A0*B2.
            3: begin op=OP_SET; a_source=A_RAW; m_source=M_EDGE; box_op=B_TILE; end
            4: begin op=OP_SUB; a_source=A_RAW; m_source=M_EDGE; m_y=1; 
                     if(scissored) box_op=B_SCISSOR; end
            5: begin op=OP_ABS; act[ACT_AREA]=1; end
            8: begin shift_edges=1; load_edges=1; end
            31: take_second=1;                   // enter the strip's second triangle
            default: begin end
            endcase
        P_EDGES: begin
            m_source=M_EDGE; m_y=edge_step[0];
            a_source=edge_step[1]?A_SPAN:A_SAMPLE;
            case(edge_step)
            0: begin op=OP_SET; take_anchor=ring==anchor_ring; end
            1: begin op=OP_ADD; act[ACT_EDGE]=1; rotate_points=1; end
            2: if(coefficient_positive) op=OP_ADD;
            default: begin
                if(coefficient_positive) op=OP_ADD;
                act[ACT_TEST]=1; shift_edges=ring!=2; load_edges=1;
            end
            endcase
        end
        P_PLANE: case(step)
            0: begin value_re=1; value_address=value_pointer+5'd2; end
            1: begin value_re=1; value_address=value_pointer+5'd1; a_source=A_VALUE; scaled=1; power=value_shift;
                     op=OP_SET; act[ACT_PLANE]=1; act[ACT_HOLD]=1; slot=2; end
            2: begin a_source=A_VALUE; scaled=1; power=value_shift;
                     op=OP_SET; act[ACT_PLANE]=1; act[ACT_HOLD]=1; slot=1; end
            3: begin a_source=A_VALUE; scaled=1; power=value_shift+4'd2; op=OP_SET; act[ACT_PLANE]=1; slot=3; end
            5: begin a_source=A_HOLD; m_source=M_ANCHOR; m_y=1; op=OP_SET; end
            6: begin a_source=A_HOLD; m_source=M_ANCHOR; op=OP_ADD; value_re=1; end
            7: begin power=4'd3; op=OP_ADD; end
            8: begin a_source=A_VALUE; scaled=job!=0; power=job==0?4'd8:value_shift;
                     op=OP_SHIFT_ADD; act[ACT_PLANE]=1; end
            default: begin end
            endcase
        P_CORNER: case(step)
            0: begin value_re=1; value_address=value_pointer+{4'd0,pass}+5'd1; end
            1,2,3,5,6,7: begin
                a_source=A_VALUE; m_source=M_EDGE; m_y=step>=5; shift_edges=1;
                op=(step==1||step==5)?OP_SET:OP_ADD; act[ACT_SIGN]=step==3||step==7;
                value_re=step!=7&&step!=3; value_address=value_pointer+{4'd0,pass}+{3'd0,(step==1||step==5)?2'd2:2'd0};
            end
            4: begin op=OP_ABS; act[ACT_DIVIDE]=1; value_re=1; value_address=value_pointer+{4'd0,pass}+5'd1; end
            8: begin op=OP_ABS; act[ACT_HOLD]=1; end
            10: begin a_source=A_QUOTIENT; op=sign_x?OP_SETNEG:OP_SET; act[ACT_PLANE]=1; act[ACT_HOLD]=1; slot=1; end
            11: begin a_source=A_QUOTIENT; power=4'd2; op=sign_x?OP_SETNEG:OP_SET; act[ACT_PLANE]=1; slot=3; end
            12: divide_y=1;
            14: begin a_source=A_QUOTIENT; op=sign_y?OP_SETNEG:OP_SET; act[ACT_PLANE]=1; slot=2; end
            15: begin a_source=A_HOLD; m_source=M_ANCHOR; op=OP_SET; value_re=1; value_address=value_pointer+5'd2; end
            16: begin a_source=A_QUOTIENT; m_source=M_ANCHOR; m_y=1; op=sign_y?OP_SUB:OP_ADD; end
            17: begin power=4'd3; op=OP_ADD; end
            18: begin a_source=A_VALUE; power=4'd8; op=OP_SHIFT_ADD; act[ACT_PLANE]=1; end
            default: begin end
            endcase
        default: begin end
        endcase
        // Reserved shifts read as zero.
        if(a_source==A_VALUE&&scaled&&!value_shift_ok) begin a_source=A_ONE; power=4'd15; end
    end
    wire settled=!(|act_q1)&&!(|act_q2)&&!(|act_q3);
    // Jobs run in the order of their value words.
    wire [JOB_BITS-1:0] after_colors=textured?4:JOB_END;
    wire [JOB_BITS-1:0] after_depth=corner_colors?1:after_colors;
    wire [JOB_BITS-1:0] first_job=has_depth?0:after_depth;
    wire [JOB_BITS-1:0] next_job=(job==0)?after_depth:last_color_job?after_colors:
        (job==3)?7:(job==6)?JOB_END:job+1'b1;
    task automatic start_job(input [JOB_BITS-1:0] n);
        begin
            job<=n; step<=0;
            phase<=(n==JOB_END)?P_DRAIN:((n==0?!textured:(n<4||n==7))?P_CORNER:P_PLANE);
        end
    endtask

    always @(posedge clk) begin
        mul_a_q<=mul_a; mul_b_q<=mul_b; product<=mul_a_q*mul_b_q;
        if(op_q2!=OP_NONE) acc<=add_sum;
        if(act_q3[ACT_HOLD]) hold<=acc[47:0];
        if(act_q3[ACT_SIGN]) begin sign_y<=acc[57]; sign_x<=sign_y; end
        if(act_q3[ACT_AREA]) begin
            area<=acc[28:0]; area_times_three<={2'b0,acc[28:0]}+{1'b0,acc[28:0],1'b0};
        end
        op_q1<=op; op_q2<=op_q1; act_q1<=act; act_q2<=act_q1; act_q3<=act_q2;
        slot_q1<=slot; slot_q2<=slot_q1; slot_q3<=slot_q2;
        tag_q1<=tag; tag_q2<=tag_q1; tag_q3<=tag_q2;
        if(divide) begin
            div_busy<=1;
            if(skip_high_digits) begin
                remainder<=high_digit_remainder; numerator<={divide_source[21:0],20'd0};
                quotient<=0; saturate<=0; div_count<=9;
            end else begin
                remainder<={11'd0,divide_source[47:30]}; numerator<={divide_source[29:0],12'd0}; div_count<=0;
            end
        end else if(div_busy) begin
            if(div_count==0) begin saturate<={1'b0,remainder}>={1'b0,area}; div_count<=1; end
            else if(last_divide_bit) begin quotient<={quotient[41:0],take_two}; div_count<=44; end
            else if(div_count<43) begin
                remainder<=digit_remainder; quotient<={quotient[40:0],quotient_digit};
                numerator<={numerator[39:0],2'b00}; div_count<=div_count+6'd2;
            end else begin
                quotient<=(saturate||rounded[43])?43'h3ffffffffff:rounded[43:1]; div_busy<=0;
            end
        end
        if(reset||begin_record) begin
            phase<=reset?P_STOP:P_WAIT; step<=0; ring<=0; pass<=0; reject<=0; job<=0; negative<=0;
            finished<=0; draw<=0; bad<=0; value_pointer<=0; div_busy<=0;
            op_q1<=0; op_q2<=0; act_q1<=0; act_q2<=0; act_q3<=0;
        end else begin
            if(act_q3[ACT_TEST]&&acc[57]) reject<=1;
            step<=step+5'd1;
            case(phase)
            P_WAIT: begin
                step<=0;
                if(points_ready) phase<=P_OUTLINE;
                else if(loaded&&!align_points) begin finished<=1; bad<=1; phase<=P_STOP; end
            end
            P_OUTLINE: begin
                if(step==7) begin
                    // The winding is settled. A strip's second triangle is
                    // listed in the opposite direction.
                    if(kind!=0) begin reject<=window_empty; step<=0; phase<=P_SETTLE; end
                    else begin
                        negative<=acc[57];
                        if(window_empty||acc==0||(cull&&(acc[57]^pass))) begin
                            reject<=1; step<=0; phase<=P_SETTLE;
                        end
                    end
                end
                if(step==8) begin step<=0; ring<=0; phase<=P_EDGES; end
            end
            P_EDGES: if(edge_step==3) begin
                step<=0;
                if(ring==2) phase<=P_SETTLE; else ring<=ring+2'd1;
            end
            // Coverage tests are in and every word has arrived.
            P_SETTLE: begin
                step<=0;
                if(settled&&loaded) begin
                    if(malformed||wanted!=W_VALUE||value_count!=values_expected) begin
                        finished<=1; bad<=1; phase<=P_STOP;
                    end else if(reject) begin
                        if(more) begin pass<=1; reject<=0; negative<=0; step<=5'd31; phase<=P_OUTLINE; end
                        else begin finished<=1; draw<=0; phase<=P_STOP; end
                    end else if(kind!=0) begin finished<=1; draw<=1; phase<=P_STOP; end
                    else begin value_pointer<=0; start_job(first_job); end
                end
            end
            P_PLANE: if(step==8) begin value_pointer<=value_pointer+5'd3; start_job(next_job); end
            P_CORNER: begin
                if((step==9||step==13)&&div_busy) step<=step;
                if(step==18) begin
                    if(job==0||last_color_job) value_pointer<=value_pointer+(two?5'd4:5'd3);
                    start_job(next_job);
                end
            end
            P_DRAIN: if(settled) begin finished<=1; draw<=1; phase<=P_STOP; end
            default: if(next) begin
                finished<=0; draw<=0; pass<=1; reject<=0; negative<=0; step<=5'd31; phase<=P_OUTLINE;
            end
            endcase
        end
    end
endmodule
