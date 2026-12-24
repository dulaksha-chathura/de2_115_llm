// Matrix-vector engine with its own streaming DMA.
// The whole weight matrix is read as ONE SDRAM burst and multiplied at 4 MACs per clock
// (one 32-bit word per clock). x is written by the CPU straight into XBUF and the results
// are read straight from OBUF, so nothing is copied through shared memory.
// OBUF has two banks: the CPU can consume one while the next matrix streams into the other.
// Registers (byte offsets from 0x1000_0000):
//   0x0000 W: start (bit 1 = OBUF bank) / R: busy
//   0x0004 weight address   0x0010 N (bytes per row, multiple of 4, <= 2048)
//   0x0014 D (rows, <= 2048)   0x0018 total words = D * N / 4
//   0x4000 XBUF, 512 words (write while idle)
//   0x8000 OBUF bank 0, 0xA000 OBUF bank 1 (read, 2048 words each)
module llm_accel (
    input  logic        clk, rst,
    input  logic        sel, wr,
    input  logic [15:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata,
    output logic        breq,
    output logic [31:0] baddr,
    output logic [24:0] blen,
    input  logic        bgnt,
    input  logic        bvalid,
    input  logic [31:0] bdata
);
    logic        busy, bank;
    logic [11:0] n;
    logic [11:0] rows;
    logic [9:0]  k;               // word inside the current row
    logic [11:0] ow;              // rows finished
    wire  [9:0]  words = n[11:2];
    wire         regw  = sel && wr && addr[15:14] == 2'b00 && !busy;
    wire         take  = busy && bvalid;
    wire         eor   = (k == words - 1'b1);

    (* ramstyle = "M9K" *) logic [31:0] xbuf [0:511];
    (* ramstyle = "M9K" *) logic [31:0] obuf [0:4095];
    logic [31:0] xq, oq;
    wire  [9:0]  next_k = !take ? k : eor ? 10'd0 : k + 1'b1;

    // pipeline: products -> pair sums -> row accumulator -> OBUF
    logic               v1, v2, f1, f2, l1, l2;
    logic signed [16:0] p0, p1, p2, p3;
    logic signed [17:0] s01, s23;
    logic signed [31:0] acc;
    wire  signed [31:0] sum = (f2 ? 32'sd0 : acc) + s01 + s23;
    wire                owe = v2 && l2;

    always_ff @(posedge clk) begin
        if (sel && wr && addr[15:14] == 2'b01 && !busy) xbuf[addr[10:2]] <= wdata;
        xq <= xbuf[next_k[8:0]];
    end
    always_ff @(posedge clk) begin
        if (owe) obuf[{bank, ow[10:0]}] <= sum;
        oq <= obuf[addr[13:2]];
    end
    assign rdata = addr[15] ? oq : {31'b0, busy};

    always_ff @(posedge clk) begin
        v1 <= take; f1 <= (k == 0); l1 <= eor;
        p0 <= $signed(bdata[7:0])   * $signed(xq[7:0]);
        p1 <= $signed(bdata[15:8])  * $signed(xq[15:8]);
        p2 <= $signed(bdata[23:16]) * $signed(xq[23:16]);
        p3 <= $signed(bdata[31:24]) * $signed(xq[31:24]);
        v2 <= v1; f2 <= f1; l2 <= l1;
        s01 <= p0 + p1;
        s23 <= p2 + p3;
        if (v2) acc <= sum;

        if (bgnt) breq <= 1'b0;
        if (take) k <= next_k;
        if (owe) begin
            ow <= ow + 1'b1;
            if (ow == rows - 1'b1) busy <= 1'b0;
        end

        if (regw) case (addr[4:2])
            3'd0: begin
                busy <= 1'b1; breq <= 1'b1; bank <= wdata[1];
                k <= '0; ow <= '0;
            end
            3'd1: baddr <= wdata;
            3'd4: n     <= wdata[11:0];
            3'd5: rows  <= wdata[11:0];
            3'd6: blen  <= wdata[24:0];
            default: ;
        endcase

        if (rst) begin busy <= 1'b0; breq <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; k <= '0; end
    end
endmodule

// Attention unit: streams the KV cache from SDRAM, bit-exact with attention_sw() in llm.c.
// Row t of K or V is `len` int32 words at base + t*stride (bytes), t < rows.
//   start bit 0 = 0 (Q.K^T): vec[r+t] = (((sum_i vec[a+i]*K[t][i]) >> 16) * scale) >> 16
//   start bit 0 = 1 (Att.V): vec[r+i] = (sum_t vec[a+t]*V[t][i]) >> 16
// Registers: 0x00 W start / R busy, 0x04 base, 0x08 stride, 0x0C len (<=256), 0x10 rows,
//   0x14 a, 0x18 r, 0x1C scale.  0x4000-0x7FFF: 4096-word vector buffer (access while idle)
module attn_dot (
    input  logic        clk, rst,
    input  logic        sel, wr,
    input  logic [14:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata,
    output logic        breq,          // burst read of one K or V row
    output logic [31:0] baddr,
    output logic [24:0] blen,
    input  logic        bgnt,
    input  logic        bvalid,
    input  logic [31:0] bdata
);
    typedef enum logic [3:0] {IDLE, ATT, ATT2, ROW, STREAM, DRAIN, SC_LO, SC_HI, SC_WAIT,
                              STORE, NEXT, OUT_RD, OUT_WR} state_t;
    state_t state;
    wire busy = (state != IDLE);

    logic [31:0] base, stride, row_addr, att_w;
    logic [8:0]  len, elem;
    logic [12:0] rows, row;
    logic [11:0] a_off, r_ptr;
    logic signed [31:0] scale;
    logic        attv;

    assign blen = {16'b0, len};

    wire        take = (state == STREAM) && bvalid;

    // ---- vector buffer: one write port, one read port ----
    (* ramstyle = "M9K" *) logic [31:0] vec [0:4095];
    (* ramstyle = "M9K" *) logic [63:0] sums [0:255];   // one running sum per element (Att.V)
    logic [31:0] vq;
    logic [63:0] acc, sum_q;
    logic [47:0] sres;
    wire         vwe = busy ? (state == STORE || state == OUT_WR) : (sel && wr && addr[14]);
    wire [11:0]  vwa = busy ? r_ptr : addr[13:2];
    wire [31:0]  vwd = !busy ? wdata : (state == STORE) ? sres[47:16] : sum_q[47:16];
    wire [11:0]  vra = !busy ? addr[13:2] : (state == ATT) ? a_off + row[11:0] :
                      a_off + {3'b0, elem} + {11'b0, take};   // one ahead while streaming
    always_ff @(posedge clk) begin
        if (vwe) vec[vwa] <= vwd;
        vq <= vec[vra];
    end
    assign rdata = addr[14] ? vq : {31'b0, busy};

    // ---- pipeline: operands (v2) -> 4 partial products -> sum -> product -> accumulate ----
    // tag: 0 = stream term, 1 = scale low half, 2 = scale high half
    logic               v2, v3, v4, v5, f2, f3, f4, f5;
    logic [1:0]         t2, t3, t4, t5;
    logic [7:0]         x2, x3, x4, x5;
    logic signed [32:0] opa, opb;
    wire signed [16:0]  ah = opa[32:16], bh = opb[32:16];
    wire signed [16:0]  al = {1'b0, opa[15:0]}, bl = {1'b0, opb[15:0]};
    logic signed [33:0] hh, hl, lh, ll;
    logic signed [65:0] s_outer, prod;
    logic signed [34:0] s_mid;

    wire         swe = v5 && t5 == 2'd0 && attv;
    wire [7:0]   sra = (state == OUT_RD || state == OUT_WR) ? elem[7:0] : x4;
    always_ff @(posedge clk) begin
        if (swe) sums[x5] <= (f5 ? 64'd0 : sum_q) + prod[63:0];
        sum_q <= sums[sra];
    end

    always_ff @(posedge clk) begin
        v2 <= take || state == SC_LO || state == SC_HI;
        t2 <= state == SC_LO ? 2'd1 : state == SC_HI ? 2'd2 : 2'd0;
        x2 <= elem[7:0];
        f2 <= (row == 0);
        if (take) begin
            opa <= attv ? {att_w[31], att_w} : {vq[31], vq};
            opb <= {bdata[31], bdata};
        end else if (state == SC_LO) begin
            opa <= {1'b0, acc[47:16]};                  // low 32 bits of (sum >> 16)
            opb <= {scale[31], scale};
        end else if (state == SC_HI) begin
            opa <= {{17{acc[63]}}, acc[63:48]};         // high 16 bits of (sum >> 16)
            opb <= {scale[31], scale};
        end

        v3 <= v2; t3 <= t2; x3 <= x2; f3 <= f2;
        hh <= ah * bh; hl <= ah * bl; lh <= al * bh; ll <= al * bl;

        v4 <= v3; t4 <= t3; x4 <= x3; f4 <= f3;
        s_outer <= (66'(hh) <<< 32) + 66'(ll);
        s_mid   <= 35'(hl) + 35'(lh);

        v5 <= v4; t5 <= t4; x5 <= x4; f5 <= f4;
        prod <= s_outer + (66'(s_mid) <<< 16);

        if (v5) case (t5)
            2'd0: acc  <= acc + prod[63:0];
            2'd1: sres <= prod[47:0];
            default: sres <= sres + {prod[15:0], 32'b0};
        endcase

        if (rst) begin
            state <= IDLE; breq <= 1'b0;
            v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0; v5 <= 1'b0;
        end else case (state)
            IDLE: if (sel && wr && !addr[14]) case (addr[4:2])
                3'd0: begin
                    attv <= wdata[0];
                    row <= '0; elem <= '0; row_addr <= base;
                    state <= wdata[0] ? ATT : ROW;
                end
                3'd1: base   <= wdata;
                3'd2: stride <= wdata;
                3'd3: len    <= wdata[8:0];
                3'd4: rows   <= wdata[12:0];
                3'd5: a_off  <= wdata[11:0];
                3'd6: r_ptr  <= wdata[11:0];
                3'd7: scale  <= wdata;
            endcase
            ATT:  state <= ATT2;                        // read att[row]
            ATT2: begin att_w <= vq; state <= ROW; end
            ROW: begin
                breq <= 1'b1; baddr <= row_addr; acc <= '0;
                state <= STREAM;
            end
            STREAM: begin                               // one word per clock
                if (bgnt) breq <= 1'b0;
                if (bvalid) begin
                    if (elem == len - 1'b1) state <= DRAIN;
                    else elem <= elem + 1'b1;
                end
            end
            DRAIN:   if (!(v2 || v3 || v4 || v5)) state <= attv ? NEXT : SC_LO;
            SC_LO:   state <= SC_HI;
            SC_HI:   state <= SC_WAIT;
            SC_WAIT: if (!(v2 || v3 || v4 || v5)) state <= STORE;
            STORE: begin r_ptr <= r_ptr + 1'b1; state <= NEXT; end
            NEXT: begin
                elem <= '0;
                if (row == rows - 1'b1) state <= attv ? OUT_RD : IDLE;
                else begin
                    row <= row + 1'b1;
                    row_addr <= row_addr + stride;
                    state <= attv ? ATT : ROW;
                end
            end
            OUT_RD: state <= OUT_WR;                    // sums[elem] appears in sum_q
            OUT_WR: begin
                r_ptr <= r_ptr + 1'b1;
                if (elem == len - 1'b1) state <= IDLE;
                else begin elem <= elem + 1'b1; state <= OUT_RD; end
            end
            default: state <= IDLE;
        endcase
    end
endmodule
