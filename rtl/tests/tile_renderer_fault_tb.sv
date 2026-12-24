`timescale 1ns/1ps
// A malformed record draws nothing; a stalled texture configuration holds its
// request; a texture fault stops the draw at once and stays until reset; and
// reset keeps every attachment pixel written before it.
module nano_tile_fault_tb;
 reg clk=0,reset=0,begin_record=0,word_valid=0,word_last=0,pix_re=0;reg[31:0]word_data=0;
 wire[4:0]tile_x=0;wire[3:0]tile_y=0;
 reg[1:0]pix_we=0;reg pix_write_pair=0;reg[9:0]pix_addr=0,pix_raddr=0;reg[31:0]pix_color=0;reg[23:0]pix_depth=0;
 wire done,bad,busy,fault,pix_rvalid;wire[31:0]pix_rcolor;wire[23:0]pix_rdepth;
 wire tex_cfg_valid;wire[20:0]tex_cfg_base;wire[3:0]tex_cfg_width,tex_cfg_height;wire[15:0]tex_cfg_pitch;
 wire tex_cfg_repeat_u,tex_cfg_repeat_v,tex_req_valid;wire signed[31:0]tex_req_x,tex_req_y;wire[5:0]tex_req_tag;
 reg tex_cfg_ready=0,tex_fault=0;wire tex_req_ready=1;
 reg tex_rsp_valid=0;wire tex_rsp_ready;wire[15:0]tex_rsp_texel=16'h5a5a;reg[5:0]tex_rsp_tag=0;
 tile_draw_unit dut(.*);
 always@(posedge clk)if(reset)tex_rsp_valid<=0;else if(!tex_rsp_valid||tex_rsp_ready)begin tex_rsp_valid<=tex_req_valid;tex_rsp_tag<=tex_req_tag;end
 reg[31:0]record[0:5];integer i,c,steps,writes,cases=0,held=0,changed;
 always@(posedge clk)if(dut.renderer.color_we||dut.renderer.depth_we)writes=writes+1;
 task tick;begin #5;clk=1;#5;clk=0;end endtask
 task sprite;begin
  // Keyed, pitched 32x32 repeat-U texture; 16x16 pixels; depth write.
  record[0]=32'h9bffffff;record[1]=32'h00096000|(5<<21)|(5<<25)|(1<<29);record[2]=32'h00201234;
  record[3]=32'h40004000;record[4]=32'h00000000;record[5]=32'h01000100;
 end endtask
 task launch(input integer missing);begin
  begin_record=1;tick();begin_record=0;word_valid=1;
  for(i=0;i<7-missing;i=i+1)begin word_data=i==6?32'h00123400:record[i];word_last=i==6-missing;tick();end
  word_valid=0;word_last=0;
 end endtask
 task restart;begin reset=1;tick();reset=0;tick();end endtask
 // Counts pixels that differ from the background.
 task inspect;begin
  changed=0;pix_re=1;
  for(i=0;i<1024;i=i+1)begin pix_raddr=i;tick();
   if(!pix_rvalid)$fatal(1,"attachment read refused after reset");
   if((i&1?pix_rcolor[31:16]:pix_rcolor[15:0])!==16'hbeef||pix_rdepth!==24'h654321)changed=changed+1;end
  pix_re=0;tick();
 end endtask
 initial begin
  restart();pix_we=3;pix_write_pair=1;pix_color=32'hbeefbeef;pix_depth=24'h654321;
  for(i=0;i<1024;i=i+2)begin pix_addr=i;tick();end
  pix_we=0;tick();writes=0;
  for(c=0;c<8;c=c+1)begin
   sprite();
   case(c)
    0:record[0][26]=1;      // a sprite has no second triangle
    1:record[0][30]=1;      // nor corner colors
    2:record[0][27]=0;      // and needs its texture
    3:record[1][31]=1;
    4:record[4][15:14]=3;   // unknown depth function
    5:record[4][31]=1;
    6:record[5][14]=1;
    default:record[0][31]=0; // depth write without its word
   endcase
   launch(0);steps=0;while(!done&&steps<100)begin tick();steps=steps+1;end
   if(!done||!bad||tex_cfg_valid)$fatal(1,"malformed sprite %0d was accepted",c);
   cases=cases+1;
  end
  sprite();launch(1);steps=0;while(!done&&steps<100)begin tick();steps=steps+1;end
  if(!done||!bad)$fatal(1,"truncated sprite was accepted");cases=cases+1;
  if(writes!=0)$fatal(1,"malformed record wrote attachments");
  // Held configuration.
  sprite();launch(0);steps=0;while(!tex_cfg_valid&&steps<100)begin tick();steps=steps+1;end
  repeat(9)begin
   if(!tex_cfg_valid||done||fault||!busy||tex_cfg_base!==21'h96000||tex_cfg_width!==5||tex_cfg_height!==5||
      tex_cfg_pitch!==16'h20||!dut.setup.pitch_given||!tex_cfg_repeat_u||tex_cfg_repeat_v||tex_req_valid||writes!=0)
    $fatal(1,"stalled texture configuration changed");
   tick();held=held+1;
  end
  // The texture unit rejects it: nothing may be drawn.
  tex_cfg_ready=1;tex_fault=1;tick();tex_fault=0;repeat(50)tick();
  if(!fault||done||writes!=0)$fatal(1,"rejected texture still drew");
  restart();if(fault||busy)$fatal(1,"reset kept the fault");inspect();if(changed!=0)$fatal(1,"rejected texture changed pixels");
  // Fault mid-draw: writes stop on that clock and stay stopped.
  sprite();launch(0);steps=0;while(writes<40&&steps<500)begin tick();steps=steps+1;end
  tex_fault=1;tick();tex_fault=0;steps=writes;repeat(300)tick();
  if(!fault||done||writes!=steps)$fatal(1,"texture fault did not stop the draw");
  restart();inspect();if(changed!=writes)$fatal(1,"reset lost %0d of %0d pixels",writes-changed,writes);
  $display("PASS renderer faults: malformed%0d held%0d pixels_before_fault%0d",cases,held,writes);$finish;
 end
endmodule
