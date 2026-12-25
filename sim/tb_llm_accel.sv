`timescale 1ns/1ps

module tb_llm_accel;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        acc_sel, acc_wr, acc_breq, acc_bgnt, acc_bvalid;
    logic [15:0] acc_addr;
    logic [31:0] acc_wdata, acc_rdata, acc_baddr, bdata;
    logic [24:0] acc_blen;
    logic [31:0] sdram_sim [0:255];

    llm_accel dut (
        .clk, .rst, .sel(acc_sel), .wr(acc_wr), .addr(acc_addr), .wdata(acc_wdata),
        .rdata(acc_rdata), .breq(acc_breq), .baddr(acc_baddr), .blen(acc_blen),
        .bgnt(acc_bgnt), .bvalid(acc_bvalid), .bdata(bdata)
    );

    // Burst memory responder
    initial begin
        acc_bgnt = 0; acc_bvalid = 0;
        forever begin
            @(posedge clk);
            if (acc_breq) begin
                logic [31:0] base;
                int          len;
                base = acc_baddr; len = acc_blen;
                acc_bgnt <= 1;
                @(posedge clk);
                acc_bgnt <= 0;
                for (int i = 0; i < len; i++) begin
                    @(posedge clk);
                    bdata <= sdram_sim[base[9:2] + i]; acc_bvalid <= 1;
                    @(posedge clk);
                    acc_bvalid <= 0;
                end
            end
        end
    end

    task acc_w(input [15:0] a, input [31:0] d);
        @(posedge clk);
        acc_sel <= 1; acc_wr <= 1; acc_addr <= a; acc_wdata <= d;
        @(posedge clk);
        acc_sel <= 0; acc_wr <= 0;
    endtask

    task acc_r(input [15:0] a, output [31:0] d);
        @(posedge clk);
        acc_sel <= 1; acc_wr <= 0; acc_addr <= a;
        @(posedge clk);
        @(negedge clk);              // registered read: data is valid one clock later
        d = acc_rdata;
        acc_sel <= 0;
    endtask

    initial begin
        logic [31:0] o0, o1;
        acc_sel = 0; acc_wr = 0;
        repeat (5) @(posedge clk);
        rst = 0;
        repeat (5) @(posedge clk);

        sdram_sim[0] = {8'd10, 8'd10, 8'd10, 8'd10};  // W0 -> 100
        sdram_sim[1] = {8'd20, 8'd20, 8'd20, 8'd20};  // W1 -> 200

        acc_w(16'h4000, {8'd4, 8'd3, 8'd2, 8'd1});    // ACC_XBUF
        acc_w(16'h0004, 32'h0800_0000);
        acc_w(16'h0010, 4);
        acc_w(16'h0014, 1);
        acc_w(16'h0018, 1);
        acc_w(16'h0000, 32'd1);                       // bank 0
        repeat (2) @(posedge clk);
        wait (acc_rdata[0] == 0);

        acc_w(16'h0004, 32'h0800_0004);
        acc_w(16'h0000, 32'd3);                       // bank 1
        repeat (2) @(posedge clk);
        wait (acc_rdata[0] == 0);

        acc_r(16'h8000, o0);
        acc_r(16'hA000, o1);
        if ($signed(o0) !== 100 || $signed(o1) !== 200) begin
            $display("FAIL dual-bank OBUF: bank0=%0d (exp 100), bank1=%0d (exp 200)",
                     $signed(o0), $signed(o1));
            $finish;
        end
        $display("PASS [llm_accel dual-bank]: Bank0=%0d, Bank1=%0d", $signed(o0), $signed(o1));
        $finish;
    end
endmodule
