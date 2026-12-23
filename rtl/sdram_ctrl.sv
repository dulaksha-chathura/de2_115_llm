// 32-bit Valid-Ready SDR SDRAM Controller using ONLY DQ[15:0]
// Streams consecutive row-hit reads at 1 32-bit word every 3 cycles via TMA lookahead
module sdram_ctrl (
    input  logic        clk, rst,
    input  logic        valid,
    input  logic [26:0] addr,
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,
    input  logic        has_next,
    input  logic [26:0] next_addr,
    output logic        ack,
    output logic [31:0] rdata,
    output logic [12:0] dram_addr,
    output logic [1:0]  dram_ba,
    output logic        dram_cas_n, dram_cke, dram_cs_n, dram_ras_n, dram_we_n,
    output logic [3:0]  dram_dqm,
    inout  wire  [31:0] dram_dq
);
    localparam NOP=3'b111, ACT=3'b011, RD=3'b101, WR=3'b100, PRE=3'b010, REF=3'b001, MRS=3'b000;
    typedef enum logic [3:0] {
        S_INIT, S_IDLE, S_PRE_ACT, S_OPEN, S_WR_HI,
        S_RD_CMD2, S_RD_WAIT, S_RD_LO, S_RD_HI, S_WAIT
    } state_t;

    state_t      state, next_after_wait;
    logic [14:0] cnt;
    logic [9:0]  ref_cnt;
    logic        ref_due, oe, row_open, next_piped;
    logic [2:0]  cmd;
    logic [15:0] dq_out, dq_in, lo_word;
    logic [1:0]  open_bank;
    logic [12:0] open_row;
    logic [31:0] wdata_q;
    logic [3:0]  wstrb_q;
    logic [25:0] haddr_q;

    logic [25:0] haddr_in, nhaddr_in;
    logic [1:0]  bank_in, nbank_in;
    logic [12:0] row_in, nrow_in;
    assign haddr_in  = {addr[25:2], 2'b00};
    assign row_in    = haddr_in[25:13];
    assign bank_in   = haddr_in[12:11];

    assign nhaddr_in = {next_addr[25:2], 2'b00};
    assign nrow_in   = nhaddr_in[25:13];
    assign nbank_in  = nhaddr_in[12:11];

    wire row_hit  = row_open && (open_bank == bank_in)  && (open_row == row_in);
    wire nrow_hit = row_open && (open_bank == nbank_in) && (open_row == nrow_in);

    assign {dram_ras_n, dram_cas_n, dram_we_n} = cmd;
    assign dram_cs_n = 1'b0;
    assign dram_cke  = 1'b1;
    assign dram_dq   = oe ? {16'h0000, dq_out} : 32'bz;

    always_ff @(negedge clk) dq_in <= dram_dq[15:0];

    always_ff @(posedge clk) begin
        cmd <= NOP; ack <= 1'b0; oe <= 1'b0;

        if (state != S_INIT) begin
            if (ref_cnt == 10'd750) begin
                ref_cnt <= '0;
                ref_due <= 1'b1;
            end else begin
                ref_cnt <= ref_cnt + 1'b1;
            end
        end

        if (rst) begin
            state <= S_INIT; cnt <= '0; ref_cnt <= '0; ref_due <= 1'b0;
            row_open <= 1'b0; next_piped <= 1'b0; dram_dqm <= 4'hF;
        end else case (state)
            S_INIT: begin
                cnt <= cnt + 1'b1;
                if (cnt == 15'd20000) begin cmd <= PRE; dram_addr <= 13'h400; end
                if (cnt == 15'd20006 || cnt == 15'd20018) cmd <= REF;
                if (cnt == 15'd20026) begin cmd <= MRS; dram_addr <= 13'h020; dram_ba <= 2'b00; end
                if (cnt == 15'd20032) begin state <= S_IDLE; cnt <= '0; end
            end

            S_IDLE: begin
                next_piped <= 1'b0;
                if (ref_due) begin
                    if (row_open) begin
                        cmd <= PRE; dram_addr <= 13'h400; row_open <= 1'b0;
                        cnt <= 15'd2; next_after_wait <= S_IDLE; state <= S_WAIT;
                    end else begin
                        cmd <= REF; ref_due <= 1'b0;
                        cnt <= 15'd7; next_after_wait <= S_IDLE; state <= S_WAIT;
                    end
                end else if (valid && !ack) begin
                    haddr_q <= haddr_in; wdata_q <= wdata; wstrb_q <= wstrb;
                    if (row_hit) begin
                        state <= S_OPEN;
                    end else if (row_open) begin
                        cmd <= PRE; dram_addr <= 13'h400; row_open <= 1'b0;
                        cnt <= 15'd2; next_after_wait <= S_PRE_ACT; state <= S_WAIT;
                    end else begin
                        cmd <= ACT; dram_addr <= row_in; dram_ba <= bank_in;
                        open_row <= row_in; open_bank <= bank_in; row_open <= 1'b1;
                        cnt <= 15'd2; next_after_wait <= S_OPEN; state <= S_WAIT;
                    end
                end
            end

            S_PRE_ACT: begin
                cmd <= ACT; dram_addr <= haddr_q[25:13]; dram_ba <= haddr_q[12:11];
                open_row <= haddr_q[25:13]; open_bank <= haddr_q[12:11]; row_open <= 1'b1;
                cnt <= 15'd2; next_after_wait <= S_OPEN; state <= S_WAIT;
            end

            S_OPEN: begin
                dram_ba <= haddr_q[12:11];
                if (wstrb_q != 4'b0000) begin
                    cmd <= WR; oe <= 1'b1;
                    dram_addr <= {3'b000, haddr_q[10:1]};
                    dq_out <= wdata_q[15:0];
                    dram_dqm <= {2'b11, ~wstrb_q[1:0]};
                    state <= S_WR_HI;
                end else begin
                    cmd <= RD; dram_dqm <= 4'b1100;
                    dram_addr <= {3'b000, haddr_q[10:1]};
                    state <= S_RD_CMD2;
                end
            end

            S_WR_HI: begin
                cmd <= WR; oe <= 1'b1;
                dram_ba <= haddr_q[12:11];
                dram_addr <= {3'b000, haddr_q[10:1]} + 13'd1;
                dq_out <= wdata_q[31:16];
                dram_dqm <= {2'b11, ~wstrb_q[3:2]};
                ack <= 1'b1;
                cnt <= 15'd1; next_after_wait <= S_IDLE; state <= S_WAIT;
            end

            S_RD_CMD2: begin
                cmd <= RD; dram_dqm <= 4'b1100;
                dram_ba <= haddr_q[12:11];
                dram_addr <= {3'b000, haddr_q[10:1]} + 13'd1;
                state <= S_RD_WAIT;
            end

            S_RD_WAIT: begin
                state <= S_RD_LO;
            end

            S_RD_LO: begin
                lo_word <= dq_in;
                if (valid && has_next && !ref_due && nrow_hit && (wstrb == 4'b0000)) begin
                    cmd <= RD; dram_dqm <= 4'b1100;
                    dram_ba <= nbank_in;
                    dram_addr <= {3'b000, nhaddr_in[10:1]};
                    haddr_q <= nhaddr_in;
                    next_piped <= 1'b1;
                end else begin
                    next_piped <= 1'b0;
                end
                state <= S_RD_HI;
            end

            S_RD_HI: begin
                rdata <= {dq_in, lo_word};
                ack   <= 1'b1;
                if (next_piped) begin
                    cmd <= RD; dram_dqm <= 4'b1100;
                    dram_ba <= haddr_q[12:11];
                    dram_addr <= {3'b000, haddr_q[10:1]} + 13'd1;
                    next_piped <= 1'b0;
                    state <= S_RD_WAIT; // RD -> dq_in takes 3 edges: S_RD_LO must not sample early
                end else begin
                    state <= S_IDLE;
                end
            end

            S_WAIT: begin
                if (cnt == 0) state <= next_after_wait;
                else cnt <= cnt - 1'b1;
            end

            default: state <= S_INIT;
        endcase
    end
endmodule



