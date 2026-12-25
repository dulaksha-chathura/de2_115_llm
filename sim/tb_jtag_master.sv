`timescale 1ns/1ps

module tb_jtag_master;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        cpu_run, m_valid, m_ready;
    logic [31:0] m_addr, m_wdata, m_rdata;
    logic [3:0]  m_wstrb;
    logic [31:0] sim_ram [0:63];

    jtag_master dut (
        .clk, .rst, .cpu_run,
        .m_valid, .m_addr, .m_wdata, .m_wstrb, .m_ready, .m_rdata
    );

    always @(posedge clk) begin
        m_ready <= 1'b0;
        if (m_valid && !m_ready) begin
            m_ready <= 1'b1;
            if (m_wstrb != 0) sim_ram[m_addr[7:2]] <= m_wdata;
            m_rdata <= sim_ram[m_addr[7:2]];
        end
    end

    task tck_pulse;
        #20; dut.u_vj.tck = 1'b1;
        #20; dut.u_vj.tck = 1'b0;
    endtask

    task jtag_ir_shift(input [1:0] ir_val);
        dut.u_vj.ir_in = ir_val;
        dut.u_vj.virtual_state_uir = 1'b1;
        tck_pulse();
        dut.u_vj.virtual_state_uir = 1'b0;
    endtask

    task jtag_dr_write32(input [31:0] data_val);
        dut.u_vj.virtual_state_cdr = 1'b1;  // capture-DR resets the bit counter
        tck_pulse();
        dut.u_vj.virtual_state_cdr = 1'b0;
        dut.u_vj.virtual_state_sdr = 1'b1;
        for (int i = 0; i < 32; i++) begin
            dut.u_vj.tdi = data_val[i];
            tck_pulse();
        end
        dut.u_vj.virtual_state_sdr = 1'b0;
        dut.u_vj.virtual_state_udr = 1'b1;
        tck_pulse();
        dut.u_vj.virtual_state_udr = 1'b0;
    endtask

    initial begin
        repeat (10) @(posedge clk);
        rst = 0;
        repeat (10) @(posedge clk);

        jtag_ir_shift(2'd0);
        jtag_dr_write32(32'd1);
        repeat (10) @(posedge clk);
        if (cpu_run !== 1'b1) begin
            $display("FAIL [jtag_master]: cpu_run did not assert");
            $finish;
        end
        $display("PASS [jtag_master]: cpu_run asserted via IR=0");

        jtag_ir_shift(2'd1);
        jtag_dr_write32(32'h0800_0010);
        jtag_ir_shift(2'd2);
        jtag_dr_write32(32'h1234_5678);
        repeat (20) @(posedge clk);
        if (sim_ram[4] !== 32'h1234_5678) begin
            $display("FAIL [jtag_master]: got %h (exp 12345678)", sim_ram[4]);
            $finish;
        end
        $display("PASS [jtag_master]: Burst write verified = %h", sim_ram[4]);
        $finish;
    end
endmodule
