// Blackwell / Vera Rubin Tensor Core + TMA DMA Engine (scales 260K -> 42M, N <= 2048)
// Includes 1-cycle PREFETCH state so skip_loadx (bit 1) aligns xq with xbuf with zero phase shift
// Registers:
//   0x00 W: start (bit 0 = start, bit 1 = skip_loadx, bit 2 = x_unsigned) / R: busy
//   0x04 W_base addr, 0x08 X_base addr, 0x0C OUT_base addr,
//   0x10 N (vector length in bytes, multiple of 4, <=2048), 0x14 D (rows), 0x18 W_stride
module llm_accel (
    input  logic        clk, rst,
    input  logic        s_valid,
    input  logic [4:0]  s_addr,
    input  logic [31:0] s_wdata,
    input  logic        s_write,
    output logic [31:0] s_rdata,
    output logic        m_valid,
    output logic [31:0] m_addr, m_wdata,
    output logic [3:0]  m_wstrb,
    output logic        m_has_next,
    output logic [31:0] m_next_addr,
    input  logic        m_ready,
    input  logic [31:0] m_rdata
);
    typedef enum logic [2:0] {IDLE, LOADX, PREFETCH, STREAM, STORE} state_t;
    state_t state;
    logic [31:0] w_base, x_base, o_base, w_stride_reg, row_base, w_ptr, o_ptr, rows, row;
    logic [11:0] n;
    logic [9:0]  k, words;
    logic        mac_pipe_valid, stream_done, x_unsigned;
    logic signed [31:0] acc;
    logic signed [16:0] p0, p1, p2, p3;
    (* ramstyle = "M9K" *) logic [31:0] xbuf [0:511];
    logic [31:0] xq;

    assign words   = n[11:2];
    assign s_rdata = {31'b0, state != IDLE};

    wire [31:0] eff_stride = (w_stride_reg == 32'd0) ? {20'd0, n} : w_stride_reg;

    // Lookahead to the next sequential word within the current row.
    // In the cycle where m_ready is high, k and m_addr still hold the word that just
    // completed, so the word after the one now on the bus is two ahead, not one.
    assign m_has_next  = ((state == LOADX) || (state == STREAM)) && m_valid &&
                         (k + (m_ready ? 2'd2 : 2'd1) < words);
    assign m_next_addr = m_addr + (m_ready ? 32'd8 : 32'd4);

    wire [9:0] next_k = (state == STREAM && m_valid && m_ready && (k + 1'b1 < words)) ? (k + 1'b1) :
                        (state == STREAM) ? k : 10'd0;

    always_ff @(posedge clk) begin
        if (state == LOADX && m_valid && m_ready) xbuf[k[8:0]] <= m_rdata;
        xq <= xbuf[next_k[8:0]];
    end

    wire signed [8:0] xb0 = x_unsigned ? {1'b0, xq[7:0]}   : {xq[7],  xq[7:0]};
    wire signed [8:0] xb1 = x_unsigned ? {1'b0, xq[15:8]}  : {xq[15], xq[15:8]};
    wire signed [8:0] xb2 = x_unsigned ? {1'b0, xq[23:16]} : {xq[23], xq[23:16]};
    wire signed [8:0] xb3 = x_unsigned ? {1'b0, xq[31:24]} : {xq[31], xq[31:24]};

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE; m_valid <= 1'b0; m_wstrb <= '0;
            mac_pipe_valid <= 1'b0; stream_done <= 1'b0; k <= '0; acc <= '0;
            w_stride_reg <= 32'd0; x_unsigned <= 1'b0;
        end else begin
            if (s_valid && s_write && state == IDLE) case (s_addr[4:2])
                3'd0: begin
                    k <= '0; row <= '0;
                    row_base <= w_base; w_ptr <= w_base; o_ptr <= o_base; acc <= '0;
                    mac_pipe_valid <= 1'b0; stream_done <= 1'b0;
                    x_unsigned <= s_wdata[2];
                    if (s_wdata[1]) begin
                        // Skip LOADX: spend 1 cycle in PREFETCH so xq reads xbuf[0] cleanly
                        m_valid <= 1'b0; m_wstrb <= '0;
                        state   <= PREFETCH;
                    end else begin
                        m_valid <= 1'b1; m_wstrb <= '0; m_addr <= x_base;
                        state   <= LOADX;
                    end
                end
                3'd1: w_base       <= s_wdata;
                3'd2: x_base       <= s_wdata;
                3'd3: o_base       <= s_wdata;
                3'd4: n            <= s_wdata[11:0];
                3'd5: rows         <= s_wdata;
                3'd6: w_stride_reg <= s_wdata;
                default: ;
            endcase

            case (state)
                LOADX: begin
                    if (m_valid && m_ready) begin
                        if (k == words - 1) begin
                            k <= '0; acc <= '0; mac_pipe_valid <= 1'b0; stream_done <= 1'b0;
                            m_valid <= 1'b1; m_addr <= row_base;
                            state <= STREAM;
                        end else begin
                            k <= k + 1'b1;
                            m_addr <= m_addr + 32'd4;
                        end
                    end
                end

                PREFETCH: begin
                    m_valid <= 1'b1; m_wstrb <= '0; m_addr <= row_base;
                    state   <= STREAM;
                end

                STREAM: begin
                    if (m_valid && m_ready) begin
                        w_ptr <= w_ptr + 32'd4;
                        mac_pipe_valid <= 1'b1;
                        p0 <= $signed(m_rdata[7:0])   * xb0;
                        p1 <= $signed(m_rdata[15:8])  * xb1;
                        p2 <= $signed(m_rdata[23:16]) * xb2;
                        p3 <= $signed(m_rdata[31:24]) * xb3;

                        if (k == words - 1) begin
                            m_valid <= 1'b0;
                            stream_done <= 1'b1;
                        end else begin
                            k <= k + 1'b1;
                            m_addr <= w_ptr + 32'd4;
                        end
                    end else begin
                        mac_pipe_valid <= 1'b0;
                    end

                    if (mac_pipe_valid) begin
                        acc <= acc + p0 + p1 + p2 + p3;
                        if (stream_done) begin
                            mac_pipe_valid <= 1'b0;
                            stream_done <= 1'b0;
                            m_valid <= 1'b1; m_wstrb <= 4'hF; m_addr <= o_ptr;
                            m_wdata <= acc + p0 + p1 + p2 + p3;
                            state <= STORE;
                        end
                    end
                end

                STORE: begin
                    if (m_valid && m_ready) begin
                        o_ptr <= o_ptr + 32'd4;
                        acc <= '0; k <= '0;
                        if (row == rows - 1) begin
                            m_valid <= 1'b0; m_wstrb <= '0;
                            w_stride_reg <= 32'd0;
                            state <= IDLE;
                        end else begin
                            row      <= row + 1'b1;
                            row_base <= row_base + eff_stride;
                            w_ptr    <= row_base + eff_stride;
                            m_valid  <= 1'b1; m_wstrb <= '0;
                            m_addr   <= row_base + eff_stride;
                            state    <= STREAM;
                        end
                    end
                end

                default: ;
            endcase
        end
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
    output logic        m_valid,
    output logic [31:0] m_addr,
    output logic        m_has_next,
    output logic [31:0] m_next_addr,
    input  logic        m_ready,
    input  logic [31:0] m_rdata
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

    // Same lookahead rule as llm_accel: while m_ready is high the word on the bus is done
    assign m_has_next  = (state == STREAM) && m_valid && (elem + (m_ready ? 2'd2 : 2'd1) < len);
    assign m_next_addr = m_addr + (m_ready ? 32'd8 : 32'd4);

    // ---- vector buffer: one write port, one read port ----
    (* ramstyle = "M9K" *) logic [31:0] vec [0:4095];
    (* ramstyle = "M9K" *) logic [63:0] sums [0:255];   // one running sum per element (Att.V)
    logic [31:0] vq;
    logic [63:0] acc, sum_q;
    logic [47:0] sres;
    wire         vwe = busy ? (state == STORE || state == OUT_WR) : (sel && wr && addr[14]);
    wire [11:0]  vwa = busy ? r_ptr : addr[13:2];
    wire [31:0]  vwd = !busy ? wdata : (state == STORE) ? sres[47:16] : sum_q[47:16];
    wire [11:0]  vra = !busy ? addr[13:2] : (state == ATT) ? a_off + row[11:0] : a_off + {3'b0, elem};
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
    wire                take = (state == STREAM) && m_valid && m_ready;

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
            opb <= {m_rdata[31], m_rdata};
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
            state <= IDLE; m_valid <= 1'b0;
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
                m_valid <= 1'b1; m_addr <= row_addr; acc <= '0;
                state <= STREAM;
            end
            STREAM: if (m_valid && m_ready) begin
                if (elem == len - 1'b1) begin m_valid <= 1'b0; state <= DRAIN; end
                else begin elem <= elem + 1'b1; m_addr <= m_addr + 32'd4; end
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
