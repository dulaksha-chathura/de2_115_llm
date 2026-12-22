`timescale 1ns/1ps
module sdram_model (input clk, input [12:0] a, input [1:0] ba, input ras_n, cas_n, we_n,
                    input [3:0] dqm, inout [31:0] dq);
  reg [31:0] mem [0:(1<<22)-1];
  reg [12:0] row [0:3];
  reg [31:0] q; reg drive = 0, p1 = 0; reg [31:0] d1;
  assign dq = drive ? q : 32'bz;
  // 16 MB window: byte address bits {25:24, 21:0}
  function [21:0] idx(input [12:0] r, input [1:0] b, input [9:0] c);
    reg [26:0] ad; begin ad = {r, b, c, 2'b00}; idx = {ad[25:24], ad[21:2]}; end endfunction
  integer i;
  always @(posedge clk) begin
    if ({ras_n,cas_n,we_n} == 3'b011) row[ba] <= a;
    if ({ras_n,cas_n,we_n} == 3'b100)
      for (i = 0; i < 4; i = i+1) if (!dqm[i]) mem[idx(row[ba],ba,a[9:0])][8*i +: 8] <= dq[8*i +: 8];
    p1 <= {ras_n,cas_n,we_n} == 3'b101;
    if ({ras_n,cas_n,we_n} == 3'b101) d1 <= mem[idx(row[ba],ba,a[9:0])];
    if (p1) begin q <= #5.4 d1; drive <= #5.4 1; end else if (drive) drive <= #2.7 0;
  end
endmodule

module tb;
  reg clk = 0; always #10 clk = ~clk;
  wire [17:0] led; wire [12:0] a; wire [1:0] ba; wire cas, cke, sclk, cs, ras, we; wire [3:0] dqm; wire [31:0] dq;
  de2_115_llm dut (.CLOCK_50(clk), .KEY(1'b1), .SW(1'b0), .LEDR(led), .DRAM_ADDR(a), .DRAM_BA(ba),
    .DRAM_CAS_N(cas), .DRAM_CKE(cke), .DRAM_CLK(sclk), .DRAM_CS_N(cs), .DRAM_RAS_N(ras),
    .DRAM_WE_N(we), .DRAM_DQM(dqm), .DRAM_DQ(dq));
  sdram_model m (.clk(sclk), .a(a), .ba(ba), .ras_n(ras), .cas_n(cas), .we_n(we), .dqm(dqm), .dq(dq));
  `define J dut.u_jtag.u_vj
  function [21:0] ix(input [31:0] x); ix = {x[25:24], x[21:2]}; endfunction
  `define W(x) m.mem[ix(x)]
  reg [31:0] fw [0:8191]; reg [31:0] mdl [0:65535]; reg [31:0] r; integer i, mode, n, bad = 0; reg [31:0] sw_out [0:31];
  localparam [31:0] MODEL = 32'h08000000, MB = 32'h08200000;
  initial begin
    #230000;                                   // SDRAM init
    `J.shift(1, MODEL+32'h100, r); `J.shift(2, 32'h12345678, r); `J.shift(2, 32'hCAFEBABE, r);
    `J.shift(1, MODEL+32'h100, r); `J.shift(3, 0, r);
    if (r !== 32'h12345678) $display("FAIL jtag read 0 %h", r); 
    `J.shift(3, 0, r);
    if (r !== 32'hCAFEBABE) $display("FAIL jtag read 1 %h", r); else $display("JTAG <-> SDRAM OK");
    $readmemh("fw.hex", fw); $readmemh("model.hex", mdl);
    for (i = 0; i < 8192; i = i+1) begin
      dut.ram0[i] = fw[i][7:0]; dut.ram1[i] = fw[i][15:8]; dut.ram2[i] = fw[i][23:16]; dut.ram3[i] = fw[i][31:24];
    end
    for (i = 0; i < 65536; i = i+1) m.mem[i] = mdl[i];
    for (mode = 0; mode < 2; mode = mode+1) begin
      `J.shift(0, 0, r);
      `W(MB) = 0; `W(MB+4) = 0; `W(MB+20) = 2; `W(MB+24) = 4; `W(MB+28) = mode;
      `W(MB+32'h1000) = 1; `W(MB+32'h1004) = 5;
      `J.shift(0, 1, r);
      while (`W(MB) !== 32'hD0E) #10000;
      n = `W(MB+4);
      $write("mode %0d tokens:", mode); for (i = 0; i < n; i = i+1) $write(" %0d", `W(MB+32'h100+4*i));
      $display("\n  cycles %0d, matmul %0d, cpu sdram %0d, accel %0d, trap %b",
               `W(MB+8), `W(MB+32), `W(MB+40), `W(MB+44), dut.trap);
      // the last matvec (all 32 logits) must be bit-identical in software and hardware
      for (i = 0; i < 32; i = i+1)
        if (mode == 0) sw_out[i] = `W(32'h0A001000+4*i);
        else if (`W(32'h0A001000+4*i) !== sw_out[i]) bad = bad + 1;
    end
    $display("accelerator vs software logit mismatches: %0d of 32", bad);
    $finish;
  end
  initial begin #2000000000 $display("TIMEOUT trap=%b pc=%h", dut.trap, dut.u_cpu.reg_pc); $finish; end
endmodule
