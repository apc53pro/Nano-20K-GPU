`timescale 1ns/1ps
// Functional primitive models verify divider ratios and wrapper sequencing,
// not PLL analog behavior, pad delay or silicon timing.
module rPLL #(parameter FCLKIN="27",IDIV_SEL=2,FBDIV_SEL=27,ODIV_SEL=2,
 DYN_SDIV_SEL=2,DEVICE="GW2AR-18C")(
 input CLKIN,CLKFB,RESET,RESET_P,input [5:0] FBDSEL,IDSEL,ODSEL,
 input [3:0] PSDA,DUTYDA,FDLY,
 output reg CLKOUT=0,output reg CLKOUTD=0,output CLKOUTP,CLKOUTD3,output reg LOCK=0);
 // CLKOUT=FCLKIN*(FBDIV_SEL+1)/(IDIV_SEL+1); the clk27 input period is assumed.
 localparam real HALF_NS=500.0*(IDIV_SEL+1)/(27.0*(FBDIV_SEL+1));
 always #(HALF_NS) CLKOUT=~CLKOUT;
 integer settling=0;
 always @(posedge CLKIN) if(RESET) begin settling<=0;LOCK<=0;end
 else if(settling==4) LOCK<=1;else settling<=settling+1;
 always @(posedge CLKOUT or posedge RESET) if(RESET) CLKOUTD<=0;else CLKOUTD<=~CLKOUTD;
 assign CLKOUTP=0;assign CLKOUTD3=0;
endmodule
module CLKDIV #(parameter DIV_MODE="5",GSREN="false")(
 input HCLKIN,RESETN,CALIB,output reg CLKOUT=0);
 // Integer modes only: one output period per DIV input periods.
 localparam integer DIV=DIV_MODE=="4" ? 4 : DIV_MODE=="2" ? 2 : 5;
 integer phase=0;
 always @(posedge HCLKIN or negedge HCLKIN or negedge RESETN)
 if(!RESETN) begin phase<=0;CLKOUT<=0;end
 else if(phase==2*DIV-1) begin phase<=0;CLKOUT<=0;end
 else begin phase<=phase+1;if(phase==DIV-1) CLKOUT<=1;end
endmodule
module ODDR(input CLK,D0,D1,TX,output reg Q0=0,output Q1);
 always @(posedge CLK or negedge CLK) Q0<=CLK ? D0 : D1;
 assign Q1=TX;
endmodule
module tang20k_board_tb;
 reg clk27=0;always #18.5185 clk27=~clk27;
 reg board_reset=0,gpu_hclk=0;always #20 gpu_hclk=~gpu_hclk;
 reg gpu_reset_n=0,gpu_abort=0,gpu_ale_n=1,gpu_wr_n=1,gpu_rd_n=1;
 tri [7:0] gpu_d;reg cpu_drive=0;reg [7:0] cpu_data=0;
 assign gpu_d=cpu_drive ? cpu_data : 8'bz;
 wire gpu_wready,gpu_rvalid;
 wire [3:0] hdmi_p,hdmi_n;wire O_sdram_clk,O_sdram_cke,O_sdram_cs_n,
 O_sdram_cas_n,O_sdram_ras_n,O_sdram_wen_n;
 tri [31:0] IO_sdram_dq;wire [10:0] O_sdram_addr;wire [1:0] O_sdram_ba;wire [3:0] O_sdram_dqm;
 tang20k_top dut(.*);
 integer checks=0,cores=0,serials=0;
 real last_core=0;
 reg [10:0] expected_addr;
 always @(posedge dut.core_clk) begin
  cores=cores+1;last_core=$realtime;expected_addr=dut.sd_addr;
  #0.1;
  if(O_sdram_addr!==expected_addr) $fatal(1,"SDRAM output register not capturing controller word");
  checks=checks+1;
 end
 always @(posedge dut.serial_clk) serials=serials+1;
 // 67.5 MHz core: the chip clock rises half a core period (7.41 ns) later.
 always @(posedge O_sdram_clk) if(!dut.reset) begin
  if($realtime-last_core<6.5 || $realtime-last_core>8.5) $fatal(1,"SDRAM forwarded phase mismatch");
  checks=checks+1;
 end
 // Read data is captured on the falling core edge, half a period after
 // the chip clock edge, and reaches the controller unchanged.
 reg [31:0] dq_at_fall;
 always @(negedge dut.core_clk) begin
  dq_at_fall=IO_sdram_dq;#0.1;
  if(dut.dq_captured!==dq_at_fall || dut.core.sd_dq_in!==dq_at_fall) $fatal(1,"SDRAM read capture not on the falling core edge");
  checks=checks+1;
 end
 // SDRAM read timing at the pins. The chip clock reaches the die
 // clock_out_ns after O_sdram_clk and DQ returns dq_in_ns later. A READ
 // sampled on chip edge T0 returns beat j for sampling edge T(CL+j); a beat
 // is valid from tAC after the previous chip edge until tOH after its own.
 // The controller's contract: for a READ on the pins from core edge e, the
 // core's rising edge e+CL+1+j holds beat j. Checked across board delays
 // (clock out plus DQ in) from 1 to 9 ns; the limit is period - tAC = 9.3 ns.
 localparam integer CL=3;
 localparam real T_AC=5.5,T_OH=2.5;
 real clock_out_ns=0.5,dq_in_ns=0.5;
 reg sweep_done=0;
 reg [31:0] beat_label[0:63];reg beat_valid[0:63];
 integer fpga_edge=0,j;
 reg [31:0] chip_dq=32'bz,dq_pin=32'bz;
 initial for(j=0;j<64;j=j+1) beat_valid[j]=0;
 always @(chip_dq) dq_pin<=#(dq_in_ns) chip_dq;
 assign IO_sdram_dq=dq_pin;
 task automatic die_edge(input integer k,input bit read);
  integer b;
  begin
   #(clock_out_ns);
   if(read) for(b=0;b<8;b=b+1) begin
    beat_label[(k+CL+b)%64]={k[15:0],16'(b)};beat_valid[(k+CL+b)%64]=1;
   end
   #(T_OH);chip_dq=beat_valid[k%64] ? 32'bx : 32'bz;beat_valid[k%64]=0;
   #(T_AC-T_OH);chip_dq=beat_valid[(k+1)%64] ? beat_label[(k+1)%64] : 32'bz;
  end
 endtask
 always @(posedge O_sdram_clk) begin
  fpga_edge=fpga_edge+1;
  fork die_edge(fpga_edge,!O_sdram_cs_n && O_sdram_ras_n && !O_sdram_cas_n && O_sdram_wen_n); join_none
 end
 // Expected beats per core edge, recorded when the READ reaches the pins.
 reg [31:0] expect_beat[0:63];reg expect_valid[0:63];
 initial for(j=0;j<64;j=j+1) expect_valid[j]=0;
 integer read_checks=0;
 always @(posedge dut.core_clk) begin
  #0.2;
  if(expect_valid[cores%64]) begin
   if(dut.core.sd_dq_in!==expect_beat[cores%64])
    $fatal(1,"SDRAM beat %0h reached the core as %0h (board delay %.1f ns)",expect_beat[cores%64],dut.core.sd_dq_in,clock_out_ns+dq_in_ns);
   expect_valid[cores%64]=0;read_checks=read_checks+1;checks=checks+1;
  end
  if(!dut.reset && !O_sdram_cs_n && O_sdram_ras_n && !O_sdram_cas_n && O_sdram_wen_n)
   for(j=0;j<8;j=j+1) begin
    expect_beat[(cores+CL+1+j)%64]={fpga_edge[15:0]+16'd1,16'(j)};expect_valid[(cores+CL+1+j)%64]=1;
   end
 end
 // Change the board delay between bursts only.
 task set_delay(input real out_ns,input real in_ns);
  begin
   @(posedge dut.core_clk);while(dut.core.stamp[3:0]!=12) @(posedge dut.core_clk);
   clock_out_ns=out_ns;dq_in_ns=in_ns;
  end
 endtask
 initial begin
  wait(dut.locked);
  set_delay(0.5,0.5);repeat(40) @(posedge dut.core_clk);
  set_delay(2.0,2.0);repeat(40) @(posedge dut.core_clk);
  set_delay(3.0,4.0);repeat(40) @(posedge dut.core_clk);
  set_delay(3.5,5.5);repeat(40) @(posedge dut.core_clk);
  sweep_done=1;
 end
 // Pixel handoff across unrelated clocks: each pixel edge takes the slot
 // the core wrote three edges earlier, well before the capture, and the
 // sequence of core pixels arrives in order with none lost or repeated.
 real last_slot_write[0:3];
 initial begin last_slot_write[0]=0;last_slot_write[1]=0;last_slot_write[2]=0;last_slot_write[3]=0;end
 always @(dut.video_slot0) last_slot_write[0]=$realtime;
 always @(dut.video_slot1) last_slot_write[1]=$realtime;
 always @(dut.video_slot2) last_slot_write[2]=$realtime;
 always @(dut.video_slot3) last_slot_write[3]=$realtime;
 real slot_margin=1e9;
 integer pixel_samples=0;
 reg [15:0] previous_rgb=0;
 always @(posedge dut.pixel_clk) begin
  if(dut.reset || dut.pixel_reset_pipe[1]) pixel_samples=0;
  else begin
   if(pixel_samples>5) begin
    if($realtime-last_slot_write[~dut.pixel_gray]<15) $fatal(1,"pixel slot written too close to its capture");
    if($realtime-last_slot_write[~dut.pixel_gray]<slot_margin) slot_margin=$realtime-last_slot_write[~dut.pixel_gray];
   end
   #0.1;
   if(pixel_samples>9) begin
    if(dut.video_word[18:3]!==previous_rgb+16'd1) $fatal(1,"physical pixel handoff lost or duplicated a pixel");
    checks=checks+2;
   end
   previous_rgb=dut.video_word[18:3];pixel_samples=pixel_samples+1;
  end
 end
 task address_write(input [6:0] a);
 begin
  @(negedge gpu_hclk);gpu_ale_n=0;gpu_wr_n=0;cpu_drive=1;cpu_data={1'b0,a};
  #1;if(!gpu_wready) $fatal(1,"address latch blocked by native bank ready");
  @(posedge gpu_hclk);#1;
  if(dut.address!==a || dut.core.writes!=0) $fatal(1,"address byte reached packet path");
  @(negedge gpu_hclk);gpu_wr_n=1;gpu_ale_n=1;cpu_drive=0;#1;
  checks=checks+1;
 end endtask
 integer before_core,before_serial,release_phase;
 initial begin
  wait(dut.locked);repeat(4) @(posedge dut.core_clk);
  if(gpu_wready || gpu_rvalid || gpu_d!==8'bz) $fatal(1,"bus active during reset");
  gpu_reset_n=1;repeat(5) @(posedge gpu_hclk);#1;
  @(posedge dut.pixel_clk);#0.2;before_core=cores;before_serial=serials;
  repeat(20) @(posedge dut.pixel_clk);#0.2;
  // 20 pixel periods = 53.6 core periods at 67.5 MHz.
  if(cores-before_core<53 || cores-before_core>54 || serials-before_serial!=100) $fatal(1,"clock ratios incorrect");
  address_write(37);
  if(gpu_wready) $fatal(1,"nonzero bank incorrectly accepts packet writes");
  @(negedge gpu_hclk);gpu_rd_n=0;
  @(posedge gpu_hclk);#1;
  if(!gpu_rvalid || gpu_d!==(8'ha0^8'd37)) $fatal(1,"registered read not visible on shared bus");
  @(negedge gpu_hclk);gpu_rd_n=1;#1;
  if(gpu_rvalid || gpu_d!==8'bz) $fatal(1,"read bus not released");
  address_write(0);
  @(negedge gpu_hclk);gpu_wr_n=0;cpu_drive=1;cpu_data=8'h9d;
  @(posedge gpu_hclk);#1;
  if(dut.core.writes!=1 || dut.core.last_byte!=8'h9d) $fatal(1,"packet byte not forwarded");
  @(negedge gpu_hclk);gpu_rd_n=0;cpu_data=8'h35;#1;
  if(gpu_d!==8'h35 || gpu_rvalid) $fatal(1,"FPGA drove bus during simultaneous strobes");
  @(negedge gpu_hclk);gpu_wr_n=1;gpu_rd_n=1;cpu_drive=0;
  gpu_reset_n=0;#1;
  if(gpu_wready || gpu_rvalid || gpu_d!==8'bz) $fatal(1,"asynchronous reset did not isolate bus");
  gpu_reset_n=1;repeat(5) @(posedge gpu_hclk);#1;
  if(dut.address!=0) $fatal(1,"address did not reset to command bank");
  for(release_phase=0;release_phase<8;release_phase=release_phase+1) begin
   gpu_reset_n=0;#(23+release_phase*3);gpu_reset_n=1;
   repeat(15) @(posedge dut.pixel_clk);
  end
  wait(sweep_done);
  if(read_checks<80 || clock_out_ns+dq_in_ns<9) $fatal(1,"SDRAM read beats not checked across board delays");
  $display("PASS board wrapper: %0d clock/SDRAM pad/bus checks (%0d read beats, 1-9 ns board delay), closest pixel-slot write %.1f ns before capture",checks,read_checks,slot_margin);$finish;
 end
 initial begin #100000;$fatal(1,"board wrapper timeout");end
endmodule
