`timescale 1ns/1ps

module tb_sdram_ctrl;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        valid, ack, breq, bgnt, bvalid;
    logic [26:0] addr, baddr;
    logic [31:0] wdata, rdata;
    logic [3:0]  wstrb;
    logic [24:0] blen;
    logic [12:0] dram_addr;
    logic [1:0]  dram_ba;
    logic        dram_cas_n, dram_cke, dram_cs_n, dram_ras_n, dram_we_n;
    logic [3:0]  dram_dqm;
    wire  [31:0] dram_dq;

    sdram_ctrl dut (.*);

    sdram_model u_mem (.clk, .dram_addr, .dram_ba, .dram_cas_n, .dram_cke, .dram_cs_n,
                       .dram_ras_n, .dram_we_n, .dram_dqm, .dram_dq);

    task single_wr(input [26:0] a, input [31:0] d);
        @(posedge clk);
        valid <= 1; addr <= a; wdata <= d; wstrb <= 4'hF;
        wait (ack);
        @(posedge clk);
        valid <= 0; wstrb <= 0;
    endtask

    initial begin
        int     words_rcvd;
        longint t_start, t_end;
        words_rcvd = 0;
        valid = 0; wstrb = 0; breq = 0;
        repeat (10) @(posedge clk);
        rst = 0;
        repeat (20100) @(posedge clk);

        for (int i = 0; i < 16; i++) single_wr(27'h000_0400 + i*4, 32'hA500_0000 + i);

        @(posedge clk);
        breq <= 1; baddr <= 27'h000_0400; blen <= 25'd16;
        wait (bgnt);
        t_start = $time;
        @(posedge clk);
        breq <= 0;
        while (words_rcvd < 16) begin
            @(posedge clk);
            if (bvalid) begin
                if (rdata !== (32'hA500_0000 + words_rcvd)) begin
                    $display("FAIL burst word %0d: got %h", words_rcvd, rdata);
                    $finish;
                end
                words_rcvd++;
            end
        end
        t_end = $time;
        $display("PASS [sdram_ctrl burst]: 16 words in %0d cycles (%.2f cyc/word)",
                 (t_end - t_start)/10, real'((t_end - t_start)/10)/16.0);
        $finish;
    end
endmodule
