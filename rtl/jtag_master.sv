// High-speed USB-Blaster memory master with 1024-word dual-clock FIFO (tck -> clk).
// IR 0: control (bit0 = run CPU)  1: set address  2: burst write stream  3: read
module jtag_master (
    input  logic        clk, rst,
    output logic        cpu_run,
    output logic        m_valid,
    output logic [31:0] m_addr, m_wdata,
    output logic [3:0]  m_wstrb,
    input  logic        m_ready,
    input  logic [31:0] m_rdata
);
    logic        tck, tdi, cdr, sdr, udr;
    logic [1:0]  ir;
    logic [31:0] sr, hold, rbuf;
    logic [4:0]  bitn;
    logic [1:0]  kind;
    logic        tog = 1'b0, run_t = 1'b0;

    // FIFO write signals (tck domain)
    logic        fifo_wrreq;
    logic [31:0] fifo_wdata;

    sld_virtual_jtag #(
        .sld_auto_instance_index("NO"),
        .sld_instance_index(0),
        .sld_ir_width(2)
    ) u_vj (
        .tck(tck), .tdi(tdi), .tdo(sr[0]), .ir_in(ir), .ir_out(2'b00),
        .virtual_state_cdr(cdr), .virtual_state_sdr(sdr), .virtual_state_udr(udr)
    );

    always_ff @(posedge tck) begin
        fifo_wrreq <= 1'b0;
        if (cdr) begin
            sr   <= (ir == 2'd3) ? rbuf : 32'b0;
            bitn <= '0;
        end else if (sdr) begin
            sr   <= {tdi, sr[31:1]};
            bitn <= bitn + 1'b1;
            // Every 32 shifted bits during IR=2 pushes one full word into the async FIFO
            if (ir == 2'd2 && bitn == 5'd31) begin
                fifo_wdata <= {tdi, sr[31:1]};
                fifo_wrreq <= 1'b1;
            end
        end else if (udr) begin
            if (ir == 2'd0) run_t <= sr[0];
            if (ir == 2'd1) begin hold <= sr; kind <= 2'd1; tog <= ~tog; end
            if (ir == 2'd3) begin kind <= 2'd3; tog <= ~tog; end
        end
    end

    // Dual-clock FIFO crossing safely from JTAG tck (6 MHz) to system clk (50 MHz)
    logic        fifo_rdreq, fifo_empty;
    logic [31:0] fifo_q;

    dcfifo #(
        .intended_device_family("Cyclone IV E"),
        .lpm_numwords(1024),
        .lpm_showahead("ON"),
        .lpm_type("dcfifo"),
        .lpm_width(32),
        .lpm_widthu(10),
        .overflow_checking("ON"),
        .rdsync_delaypipe(4),
        .underflow_checking("ON"),
        .use_eab("ON"),
        .wrsync_delaypipe(4)
    ) u_wfifo (
        .wrclk   (tck),
        .wrreq   (fifo_wrreq),
        .data    (fifo_wdata),
        .rdclk   (clk),
        .rdreq   (fifo_rdreq),
        .q       (fifo_q),
        .rdempty (fifo_empty)
    );

    logic [2:0]  s;
    logic [1:0]  rs;
    logic [31:0] ptr;
    assign cpu_run = rs[1];

    always_ff @(posedge clk) begin
        s          <= {s[1:0], tog};
        rs         <= {rs[0], run_t};
        fifo_rdreq <= 1'b0;

        if (rst) begin
            m_valid <= 1'b0;
            m_wstrb <= '0;
        end else if (m_valid) begin
            if (m_ready) begin
                m_valid <= 1'b0;
                if (m_wstrb != 0)
                    ptr <= ptr + 4;
                else
                    rbuf <= m_rdata;
            end
        end else if (s[2] != s[1]) begin
            // Always update ptr / execute read before draining any pending FIFO burst
            m_valid <= 1'b1;
            case (kind)
                2'd1: begin ptr <= hold; m_addr <= hold; m_wstrb <= '0; end
                default: begin ptr <= ptr + 4; m_addr <= ptr + 4; m_wstrb <= '0; end
            endcase
        end else if (!fifo_empty) begin
            // Drain burst write words from FIFO straight into SDRAM/BRAM
            m_valid    <= 1'b1;
            m_addr     <= ptr;
            m_wdata    <= fifo_q;
            m_wstrb    <= 4'hF;
            fifo_rdreq <= 1'b1;
        end
    end
endmodule




