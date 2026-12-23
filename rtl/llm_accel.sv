// INT8 matrix-vector DMA engine: out[r] = sum_c W[r][c] * x[c]   (int32 results)
// Registers: 0x00 W: start / R: busy, 0x04 W addr, 0x08 X addr, 0x0C OUT addr,
//            0x10 N (columns, multiple of 4, <=2048), 0x14 D (rows)
module llm_accel (
    input  logic        clk, rst,
    input  logic        s_valid,          // register slave (from CPU)
    input  logic [4:0]  s_addr,
    input  logic [31:0] s_wdata,
    input  logic        s_write,
    output logic [31:0] s_rdata,
    output logic        m_valid,          // memory master (to SDRAM)
    output logic [31:0] m_addr, m_wdata,
    output logic [3:0]  m_wstrb,
    input  logic        m_ready,
    input  logic [31:0] m_rdata
);
    typedef enum logic [2:0] {IDLE, LOADX, ROW, MAC1, MAC2, STORE} state_t;
    state_t state;
    logic [31:0] w_base, x_base, o_base, w_ptr, o_ptr, rows, row;
    logic [11:0] n;
    logic [9:0]  k, words;
    logic signed [31:0] acc;
    logic signed [15:0] p0, p1, p2, p3;
    (* ramstyle = "M9K" *) logic [31:0] xbuf [0:511];
    logic [31:0] xq;

    assign words   = n[11:2];
    assign s_rdata = {31'b0, state != IDLE};

    always_ff @(posedge clk) begin
        if (state == LOADX && m_valid && m_ready) xbuf[k[8:0]] <= m_rdata;
        xq <= xbuf[k[8:0]];
    end

    always_ff @(posedge clk) begin
        if (rst) begin state <= IDLE; m_valid <= 1'b0; m_wstrb <= '0; end
        else begin
            if (s_valid && s_write && state == IDLE) case (s_addr[4:2])
                3'd0: begin state <= LOADX; k <= '0; row <= '0; w_ptr <= w_base; o_ptr <= o_base; end
                3'd1: w_base <= s_wdata;
                3'd2: x_base <= s_wdata;
                3'd3: o_base <= s_wdata;
                3'd4: n      <= s_wdata[11:0];
                3'd5: rows   <= s_wdata;
                default: ;
            endcase
            case (state)
                LOADX: if (!m_valid) begin
                    m_valid <= 1'b1; m_wstrb <= '0; m_addr <= x_base + {k, 2'b00};
                end else if (m_ready) begin
                    m_valid <= 1'b0;
                    if (k == words - 1) begin k <= '0; acc <= '0; state <= ROW; end
                    else k <= k + 1'b1;
                end
                ROW: if (!m_valid) begin
                    m_valid <= 1'b1; m_wstrb <= '0; m_addr <= w_ptr;
                end else if (m_ready) begin
                    m_valid <= 1'b0; w_ptr <= w_ptr + 4;
                    p0 <= $signed(m_rdata[7:0])   * $signed(xq[7:0]);
                    p1 <= $signed(m_rdata[15:8])  * $signed(xq[15:8]);
                    p2 <= $signed(m_rdata[23:16]) * $signed(xq[23:16]);
                    p3 <= $signed(m_rdata[31:24]) * $signed(xq[31:24]);
                    state <= MAC1;
                end
                MAC1: begin
                    acc <= acc + p0 + p1 + p2 + p3;
                    if (k == words - 1) begin k <= '0; state <= STORE; end
                    else begin k <= k + 1'b1; state <= MAC2; end
                end
                MAC2: state <= ROW;          // one cycle for xbuf read
                STORE: if (!m_valid) begin
                    m_valid <= 1'b1; m_wstrb <= 4'hF; m_addr <= o_ptr; m_wdata <= acc;
                end else if (m_ready) begin
                    m_valid <= 1'b0; o_ptr <= o_ptr + 4; acc <= '0;
                    if (row == rows - 1) state <= IDLE;
                    else begin row <= row + 1; state <= ROW; end
                end
                default: ;
            endcase
        end
    end
endmodule

