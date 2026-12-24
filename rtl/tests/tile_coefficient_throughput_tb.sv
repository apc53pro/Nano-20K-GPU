`timescale 1ns/1ps
// Prove the tile's registered coefficient lookahead, not only the downstream
// fragment block, can sustain a complete warm 32x32 tile at II1 across rows.
module nano_tile_coefficient_throughput_tb;
 reg clk=0,reset=0,begin_record=0,word_valid=0,word_last=0,pix_re=0;reg[31:0]word_data=0;
 wire[4:0]tile_x=0;wire[3:0]tile_y=0;
 reg[1:0]pix_we=0;reg pix_write_pair=0;reg[9:0]pix_addr=0,pix_raddr=0;reg[31:0]pix_color=0;reg[23:0]pix_depth=24'hffffff;
 wire done,bad,busy,fault,pix_rvalid;wire[31:0]pix_rcolor;wire[23:0]pix_rdepth;
 wire tex_cfg_valid;wire[20:0]tex_cfg_base;wire[3:0]tex_cfg_width,tex_cfg_height;wire[15:0]tex_cfg_pitch;
 wire tex_cfg_repeat_u,tex_cfg_repeat_v,tex_req_valid;wire signed[31:0]tex_req_x,tex_req_y;wire[5:0]tex_req_tag;
 wire tex_cfg_ready=1,tex_fault=0;
 wire tex_req_ready,tex_rsp_valid,tex_rsp_ready;wire[15:0]tex_rsp_texel;wire[5:0]tex_rsp_tag;
 reg[6:0]rv=0;reg[5:0]rt[0:6];reg[15:0]rd[0:6];
 assign tex_rsp_valid=rv[6];assign tex_rsp_tag=rt[6];assign tex_rsp_texel=rd[6];
 assign tex_req_ready=!rv[6]||tex_rsp_ready;
 tile_draw_unit dut(.*);
 reg[31:0]record[0:24];integer i,j,kind,words,steps,got=0,accept_run=0,max_accept=0,commit_run=0,max_commit=0;
 always@(posedge clk)begin
  if(reset)begin rv<=0;got=0;accept_run=0;max_accept=0;commit_run=0;max_commit=0;end
  else begin
   if(tex_req_ready)begin
    rv<={rv[5:0],tex_req_valid};
    for(j=6;j>0;j=j-1)begin rt[j]<=rt[j-1];rd[j]<=rd[j-1];end
    rt[0]<=tex_req_tag;rd[0]<=16'h4000+32*tex_req_y+tex_req_x;
   end
   if(tex_req_valid&&tex_req_ready&&
      (tex_req_x<0||tex_req_x>=32||tex_req_y<0||tex_req_y>=32))
    $fatal(1,"coefficient lookup generated invalid warm texel %0d/%0d",tex_req_x,tex_req_y);
   if(dut.renderer.state==8&&dut.renderer.inside_sample&&dut.renderer.need_texture&&dut.renderer.fragment_ready)begin
    accept_run=accept_run+1;if(accept_run>max_accept)max_accept=accept_run;
   end else accept_run=0;
   if(dut.renderer.fragment_retired)begin
    if(!dut.renderer.fragment_color_write||!dut.renderer.fragment_depth_write||dut.renderer.fragment_address!==got[9:0]||
       dut.renderer.fragment_depth!==24'd123||dut.renderer.fragment_color!==(16'h4000+got))
     $fatal(1,"tile fragment%0d addr%0d depth%h color%h",got,dut.renderer.fragment_address,dut.renderer.fragment_depth,dut.renderer.fragment_color);
    got=got+1;commit_run=commit_run+1;if(commit_run>max_commit)max_commit=commit_run;
   end else commit_run=0;
   if(fault)$fatal(1,"tile coefficient throughput fault");
  end
 end
 task tick;begin #5;clk=1;#5;clk=0;end endtask
 initial begin
  for(kind=0;kind<2;kind=kind+1)begin
   reset=1;tick();reset=0;tick();
   for(i=0;i<1024;i=i+1)begin pix_we=3;pix_addr=i;tick();end
   pix_we=0;
   // White 32x32 texture at the heap base; color and depth writes, no test.
   record[0]=(kind==0)?32'h8bffffff:32'h88ffffff;
   record[1]=(32'h258000>>2)|(5<<21)|(5<<25);
   if(kind==0)begin
    record[2]=32'h40004000;record[3]=32'h00000000;record[4]=32'h02000200; // source, first, end corner
    record[5]=123<<8;words=6;
   end else begin
    record[2]=32'h40004000;record[3]=32'h00000400;record[4]=32'h04000000; // Q4 (0,0),(64,0),(0,64)
    record[5]=123<<8;record[6]=0;record[7]=0;
    record[8]=32'h40000006;record[9]=0;record[10]=0;           // q=2^36 (normalized 1/2)
    record[11]=0;record[12]=32'h04000000;record[13]=0;         // u: 0 at the third corner, 2^26 per x
    record[14]=32'h40000002;record[15]=0;record[16]=32'h04000000; // v: 2^32 at (0,64), 2^26 per y
    words=17;
   end
   begin_record=1;tick();begin_record=0;word_valid=1;
   for(i=0;i<words;i=i+1)begin word_data=record[i];word_last=i==words-1;tick();end
   word_valid=0;word_last=0;steps=0;
   while(!done&&steps<10000)begin tick();steps=steps+1;end
   if(!done||got!=1024||max_accept!=1024||max_commit!=1024)
    $fatal(1,"tile kind%0d got%0d maxaccept%0d maxcommit%0d steps%0d",kind,got,max_accept,max_commit,steps);
   $display("PASS tile %s:1024 consecutive accepts and commits, elapsed%0d",kind==0?"sprite":"triangle",steps);
  end
  $finish;
 end
endmodule
