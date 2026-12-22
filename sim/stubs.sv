`timescale 1ns/1ps
// Simulation stand-ins for the two Altera primitives.
module altpll #(parameter intended_device_family="", lpm_type="", operation_mode="", compensate_clock="",
  inclk0_input_frequency=0, clk0_multiply_by=1, clk0_divide_by=1, clk0_phase_shift="0",
  clk1_multiply_by=1, clk1_divide_by=1, clk1_phase_shift="0", port_inclk0="", port_areset="",
  port_locked="", port_clk0="", port_clk1="", width_clock=5)
 (input [1:0] inclk, input areset, output [4:0] clk, output reg locked);
  reg c1 = 0;
  always @(inclk[0]) c1 <= #17 inclk[0];
  assign clk = {3'b0, c1, inclk[0]};
  initial begin locked = 0; #200 locked = 1; end
endmodule

module sld_virtual_jtag #(parameter sld_auto_instance_index="", sld_instance_index=0, sld_ir_width=2)
 (output reg tck, output reg tdi, input tdo, output reg [1:0] ir_in, input [1:0] ir_out,
  output reg virtual_state_cdr, output reg virtual_state_sdr, output reg virtual_state_udr);
  initial begin tck=0; tdi=0; ir_in=0; virtual_state_cdr=0; virtual_state_sdr=0; virtual_state_udr=0; end
  task pulse; begin #80 tck = 1; #80 tck = 0; end endtask
  task shift(input [1:0] ir, input [31:0] v, output [31:0] r);
    integer i; begin
      ir_in = ir; virtual_state_cdr = 1; pulse(); virtual_state_cdr = 0; virtual_state_sdr = 1;
      for (i = 0; i < 32; i = i+1) begin tdi = v[i]; r[i] = tdo; pulse(); end
      virtual_state_sdr = 0; virtual_state_udr = 1; pulse(); virtual_state_udr = 0; repeat (3) pulse();
    end endtask
endmodule
