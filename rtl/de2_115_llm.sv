// Top level: PicoRV32 + streaming matrix engine + streaming attention unit, 16-bit SDRAM data lane
// Map: 0x0000_0000 32 KB CPU BRAM (Code/Stack)
//      0x0002_0000 128 KB On-Chip Shared Memory (activations, small tables)
//      0x0800_0000 64 MB SDRAM (Model Weights, KV Cache, mailbox)
//      0x3000_0000 Attention unit (streams the KV cache from SDRAM)
//      0x1000_0000 Matrix engine (registers, XBUF, OBUF)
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

    // ---- bus masters: JTAG (priority) and CPU. The two streaming units use the burst port ----
    logic        j_valid, j_ready, c_valid, c_ready;
    logic [31:0] j_addr, j_wdata, c_addr, c_wdata;
    logic [3:0]  j_wstrb, c_wstrb;
    logic [31:0] rd;

    logic cpu_run, trap;
    jtag_master u_jtag (.clk, .rst, .cpu_run, .m_valid(j_valid), .m_addr(j_addr), .m_wdata(j_wdata),
                        .m_wstrb(j_wstrb), .m_ready(j_ready), .m_rdata(rd));

    picorv32 #(.ENABLE_FAST_MUL(1), .ENABLE_DIV(1), .BARREL_SHIFTER(1),
               .PROGADDR_RESET(32'h0), .STACKADDR(32'h8000))
    u_cpu (.clk(clk), .resetn(!rst && cpu_run), .trap(trap),
           .mem_valid(c_valid), .mem_ready(c_ready), .mem_addr(c_addr), .mem_wdata(c_wdata),
           .mem_wstrb(c_wstrb), .mem_rdata(rd), .irq(32'b0), .pcpi_wr(1'b0), .pcpi_rd(32'b0),
           .pcpi_wait(1'b0), .pcpi_ready(1'b0));

    typedef enum logic [1:0] {B_IDLE, B_BUSY, B_DONE} bus_t;
    bus_t        bs;
    logic        g_cpu;
    logic [31:0] a, wd;
    logic [3:0]  st;
    logic        sel_ram, sel_smem, sel_sd, sel_acc, sel_dot, sel_io;
    logic        ram_ack, smem_ack, sd_ack, acc_ack, dot_ack, ack;

    assign sel_ram  = (a[31:15] == 17'd0); // 0x0000_0000 - 0x0000_7FFF (32 KB CPU BRAM)
    assign sel_smem = (a[31:17] == 15'd1); // 0x0002_0000 - 0x0003_FFFF (128 KB shared mem)
    assign sel_sd   = (a[31:27] == 5'b00001);
    assign sel_acc  = (a[31:28] == 4'h1);
    assign sel_dot  = (a[31:28] == 4'h3);
    assign sel_io   = !(sel_ram || sel_smem || sel_sd || sel_acc || sel_dot);
    assign ack      = sel_ram ? ram_ack : sel_smem ? smem_ack : sel_sd ? sd_ack :
                      sel_acc ? acc_ack : sel_dot ? dot_ack : 1'b1;

    logic [31:0] ram_q, smem_q, sd_q, acc_q, dot_q, io_q;
    logic [31:0] n_cpu, n_acc;
    logic [13:0] led_reg;

    // ---- burst port: matrix engine or attention unit (firmware never runs both at once) ----
    logic        acc_breq, dot_breq, b_gnt, b_valid, own_q;
    wire         pick_dot = dot_breq && !acc_breq;
    wire         own_dot  = b_gnt ? pick_dot : own_q;
    logic [31:0] acc_baddr, dot_baddr;
    logic [24:0] acc_blen, dot_blen;

    always_ff @(posedge clk) begin
        j_ready <= 1'b0; c_ready <= 1'b0;
        if (rst) begin bs <= B_IDLE; n_cpu <= '0; n_acc <= '0; led_reg <= '0; a <= '0; own_q <= 1'b0; end
        else begin
            case (bs)
                B_IDLE: if (j_valid || c_valid) begin
                    g_cpu <= !j_valid;
                    a  <= j_valid ? j_addr  : c_addr;
                    wd <= j_valid ? j_wdata : c_wdata;
                    st <= j_valid ? j_wstrb : c_wstrb;
                    bs <= B_BUSY;
                end
                B_BUSY: if (ack) begin
                    rd <= sel_ram ? ram_q : sel_smem ? smem_q : sel_sd ? sd_q :
                          sel_acc ? acc_q : sel_dot ? dot_q : io_q;
                    if (g_cpu) c_ready <= 1'b1; else j_ready <= 1'b1;
                    if (sel_sd && g_cpu) n_cpu <= n_cpu + 1;
                    if (sel_io && st != 0 && !a[4]) begin
                        if (a[3:2] == 2'd0) led_reg <= wd[13:0];
                        if (a[3:2] == 2'd2) begin n_cpu <= '0; n_acc <= '0; end
                    end
                    bs <= B_DONE;
                end
                default: bs <= B_IDLE;
            endcase
            if (b_valid) n_acc <= n_acc + 1;           // 32-bit words streamed by DMA
            if (b_gnt) own_q <= pick_dot;
        end
    end

    always_comb
        if (a[4]) io_q = 32'h4B56_0003;   // 0x2000_0010: burst streaming hardware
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

    logic dot_go, acc_go;
    assign dot_go = (bs == B_BUSY) && sel_dot && !dot_ack;
    assign acc_go = (bs == B_BUSY) && sel_acc && !acc_ack;
    always_ff @(posedge clk) begin dot_ack <= dot_go; acc_ack <= acc_go; end

    attn_dot u_dot (.clk, .rst, .sel(dot_go), .wr(st != 0), .addr(a[14:0]), .wdata(wd), .rdata(dot_q),
        .breq(dot_breq), .baddr(dot_baddr), .blen(dot_blen), .bgnt(b_gnt && own_dot),
        .bvalid(b_valid && own_dot), .bdata(sd_q));

    llm_accel u_acc (.clk, .rst, .sel(acc_go), .wr(st != 0), .addr(a[15:0]), .wdata(wd), .rdata(acc_q),
        .breq(acc_breq), .baddr(acc_baddr), .blen(acc_blen), .bgnt(b_gnt && !own_dot),
        .bvalid(b_valid && !own_dot), .bdata(sd_q));

    sdram_ctrl u_sdram (.clk, .rst, .valid(bs == B_BUSY && sel_sd), .addr(a[26:0]), .wdata(wd),
        .wstrb(st), .ack(sd_ack), .rdata(sd_q),
        .breq(acc_breq || dot_breq), .baddr(pick_dot ? dot_baddr[26:0] : acc_baddr[26:0]),
        .blen(pick_dot ? dot_blen : acc_blen), .bgnt(b_gnt), .bvalid(b_valid),
        .dram_addr(DRAM_ADDR), .dram_ba(DRAM_BA),
        .dram_cas_n(DRAM_CAS_N), .dram_cke(DRAM_CKE), .dram_cs_n(DRAM_CS_N),
        .dram_ras_n(DRAM_RAS_N), .dram_we_n(DRAM_WE_N), .dram_dqm(DRAM_DQM), .dram_dq(DRAM_DQ));

    logic [25:0] hb;
    always_ff @(posedge clk) hb <= hb + 1'b1;
    assign LEDR = {led_reg, trap, cpu_run, locked, hb[24]};
endmodule

