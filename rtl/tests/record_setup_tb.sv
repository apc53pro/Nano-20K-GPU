`timescale 1ns/1ps
// Compares nano_record_setup with the reference for thousands of records:
// format checks, winding, culling, clipped window, edge coefficients and
// values, and every plane word. Records follow each other without a reset;
// some are abandoned part-way first.
module nano_record_setup_tb;
 reg clk=0,reset=0,begin_record=0,word_valid=0,word_last=0,next=0;reg[31:0]word_data=0;
 reg[4:0]tile_x=0;reg[3:0]tile_y=0;
 wire finished,draw,bad,more,edge_we,plane_we;
 wire[9:0]window_x0,window_y0;wire[10:0]window_x1,window_y1;wire[4:0]span_x,span_y;
 wire[44:0]edge_a,edge_b;wire[1:0]edge_index,plane_slot;wire[29:0]edge_value;wire[2:0]plane_index;wire[53:0]plane_value;
 wire[1:0]blend;wire[4:0]opacity;wire[23:0]added_color;wire adds_color;
 nano_record_setup dut(.kind(),.textured(),.corner_colors(),.color_write(),.depth_test(),.depth_write(),
  .key_enable(),.depth_func(),.color(),.constant_depth(),.key_color(),.texture_base(),.texture_width(),.texture_height(),
  .texture_pitch(),.pitch_given(),.repeat_u(),.repeat_v(),.source_x(),.source_y(),.first_x(),.first_y(),.second_x(),.second_y(),.*);
 reg[29:0]edges[0:2];reg[53:0]planes[0:31];reg[31:0]written;
 always@(posedge clk)begin
  if(edge_we)edges[edge_index]<=edge_value;
  if(plane_we)begin planes[{plane_index,plane_slot}]<=plane_value;written[{plane_index,plane_slot}]<=1;end
 end
 function automatic [53:0] plane_mask(input integer p);
  plane_mask=(54'd1<<(p==0?42:((p<4||p==7)?28:(p==4?40:45))))-54'd1;
 endfunction
 task tick;begin #5;clk=1;#5;clk=0;end endtask
 integer fd,count,c,j,k,rv,words,parts,expect_bad,steps,total_steps=0,longest=0,part;
 integer malformed=0,drawn=0,culled=0,rejected=0,second=0,abandoned=0,planes_checked=0,tx,ty,present,want_blend,want_opacity,want_added;
 reg[31:0]record[0:31];
 // Per part: covered (0 no draw allowed, 1 optional, 2 required), window,
 // edges a/b/value, then seed/dx/dy of each present plane.
 integer coverage[0:1],wx0[0:1],wx1[0:1],wy0[0:1],wy1[0:1],ea[0:5],eb[0:5],ev[0:5];
 integer n0,n1,n2,n3,n4;reg[63:0]wide;
 reg[63:0]pv[0:47];reg[53:0]want;
 string path;
 task load_words(input integer n);begin
  begin_record=1;tick();begin_record=0;written=0;
  for(j=0;j<n;j=j+1)begin
   if((c+j)%5==0)begin word_valid=0;tick();end
   word_valid=1;word_data=record[j];word_last=j==words-1;tick();
  end
  word_valid=0;word_last=0;
 end endtask
 task wait_finished;begin
  steps=0;while(!finished&&steps<2000)begin tick();steps=steps+1;end
  if(!finished)$fatal(1,"record%0d setup did not finish",c);
  total_steps=total_steps+steps;if(steps>longest)longest=steps;
 end endtask
 task check_part(input integer p);begin
  if(window_x0!=wx0[p]||window_x1!=wx1[p]||window_y0!=wy0[p]||window_y1!=wy1[p]||
     span_x!=((wx1[p]-wx0[p]-1)&31)||span_y!=((wy1[p]-wy0[p]-1)&31))
   $fatal(1,"record%0d part%0d window %0d..%0d %0d..%0d expected %0d..%0d %0d..%0d",c,p,window_x0,window_x1,window_y0,window_y1,wx0[p],wx1[p],wy0[p],wy1[p]);
  if(blend!=want_blend||opacity!=want_opacity||adds_color!=present[7]||(adds_color&&added_color!=want_added))
   $fatal(1,"record%0d effects blend%0d opacity%0d added%b %h",c,blend,opacity,adds_color,added_color);
  for(k=0;k<3;k=k+1)
   if($signed(edge_a[15*k+:15])!=ea[3*p+k]||$signed(edge_b[15*k+:15])!=eb[3*p+k]||$signed(edges[k])!=ev[3*p+k])
    $fatal(1,"record%0d part%0d edge%0d %0d,%0d,%0d expected %0d,%0d,%0d",c,p,k,$signed(edge_a[15*k+:15]),$signed(edge_b[15*k+:15]),$signed(edges[k]),ea[3*p+k],eb[3*p+k],ev[3*p+k]);
  for(k=0;k<8;k=k+1)begin
   if(written[4*k+:4]!=(present[k]?4'hf:4'h0))$fatal(1,"record%0d part%0d plane%0d wrote slots %b",c,p,k,written[4*k+:4]);
   if(present[k])for(j=0;j<4;j=j+1)begin
    want=j==3?pv[24*p+3*k+1][53:0]<<2:pv[24*p+3*k+j][53:0];
    if((planes[4*k+j]^want)&plane_mask(k))$fatal(1,"record%0d part%0d plane%0d slot%0d %h expected %h",c,p,k,j,planes[4*k+j],want);
    planes_checked=planes_checked+1;
   end
  end
 end endtask
 initial begin
  if(!$value$plusargs("vectors=%s",path))$fatal(1,"use +vectors=PATH");
  fd=$fopen(path,"r");if(!fd)$fatal(1,"cannot open setup vectors");
  rv=$fscanf(fd,"%d",count);
  reset=1;tick();reset=0;tick();
  for(c=0;c<count;c=c+1)begin
   rv=$fscanf(fd,"%d %d %d %d %d %d %d %d %d",tx,ty,words,expect_bad,parts,present,want_blend,want_opacity,want_added);if(rv!=9)$fatal(1,"truncated setup vectors");
   for(j=0;j<words;j=j+1)rv=$fscanf(fd,"%h",record[j]);
   for(k=0;k<parts;k=k+1)begin
    rv=$fscanf(fd,"%d %d %d %d %d",n0,n1,n2,n3,n4);
    coverage[k]=n0;wx0[k]=n1;wx1[k]=n2;wy0[k]=n3;wy1[k]=n4;
    for(j=0;j<3;j=j+1)begin rv=$fscanf(fd,"%d %d %d",n0,n1,n2);ea[3*k+j]=n0;eb[3*k+j]=n1;ev[3*k+j]=n2;end
    for(j=0;j<24;j=j+1)begin rv=$fscanf(fd,"%h",wide);pv[24*k+j]=wide;end
    if(rv!=1)$fatal(1,"truncated setup vectors");
   end
   tile_x=tx;tile_y=ty;
   if(c%11==3)begin load_words(1+c%(words-1));repeat(c%97)tick();abandoned=abandoned+1;if(c%2)begin reset=1;tick();reset=0;end end
   load_words(words);wait_finished();
   if(bad!=expect_bad)$fatal(1,"record%0d bad=%b expected%0d",c,bad,expect_bad);
   if(expect_bad)malformed=malformed+1;
   else begin
    part=0;
    // A part the setup dropped must have no covered pixel in the tile.
    while(part<parts)begin
     if(finished&&draw&&dut.pass==part)begin
      if(coverage[part]==0)$fatal(1,"record%0d part%0d drew a culled or clipped triangle",c,part);
      check_part(part);drawn=drawn+1;if(part==1)second=second+1;
      if(more!=(part+1<parts))$fatal(1,"record%0d wrong strip length",c);
      if(more)begin next=1;written=0;tick();next=0;wait_finished();end
     end else begin
      if(coverage[part]==2)$fatal(1,"record%0d part%0d lost a covered triangle",c,part);
      if(coverage[part]==0)culled=culled+1;else rejected=rejected+1;
     end
     part=part+1;
    end
   end
   tick();
  end
  $display("PASS record setup: records%0d malformed%0d draws%0d second%0d dropped%0d uncovered%0d abandoned%0d planes%0d longest%0d mean%0d",
   count,malformed,drawn,second,culled,rejected,abandoned,planes_checked,longest,total_steps/count);
  $finish;
 end
endmodule
