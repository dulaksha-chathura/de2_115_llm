// Top level: Blackwell / Vera Rubin SM-Style Memory Hierarchy
// Map: 0x0000_0000 32 KB CPU BRAM (Code/Stack)
//      0x0002_0000 128 KB On-Chip Shared Memory (activations, XBUF, OBUF, small tables)
//      0x0800_0000 64 MB SDRAM (Model Weights, KV Cache, mailbox)
//      0x3000_0000 Attention unit (streams the KV cache from SDRAM)
//      0x1000_0000 Tensor Core + TMA DMA Engine
//      0x2000_0000 LEDs/switches/counters
module de2_115_llm (
    input  logic        CLOCK_50,
    input  logic [0:0]  KEY,
    input  logic [0:0]  SW,
    output logic [17:0] LEDR,
    output logic [12:0] DRAM_ADDR,
    output logic [1:0]  DRAM_BA,
    output logic        DRAM_CAS_N, DRAM_CKE, DRAM_CLK, DRAM_CS_N, DRAM_RAS_N, DRAM_WE_N,
    output logic [3:0]  DRAM_DQM,
    inout  wire  [31:0] DRAM_DQ
);
    logic [4:0] pclk;
    logic       clk, locked;
    altpll #(
        .intended_device_family("Cyclone IV E"), .lpm_type("altpll"),
        .operation_mode("NORMAL"), .compensate_clock("CLK0"), .inclk0_input_frequency(20000),
        .clk0_multiply_by(2), .clk0_divide_by(1), .clk0_phase_shift("0"),
        .clk1_multiply_by(2), .clk1_divide_by(1), .clk1_phase_shift("-2000"),
        .port_inclk0("PORT_USED"), .port_areset("PORT_USED"), .port_locked("PORT_USED"),
        .port_clk0("PORT_USED"), .port_clk1("PORT_USED"), .width_clock(5)
    ) u_pll (.inclk({1'b0, CLOCK_50}), .areset(~KEY[0]), .clk(pclk), .locked(locked));
    assign clk      = pclk[0];
    assign DRAM_CLK = pclk[1];

    logic [2:0] rsync;
    logic       rst;
    always_ff @(posedge clk or negedge locked)
        if (!locked) rsync <= 3'b111; else rsync <= {rsync[1:0], 1'b0};
    assign rst = rsync[2];

    // ---- masters: 0 JTAG, 1 accelerator, 2 CPU, 3 attention unit ----
    logic [3:0]  mv, mr;
    logic [31:0] ma [0:3];
    logic [31:0] md [0:3];
    logic [3:0]  ms [0:3];
    logic [31:0] rd;
    logic        acc_has_next;
    logic [31:0] acc_next_addr;
    logic        dot_has_next;
    logic [31:0] dot_next_addr;
    assign md[3] = 32'd0;            // the attention unit only reads
    assign ms[3] = 4'd0;

    logic cpu_run, trap;
    jtag_master u_jtag (.clk, .rst, .cpu_run, .m_valid(mv[0]), .m_addr(ma[0]), .m_wdata(md[0]),
                        .m_wstrb(ms[0]), .m_ready(mr[0]), .m_rdata(rd));

    picorv32 #(.ENABLE_FAST_MUL(1), .ENABLE_DIV(1), .BARREL_SHIFTER(1),
               .PROGADDR_RESET(32'h0), .STACKADDR(32'h8000))
    u_cpu (.clk(clk), .resetn(!rst && cpu_run), .trap(trap),
           .mem_valid(mv[2]), .mem_ready(mr[2]), .mem_addr(ma[2]), .mem_wdata(md[2]),
           .mem_wstrb(ms[2]), .mem_rdata(rd), .irq(32'b0), .pcpi_wr(1'b0), .pcpi_rd(1'b0),
           .pcpi_wait(1'b0), .pcpi_ready(1'b0));

    // ---- zero-bubble streaming bus ----
    typedef enum logic [1:0] {B_IDLE, B_BUSY, B_DONE} bus_t;
    bus_t        bs;
    logic [1:0]  g;
    logic [31:0] a, wd;
    logic [3:0]  st;
    logic        sel_ram, sel_smem, sel_sd, sel_acc, sel_dot, sel_io;
    logic        ram_ack, smem_ack, sd_ack, dot_ack, ack;

    assign sel_ram  = (a[31:15] == 17'd0); // 0x0000_0000 - 0x0000_7FFF (32 KB CPU BRAM)
    assign sel_smem = (a[31:17] == 15'd1); // 0x0002_0000 - 0x0003_FFFF (128 KB shared mem)
    assign sel_sd   = (a[31:27] == 5'b00001);
    assign sel_acc  = (a[31:28] == 4'h1);
    assign sel_dot  = (a[31:28] == 4'h3);
    assign sel_io   = !(sel_ram || sel_smem || sel_sd || sel_acc || sel_dot);
    assign ack      = sel_ram ? ram_ack : sel_smem ? smem_ack :
                      sel_sd ? sd_ack : sel_dot ? dot_ack : 1'b1;

    logic [1:0]  w;
    assign w = mv[0] ? 2'd0 : mv[1] ? 2'd1 : mv[3] ? 2'd3 : 2'd2;

    logic [31:0] ram_q, smem_q, sd_q, acc_q, dot_q, io_q;
    logic [31:0] n_cpu, n_acc;
    logic [13:0] led_reg;

    // only the two streaming masters get the zero-bubble lookahead
    wire        has_next  = (g == 2'd1 && acc_has_next) || (g == 2'd3 && dot_has_next);
    wire [31:0] next_addr = (g == 2'd3) ? dot_next_addr : acc_next_addr;
    wire        stream_cont = (bs == B_BUSY) && ack && sel_sd && has_next;

    always_ff @(posedge clk) begin
        mr <= 4'b0;
        if (rst) begin bs <= B_IDLE; n_cpu <= '0; n_acc <= '0; led_reg <= '0; a <= '0; end
        else case (bs)
            B_IDLE: if (|mv) begin
                g <= w; a <= ma[w]; wd <= md[w]; st <= ms[w]; bs <= B_BUSY;
            end
            B_BUSY: if (ack) begin
                rd <= sel_ram ? ram_q : sel_smem ? smem_q : sel_sd ? sd_q :
                      sel_acc ? acc_q : sel_dot ? dot_q : io_q;
                mr[g] <= 1'b1;
                if (sel_sd && g == 2'd2) n_cpu <= n_cpu + 1;
                if (sel_sd && (g == 2'd1 || g == 2'd3)) n_acc <= n_acc + 1;
                if (sel_io && st != 0 && !a[4]) begin
                    if (a[3:2] == 2'd0) led_reg <= wd[13:0];
                    if (a[3:2] == 2'd2) begin n_cpu <= '0; n_acc <= '0; end
                end
                if (stream_cont) begin
                    a  <= next_addr;
                    bs <= B_BUSY;
                end else begin
                    bs <= B_DONE;
                end
            end
            default: bs <= B_IDLE;
        endcase
    end

    always_comb
        if (a[4]) io_q = 32'h4B56_0002;   // 0x2000_0010: streaming attention unit present
        else case (a[3:2])
            2'd0: io_q = {18'b0, led_reg};
            2'd1: io_q = {31'b0, SW[0]};
            2'd2: io_q = n_cpu;
            default: io_q = n_acc;
        endcase

    // ---- Bank 0: 32 KB CPU Block RAM (0x0000_0000 - 0x0000_7FFF) ----
    (* ramstyle = "M9K" *) logic [7:0] ram0 [0:8191], ram1 [0:8191], ram2 [0:8191], ram3 [0:8191];
    logic ram_go;
    assign ram_go = (bs == B_BUSY) && sel_ram && !ram_ack;
    always_ff @(posedge clk) begin
        if (ram_go && st[0]) ram0[a[14:2]] <= wd[7:0];
        if (ram_go && st[1]) ram1[a[14:2]] <= wd[15:8];
        if (ram_go && st[2]) ram2[a[14:2]] <= wd[23:16];
        if (ram_go && st[3]) ram3[a[14:2]] <= wd[31:24];
        ram_q[7:0]   <= ram0[a[14:2]];
        ram_q[15:8]  <= ram1[a[14:2]];
        ram_q[23:16] <= ram2[a[14:2]];
        ram_q[31:24] <= ram3[a[14:2]];
        ram_ack <= ram_go;
    end

    // ---- Bank 1: 128 KB On-Chip Shared Memory (0x0002_0000 - 0x0003_FFFF) ----
    (* ramstyle = "M9K" *) logic [7:0] smem0 [0:32767], smem1 [0:32767], smem2 [0:32767], smem3 [0:32767];
    logic smem_go;
    assign smem_go = (bs == B_BUSY) && sel_smem && !smem_ack;
    always_ff @(posedge clk) begin
        if (smem_go && st[0]) smem0[a[16:2]] <= wd[7:0];
        if (smem_go && st[1]) smem1[a[16:2]] <= wd[15:8];
        if (smem_go && st[2]) smem2[a[16:2]] <= wd[23:16];
        if (smem_go && st[3]) smem3[a[16:2]] <= wd[31:24];
        smem_q[7:0]   <= smem0[a[16:2]];
        smem_q[15:8]  <= smem1[a[16:2]];
        smem_q[23:16] <= smem2[a[16:2]];
        smem_q[31:24] <= smem3[a[16:2]];
        smem_ack <= smem_go;
    end

    logic dot_go;
    assign dot_go = (bs == B_BUSY) && sel_dot && !dot_ack;
    always_ff @(posedge clk) dot_ack <= dot_go;
    attn_dot u_dot (.clk, .rst, .sel(dot_go), .wr(st != 0), .addr(a[14:0]), .wdata(wd), .rdata(dot_q),
        .m_valid(mv[3]), .m_addr(ma[3]), .m_has_next(dot_has_next), .m_next_addr(dot_next_addr),
        .m_ready(mr[3]), .m_rdata(rd));
    sdram_ctrl u_sdram (.clk, .rst, .valid(bs == B_BUSY && sel_sd), .addr(a[26:0]), .wdata(wd),
        .wstrb(st), .has_next(has_next), .next_addr(next_addr[26:0]),
        .ack(sd_ack), .rdata(sd_q), .dram_addr(DRAM_ADDR), .dram_ba(DRAM_BA),
        .dram_cas_n(DRAM_CAS_N), .dram_cke(DRAM_CKE), .dram_cs_n(DRAM_CS_N),
        .dram_ras_n(DRAM_RAS_N), .dram_we_n(DRAM_WE_N), .dram_dqm(DRAM_DQM), .dram_dq(DRAM_DQ));

    llm_accel u_acc (.clk, .rst, .s_valid(bs == B_BUSY && sel_acc), .s_addr(a[4:0]),
        .s_wdata(wd), .s_write(st != 0), .s_rdata(acc_q), .m_valid(mv[1]), .m_addr(ma[1]),
        .m_wdata(md[1]), .m_wstrb(ms[1]), .m_has_next(acc_has_next), .m_next_addr(acc_next_addr),
        .m_ready(mr[1]), .m_rdata(rd));

    logic [25:0] hb;
    always_ff @(posedge clk) hb <= hb + 1'b1;
    assign LEDR = {led_reg, trap, cpu_run, locked, hb[24]};
endmodule

