`timescale 1ns/1ps

module tb_attn_dot;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        dot_sel, dot_wr, dot_m_valid, dot_m_ready, dot_has_next;
    logic [14:0] dot_addr;
    logic [31:0] dot_wdata, dot_rdata, dot_m_addr, dot_next_addr, m_rdata;
    logic [31:0] kv_sim [0:255];

    attn_dot dut (
        .clk, .rst, .sel(dot_sel), .wr(dot_wr), .addr(dot_addr), .wdata(dot_wdata),
        .rdata(dot_rdata), .m_valid(dot_m_valid), .m_addr(dot_m_addr),
        .m_has_next(dot_has_next), .m_next_addr(dot_next_addr),
        .m_ready(dot_m_ready), .m_rdata(m_rdata)
    );

    always @(posedge clk) begin
        dot_m_ready <= 1'b0;
        if (dot_m_valid && !dot_m_ready) begin
            dot_m_ready <= 1'b1;
            m_rdata <= kv_sim[dot_m_addr[9:2]];
        end
    end

    task dot_w(input [14:0] a, input [31:0] d);
        @(posedge clk);
        dot_sel <= 1; dot_wr <= 1; dot_addr <= a; dot_wdata <= d;
        @(posedge clk);
        dot_sel <= 0; dot_wr <= 0;
    endtask

    task dot_r(input [14:0] a, output [31:0] d);
        @(posedge clk);
        dot_sel <= 1; dot_wr <= 0; dot_addr <= a;
        @(posedge clk);
        @(negedge clk);              // registered read: data is valid one clock later
        d = dot_rdata;
        dot_sel <= 0;
    endtask

    initial begin
        logic [31:0] res;
        dot_sel = 0; dot_wr = 0;
        repeat (5) @(posedge clk);
        rst = 0;
        repeat (5) @(posedge clk);

        kv_sim[0] = 32'd196608;
        kv_sim[1] = 32'd262144;
        dot_w(15'h4000, 32'd65536);
        dot_w(15'h4004, 32'd131072);
        dot_w(15'h0004, 32'h0800_0000);
        dot_w(15'h0008, 32'd8);
        dot_w(15'h000C, 32'd2);
        dot_w(15'h0010, 32'd1);
        dot_w(15'h0014, 32'd0);
        dot_w(15'h0018, 32'd16);
        dot_w(15'h001C, 32'd32768);
        dot_w(15'h0000, 32'd0);
        repeat (2) @(posedge clk);
        wait (dot_rdata[0] == 0);

        dot_r(15'h4040, res);
        if ($signed(res) !== 360448) begin
            $display("FAIL [attn_dot]: got %0d (exp 360448)", $signed(res));
            $finish;
        end
        $display("PASS [attn_dot Q.K^T]: score = %0d (5.50 in Q16.16)", $signed(res));
        $finish;
    end
endmodule
