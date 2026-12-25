`timescale 1ns/1ps

module tb_attn_dot;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        dot_sel, dot_wr, dot_breq, dot_bgnt, dot_bvalid;
    logic [14:0] dot_addr;
    logic [31:0] dot_wdata, dot_rdata, dot_baddr, bdata;
    logic [24:0] dot_blen;
    logic [31:0] kv_sim [0:255];

    attn_dot dut (
        .clk, .rst, .sel(dot_sel), .wr(dot_wr), .addr(dot_addr), .wdata(dot_wdata),
        .rdata(dot_rdata), .breq(dot_breq), .baddr(dot_baddr), .blen(dot_blen),
        .bgnt(dot_bgnt), .bvalid(dot_bvalid), .bdata(bdata)
    );

    // Burst memory responder
    initial begin
        dot_bgnt = 0; dot_bvalid = 0;
        forever begin
            @(posedge clk);
            if (dot_breq) begin
                logic [31:0] base;
                int          len;
                base = dot_baddr; len = dot_blen;
                dot_bgnt <= 1;
                @(posedge clk);
                dot_bgnt <= 0;
                for (int i = 0; i < len; i++) begin
                    @(posedge clk);
                    bdata <= kv_sim[base[9:2] + i]; dot_bvalid <= 1;
                    @(posedge clk);
                    dot_bvalid <= 0;
                end
            end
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

        kv_sim[0] = 32'd196608;           // 3.0 in Q16
        kv_sim[1] = 32'd262144;           // 4.0 in Q16
        dot_w(15'h4000, 32'd65536);       // Q[0] = 1.0
        dot_w(15'h4004, 32'd131072);      // Q[1] = 2.0
        dot_w(15'h0004, 32'h0800_0000);   // base
        dot_w(15'h0008, 32'd8);           // stride
        dot_w(15'h000C, 32'd2);           // len
        dot_w(15'h0010, 32'd1);           // rows
        dot_w(15'h0014, 32'd0);           // a_off
        dot_w(15'h0018, 32'd16);          // r_ptr
        dot_w(15'h001C, 32'd32768);       // scale = 0.5
        dot_w(15'h0000, 32'd0);           // start Q.K^T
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
