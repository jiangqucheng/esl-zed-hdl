// Testbench for lcd_spi_tx: checks every byte and its D/C level against
// what was queued, over several clock settings and with random stalls.
//   iverilog -g2005 -o tb lcd_spi_tx_tb.v lcd_spi_tx.v && ./tb
// Bytes reported with "want xxx" come from the deliberate abort near the end.
`timescale 1ns/1ps
module tb;
  reg clk=0, rstn=0; always #10 clk=~clk;           // 50 MHz
  reg [5:0] awa=0, ara=0; reg awv=0,wv=0,arv=0; reg [31:0] wd=0;
  wire awr,wr_,bv,arr,rv; wire [31:0] rdt;
  reg [31:0] td=0; reg tv=0; wire tr; wire scl,sda,dc,irq,rst_n,bl;
  lcd_spi_tx dut(.aclk(clk),.aresetn(rstn),.s_axi_awaddr(awa),.s_axi_awvalid(awv),.s_axi_awready(awr),
   .s_axi_wdata(wd),.s_axi_wstrb(4'hf),.s_axi_wvalid(wv),.s_axi_wready(wr_),.s_axi_bresp(),.s_axi_bvalid(bv),.s_axi_bready(1'b1),
   .s_axi_araddr(ara),.s_axi_arvalid(arv),.s_axi_arready(arr),.s_axi_rdata(rdt),.s_axi_rresp(),.s_axi_rvalid(rv),.s_axi_rready(1'b1),
   .s_axis_tdata(td),.s_axis_tvalid(tv),.s_axis_tready(tr),.s_axis_tlast(1'b0),.scl(scl),.sda(sda),.dc(dc),.lcd_rst_n(rst_n),.lcd_bl(bl),.irq(irq));
  // expected and received byte queues, {dc, byte}
  reg [8:0] exp [0:400000]; integer ne=0, nr=0, err=0, total=0;
  reg [7:0] s; integer b=0; reg dc0; realtime tf=0, tr0=0, tsda=0, tdc=0, minlo=1e9, minhi=1e9, minsu=1e9;
  always @(sda) tsda=$realtime; always @(dc) tdc=$realtime;
  always @(negedge scl) if (rstn) begin if (tr0>0 && $realtime-tr0<minhi) minhi=$realtime-tr0; tf=$realtime; end
  always @(posedge scl) if (rstn) begin
    if ($realtime-tf<minlo) minlo=$realtime-tf; tr0=$realtime;
    if ($realtime-tsda<minsu) minsu=$realtime-tsda;
    if ($realtime-tdc<minsu) minsu=$realtime-tdc;
    s={s[6:0],sda}; if (b==0) dc0=dc; else if (dc!==dc0) begin err=err+1; $display("DC moved inside a byte"); end
    b=b+1; if (b==8) begin b=0;
      if (nr>=ne || exp[nr]!=={dc,s}) begin err=err+1; if (err<10) $display("%0t byte %0d got %h want %h",$realtime,nr,{dc,s},exp[nr]); end
      nr=nr+1; end
  end
  task w(input [5:0] a, input [31:0] d); begin
    @(posedge clk); #1 awa=a; wd=d; awv=1; wv=1; @(posedge clk); while(!awr) @(posedge clk); #1 awv=0; wv=0; @(posedge clk); end endtask
  task r(input [5:0] a, output [31:0] d); begin
    @(posedge clk); #1 ara=a; arv=1; @(posedge clk); while(!arr) @(posedge clk); #1 arv=0; while(!rv) @(posedge clk); d=rdt; @(posedge clk); end endtask
  task cmd(input [8:0] v); begin exp[ne]=v; ne=ne+1; w(6'h08,{23'd0,v}); end endtask
  integer i,k,n,gap; reg [31:0] q; reg [7:0] pb;
  task pixels(input integer nb, input integer stall); begin
    // words are produced from expected bytes, low address first
    for(i=0;i<nb;i=i+4) begin
      for(k=0;k<4;k=k+1) begin pb=$random; td[8*k +: 8]=pb; if(i+k<nb) begin exp[ne]={1'b1,pb}; ne=ne+1; end end
      if (stall) begin gap=$random & 63; repeat(gap) @(posedge clk); #1; end
      tv=1; @(negedge clk); while(!tr) @(negedge clk); @(posedge clk); #1 tv=0;
    end end endtask
  task frame(input integer nb, input integer stall); begin
    cmd(9'h02A); cmd(9'h100); cmd(9'h100); cmd(9'h100); cmd(9'h1EF);
    cmd(9'h02B); cmd(9'h100); cmd(9'h1C8); cmd(9'h100); cmd(9'h1EF); cmd(9'h02C);
    w(6'h14,32'h101); w(6'h0C,nb); pixels(nb,stall);
    n=0; while(!irq && n<20000000) begin @(posedge clk); n=n+1; end
    if(!irq) begin err=err+1; $display("no irq"); end
    r(6'h10,q); if(q[0]) begin err=err+1; $display("busy after irq"); end
    r(6'h18,q); if(q!=0) begin err=err+1; $display("left %0d",q); end
    if(nr!=ne) begin err=err+1; $display("count got %0d want %0d",nr,ne); end
    w(6'h14,32'h101); repeat(3) @(posedge clk); if(irq) begin err=err+1; $display("irq stuck"); end
  end endtask
  // Backlight: count high clocks over exactly one PWM period, 255 * 196 clocks
  integer hc, tog; reg blp;
  task duty(input [7:0] lv); begin
    w(6'h24,{24'd0,lv}); repeat(4) @(posedge clk);
    hc=0; tog=0; blp=bl;
    repeat(255*196) begin @(negedge clk); if(bl) hc=hc+1; if(bl!==blp) tog=tog+1; blp=bl; end
    if (hc!=lv*196 || tog>2 || ((lv==0||lv==255) && tog!=0)) begin err=err+1; $display("BL %0d: high %0d want %0d, %0d edges",lv,hc,lv*196,tog); end
    r(6'h24,q); if(q!=lv) begin err=err+1; $display("BL reads %h",q); end
  end endtask
  // Panel pins must stay put unless they are written
  reg watch=0; integer moved=0;
  always @(rst_n or bl) if (watch) moved=moved+1;
  realtime t0; integer lo,hi;
  initial begin
    repeat(5) @(posedge clk); #1 rstn=1;
    r(0,q); if(q!=32'h4C534354) begin err=err+1; $display("id %h",q); end
    r(6'h28,q); if(q!=2) begin err=err+1; $display("version %h",q); end
    // in reset and dark until told otherwise
    if (rst_n!==1'b0 || bl!==1'b0) begin err=err+1; $display("panel pins after reset: %b %b",rst_n,bl); end
    w(6'h20,1); r(6'h20,q); if(q!=1 || rst_n!==1'b1 || bl!==1'b0) begin err=err+1; $display("PANEL %h pin %b bl %b",q,rst_n,bl); end
    duty(0); duty(1); duty(2); duty(128); duty(254); duty(255);
    if (rst_n!==1'b1) begin err=err+1; $display("BL write moved reset"); end
    $display("panel pins: errors %0d",err);
    watch=1;                                 // full on, held through all below
    for(lo=0;lo<3;lo=lo+1) for(hi=0;hi<2;hi=hi+1) begin
      w(6'h04,{16'd0,hi[7:0],lo[7:0]}); minlo=1e9;minhi=1e9;minsu=1e9;tr0=0;
      frame(480,0); frame(481,1); frame(2,0); frame(4800,1); frame(3,1);
      $display("low %0d high %0d: SCL low>=%0.0f high>=%0.0f setup>=%0.0f ns  errors %0d",lo+1,hi+1,minlo,minhi,minsu,err);
    end
    w(6'h04,32'd0); t0=$realtime; frame(115200,0); $display("full frame 25 MHz  %0.3f ms",($realtime-t0)/1e6);
    // command only, no pixels: irq must still come
    w(6'h04,32'h001); cmd(9'h029); w(6'h14,32'h101); repeat(200) @(posedge clk); if(irq) begin err=err+1; $display("irq without job"); end cmd(9'h013); w(6'h0C,0); n=0; while(!irq&&n<1000) begin @(posedge clk); n=n+1; end if(!irq) begin err=err+1; $display("no irq cmd"); end
    w(6'h14,32'h101);
    // abort mid frame, then a clean frame
    w(6'h0C,1000); td=32'h55555555; tv=1; repeat(300) @(posedge clk); #1 tv=0; w(6'h1C,1); repeat(60) @(posedge clk);
    r(6'h10,q); if(q[0]) begin err=err+1; $display("busy after abort"); end
    ne=0; nr=0; err=0+(b!=0); w(6'h14,32'h001);
    frame(960,1); $display("after abort: errors %0d",err);
    if (moved!=0) begin err=err+1; $display("panel pins moved %0d times during transfers",moved); end
    watch=0; w(6'h24,0); w(6'h20,0); repeat(3) @(posedge clk);
    if (rst_n!==1'b0 || bl!==1'b0) begin err=err+1; $display("panel pins not off: %b %b",rst_n,bl); end
    if(err==0) $display("ALL OK"); else $display("FAILED"); $finish;
  end
endmodule
