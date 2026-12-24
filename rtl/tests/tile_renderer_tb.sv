`timescale 1ns/1ps
// The canonical monolithic SRR supplies packed records and every expected
// RGB565/D24 attachment value. The texture interface responder deliberately
// stalls requests; this is a raster unit test, not cache or SDRAM qualification.
module nano_tile_testbench;
 reg clk=0,reset=0,begin_record=0,word_valid=0,word_last=0,pix_re=0;reg[31:0]word_data=0;
 reg[4:0]tile_x=0;reg[3:0]tile_y=0;wire done,bad,busy,fault;
 reg[1:0]pix_we=0;reg pix_write_pair=0;reg[9:0]pix_addr=0,pix_raddr=0;reg[31:0]pix_color=0;reg[23:0]pix_depth=0;
 wire pix_rvalid;wire[31:0]pix_rcolor;wire[23:0]pix_rdepth;
 reg read_odd=0;always@(posedge clk)if(pix_re)read_odd<=pix_raddr[0];
 wire[15:0]read_pixel_color=read_odd?pix_rcolor[31:16]:pix_rcolor[15:0];
 wire tex_cfg_valid;wire[20:0]tex_cfg_base;wire[3:0]tex_cfg_width,tex_cfg_height;wire[15:0]tex_cfg_pitch;
 wire tex_cfg_repeat_u,tex_cfg_repeat_v,tex_req_valid;wire signed[31:0]tex_req_x,tex_req_y;wire[5:0]tex_req_tag;
 reg tex_rsp_valid=0;wire tex_rsp_ready;reg[15:0]tex_rsp_texel=0;reg[5:0]tex_rsp_tag=0;
 wire tex_fault=0;integer cycles=0;reg active=0;integer delay_count=0;reg[15:0]held_texel;reg[5:0]held_tag;
 reg repeat_u=0,repeat_v=0;reg[15:0]image[0:63];
 wire tex_cfg_ready=cycles%7!=0;
 wire tex_req_ready=!active&&!tex_rsp_valid&&(cycles%3!=0);
 tile_draw_unit dut(.*);
 localparam integer RASTER=8,ROW_SKIP=9,RASTER_SKIP4=10;
 integer ix,iy,penultimate_stalls=0,row_end_stalls=0,skips=0,row_exits=0,strips=0;
 always@(posedge clk)begin
  cycles<=cycles+1;
  if(reset)begin tex_rsp_valid<=0;active<=0;delay_count<=0;end
  else begin
   if(dut.renderer.state==RASTER&&dut.kind!=2&&dut.renderer.inside_sample&&dut.renderer.need_texture&&!dut.renderer.fragment_ready)begin
    if(dut.renderer.remaining_x==0)row_end_stalls=row_end_stalls+1;
    else if(dut.renderer.remaining_x==1)penultimate_stalls=penultimate_stalls+1;
   end
   if(dut.renderer.state==RASTER_SKIP4)skips=skips+1;
   if(dut.renderer.state==ROW_SKIP)row_exits=row_exits+1;
   if(dut.next)strips=strips+1;
   if(tex_cfg_valid&&tex_cfg_ready)begin
    if(tex_cfg_width!=3||tex_cfg_height!=3)$fatal(1,"texture size changed");
    repeat_u<=tex_cfg_repeat_u;repeat_v<=tex_cfg_repeat_v;
   end
   if(tex_rsp_valid&&tex_rsp_ready)tex_rsp_valid<=0;
   if(active)begin
    if(delay_count==0)begin tex_rsp_texel<=held_texel;tex_rsp_tag<=held_tag;tex_rsp_valid<=1;active<=0;end
    else delay_count<=delay_count-1;
   end
   if(tex_req_valid&&tex_req_ready)begin
    ix=$signed(tex_req_x);iy=$signed(tex_req_y);
    if(repeat_u)ix=ix&7;else begin if(ix<0)ix=0; if(ix>7)ix=7;end
    if(repeat_v)iy=iy&7;else begin if(iy<0)iy=0; if(iy>7)iy=7;end
    held_texel<=image[iy*8+ix];held_tag<=tex_req_tag;active<=1;delay_count<=cycles%5;
   end
  end
 end
 task tick;begin #5;clk=1;#5;clk=0;end endtask
 integer fd,ncases,c,tx,ty,ncmd,j,n,rv,steps,record_words,records=0;reg[15:0]clear_color;reg[23:0]clear_depth;
 reg[15:0]ec[0:1023];reg[23:0]ez[0:1023];
 string vectors_path;
 // Independent slices of the vector file can run side by side.
 integer shard=0,shards=1,ran=0;
 task require_read;
  input integer count;
  begin if(rv!=count)$fatal(1,"truncated or malformed tile vectors at case%0d",c);end
 endtask
 initial begin
  if(!$value$plusargs("vectors=%s",vectors_path))$fatal(1,"use +vectors=PATH");
  void'($value$plusargs("shard=%d",shard));void'($value$plusargs("shards=%d",shards));
  fd=$fopen(vectors_path,"r");if(!fd)$fatal(1,"cannot open tile vectors: %s",vectors_path);
  rv=$fscanf(fd,"%d",ncases);require_read(1);
  if(ncases<=0||ncases>10000)$fatal(1,"invalid tile vector case count");
  reset=1;tick();reset=0;tick();
  for(c=0;c<ncases;c=c+1)begin
   rv=$fscanf(fd,"%d %d %h %h %d",tx,ty,clear_color,clear_depth,ncmd);require_read(5);
   if(ncmd<=0||ncmd>1024)$fatal(1,"invalid tile command count");
   tile_x=tx/32;tile_y=ty/32;
   for(j=0;j<64;j=j+1)begin rv=$fscanf(fd,"%h",image[j]);require_read(1);end
   if(c%shards!=shard)begin
    for(n=0;n<ncmd;n=n+1)begin
     rv=$fscanf(fd,"%d",record_words);require_read(1);
     for(j=0;j<record_words;j=j+1)begin rv=$fscanf(fd,"%h",word_data);require_read(1);end
    end
    for(j=0;j<1024;j=j+1)begin rv=$fscanf(fd,"%h %h",ec[j],ez[j]);require_read(2);end
    continue;
   end
   ran=ran+1;
   pix_write_pair=1;
   for(j=0;j<1024;j=j+2)begin pix_we=3;pix_addr=j;pix_color={2{clear_color}};pix_depth=clear_depth;tick();end
   pix_we=0;tick();
   for(n=0;n<ncmd;n=n+1)begin
    rv=$fscanf(fd,"%d",record_words);require_read(1);
    if(record_words<3||record_words>25)$fatal(1,"invalid record size %0d",record_words);
    begin_record=1;tick();begin_record=0;
    for(j=0;j<record_words;j=j+1)begin
     // The SDRAM delivers bursts with gaps.
     word_valid=0;repeat(cycles%3==0?2:0)tick();
     rv=$fscanf(fd,"%h",word_data);require_read(1);word_valid=1;word_last=j==record_words-1;tick();
    end
    word_valid=0;word_last=0;
    steps=0;while(!done&&!fault&&steps<200000)begin tick();steps=steps+1;end
    if(fault||bad||steps==200000)$fatal(1,"case%0d record%0d fault=%b bad=%b state=%d",c,n,fault,bad,dut.renderer.state);
    records=records+1;tick();
   end
   for(j=0;j<1024;j=j+1)begin rv=$fscanf(fd,"%h %h",ec[j],ez[j]);require_read(2);end
   for(j=0;j<1024;j=j+1)begin
    pix_re=1;pix_raddr=j;tick();
    if(!pix_rvalid||read_pixel_color!==ec[j]||pix_rdepth!==ez[j])$fatal(1,"case%0d pixel%0d color%h expected%h depth%h expected%h",c,j,read_pixel_color,ec[j],pix_rdepth,ez[j]);
   end
   pix_re=0;tick();
  end
  if(penultimate_stalls==0||row_end_stalls==0)$fatal(1,"tile oracle did not exercise row-boundary backpressure");
  if(skips<100||row_exits<100||strips<5)$fatal(1,"tile oracle missed skips%0d row exits%0d strips%0d",skips,row_exits,strips);
  $display("PASS raster paths: records%0d draws%0d skips%0d row_exits%0d strips%0d stalls%0d/%0d",records,dut.draws,skips,row_exits,strips,penultimate_stalls,row_end_stalls);
  $fclose(fd);$display("%0d tile oracle cases passed",ran);$finish;
 end
endmodule
