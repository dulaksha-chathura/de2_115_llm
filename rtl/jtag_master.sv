// USB-Blaster memory master built on the sld_virtual_jtag primitive.
// IR 0: control (bit0 = run CPU)  1: set address  2: write stream (32 bits per word)  3: read
module jtag_master (
    input  logic        clk, rst,
    output logic        cpu_run,
    output logic        m_valid,
    output logic [31:0] m_addr, m_wdata,
    output logic [3:0]  m_wstrb,
    input  logic        m_ready,
    input  logic [31:0] m_rdata
);
    logic       tck, tdi, cdr, sdr, udr;
    logic [1:0] ir;
    logic [31:0] sr, hold, rbuf;
    logic [4:0]  bitn;
    logic [1:0]  kind;
    logic        tog = 1'b0, run_t = 1'b0;

    sld_virtual_jtag #(.sld_auto_instance_index("NO"), .sld_instance_index(0), .sld_ir_width(2))
    u_vj (.tck(tck), .tdi(tdi), .tdo(sr[0]), .ir_in(ir), .ir_out(2'b00),
          .virtual_state_cdr(cdr), .virtual_state_sdr(sdr), .virtual_state_udr(udr));

    always_ff @(posedge tck) begin
        if (cdr) begin sr <= (ir == 2'd3) ? rbuf : 32'b0; bitn <= '0; end
        else if (sdr) begin
            sr <= {tdi, sr[31:1]}; bitn <= bitn + 1'b1;
            if (ir == 2'd2 && bitn == 5'd31) begin hold <= {tdi, sr[31:1]}; kind <= 2'd2; tog <= ~tog; end
        end else if (udr) begin
            if (ir == 2'd0) run_t <= sr[0];
            if (ir == 2'd1) begin hold <= sr; kind <= 2'd1; tog <= ~tog; end
            if (ir == 2'd3) begin kind <= 2'd3; tog <= ~tog; end
        end
    end

    logic [2:0]  s;
    logic [1:0]  rs;
    logic [31:0] ptr;
    assign cpu_run = rs[1];

    always_ff @(posedge clk) begin
        s  <= {s[1:0], tog};
        rs <= {rs[0], run_t};
        if (rst) begin m_valid <= 1'b0; m_wstrb <= '0; end
        else if (m_valid) begin
            if (m_ready) begin
                m_valid <= 1'b0;
                if (m_wstrb != 0) ptr <= ptr + 4; else rbuf <= m_rdata;
            end
        end else if (s[2] != s[1]) begin
            m_valid <= 1'b1;
            case (kind)
                2'd1: begin ptr <= hold; m_addr <= hold; m_wstrb <= '0; end
                2'd2: begin m_addr <= ptr; m_wdata <= hold; m_wstrb <= 4'hF; end
                default: begin ptr <= ptr + 4; m_addr <= ptr + 4; m_wstrb <= '0; end
            endcase
        end
    end
endmodule
