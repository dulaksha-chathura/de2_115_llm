`timescale 1ns/1ps

module sdram_model (
    input  logic        clk,
    input  logic [12:0] dram_addr,
    input  logic [1:0]  dram_ba,
    input  logic        dram_cas_n, dram_cke, dram_cs_n, dram_ras_n, dram_we_n,
    input  logic [3:0]  dram_dqm,
    inout  wire  [31:0] dram_dq
);
    logic [15:0] mem [0:131071];
    logic [12:0] active_row [0:3];
    logic [15:0] rd_pipe0, rd_pipe1;
    logic        rd_v0, rd_v1;

    assign dram_dq = rd_v1 ? {16'hDEAD, rd_pipe1} : 32'bz;

    wire [2:0] cmd = {dram_ras_n, dram_cas_n, dram_we_n};

    always @(posedge clk) begin
        rd_v0    <= 1'b0;
        rd_v1    <= rd_v0;
        rd_pipe1 <= rd_pipe0;
        if (!dram_cs_n && dram_cke) begin
            if (cmd == 3'b011) active_row[dram_ba] <= dram_addr;
            if (cmd == 3'b100) begin
                logic [16:0] idx;
                idx = {dram_ba, active_row[dram_ba][5:0], dram_addr[8:0]};
                if (!dram_dqm[0]) mem[idx][7:0]  <= dram_dq[7:0];
                if (!dram_dqm[1]) mem[idx][15:8] <= dram_dq[15:8];
            end
            if (cmd == 3'b101) begin
                logic [16:0] idx;
                idx = {dram_ba, active_row[dram_ba][5:0], dram_addr[8:0]};
                rd_pipe0 <= mem[idx];
                rd_v0    <= 1'b1;
            end
        end
    end
endmodule
