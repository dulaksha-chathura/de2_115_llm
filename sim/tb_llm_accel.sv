`timescale 1ns/1ps

module tb_llm_accel;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        s_valid, s_write, m_valid, m_ready, m_has_next;
    logic [4:0]  s_addr;
    logic [31:0] s_wdata, s_rdata, m_addr, m_wdata, m_next_addr, m_rdata;
    logic [3:0]  m_wstrb;
    logic [31:0] mem [0:255];

    llm_accel dut (.*);

    always @(posedge clk) begin
        m_ready <= 1'b0;
        if (m_valid && !m_ready) begin
            m_ready <= 1'b1;
            if (m_wstrb != 0) mem[m_addr[9:2]] <= m_wdata;
            m_rdata <= mem[m_addr[9:2]];
        end
    end

    task reg_wr(input [4:0] a, input [31:0] d);
        @(posedge clk);
        s_valid <= 1; s_write <= 1; s_addr <= a; s_wdata <= d;
        @(posedge clk);
        s_valid <= 0; s_write <= 0;
    endtask

    initial begin
        s_valid = 0; s_write = 0;
        mem[0]  = {8'd10, 8'd10, 8'd10, 8'd10};  // W_A -> 100
        mem[16] = {8'd2, 8'd2, 8'd2, 8'd2};      // W_B -> 20
        mem[64] = {8'd4, 8'd3, 8'd2, 8'd1};      // X = [1,2,3,4]
        repeat (5) @(posedge clk);
        rst = 0;
        repeat (5) @(posedge clk);

        reg_wr(5'h04, 32'h0800_0000);
        reg_wr(5'h08, 32'h0800_0100);
        reg_wr(5'h0C, 32'h0800_0200);
        reg_wr(5'h10, 4);
        reg_wr(5'h14, 1);
        reg_wr(5'h18, 0);
        reg_wr(5'h00, 1);
        repeat (2) @(posedge clk);
        wait (s_rdata[0] == 0);

        reg_wr(5'h04, 32'h0800_0040);
        reg_wr(5'h0C, 32'h0800_0204);
        reg_wr(5'h00, 3);
        repeat (2) @(posedge clk);
        wait (s_rdata[0] == 0);

        if ($signed(mem[128]) !== 100 || $signed(mem[129]) !== 20) begin
            $display("FAIL llm_accel: out0=%0d, out1=%0d", $signed(mem[128]), $signed(mem[129]));
            $finish;
        end
        $display("PASS [llm_accel]: Normal=%0d, skip_loadx reuse=%0d",
                 $signed(mem[128]), $signed(mem[129]));
        $finish;
    end
endmodule
