`timescale 1ns/1ps

module tb_system_top;
    logic        clk50 = 0;
    logic [0:0]  key = 0, sw = 1;
    logic [17:0] ledr;
    logic [12:0] dram_addr;
    logic [1:0]  dram_ba;
    logic        dram_cas_n, dram_cke, dram_cs_n, dram_ras_n, dram_we_n;
    logic [3:0]  dram_dqm;
    wire  [31:0] dram_dq;
    wire         dram_clk;

    always #10 clk50 = ~clk50;

    de2_115_llm dut_top (
        .CLOCK_50(clk50), .KEY(key), .SW(sw), .LEDR(ledr),
        .DRAM_ADDR(dram_addr), .DRAM_BA(dram_ba), .DRAM_CAS_N(dram_cas_n),
        .DRAM_CKE(dram_cke), .DRAM_CLK(dram_clk), .DRAM_CS_N(dram_cs_n),
        .DRAM_RAS_N(dram_ras_n), .DRAM_WE_N(dram_we_n), .DRAM_DQM(dram_dqm),
        .DRAM_DQ(dram_dq)
    );

    sdram_model u_sdram_chip (
        .clk(dram_clk), .dram_addr, .dram_ba, .dram_cas_n, .dram_cke,
        .dram_cs_n, .dram_ras_n, .dram_we_n, .dram_dqm, .dram_dq
    );

    initial begin
        dut_top.ram0[0] = 8'hB7; dut_top.ram1[0] = 8'h00; dut_top.ram2[0] = 8'h00; dut_top.ram3[0] = 8'h20;
        dut_top.ram0[1] = 8'h13; dut_top.ram1[1] = 8'h01; dut_top.ram2[1] = 8'hA0; dut_top.ram3[1] = 8'h02;
        dut_top.ram0[2] = 8'h23; dut_top.ram1[2] = 8'hA0; dut_top.ram2[2] = 8'h20; dut_top.ram3[2] = 8'h00;
        dut_top.ram0[3] = 8'h6F; dut_top.ram1[3] = 8'h00; dut_top.ram2[3] = 8'h00; dut_top.ram3[3] = 8'h00;
        #50 key = 1;
        force dut_top.cpu_run = 1'b1;
        repeat (200) @(posedge dut_top.clk);
        if (ledr[17:4] !== 14'd42) begin
            $display("FAIL [system_top]: LED register = %0d (expected 42)", ledr[17:4]);
            $finish;
        end
        $display("PASS [system_top]: PicoRV32 booted from BRAM and wrote LEDR = %0d (trap=%b)",
                 ledr[17:4], ledr[3]);
        $finish;
    end
endmodule
