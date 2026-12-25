`timescale 1ns/1ps

module tb_sdram_ctrl;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        valid, ack, has_next;
    logic [26:0] addr, next_addr;
    logic [31:0] wdata, rdata;
    logic [3:0]  wstrb;
    logic [12:0] dram_addr;
    logic [1:0]  dram_ba;
    logic        dram_cas_n, dram_cke, dram_cs_n, dram_ras_n, dram_we_n;
    logic [3:0]  dram_dqm;
    wire  [31:0] dram_dq;

    sdram_ctrl dut (.*);

    sdram_model u_mem (.clk, .dram_addr, .dram_ba, .dram_cas_n, .dram_cke, .dram_cs_n,
                       .dram_ras_n, .dram_we_n, .dram_dqm, .dram_dq);

    initial begin
        valid = 0; wstrb = 0; has_next = 0;
        repeat (10) @(posedge clk);
        rst = 0;
        repeat (20100) @(posedge clk);

        @(posedge clk);
        valid <= 1; addr <= 27'h000_0000; wdata <= 32'h1111_2222; wstrb <= 4'hF;
        do @(negedge clk); while (!ack);  // sample a fresh ack
        @(posedge clk);
        addr <= 27'h000_0004; wdata <= 32'h3333_4444;
        do @(negedge clk); while (!ack);  // sample a fresh ack
        @(posedge clk);
        valid <= 0; wstrb <= 0;

        @(posedge clk);
        valid <= 1; addr <= 27'h000_0000; has_next <= 1; next_addr <= 27'h000_0004;
        do @(negedge clk); while (!ack);  // sample a fresh ack
        if (rdata !== 32'h1111_2222) begin
            $display("FAIL word0: %h", rdata);
            $finish;
        end
        @(posedge clk);
        addr <= 27'h000_0004; has_next <= 0;
        do @(negedge clk); while (!ack);  // sample a fresh ack
        if (rdata !== 32'h3333_4444) begin
            $display("FAIL word1: %h", rdata);
            $finish;
        end
        @(posedge clk);
        valid <= 0;
        $display("PASS [sdram_ctrl lookahead]: Pipelined row-hit reads verified");
        $finish;
    end
endmodule
