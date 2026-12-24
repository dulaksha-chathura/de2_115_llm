// SDR SDRAM controller using ONLY DQ[15:0] (the upper lane is unusable), 100 MHz, CL=2, BL=1.
// Every 32-bit word is two 16-bit column accesses, low half first.
// Two ports:
//   single : one 32-bit read/write with valid/ack (JTAG and CPU)
//   burst  : blen consecutive words, one word per 2 clocks, no back-pressure
// A waiting single access interrupts a burst after the current word, so JTAG and CPU
// reads never wait for a whole matrix.
// Peak burst rate is 2 bytes/clock = 200 MB/s; only row changes and refresh interrupt it.
// Word address = addr[25:2] = {row[12:0], bank[1:0], column[9:1]}  (64 MB)
module sdram_ctrl (
    input  logic        clk, rst,
    input  logic        valid,
    input  logic [26:0] addr,
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,
    output logic        ack,
    output logic [31:0] rdata,          // also the burst data
    input  logic        breq,           // hold with baddr/blen until bgnt
    input  logic [26:0] baddr,
    input  logic [24:0] blen,           // words, >= 1
    output logic        bgnt,
    output logic        bvalid,
    output logic [12:0] dram_addr,
    output logic [1:0]  dram_ba,
    output logic        dram_cas_n, dram_cke, dram_cs_n, dram_ras_n, dram_we_n,
    output logic [3:0]  dram_dqm,
    inout  wire  [31:0] dram_dq
);
    localparam NOP=3'b111, ACT=3'b011, RD=3'b101, WR=3'b100, PRE=3'b010, REF=3'b001, MRS=3'b000;
    typedef enum logic [2:0] {S_INIT, S_IDLE, S_OPEN, S_WRITE, S_READ, S_RUN, S_DRAIN, S_WAIT} state_t;

    state_t      state, after_wait, after_open;
    logic [14:0] cnt;
    logic [9:0]  ref_cnt;
    logic        ref_due, oe, row_open, in_burst, hi;   // hi: second half of a word
    logic [2:0]  cmd, pipe, bpipe, hpipe;  // read commands in flight
    logic [15:0] dq_out, dq_in, lo_word;
    logic [31:0] wdata_q;
    logic [3:0]  wstrb_q;
    logic [23:0] a_q, b_q;              // current word address: single, burst
    logic [24:0] left;                  // burst words still to issue
    logic [1:0]  open_bank;
    logic [12:0] open_row;

    logic        sel_b;                // the access being set up belongs to the burst
    wire [23:0]  cur = sel_b ? b_q : a_q;
    wire row_hit = row_open && open_bank == cur[10:9] && open_row == cur[23:11];

    assign {dram_ras_n, dram_cas_n, dram_we_n} = cmd;
    assign dram_cs_n = 1'b0;
    assign dram_cke  = 1'b1;
    assign dram_dq   = oe ? {16'h0000, dq_out} : 32'bz;

    always_ff @(negedge clk) dq_in <= dram_dq[15:0];

    wire issue_single = (state == S_READ);
    wire issue_burst  = (state == S_RUN) && (hi || !(ref_due || valid));  // never split a word

    always_ff @(posedge clk) begin
        cmd <= NOP; oe <= 1'b0; dram_dqm <= 4'b1100;   // upper lane always masked
        ack <= 1'b0; bgnt <= 1'b0; bvalid <= 1'b0;

        // a read issued at edge E is captured at edge E+3
        pipe  <= {pipe[1:0],  issue_single};
        bpipe <= {bpipe[1:0], issue_burst};
        hpipe <= {hpipe[1:0], hi};
        if ((pipe[2] || bpipe[2]) && !hpipe[2]) lo_word <= dq_in;
        if ((pipe[2] || bpipe[2]) &&  hpipe[2]) begin
            rdata  <= {dq_in, lo_word};
            ack    <= pipe[2];
            bvalid <= bpipe[2];
        end

        if (state != S_INIT) begin
            if (ref_cnt == 10'd750) begin ref_cnt <= '0; ref_due <= 1'b1; end
            else ref_cnt <= ref_cnt + 1'b1;
        end

        if (rst) begin
            state <= S_INIT; cnt <= '0; ref_cnt <= '0; ref_due <= 1'b0;
            row_open <= 1'b0; in_burst <= 1'b0; hi <= 1'b0; pipe <= '0; bpipe <= '0; dram_dqm <= 4'hF;
        end else case (state)
            S_INIT: begin
                cnt <= cnt + 1'b1;
                dram_dqm <= 4'hF;
                if (cnt == 15'd20000) begin cmd <= PRE; dram_addr <= 13'h400; end
                if (cnt == 15'd20008 || cnt == 15'd20020) cmd <= REF;
                if (cnt == 15'd20032) begin cmd <= MRS; dram_addr <= 13'h020; dram_ba <= 2'b00; end
                if (cnt == 15'd20040) begin state <= S_IDLE; cnt <= '0; end
            end

            S_IDLE: begin
                if (ref_due) begin
                    if (row_open) begin
                        cmd <= PRE; dram_addr <= 13'h400; row_open <= 1'b0;
                        cnt <= 15'd2; after_wait <= S_IDLE; state <= S_WAIT;
                    end else begin
                        cmd <= REF; ref_due <= 1'b0;
                        cnt <= 15'd7; after_wait <= S_IDLE; state <= S_WAIT;
                    end
                end else if (valid && !ack) begin       // singles go first, even mid-burst
                    a_q <= addr[25:2]; wdata_q <= wdata; wstrb_q <= wstrb; sel_b <= 1'b0;
                    after_open <= (wstrb != 4'b0000) ? S_WRITE : S_READ;
                    state <= S_OPEN;
                end else if (in_burst) begin            // resume after an interruption
                    sel_b <= 1'b1; after_open <= S_RUN; state <= S_OPEN;
                end else if (breq && !bgnt) begin
                    b_q <= baddr[25:2]; left <= blen; bgnt <= 1'b1; in_burst <= 1'b1; sel_b <= 1'b1;
                    after_open <= S_RUN; state <= S_OPEN;
                end
            end

            // make sure the row that holds the next word is open
            S_OPEN: begin
                if (row_hit) state <= after_open;
                else if (row_open) begin
                    cmd <= PRE; dram_addr <= 13'h400; row_open <= 1'b0;
                    cnt <= 15'd1; after_wait <= S_OPEN; state <= S_WAIT;
                end else begin
                    cmd <= ACT; dram_addr <= cur[23:11]; dram_ba <= cur[10:9];
                    open_row <= cur[23:11]; open_bank <= cur[10:9]; row_open <= 1'b1;
                    cnt <= 15'd2; after_wait <= after_open; state <= S_WAIT;
                end
            end

            S_WRITE: begin
                cmd <= WR; oe <= 1'b1;
                dram_ba <= a_q[10:9]; dram_addr <= {3'b000, a_q[8:0], hi};
                dq_out <= hi ? wdata_q[31:16] : wdata_q[15:0];
                dram_dqm <= {2'b11, hi ? ~wstrb_q[3:2] : ~wstrb_q[1:0]};
                hi <= !hi;
                if (hi) begin
                    ack <= 1'b1;
                    cnt <= 15'd2; after_wait <= S_IDLE; state <= S_WAIT;   // write recovery
                end
            end

            S_READ: begin
                cmd <= RD; dram_ba <= a_q[10:9]; dram_addr <= {3'b000, a_q[8:0], hi};
                hi <= !hi;
                if (hi) state <= S_DRAIN;
            end

            S_RUN: begin
                if (!issue_burst) state <= S_DRAIN;      // refresh or single access: resume later
                else begin
                    cmd <= RD; dram_ba <= b_q[10:9]; dram_addr <= {3'b000, b_q[8:0], hi};
                    hi <= !hi;
                    if (hi) begin
                        b_q  <= b_q + 1'b1;
                        left <= left - 1'b1;
                        if (left == 25'd1) begin in_burst <= 1'b0; state <= S_DRAIN; end
                        else if (&b_q[8:0]) state <= S_DRAIN; // end of row
                    end
                end
            end

            // wait until every outstanding read has been captured
            S_DRAIN: if (pipe == 3'b000 && bpipe == 3'b000) state <= S_IDLE;

            S_WAIT: begin
                if (cnt == 0) state <= after_wait;
                else cnt <= cnt - 1'b1;
            end

            default: state <= S_INIT;
        endcase
    end
endmodule
