// 32-bit Valid-Ready SDR SDRAM Controller using ONLY the lower 16-bit chip (DQ[15:0])
// Bypasses physical fault on DQ[31:24] while providing 64 MB (0x0800_0000 - 0x0BFF_FFFF).
module sdram_ctrl (
    input  logic        clk, rst,
    input  logic        valid,
    input  logic [26:0] addr,
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,
    output logic        ack,
    output logic [31:0] rdata,
    output logic [12:0] dram_addr,
    output logic [1:0]  dram_ba,
    output logic        dram_cas_n, dram_cke, dram_cs_n, dram_ras_n, dram_we_n,
    output logic [3:0]  dram_dqm,
    inout  wire  [31:0] dram_dq
);
    localparam NOP=3'b111, ACT=3'b011, RD=3'b101, WR=3'b100, PRE=3'b010, REF=3'b001, MRS=3'b000;
    typedef enum logic [2:0] {S_INIT, S_IDLE, S_RCD, S_READ, S_WAIT} state_t;
    state_t state;
    logic [13:0] cnt;
    logic [8:0]  ref_cnt;
    logic        ref_due, oe, half;
    logic [2:0]  cmd;
    logic [15:0] dq_out, dq_in, lo_word;

    assign {dram_ras_n, dram_cas_n, dram_we_n} = cmd;
    assign dram_cs_n = 1'b0;
    assign dram_cke  = 1'b1;
    assign dram_dq   = oe ? {16'h0000, dq_out} : 32'bz;

    // Sample lower 16 bits mid-cycle
    always_ff @(negedge clk) dq_in <= dram_dq[15:0];

    // 25-bit half-word address (64 MB): row[25:13], bank[12:11], col[10:1]
    logic [25:0] haddr;
    assign haddr = {addr[25:2], half, 1'b0};

    always_ff @(posedge clk) begin
        cmd <= NOP; ack <= 1'b0; oe <= 1'b0;
        if (ref_cnt == 9'd380) begin ref_cnt <= '0; ref_due <= 1'b1; end
        else ref_cnt <= ref_cnt + 1'b1;

        if (rst) begin
            state <= S_INIT; cnt <= '0; ref_cnt <= '0; ref_due <= 1'b0;
            dram_dqm <= 4'hF; half <= 1'b0;
        end else case (state)
            S_INIT: begin
                cnt <= cnt + 1'b1;
                if (cnt == 10000) begin cmd <= PRE; dram_addr <= 13'h400; end
                if (cnt == 10004 || cnt == 10012) cmd <= REF;
                if (cnt == 10020) begin cmd <= MRS; dram_addr <= 13'h020; dram_ba <= 2'b00; end // CL=2
                if (cnt == 10024) begin state <= S_IDLE; cnt <= '0; end
            end
            S_IDLE: if (ref_due) begin
                cmd <= REF; ref_due <= 1'b0; cnt <= 14'd5; state <= S_WAIT;
            end else if (valid && !ack) begin
                cmd <= ACT; dram_addr <= haddr[25:13]; dram_ba <= haddr[12:11]; state <= S_RCD;
            end
            S_RCD: begin
                dram_addr <= {2'b00, 1'b1, haddr[10:1]}; // Auto-precharge
                if (wstrb != 0) begin
                    cmd <= WR; oe <= 1'b1;
                    dq_out   <= half ? wdata[31:16] : wdata[15:0];
                    dram_dqm <= {2'b11, half ? ~wstrb[3:2] : ~wstrb[1:0]}; // Mask upper chip
                    if (half) begin
                        ack <= 1'b1; half <= 1'b0;
                    end else begin
                        half <= 1'b1;
                    end
                    cnt <= 14'd4; state <= S_WAIT;
                end else begin
                    cmd <= RD; dram_dqm <= 4'b1100; cnt <= '0; state <= S_READ;
                end
            end
            S_READ: begin
                cnt <= cnt + 1'b1;
                if (cnt == 2) begin
                    if (!half) begin
                        lo_word <= dq_in;
                        half    <= 1'b1;
                    end else begin
                        rdata <= {dq_in, lo_word};
                        ack   <= 1'b1;
                        half  <= 1'b0;
                    end
                    cnt <= 14'd1; state <= S_WAIT;
                end
            end
            S_WAIT: if (cnt == 0) state <= S_IDLE; else cnt <= cnt - 1'b1;
            default: state <= S_INIT;
        endcase
    end
endmodule


