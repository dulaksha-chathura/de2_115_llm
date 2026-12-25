`timescale 1ns/1ps

module altpll #(
    parameter intended_device_family = "", lpm_type = "", operation_mode = "",
    compensate_clock = "", inclk0_input_frequency = 20000,
    clk0_multiply_by = 2, clk0_divide_by = 1, clk0_phase_shift = "0",
    clk1_multiply_by = 2, clk1_divide_by = 1, clk1_phase_shift = "-2000",
    port_inclk0 = "", port_areset = "", port_locked = "",
    port_clk0 = "", port_clk1 = "", width_clock = 5
)(
    input  logic [1:0] inclk,
    input  logic       areset,
    output logic [4:0] clk,
    output logic       locked
);
    logic c100 = 0;
    always #5 c100 = ~c100;
    assign clk    = {3'b0, c100, c100};
    assign locked = !areset;
endmodule

// Directions match the Altera IP: tck, tdi, ir_in come OUT of it.
// The testbench drives them hierarchically.
module sld_virtual_jtag #(
    parameter sld_auto_instance_index = "YES", sld_instance_index = 0,
    sld_ir_width = 2, lpm_type = ""
)(
    input  logic [sld_ir_width-1:0] ir_out,
    output logic [sld_ir_width-1:0] ir_in,
    input  logic tdo,
    output logic tdi, tck,
    output logic virtual_state_cdr, virtual_state_sdr, virtual_state_e1dr,
    output logic virtual_state_pdr, virtual_state_udr, virtual_state_e2dr,
    output logic virtual_state_uir, virtual_state_cir
);
    initial begin
        ir_in = 0; tdi = 0; tck = 0;
        virtual_state_cdr = 0; virtual_state_sdr = 0;
        virtual_state_e1dr = 0; virtual_state_pdr = 0; virtual_state_udr = 0;
        virtual_state_e2dr = 0; virtual_state_uir = 0; virtual_state_cir = 0;
    end
endmodule

module dcfifo #(
    parameter intended_device_family = "", lpm_numwords = 1024, lpm_showahead = "ON",
    lpm_type = "dcfifo", lpm_width = 32, lpm_widthu = 10,
    overflow_checking = "ON", rdsync_delaypipe = 4, underflow_checking = "ON",
    use_eab = "ON", wrsync_delaypipe = 4
)(
    input  logic wrclk, rdclk, wrreq, rdreq, aclr,
    input  logic [lpm_width-1:0] data,
    output logic [lpm_width-1:0] q,
    output logic rdempty, wrfull
);
    logic [lpm_width-1:0] fifo [0:lpm_numwords-1];
    int wp = 0, rp = 0;

    assign rdempty = (wp == rp);
    assign wrfull  = ((wp - rp) >= lpm_numwords);
    assign q       = fifo[rp % lpm_numwords];

    always @(posedge wrclk or posedge aclr)
        if (aclr) wp <= 0;
        else if (wrreq) begin
            fifo[wp % lpm_numwords] <= data;
            wp <= wp + 1;
        end

    always @(posedge rdclk or posedge aclr)
        if (aclr) rp <= 0;
        else if (rdreq && !rdempty) rp <= rp + 1;
endmodule
