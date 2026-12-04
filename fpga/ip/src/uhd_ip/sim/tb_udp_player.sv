// tb_udp_player -- plays the UHD host against udp_player (Protocol §6/7).
//
// The testbench builds host frames (ARP requests, VRT sample packets) and
// feeds them to s_axis_rx the way a CMAC does: no tready, random tvalid gaps
// inside and between frames, tuser on tlast for a bad FCS. It keeps a host
// flow-control model: it sends only while sent - consumed <= credit, with
// consumed taken from the status packets the DUT sends back.
//
// Everything observable is written to player.log and checked by
// check_player.py:
//   D <tick> <hex>      every non-zero DAC beat (tick = adc_time that cycle),
//                       M_WIDTH/4 hex digits
//   C <hex>             every m_axis_ctl frame, byte 0 first
//   S <hex>             (INTEG) every udp_streamer frame out of axis_pkt_arb
//   # ...               test metadata (bursts, expected values, stats)
//
// Sample model: sample n of burst B is I = (7n + 4096B) | 1, Q = n ^ (B<<8) ^ 0xA5A5
// (I is odd, so a sample is never zero and a zero beat is never data).
//
// Compile with -d INTEG to add udp_streamer + axis_pkt_arb and check that the
// arbiter merges the two frame streams without corrupting either.
//
// TTL events in the status packet (ttl_status_tx.v; TTL revision 2): every
// TTL status packet (288 bytes, w1 0x5A177710) is checked byte for byte here
// (header, checksum, the shared IP id, the TTL header, every record, zero
// slots) and logged as   T <hex>   for check_player.py. Without INTEG a record
// source stands in for udp_streamer's m_axis_ttl (records with a running
// index and a pattern); with INTEG the real streamer's TTL inputs (TTL_N 8,
// the test generator) feed the player. Phases: delivery with no stream ever
// set up; FC with a TTL storm at gap 640 (the streamer's floor) and 8 (a
// stress below it, only possible with the sideband driven here): worst added
// FC wait, the consumed step between status packets and the FC packet count
// against the run without TTL (a TTL packet must not count as an FC update),
// no underflow; CTRL[0] off (backpressure); the TX flush / stream_setup_tx
// during a storm; a destination change during a storm (never a mixed header);
// the release with records staged (TTL_DISCARDED exact: the identity events =
// received + drops + discarded closes); the TTL_SEND drop swept from 3 cycles
// before to 3 after a grant with 6 records staged, at gap 640 and 1024 (every
// record taken is in a packet or in TTL_DISCARDED, n <= 6 always); the
// destination commit swept against the packet phase (every packet's header
// entirely old or entirely new; a packet granted after CTRL R[4] reads 0 has
// the new destination; a CTRL write with [4] commits nothing); an s_axi reset
// (the destination reads back and is used as its reset values). Throughout:
// a TTL packet is never granted while an FC update, an adc event, a sequence
// error or an ARP reply is due, and never moves the FC reference (last_rep).
// -d OLD_RTL compiles the INTEG phases against the cores before TTL revision
// 2 (no s_axis_ttl): they must FAIL there. -d R4_RTL compiles against the
// earlier TTL revision 2 cores (u_ttl not in a generate): the later TTL
// phases must FAIL there.
//
// TICK_STEP (xelab -generic_top): ticks per slot. M_WIDTH (128/256/512): DAC
// beat width, M_WIDTH/32 slots per beat. adc_time advances by
// (M_WIDTH/32)*TICK_STEP per beat, packet TSFs by TICK_STEP per slot, and
// every time offset in the sequence is scaled by TICK_STEP*M_WIDTH/128 so the
// scenarios keep the same length in adc_clk cycles. The ADC clock follows the
// Protocol §9 table (300 / 150 / 60 MHz for 128 / 256 / 512 bits).
// check_player.py --tick-step/--width must match.
//
// FMT (xelab -generic_top; 0 sc16, 1 sc8, 2 sc12, 3 fc32; Protocol §10): the
// player's FMT register. Packets then carry wire-format samples (model below,
// mirrored in check_player.py) whose payload bytes are logged as
//   W <burst> <first slot> <hex>
// so the checker can hold them to its reference packer (UHD's sc12 pack, numpy
// float32) before deriving the DAC samples it expects. Wire models, slot n of
// burst B:
//   sc8   I = (7n + 16B) | 1, Q = n ^ (B<<3) ^ 0xA5             (8 bit)
//   sc12  I = (7n + 64B) | 1, Q = n ^ (B<<5) ^ 0xA5A            (12 bit)
//   fc32  Q = q/32768 with q = int16((n ^ (B<<8) ^ 0xA5A5) | 1); I = one of 24
//         corner floats (NaN, inf, saturation, ties) when n % 64 < 24, else
//         (4i + FR[n % 8]) / 2^17 with i = int16((7n + 4096B) | 1)
// Packet sizes follow the format's limits (sc8 up to 4096 slots, sc12 2688,
// fc32 1024, with odd-word fc32 packets inside and at the end of bursts).
// With -d INTEG the streamer runs the same FMT (sc16 for fc32 at M_WIDTH 512,
// which it does not support).
`timescale 1ns / 1ps

// FAST = 1 (xelab -generic_top): adc_clk at 300 MHz whatever M_WIDTH -- at
// 512 bits that is the "max rate" geometry, one 16-slot group per cycle.
// M_WIDTH 1024 (the sc8-only wide beat no build uses: run it with FMT 1) always runs its
// own max-rate geometry: adc_clk 187.5 MHz, one sc8 wire word per cycle.
// TXBW (xelab -generic_top): TX_BUF_WORDS (default 256); above 256 the
// metadata FIFO grows to 4096 and the overflow phase fills the buffer with
// maximum-size packets. CHAIN / CHAIN_D: the deep play-out chain (the
// shipped v49 builds: TXBW 32768, CHAIN 8 x 4096 -- `make sim-ship`). The
// overflow phase parks the chain + crossing FIFO full (credit-paced, then
// consumed read once steady) and checks what they took against the
// geometry (fc32: two wire words per chain word); per stage and for the
// crossing FIFO the most writes after prog_full stay below the 16-word
// slack; a flush is swept across every hop phase of one parked packet.
// DAC back-pressure: m_axis_dac_tready stays 1 here. The player honours it
// (adv), but in the v49 designs its sink is the RFDC DAC (directly or
// through tx_beamformer, whose ce follows it), which holds tready high
// while its tile runs (tx_beamformer.v header); it is low only while the
// tile is in reset, and the daemon stops play-out before any tile reset
// (_quiesce before a retune / reload). So play-out under back-pressure is
// not randomised: the real design never applies it during play-out.
module tb_udp_player #(parameter int TICK_STEP = 1, parameter int M_WIDTH = 128,
                       parameter int FMT = 0, parameter int FAST = 0,
                       parameter int TXBW = 256, parameter int CHAIN = 0,
                       parameter int CHAIN_D = 64);
    localparam int BPS  = (FMT == 1) ? 2 : (FMT == 2) ? 3 : (FMT == 3) ? 8 : 4;  // bytes per slot
    localparam int GW   = (FMT == 2) ? 3 : 1;          // smallest packet, words
    localparam int GS   = GW * 64 / BPS;               // ... in slots
    localparam int SFMT = (FMT == 3 && M_WIDTH == 512) ? 0 : FMT;   // INTEG streamer
    localparam int  SLOTS = M_WIDTH / 32;
    localparam int  K     = M_WIDTH / 128;          // time-offset scale
    localparam int  MAXR  = FAST || (M_WIDTH == 1024);   // a group per cycle: timed bursts
    localparam real ADC_HALF = (M_WIDTH == 1024) ? 2.6667 : FAST ? 1.6667 :
                               (M_WIDTH == 512) ? 8.3333 : (M_WIDTH == 256) ? 3.3333 : 1.6667;
    localparam int MAXS   = (FMT == 1) ? 4096 : (FMT == 2) ? 2688 : (FMT == 3) ? 1024 : 2048;
    localparam int RSV    = 16;
    localparam int CREDIT = TXBW - RSV;
    localparam int XD     = (FMT == 0) ? 32 : 64;      // XFER_DEPTH (the crossing FIFO), words
    localparam int WPC    = (FMT == 3) ? 2 : 1;        // wire words per chain / crossing word (fc32: two)
`ifdef INTEG
    localparam int FCI    = 8;
`else
    localparam int FCI    = 32;
`endif
    localparam [47:0] MY_MAC   = 48'h02_11_22_33_44_55;
    localparam [47:0] HOST_MAC = 48'h1a_2b_3c_4d_5e_6f;
    localparam [31:0] MY_IP    = 32'hC0A80502;
    localparam [31:0] HOST_IP  = 32'hC0A80501;
    localparam [15:0] TX_PORT  = 16'd49900;
    localparam [15:0] ASYNC_PORT = 16'd49826;
    localparam [15:0] SRC_PORT = 16'd49801;
    localparam [31:0] SID      = 32'h5A170003;
    // TTL: a second async destination for the destination change
    localparam [47:0] HOST_MAC2  = 48'h0a_00_00_00_00_02;
    localparam [31:0] HOST_IP2   = 32'hC0A80509;
    localparam [15:0] ASYNC_PORT2 = 16'd50000;
    localparam [47:0] RST_MAC    = 48'hFF_FF_FF_FF_FF_FF;   // HOST_MAC's reset value
    localparam [31:0] TTL_SESSION = 32'h5E5510A1;
    localparam [31:0] TTL_SEND_ON = 32'h5E4D0001, TTL_SEND_OFF = 32'h5E4D0000;   // TTL_SEND (key)
    localparam int    TTL_BT = (M_WIDTH / 32) * TICK_STEP;   // the streamer's BEAT_TICKS

    reg adc_clk = 0, tx_clk = 0, axi_clk = 0;
    always #ADC_HALF adc_clk = ~adc_clk;   // 300 / 150 / 60 MHz
    bit tx_run = 0;                      // the CMAC user clock starts late
    always #1.5515 tx_clk  = tx_run ? ~tx_clk : tx_clk;    // 322.27 MHz
    always #5.0    axi_clk = ~axi_clk;   // 100 MHz
    reg adc_rstn = 0, tx_rstn = 0, axi_rstn = 0;

    integer fd;
    int errors = 0;

    // ------------------------------------------------------------------
    // Time base
    // ------------------------------------------------------------------
    wire [63:0] adc_time;
`ifndef INTEG
    reg  [63:0] tb_time = 64'h0000_0000_FFFF_C000;   // crosses 2^32 during the run
    always @(posedge adc_clk) if (adc_rstn) tb_time <= tb_time + SLOTS * TICK_STEP;
    assign adc_time = tb_time;
`endif

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    reg  [511:0] rx_tdata = 0; reg [63:0] rx_tkeep = 0;
    reg          rx_tvalid = 0, rx_tlast = 0, rx_tuser = 0;
    wire [511:0] ctl_tdata; wire [63:0] ctl_tkeep; wire ctl_tvalid, ctl_tlast, ctl_tuser;
    wire         ctl_tready;
    reg  [M_WIDTH-1:0] dma_tdata = 0; reg dma_tvalid = 0; wire dma_tready;
    wire [M_WIDTH-1:0] dac_tdata; wire dac_tvalid; reg dac_tready = 1;

    reg  [7:0]  awaddr, araddr; reg awvalid = 0, wvalid = 0, bready = 1, arvalid = 0, rready = 1;
    reg  [31:0] wdata;
    wire awready, wready, bvalid, arready, rvalid; wire [31:0] rdata; wire [1:0] bresp, rresp;
    reg  [7:0]  awaddr_p, araddr_p; reg awvalid_p = 0, wvalid_p = 0, arvalid_p = 0;
    wire awready_p, wready_p, bvalid_p, arready_p, rvalid_p; wire [31:0] rdata_p;

    // TTL records into the player: from the source below, or (INTEG) udp_streamer
    wire [255:0] ttl_tdata; wire ttl_tvalid, ttl_tready; wire [72:0] ttl_cfg;
`ifndef INTEG
    // Record source standing in for udp_streamer's m_axis_ttl: record k has
    // index k (bytes 8..11) and a pattern elsewhere; src_rate % of the cycles
    // offer the next one (AXI-Stream: held until taken). src_k = records taken.
    reg  [255:0] src_tdata = 0; reg src_tvalid = 0;
    reg          src_send = 0; reg [15:0] src_gap = 16'd1024;
    int          src_k = 0, src_rate = 0;
    function automatic [255:0] rec_pat(input int k);
        for (int i = 0; i < 8; i++) rec_pat[32*i +: 32] = (k * 32'h9E3779B1) ^ (i * 32'h01000193) ^ (k << i);
        rec_pat[95:64] = k;
    endfunction
    assign ttl_tdata = src_tdata; assign ttl_tvalid = src_tvalid;
    assign ttl_cfg = {16'(TTL_BT), 8'd8, TTL_SESSION, src_gap, src_send};
    always @(posedge tx_clk) begin
        automatic int k = src_k;
        if (src_tvalid && ttl_tready) k = k + 1;
        if (!src_tvalid || ttl_tready) begin
            if (src_rate > 0 && ($urandom % 100) < src_rate) begin
                src_tvalid <= 1; src_tdata <= rec_pat(k);
            end else src_tvalid <= 0;
        end
        src_k = k;
    end
`endif

    // XFER_DEPTH: 32 (the build uses 512) leaves ~16 groups of play-out
    // ahead of the mover. With FMT != 0 the converter adds up to 12 tx_clk of
    // latency, which at fc32 / M_WIDTH 512 is just more than burst 6 (a bad-
    // FCS packet the mover discards word by word) leaves: use 64 there.
    // META_DEPTH: 4096 above 256 words, as the builds have (v49_tx_buffer): the
    // overflow phase parks ~2056 8-word sc8 packets at TXBW 32768, more than 2048
    udp_player #(.TX_BUF_WORDS(TXBW), .TX_BUF_RESERVE(RSV), .META_DEPTH((TXBW > 256) ? 4096 : 64),
                 .XFER_DEPTH(XD), .CHAIN_STAGES(CHAIN), .CHAIN_DEPTH(CHAIN_D),
                 .URAM_RD_LATENCY(4), .TICK_STEP(TICK_STEP),
                 .M_WIDTH(M_WIDTH)) dut (
        .tx_clk(tx_clk), .tx_aresetn(tx_rstn),
        .s_axis_rx_tdata(rx_tdata), .s_axis_rx_tkeep(rx_tkeep), .s_axis_rx_tvalid(rx_tvalid),
        .s_axis_rx_tlast(rx_tlast), .s_axis_rx_tuser(rx_tuser),
        .m_axis_ctl_tdata(ctl_tdata), .m_axis_ctl_tkeep(ctl_tkeep), .m_axis_ctl_tvalid(ctl_tvalid),
        .m_axis_ctl_tlast(ctl_tlast), .m_axis_ctl_tuser(ctl_tuser), .m_axis_ctl_tready(ctl_tready),
        .adc_clk(adc_clk), .adc_aresetn(adc_rstn), .adc_time(adc_time),
        .s_axis_dma_tdata(dma_tdata), .s_axis_dma_tvalid(dma_tvalid), .s_axis_dma_tready(dma_tready),
        .m_axis_dac_tdata(dac_tdata), .m_axis_dac_tvalid(dac_tvalid), .m_axis_dac_tready(dac_tready),
`ifndef OLD_RTL
        .s_axis_ttl_tdata(ttl_tdata), .s_axis_ttl_tvalid(ttl_tvalid), .s_axis_ttl_tready(ttl_tready),
        .ttl_cfg(ttl_cfg),
`endif
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr({8'd0, awaddr_p}), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid_p), .s_axi_awready(awready_p),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid_p), .s_axi_wready(wready_p),
        .s_axi_bresp(), .s_axi_bvalid(bvalid_p), .s_axi_bready(bready),
        .s_axi_araddr({8'd0, araddr_p}), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid_p), .s_axi_arready(arready_p),
        .s_axi_rdata(rdata_p), .s_axi_rresp(), .s_axi_rvalid(rvalid_p), .s_axi_rready(rready));

    // Frames seen by the host: straight from m_axis_ctl, or (INTEG) out of the arbiter.
    wire [511:0] mon_tdata; wire [63:0] mon_tkeep; wire mon_tvalid, mon_tlast; reg mon_tready = 1;

`ifdef INTEG
    reg  [7:0]  awaddr_s, araddr_s; reg awvalid_s = 0, wvalid_s = 0, arvalid_s = 0;
    wire awready_s, wready_s, bvalid_s, arready_s, rvalid_s; wire [31:0] rdata_s;
    wire [511:0] st_tdata; wire [63:0] st_tkeep; wire st_tvalid, st_tlast, st_tuser, st_tready;
    wire mon_tuser;
    reg  [7:0]  ttl_pins = 8'h00;
    udp_streamer #(.DATA_FIFO_DEPTH(512), .TICK_STEP(TICK_STEP), .S_WIDTH(M_WIDTH), .TTL_N(8)) u_str (
        .adc_clk(adc_clk), .adc_aresetn(adc_rstn),
        .ttl_in(ttl_pins),
`ifndef OLD_RTL
        .m_axis_ttl_tdata(ttl_tdata), .m_axis_ttl_tvalid(ttl_tvalid), .m_axis_ttl_tready(ttl_tready),
        .ttl_cfg(ttl_cfg),
`endif
        .s_axis_tdata({M_WIDTH{1'b0}}), .s_axis_tvalid(1'b1), .s_axis_tready(),
        .m_axis_adc_tdata(), .m_axis_adc_tvalid(), .m_axis_adc_tready(1'b1),
        .adc_time(adc_time),
        .tx_clk(tx_clk), .tx_aresetn(tx_rstn),
        .m_axis_tdata(st_tdata), .m_axis_tkeep(st_tkeep), .m_axis_tvalid(st_tvalid),
        .m_axis_tlast(st_tlast), .m_axis_tuser(st_tuser), .m_axis_tready(st_tready),
        .cmac_rx_aligned(1'b1), .cmac_tx_ready(1'b1),
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr({8'd0, awaddr_s}), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid_s), .s_axi_awready(awready_s),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid_s), .s_axi_wready(wready_s),
        .s_axi_bresp(), .s_axi_bvalid(bvalid_s), .s_axi_bready(bready),
        .s_axi_araddr({8'd0, araddr_s}), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid_s), .s_axi_arready(arready_s),
        .s_axi_rdata(rdata_s), .s_axi_rresp(), .s_axi_rvalid(rvalid_s), .s_axi_rready(rready));
    axis_pkt_arb #(.REG_OUT(1)) u_arb (
        .clk(tx_clk), .aresetn(tx_rstn),
        .s0_axis_tdata(st_tdata), .s0_axis_tkeep(st_tkeep), .s0_axis_tvalid(st_tvalid),
        .s0_axis_tlast(st_tlast), .s0_axis_tuser(st_tuser), .s0_axis_tready(st_tready),
        .s1_axis_tdata(ctl_tdata), .s1_axis_tkeep(ctl_tkeep), .s1_axis_tvalid(ctl_tvalid),
        .s1_axis_tlast(ctl_tlast), .s1_axis_tuser(ctl_tuser), .s1_axis_tready(ctl_tready),
        .m_axis_tdata(mon_tdata), .m_axis_tkeep(mon_tkeep), .m_axis_tvalid(mon_tvalid),
        .m_axis_tlast(mon_tlast), .m_axis_tuser(mon_tuser), .m_axis_tready(mon_tready));
    // AXI select: 0 = player, 1 = streamer
    reg axsel = 0;
    always @(*) begin
        awaddr_p = awaddr; araddr_p = araddr; awaddr_s = awaddr; araddr_s = araddr;
        awvalid_p = awvalid & ~axsel; wvalid_p = wvalid & ~axsel; arvalid_p = arvalid & ~axsel;
        awvalid_s = awvalid &  axsel; wvalid_s = wvalid &  axsel; arvalid_s = arvalid &  axsel;
    end
    assign awready = axsel ? awready_s : awready_p;
    assign wready  = axsel ? wready_s  : wready_p;
    assign bvalid  = axsel ? bvalid_s  : bvalid_p;
    assign arready = axsel ? arready_s : arready_p;
    assign rvalid  = axsel ? rvalid_s  : rvalid_p;
    assign rdata   = axsel ? rdata_s   : rdata_p;
`else
    assign mon_tdata = ctl_tdata; assign mon_tkeep = ctl_tkeep;
    assign mon_tvalid = ctl_tvalid; assign mon_tlast = ctl_tlast;
    assign ctl_tready = mon_tready;
    always @(*) begin
        awaddr_p = awaddr; araddr_p = araddr;
        awvalid_p = awvalid; wvalid_p = wvalid; arvalid_p = arvalid;
    end
    assign awready = awready_p; assign wready = wready_p; assign bvalid = bvalid_p;
    assign arready = arready_p; assign rvalid = rvalid_p; assign rdata = rdata_p;
`endif

    // ------------------------------------------------------------------
    // AXI-Lite
    // ------------------------------------------------------------------
    task axi_wr(input [7:0] a, input [31:0] d);
        begin
            @(posedge axi_clk); awaddr <= a; wdata <= d; awvalid <= 1; wvalid <= 1;
            fork
                begin wait (awready); @(posedge axi_clk); awvalid <= 0; end
                begin wait (wready);  @(posedge axi_clk); wvalid  <= 0; end
            join
            wait (bvalid); @(posedge axi_clk);
        end
    endtask
    task axi_rd(input [7:0] a, output [31:0] d);
        begin
            @(posedge axi_clk); araddr <= a; arvalid <= 1;
            wait (arready); @(posedge axi_clk); arvalid <= 0;
            wait (rvalid); d = rdata; @(posedge axi_clk);
        end
    endtask
    task expect_rd(input [7:0] a, input [31:0] want, input string what);
        reg [31:0] d;
        begin
            axi_rd(a, d);
            $fwrite(fd, "# reg %s 0x%02x = %0d (want %0d)\n", what, a, d, want);
            if (d !== want) begin
                $display("ERROR reg %s (0x%02x) = %0d / 0x%h, want %0d / 0x%h", what, a, d, d, want, want);
                errors++;
            end
        end
    endtask

    // ------------------------------------------------------------------
    // CMAC RX model: a queue of frames, sent with random tvalid gaps
    // ------------------------------------------------------------------
    localparam int FMEM = 1 << 22;
    byte unsigned fmem [0:FMEM-1];
    typedef struct { int off; int len; bit bad; } fdesc_t;
    fdesc_t fq[$];
    int fwp = 0, bp = 0, bstart = 0;
    int gap_pct = 20;
    int frames_sent = 0;

    fdesc_t cur;
    int     cur_b = -1;
    always @(posedge tx_clk) begin
        if (cur_b < 0 && fq.size() > 0) begin cur = fq.pop_front(); cur_b = 0; end
        if (cur_b >= 0 && ($urandom % 100) >= gap_pct) begin
            bit last;
            for (int i = 0; i < 64; i++) begin
                int p;
                p = cur_b * 64 + i;
                rx_tdata[8*i +: 8] <= (p < cur.len) ? fmem[cur.off + p] : $urandom;
                rx_tkeep[i]        <= (p < cur.len);
            end
            last = ((cur_b + 1) * 64 >= cur.len);
            rx_tvalid <= 1; rx_tlast <= last; rx_tuser <= last && cur.bad;
            if (last) cur_b = -1; else cur_b = cur_b + 1;
        end else begin
            rx_tvalid <= 0; rx_tlast <= $urandom; rx_tuser <= $urandom;
            rx_tdata  <= {16{$urandom}};
        end
    end

    function void b8(input [7:0] v);   fmem[bp] = v; bp = bp + 1; endfunction
    function void b16(input [15:0] v); b8(v[15:8]); b8(v[7:0]); endfunction
    function void b32(input [31:0] v); b16(v[31:16]); b16(v[15:0]); endfunction
    function void b48(input [47:0] v); b16(v[47:32]); b32(v[31:0]); endfunction
    function void l16(input [15:0] v); b8(v[7:0]); b8(v[15:8]); endfunction
    function void l32(input [31:0] v); l16(v[15:0]); l16(v[31:16]); endfunction
    function void begin_frame();
        if (fwp + 10000 > FMEM) fwp = 0;
        bp = fwp; bstart = fwp;
    endfunction
    function void end_frame(input bit bad);
        fdesc_t d, o;
        d.off = bstart; d.len = bp - bstart; d.bad = bad;
        // the frame memory is a ring: the new frame must not overwrite the
        // oldest one still waiting to be sent (an unpaced burst of sends)
        if (cur_b >= 0 || fq.size() > 0) begin
            o = (cur_b >= 0) ? cur : fq[0];
            if (bstart < o.off + o.len && o.off < bp) begin
                $display("ERROR bench frame memory overrun: a frame written over one not yet sent (%0d queued)",
                         fq.size());
                errors++;
            end
        end
        fq.push_back(d);
        fwp = bp;
        frames_sent++;
    endfunction
    function void ip_csum_patch(input int ip0);   // ip0 = byte offset of the IPv4 header
        int s;
        s = 0;
        for (int i = 0; i < 20; i += 2) s += {fmem[ip0 + i], fmem[ip0 + i + 1]};
        while (s >> 16) s = (s & 16'hFFFF) + (s >> 16);
        s = ~s & 16'hFFFF;
        fmem[ip0 + 10] = s[15:8]; fmem[ip0 + 11] = s[7:0];
    endfunction

    task arp_req(input [47:0] dmac, input [47:0] sha, input [31:0] spa, input [31:0] tpa, input bit bad);
        begin
            begin_frame();
            b48(dmac); b48(sha); b16(16'h0806);
            b16(16'h0001); b16(16'h0800); b8(6); b8(4); b16(16'h0001);
            b48(sha); b32(spa); b48(48'h0); b32(tpa);
            repeat (18) b8(8'h00);
            end_frame(bad);
        end
    endtask

    function [31:0] samp(input int B, input int n);
        reg [15:0] i, q;
        i = ((n * 7 + B * 4096) | 1);
        q = n ^ (B << 8) ^ 16'hA5A5;
        samp = {q, i};
    endfunction

    // ---- wire-format models (FMT != 0)
    localparam bit [31:0] FCORN [24] = '{
        32'h7FC00000, 32'hFFC00001, 32'h7F800000, 32'hFF800000,   // NaN, -NaN, +inf, -inf
        32'h3F800000, 32'hBF800000, 32'h40000000, 32'hC0600000,   // 1, -1, 2, -3.5
        32'h7149F2CA, 32'h8C0A0B0C, 32'h3F7FFFFF, 32'hBF800001,   // 1e30, -tiny, 1-eps, -1-eps
        32'h38000000, 32'h37800000, 32'h37C00000, 32'h38400000,   // x32768: 1, 0.5, 0.75, 1.5
        32'h38200000, 32'h38A00000, 32'hB7800000, 32'hB8400000,   // 1.25, 2.5, -0.5, -1.5
        32'h80000000, 32'h00000001, 32'h3F7FFF00, 32'hBF7FFF00};  // -0, denormal, +-32767.5
    localparam int FR [8] = '{0, 2, -2, 1, 3, -1, 6, -6};         // quarters of an LSB

    function automatic [31:0] fbits(input int m);    // float32 of m / 2^17, exact
        int a, p;
        begin
            if (m == 0) return 32'd0;
            a = (m < 0) ? -m : m;
            p = 0;
            while ((a >> (p + 1)) != 0) p++;
            return {(m < 0) ? 1'b1 : 1'b0, 8'(127 + p - 17), 23'((a << (23 - p)) & 32'h7FFFFF)};
        end
    endfunction
    function automatic [31:0] wslot_i(input int B, input int n);
        reg [15:0] v;
        case (FMT)
            1: return ((n * 7 + B * 16) | 1) & 8'hFF;
            2: return ((n * 7 + B * 64) | 1) & 12'hFFF;
            default: begin
                if (n % 64 < 24) return FCORN[n % 64];
                v = (n * 7 + B * 4096) | 1;
                return fbits(4 * $signed(v) + FR[n % 8]);
            end
        endcase
    endfunction
    function automatic [31:0] wslot_q(input int B, input int n);
        reg [15:0] v;
        case (FMT)
            1: return (n ^ (B << 3) ^ 8'hA5) & 8'hFF;
            2: return (n ^ (B << 5) ^ 12'hA5A) & 12'hFFF;
            default: begin
                v = (n ^ (B << 8) ^ 16'hA5A5) | 1;
                return fbits(4 * $signed(v));
            end
        endcase
    endfunction
    // byte k of a packet payload whose first slot is n0 (n0 % 4 == 0 for sc12)
    function automatic [7:0] wbyte(input int B, input int n0, input int k);
        reg [11:0] v [8];
        reg [31:0] l [3];
        reg [31:0] w;
        int n;
        case (FMT)
            1: begin
                n = n0 + k / 2;
                w = (k % 2 == 0) ? wslot_i(B, n) : wslot_q(B, n);
                return w[7:0];
            end
            2: begin   // UHD pack(): 4 slots in 3 little-endian lines
                n = n0 + 4 * (k / 12);
                for (int j = 0; j < 4; j++) begin
                    v[2 * j] = wslot_i(B, n + j); v[2 * j + 1] = wslot_q(B, n + j);
                end
                l[0] = {v[0], v[1], v[2][11:4]};
                l[1] = {v[2][3:0], v[3], v[4], v[5][11:8]};
                l[2] = {v[5][7:0], v[6], v[7]};
                w = l[(k % 12) / 4];
                return w[8 * (k % 4) +: 8];
            end
            default: begin
                n = n0 + k / 8;
                w = (k % 8 < 4) ? wslot_i(B, n) : wslot_q(B, n);
                return w[8 * (k % 4) +: 8];
            end
        endcase
    endfunction

    // host flow-control state
    int unsigned host_sent = 0;     // words the FPGA will eventually pop
    int unsigned host_cons = 0;     // latest consumed from a status packet
    int          host_pcnt = 0;
    int          n_acc = 0;          // packets expected to be accepted
    int          ip_id = 0;

    task send_pkt(input int B, input int n0, input int ns, input bit sob, input bit eob,
                  input bit timed, input [63:0] tsf,
                  input bit bad = 0, input bit fc = 1, input int vlen_adj = 0,
                  input int ulen_adj = 0, input [15:0] dport = TX_PORT,
                  input [47:0] dmac = MY_MAC, input [31:0] dip = MY_IP,
                  input bit counts = 1);
        int nw, vlen, ulen, ip0;
        reg [31:0] w0;
        begin
            nw = ns * BPS / 64;
            if (fc) while (host_sent - host_cons + nw > CREDIT) @(posedge tx_clk);
            vlen = 4 + ns * BPS / 4 + vlen_adj;
            ulen = 8 + 4 * vlen + ulen_adj;
            begin_frame();
            b48(dmac); b48(HOST_MAC); b16(16'h0800);
            ip0 = bp;
            b8(8'h45); b8(8'h00); b16(ulen + 20); b16(ip_id); b16(16'h4000); b8(64); b8(17);
            b16(16'h0000); b32(HOST_IP); b32(dip);
            ip_csum_patch(ip0);
            ip_id++;
            b16(16'd50000); b16(dport); b16(ulen); b16(16'h0000);
            w0 = (32'h1 << 28) | (sob << 25) | (eob << 24) | (timed << 20) |
                 ((host_pcnt & 15) << 16) | (vlen & 16'hFFFF);
            l32(w0); l32(SID); l32(tsf[63:32]); l32(tsf[31:0]);
            if (FMT == 0)
                for (int i = 0; i < 4 * vlen - 16; i += 4) l32(samp(B, n0 + i / 4));
            else begin
                for (int i = 0; i < 4 * vlen - 16; i++) b8(wbyte(B, n0, i));
                if (counts && vlen_adj == 0 && ulen_adj == 0) begin
                    $fwrite(fd, "W %0d %0d ", B, n0);
                    for (int i = bp - (4 * vlen - 16); i < bp; i++) $fwrite(fd, "%02x", fmem[i]);
                    $fwrite(fd, "\n");
                end
            end
            end_frame(bad);
            if (counts) begin
                host_pcnt++;
                host_sent += nw;
                if (!bad) n_acc++;
            end
        end
    endtask

    // A burst: list of packet sizes; TSF advances with the packets as UHD does.
    task send_burst(input int B, input int sizes[], input bit timed, input [63:0] tsf,
                    input int skip_pcnt_before = -1);
        int n0;
        begin
            n0 = 0;
            for (int k = 0; k < sizes.size(); k++) begin
                if (k == skip_pcnt_before) host_pcnt++;
                send_pkt(B, n0, sizes[k], k == 0, k == sizes.size() - 1, timed,
                         tsf + n0 * TICK_STEP);
                n0 += sizes[k];
            end
        end
    endtask

    // ------------------------------------------------------------------
    // Host side monitor of the frames coming back
    // ------------------------------------------------------------------
    byte unsigned mbuf [0:16383];
    int  mlen = 0, n_ctl = 0, n_status = 0, n_arp_rx = 0, n_str = 0, bubbles = 0;
    int  n_ev [0:255];
    bit  in_frame = 0;
    initial for (int i = 0; i < 256; i++) n_ev[i] = 0;

`ifndef OLD_RTL
`ifdef R4_RTL
`define TTLU dut.u_ttl
`else
`define TTLU dut.g_ttl.u_ttl
`endif
    // ---- white-box monitors (values of the cycle before each edge)
    // B1: a TTL packet is never granted while an FC update (the condition
    // fc_need registers, computed here from consumed / last_rep), an adc
    // event, a sequence error or an ARP reply is due; b1_conf counts the
    // cycles where a TTL packet was ready while one of those was due (the
    // case is exercised).
    // B2: last_rep (the FC reference) only moves with a non-TTL packet.
    // R1: never more than 6 records staged.
    bit  fc_due_q = 0;
    int  b1_viol = 0, b1_conf = 0, b2_viol = 0, n_viol = 0;
    int unsigned lr_prev = 0;
    realtime ttl_grant_t [$];                       // grant time of every TTL packet, in order
    always @(posedge tx_clk) if (tx_rstn) begin
        automatic bit ev_due = !dut.ev_empty && !dut.ev_rd_busy;
        automatic bit hi_due = fc_due_q || ev_due || dut.seq_pend || dut.arp_pend;
        if (dut.ttl_take) begin
            ttl_grant_t.push_back($realtime);
            if (hi_due) begin
                b1_viol++;
                if (b1_viol <= 5) $display("ERROR TTL granted while a higher packet is due (fc %0d ev %0d seq %0d arp %0d)",
                                           fc_due_q, ev_due, dut.seq_pend, dut.arp_pend);
            end
        end
        if (dut.st_c == 3'd0 && dut.ttl_rdy && dut.en_t && hi_due) b1_conf++;
        if (dut.last_rep != lr_prev && dut.s_ttl) begin
            b2_viol++;
            if (b2_viol <= 5) $display("ERROR FC reference last_rep moved by a TTL packet");
        end
        lr_prev = dut.last_rep;
        if (`TTLU.n > 3'd6) begin
            n_viol++;
            if (n_viol <= 5) $display("ERROR %0d records staged (more than 6)", `TTLU.n);
        end
        fc_due_q <= dut.en_t && !dut.flush_busy && (dut.consumed_t != dut.last_rep) &&
                    ((dut.consumed_t - dut.last_rep >= dut.fcint_t) || dut.eob_fc);
    end
`ifndef R4_RTL
    // Untimed-start gate (timing fix): the registered ug_on_q / ug_fill_q /
    // ug_tout_q equal the combinational compares of the same cycle, except
    // in the cycle after a USTART change (ug_on_q, ug_fill_q) and the two
    // after a UTIMEOUT change (ug_tout_q). ug_gated: cycles a head was held
    // (the gate in use); ug_cfg_held: config changes while a head was held.
    int  ug_viol = 0, ug_cmp = 0, ug_gated = 0, ug_cfg_held = 0;
    logic [23:0] us_q1 = 0; logic [31:0] uo_q1 = 0, uo_q2 = 0;
    always @(posedge tx_clk) begin
        automatic bit on_c   = (dut.ustart_t != 24'd0);
        automatic bit fill_c = (dut.occ_t >= dut.ustart_t) || (dut.eob_pend != 16'd0);
        automatic bit tout_c = (dut.uto_t != 32'd0) && (dut.ug_cnt >= dut.uto_t);
        automatic bit us_chg = (dut.ustart_t != us_q1);
        automatic bit uo_chg = (dut.uto_t != uo_q1) || (uo_q1 != uo_q2);
        if (tx_rstn) begin
            if (!us_chg && (dut.ug_on_q !== on_c || dut.ug_fill_q !== fill_c)) begin
                ug_viol++;
                if (ug_viol <= 5) $display("ERROR untimed gate: registered on/fill %0d%0d, combinational %0d%0d",
                                           dut.ug_on_q, dut.ug_fill_q, on_c, fill_c);
            end
            if (!uo_chg && dut.ug_tout_q !== tout_c) begin
                ug_viol++;
                if (ug_viol <= 5) $display("ERROR untimed gate: registered timeout %0d, combinational %0d",
                                           dut.ug_tout_q, tout_c);
            end
            ug_cmp++;
            if (!dut.mv_act && dut.ug_head && on_c && !dut.meta_rd) begin
                ug_gated++;
                if (us_chg || dut.uto_t != uo_q1) ug_cfg_held++;
            end
        end
        us_q1 <= dut.ustart_t; uo_q2 <= uo_q1; uo_q1 <= dut.uto_t;
    end
    // flush_busy from flops (timing fix): it must be high in every cycle a
    // tx-written FIFO reports reset-busy (the registered copies may only
    // lag at the fall), and in every cycle fl_cnt_t is non-zero (exact)
    int  fb_viol = 0, fb_busy = 0, fb_cmp = 0;
    bit  fb_bq = 0;
    always @(posedge tx_clk) begin
        if (tx_rstn === 1'b1 && dut.fl_cnt_t !== 6'bx) begin
            automatic bit busy = dut.buf_wr_busy || dut.meta_wr_busy || dut.x_wr_busy;
            fb_cmp++;
            if (busy) fb_busy++;
            if ((busy || dut.fl_cnt_t != 6'd0) && dut.flush_busy !== 1'b1) begin
                fb_viol++;
                if (fb_viol <= 5) $display("ERROR flush_busy low with fl_cnt_t %0d, reset-busy %0d", dut.fl_cnt_t, busy);
            end
            if (dut.fb_q !== ((dut.fl_cnt_t != 6'd0) || fb_bq)) begin
                fb_viol++;
                if (fb_viol <= 5) $display("ERROR fb_q %0d != (fl_cnt_t != 0) %0d || registered reset-busy %0d",
                                           dut.fb_q, dut.fl_cnt_t != 6'd0, fb_bq);
            end
            // flush_busy is one flop per consumer group; each must
            // equal the reference fb_q || chain_busy in every cycle
            if (dut.fbw_q !== (dut.fb_q || dut.chain_busy) || dut.fbm_q !== (dut.fb_q || dut.chain_busy)
                || dut.fbs_q !== (dut.fb_q || dut.chain_busy)) begin
                fb_viol++;
                if (fb_viol <= 5) $display("ERROR flush copies w/m/s %0d%0d%0d != fb_q || chain_busy %0d",
                                           dut.fbw_q, dut.fbm_q, dut.fbs_q, dut.fb_q || dut.chain_busy);
            end
        end
        fb_bq <= dut.buf_wr_busy || dut.meta_wr_busy || dut.x_wr_busy;
    end
    // the deep play-out chain (each stage is 4 FIFO slices side by side,
    // two flops per hop, its reset-busy registered twice): every slice's
    // flags equal slice 0's in every cycle (lockstep), no slice is written
    // while full (the words in flight fit below prog_full), and flush_busy
    // is high in every cycle a stage reports reset-busy
    int  ch_viol = 0, ch_busy = 0, ch_wr = 0;
    if (CHAIN > 0) begin : g_cchk
        for (genvar k = 0; k < CHAIN; k++) begin : g_k
            for (genvar j = 0; j < 4; j++) begin : g_j
                always @(posedge tx_clk) if (tx_rstn === 1'b1) begin
                    if (j > 0 && ({dut.g_chain.g_st[k].g_sl[j].e_, dut.g_chain.g_st[k].g_sl[j].pf_,
                                   dut.g_chain.g_st[k].g_sl[j].wb_, dut.g_chain.g_st[k].g_sl[j].rb_} !==
                                  {dut.g_chain.g_st[k].g_sl[0].e_, dut.g_chain.g_st[k].g_sl[0].pf_,
                                   dut.g_chain.g_st[k].g_sl[0].wb_, dut.g_chain.g_st[k].g_sl[0].rb_})) begin
                        ch_viol++;
                        if (ch_viol <= 5) $display("ERROR chain stage %0d slice %0d out of lockstep", k, j);
                    end
                    if (dut.g_chain.g_st[k].g_sl[j].u_st.wr_en && dut.g_chain.g_st[k].g_sl[j].u_st.full) begin
                        ch_viol++;
                        if (ch_viol <= 5) $display("ERROR chain stage %0d slice %0d written while full", k, j);
                    end
                    if (j == 0 && (dut.g_chain.g_st[k].g_sl[0].wb_ || dut.g_chain.g_st[k].g_sl[0].rb_)) begin
                        ch_busy++;
                        if (dut.flush_busy !== 1'b1) begin
                            ch_viol++;
                            if (ch_viol <= 5) $display("ERROR flush_busy low while chain stage %0d is reset-busy", k);
                        end
                    end
                    if (j == 0 && dut.g_chain.g_st[k].g_sl[0].u_st.wr_en) ch_wr++;
                end
            end
        end
    end
    // the headroom below prog_full, measured. A stage reads
    // only while the next one was below prog_full a cycle ago, so words
    // already in flight still land once prog_full is up: per stage (and the
    // crossing FIFO) the most writes in one stretch of prog_full high (not
    // reset-busy) must stay below the 16 words of slack (CHAIN_D - 16)
    int  pf_run [0:16], pf_max [0:16];
    initial for (int i = 0; i <= 16; i++) begin pf_run[i] = 0; pf_max[i] = 0; end
    if (CHAIN > 0) begin : g_pfchk
        for (genvar k = 0; k < CHAIN; k++) begin : g_k
            always @(posedge tx_clk) if (tx_rstn === 1'b1) begin
                if (dut.g_chain.g_st[k].g_sl[0].pf_ && !dut.g_chain.g_st[k].g_sl[0].wb_) begin
                    if (dut.g_chain.g_st[k].g_sl[0].u_st.wr_en) pf_run[k]++;
                    if (pf_run[k] > pf_max[k]) pf_max[k] = pf_run[k];
                end else pf_run[k] = 0;
            end
        end
    end
    always @(posedge tx_clk) if (tx_rstn === 1'b1) begin      // the crossing FIFO: index 16
        if (dut.xx_pfull && !dut.x_wr_busy) begin
            if (dut.xx_wr) pf_run[16]++;
            if (pf_run[16] > pf_max[16]) pf_max[16] = pf_run[16];
        end else pf_run[16] = 0;
    end
`endif
    // R7c: a credit tick in the cycle a credit is spent (take_q) with 4
    // banked is kept (4 + 1 - 1 = 4); r7_hit counts those cycles
    int  r7_hit = 0, r7_viol = 0;
    bit  r7_pend = 0;
    always @(posedge tx_clk) begin
        #0.05;
        if (r7_pend && `TTLU.tok != 3'd4) begin
            r7_viol++;
            if (r7_viol <= 5) $display("ERROR TTL credit: a tick in the cycle of a spent credit (4 banked) was lost: %0d left", `TTLU.tok);
        end
        r7_pend = `TTLU.rstn && `TTLU.tick && `TTLU.take_q && (`TTLU.tok == 3'd4);
        if (r7_pend) r7_hit++;
    end
    // the R1 sweep: cycle numbers of the last credit tick, TTL_SEND's fall
    // (send_q) and the last grant
    int  cyc = 0, tick_cyc = -1, sq_fall_cyc = -1, take_cyc = -1;
    bit  sq_prev = 0;
    always @(posedge tx_clk) begin
        #0.1;
        cyc++;
        if (`TTLU.tick) tick_cyc = cyc;
        if (sq_prev && !`TTLU.send_q) sq_fall_cyc = cyc;
        sq_prev = `TTLU.send_q;
        if (dut.ttl_take) take_cyc = cyc;
    end
    // B3: the phase of the status sender when a destination commit reaches
    // tx_clk (dst_req rises): 0 idle, 1 sum, 2 fold, 3 beat 0, 4..7 TTL
    // beats 1..4, 8 the status packet's beat 1, 9 ARP
    int  dph [10];
    bit  dreq_prev = 0;
    initial foreach (dph[i]) dph[i] = 0;
    always @(posedge tx_clk) begin
        if (dut.dst_req_t && !dreq_prev)
            case (dut.st_c)
                3'd0, 3'd1, 3'd2, 3'd3: dph[dut.st_c]++;
                3'd4: dph[8]++;
                3'd5: dph[9]++;
                3'd6: dph[4 + dut.t_beat]++;
                default: ;
            endcase
        dreq_prev = dut.dst_req_t;
    end
    // packets granted after a commit's CTRL R[4] read 0 (and before the next
    // commit's port write) must carry that commit's destination
    realtime dw_start [$], dw_end [$];
    int      dw_which [$];
    int      dw_lo = 0, dw_checked = 0;
`endif
    // ---- TTL status packets (ttl_status_tx.v, TTL revision 2), checked here
    int  n_ttl = 0, n_ttl_recs = 0, n_ttl_d2 = 0, n_ttl_rst = 0, ttl_errs = 0;
    int  ttl_last_seq = -1;
    longint ttl_last_idx = -1, ttl_last_drops = 0;
    longint ttl_gap_sum = 0, ttl_dgap_sum = 0;      // missing indices; the drops fields' share
    int  pl_last_id = -1;                           // IP id of the player's last IPv4 packet
    int unsigned cst_prev = 0; int cst_max = 0;     // largest consumed step between status packets
    int unsigned ttl_last_cons = 0;
    function automatic longint mle(int o, int n);
        longint v = 0;
        for (int i = n - 1; i >= 0; i--) v = (v << 8) | mbuf[o + i];
        return v;
    endfunction
    function automatic void ttl_fail(string m);
        ttl_errs++; errors++;
        if (ttl_errs <= 20) $display("ERROR TTL packet %0d: %s", n_ttl, m);
    endfunction
    function automatic void ttl_pkt();
        bit [47:0] dmac; bit [31:0] dip, sum; int dport, n, seq, id;
        bit d2;
        dmac = {mbuf[0], mbuf[1], mbuf[2], mbuf[3], mbuf[4], mbuf[5]};
        dip  = {mbuf[30], mbuf[31], mbuf[32], mbuf[33]};
        dport = {mbuf[36], mbuf[37]};
        // the destination is one committed unit: never half old, half new
        d2 = (dmac == HOST_MAC2);
        if (!((dmac == HOST_MAC && dip == HOST_IP && dport == ASYNC_PORT) ||
              (dmac == HOST_MAC2 && dip == HOST_IP2 && dport == ASYNC_PORT2) ||
              (dmac == RST_MAC && dip == HOST_IP && dport == ASYNC_PORT)))
            ttl_fail($sformatf("destination %012x %08x :%0d is not one committed pair", dmac, dip, dport));
        if (d2) n_ttl_d2++;
        if (dmac == RST_MAC) n_ttl_rst++;
`ifndef OLD_RTL
        begin
            realtime g;
            int which;
            which = d2 ? 1 : (dmac == RST_MAC) ? 2 : 0;
            g = (ttl_grant_t.size() > 0) ? ttl_grant_t.pop_front() : 0;
            while (dw_lo < dw_start.size() && dw_end[dw_lo] >= 0 && g >= dw_end[dw_lo]) dw_lo++;
            if (dw_lo < dw_start.size() && g >= dw_start[dw_lo] && (dw_end[dw_lo] < 0 || g < dw_end[dw_lo])) begin
                dw_checked++;
                if (which != dw_which[dw_lo])
                    ttl_fail($sformatf("granted at %0t, after the commit of destination %0d read done, but sent to %0d",
                                       g, dw_which[dw_lo], which));
            end
        end
`endif
        if ({mbuf[6], mbuf[7], mbuf[8], mbuf[9], mbuf[10], mbuf[11]} != MY_MAC) ttl_fail("source MAC");
        if ({mbuf[12], mbuf[13]} != 16'h0800) ttl_fail("ethertype");
        if ({mbuf[14], mbuf[15], mbuf[16], mbuf[17]} != {8'h45, 8'h00, 16'd274}) ttl_fail("IPv4 version / length");
        if ({mbuf[20], mbuf[21], mbuf[22], mbuf[23]} != 32'h40004011) ttl_fail("IPv4 flags / TTL / protocol");
        if ({mbuf[26], mbuf[27], mbuf[28], mbuf[29]} != MY_IP) ttl_fail("source IP");
        sum = 0;
        for (int i = 14; i < 34; i += 2) sum += {mbuf[i], mbuf[i + 1]};
        sum = (sum & 16'hFFFF) + (sum >> 16); sum = (sum & 16'hFFFF) + (sum >> 16);
        if (sum != 16'hFFFF) ttl_fail("IPv4 checksum");
        id = {mbuf[18], mbuf[19]};
        if (pl_last_id >= 0 && id != ((pl_last_id + 1) & 16'hFFFF))
            ttl_fail($sformatf("IP id %0d after %0d (one counter with the status packets)", id, pl_last_id));
        pl_last_id = id;
        if ({mbuf[34], mbuf[35]} != SRC_PORT || {mbuf[38], mbuf[39], mbuf[40], mbuf[41]} != {16'd254, 16'd0})
            ttl_fail("UDP source port / length / checksum");
        if (mle(42, 4) != 32'h5A17A5C0 || mle(46, 4) != 32'h5A177710 || mle(58, 4) != 32'h77170000)
            ttl_fail("words 0, 1, 4");
        if (mle(62, 4) < ttl_last_cons) ttl_fail("word 5 (consumed) went back");
        ttl_last_cons = mle(62, 4);
        if (mle(66, 4) != 32'h5A17771E) ttl_fail("TTL magic");
        seq = mle(70, 4);
        if (ttl_last_seq >= 0 && seq != ttl_last_seq + 1) ttl_fail($sformatf("frame sequence %0d after %0d", seq, ttl_last_seq));
        ttl_last_seq = seq;
        if (mle(74, 4) != TTL_SESSION) ttl_fail("session");
        n = mbuf[78];
        if (n < 1 || n > 6) ttl_fail($sformatf("n = %0d", n));
        if (mbuf[79] != 8 || mle(80, 2) != TTL_BT || mbuf[82] != 2) ttl_fail("N / ticks per beat / revision");
        for (int i = 83; i < 96; i++) if (mbuf[i] != 0) ttl_fail($sformatf("header byte %0d not zero", i));
        for (int k = 0; k < 6; k++) begin
            int o = 96 + 32 * k;
            if (k >= n) begin
                for (int i = 0; i < 32; i++) if (mbuf[o + i] != 0) begin ttl_fail($sformatf("slot %0d not zero", k)); break; end
            end else begin
                longint idx = mle(o + 8, 4), dr = mle(o + 12, 4);
`ifndef INTEG
                bit [255:0] want = rec_pat(idx);
                for (int i = 0; i < 32; i++) if (mbuf[o + i] != want[8*i +: 8]) begin
                    ttl_fail($sformatf("record %0d byte %0d", idx, i)); break;
                end
                dr = 0;
`endif
                if (ttl_last_idx >= 0) begin
                    if (idx <= ttl_last_idx) ttl_fail($sformatf("record index %0d after %0d", idx, ttl_last_idx));
                    else begin
                        ttl_gap_sum += idx - ttl_last_idx - 1;
                        ttl_dgap_sum += dr - ttl_last_drops;
                    end
                end
                ttl_last_idx = idx; ttl_last_drops = dr;
                n_ttl_recs++;
            end
        end
        n_ttl++;
    endfunction
    always @(posedge tx_clk) begin
        if (in_frame && !mon_tvalid) bubbles++;
        if (mon_tvalid && mon_tready) begin
            in_frame = !mon_tlast;
            for (int b = 0; b < 64; b++) if (mon_tkeep[b]) begin mbuf[mlen] = mon_tdata[8*b +: 8]; mlen++; end
            if (mon_tlast) begin
                bit is_status, is_str, is_ttl;
                is_ttl = (mlen == 288) && {mbuf[12], mbuf[13]} == 16'h0800 && {mbuf[34], mbuf[35]} == SRC_PORT &&
                         {mbuf[49], mbuf[48], mbuf[47], mbuf[46]} == 32'h5A177710;
                is_status = (mlen == 66) && {mbuf[36], mbuf[37]} == ASYNC_PORT && {mbuf[12], mbuf[13]} == 16'h0800;
                is_str = !is_ttl && (mlen > 66) && {mbuf[12], mbuf[13]} == 16'h0800;
                if (is_ttl) $fwrite(fd, "T "); else if (is_str) $fwrite(fd, "S "); else $fwrite(fd, "C ");
                for (int i = 0; i < mlen; i++) $fwrite(fd, "%02x", mbuf[i]);
                $fwrite(fd, "\n");
                if (is_ttl) ttl_pkt();
                else if (is_str) n_str++;
                else begin
                    n_ctl++;
                    if (is_status) begin
                        if (pl_last_id >= 0 && {mbuf[18], mbuf[19]} != ((pl_last_id + 1) & 16'hFFFF)) begin
                            errors++; $display("ERROR status IP id %0d after %0d", {mbuf[18], mbuf[19]}, pl_last_id);
                        end
                        pl_last_id = {mbuf[18], mbuf[19]};
                        n_status++;
                        host_cons = {mbuf[65], mbuf[64], mbuf[63], mbuf[62]};
                        if (int'(host_cons - cst_prev) > cst_max) cst_max = host_cons - cst_prev;
                        cst_prev = host_cons;
                        n_ev[mbuf[58]]++;
                    end else if ({mbuf[12], mbuf[13]} == 16'h0806) n_arp_rx++;
                end
                mlen = 0;
            end
        end
    end
    // b1_stall (storm phase 3): the output stalls while an FC update / event
    // packet (not a TTL or ARP one: a TTL packet in the sender keeps the next
    // one from being ready) is in the sender, until the next FC update (or
    // event) is due AND a TTL packet is ready (at most 1024 cycles), then runs
    // free for 512 cycles (the FC credit flows): the sender comes back to
    // idle with both due -- the B1 priority case, made certain at every width
    // (a fixed 128-of-256 stall pattern met it at 128 bits, missed it at 256)
    bit b1_stall = 0, b1_hold = 0; int b1_hc = 0, b1_free = 0;
`ifdef OLD_RTL
    always @(posedge tx_clk) mon_tready <= ($urandom % 100) < `ifdef INTEG 70 `else 85 `endif;
`else
    always @(posedge tx_clk) begin
        automatic bit hi_due = fc_due_q || (!dut.ev_empty && !dut.ev_rd_busy) || dut.seq_pend || dut.arp_pend;
        if (!b1_stall) begin
            b1_hold <= 0; b1_hc <= 0; b1_free <= 0;
        end else if (b1_hold) begin
            b1_hc <= b1_hc + 1;
            if ((hi_due && dut.ttl_rdy) || b1_hc >= 1024) begin b1_hold <= 0; b1_free <= 512; end
        end else if (b1_free > 0) begin
            b1_free <= b1_free - 1;
        end else if (dut.st_c != 3'd0 && dut.st_c != 3'd5 && !dut.s_ttl) begin
            b1_hold <= 1; b1_hc <= 0;
        end
        mon_tready <= !b1_hold && (($urandom % 100) < `ifdef INTEG 70 `else 85 `endif);
    end
`endif

    // ------------------------------------------------------------------
    // DAC side: log non-zero beats; check the DMA pass-through
    // ------------------------------------------------------------------
    bit log_dac = 0, chk_dma = 0, chk_player = 0, rand_ready = 0;
    int dma_err = 0, dma_beats = 0;
    always @(posedge adc_clk) begin
        if (log_dac && dut.src_d && dac_tvalid && dac_tready && dac_tdata != '0)
            $fwrite(fd, "D %0d %h\n", adc_time, dac_tdata);     // %h: full width, zero-padded
        for (int w = 0; w < SLOTS; w += 4)
            dma_tdata[32*w +: 128] <= {$urandom, $urandom, $urandom, $urandom};
        dma_tvalid <= ($urandom % 4) != 0;
        dac_tready <= rand_ready ? (($urandom % 4) != 0) : 1'b1;
    end
    // the URAM buffer must never be written while full (credit exactness)
    int buf_ovf = 0;
    always @(posedge tx_clk) if (tx_rstn && dut.bw_en && dut.u_buf.full) buf_ovf++;
    always @(negedge adc_clk) begin
        if (chk_dma) begin
            dma_beats++;
            if (dac_tdata !== dma_tdata || dac_tvalid !== dma_tvalid || dma_tready !== dac_tready)
                dma_err++;
        end
        if (chk_player && (dma_tready !== 1'b1 || dac_tvalid !== 1'b1)) dma_err++;
    end

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------
    task wait_ev(input int code, input int n, input int timeout_us = 200);
        int t0;
        begin
            t0 = $time;
            while (n_ev[code] < n) begin
                @(posedge tx_clk);
                if ($time - t0 > timeout_us * 1000) begin
                    $display("ERROR timeout waiting for event 0x%0h #%0d", code, n);
                    errors++;
                    return;
                end
            end
        end
    endtask
    task quiesce(input string what);
        reg [31:0] d;
        begin
            repeat (3000) @(posedge adc_clk);
            axi_rd(8'h64, d);
            if (d !== host_sent) begin
                $display("ERROR %s: CONSUMED=%0d, host sent %0d", what, d, host_sent);
                errors++;
            end
            $fwrite(fd, "# quiesce %s consumed %0d\n", what, host_sent);
        end
    endtask
    // ---- TTL helpers
    task automatic ttl_chk(input string what, input longint got, input longint want);
        if (got != want) begin errors++; $display("ERROR TTL %s: got %0d, want %0d", what, got, want); end
        else $display("ok   TTL %s = %0d", what, got);
        $fwrite(fd, "# ttl %s got %0d want %0d\n", what, got, want);
    endtask
    task automatic ttl_chk_ge(input string what, input longint got, input longint want);
        if (got < want) begin errors++; $display("ERROR TTL %s: got %0d, want >= %0d", what, got, want); end
        else $display("ok   TTL %s = %0d (>= %0d)", what, got, want);
        $fwrite(fd, "# ttl %s got %0d want >= %0d\n", what, got, want);
    endtask
    // until no TTL packet came for `quiet` tx_clk cycles
    task automatic ttl_wait_quiet(input int quiet = 4000);
        int n0, c;
        n0 = n_ttl; c = 0;
        while (c < quiet) begin
            @(posedge tx_clk);
            if (n_ttl != n0) begin n0 = n_ttl; c = 0; end else c++;
        end
    endtask
`ifndef OLD_RTL
`ifndef INTEG
    // commit destination A (which 0) or B (1) by the port write, then wait
    // until CTRL R[4] reads 0; from then on (until the next commit's port
    // write) every packet granted must go there
    task automatic commit_dst(input bit which);
        reg [31:0] d;
        axi_wr(8'h18, which ? HOST_MAC2[31:0] : HOST_MAC[31:0]);
        axi_wr(8'h1C, which ? HOST_MAC2[47:32] : HOST_MAC[47:32]);
        axi_wr(8'h20, which ? HOST_IP2 : HOST_IP);
        if (dw_end.size() > 0 && dw_end[dw_end.size() - 1] < 0) dw_end[dw_end.size() - 1] = $realtime;
        axi_wr(8'h24, which ? ASYNC_PORT2 : ASYNC_PORT);
        d = 32'h10;
        for (int k = 0; k < 1000 && d[4]; k++) axi_rd(8'h04, d);
        if (d[4]) begin errors++; $display("ERROR destination commit busy stuck"); end
        dw_start.push_back($realtime); dw_end.push_back(-1); dw_which.push_back(which);
    endtask
`endif
`endif
`ifdef INTEG
    task automatic str_wr(input [7:0] a, input [31:0] d); axsel = 1; axi_wr(a, d); axsel = 0; endtask
    task automatic str_rd(input [7:0] a, output [31:0] d); axsel = 1; axi_rd(a, d); axsel = 0; endtask
    // the loss identity over a phase: TTL_EVENTS = records received +
    // TTL_DROPS (the FIFO full) + TTL_DISCARDED (TTL_SEND 0)
    longint s_ev, s_dr, s_disc, s_rx, s_gap, s_dgap;
    task automatic ttl_snap();
        reg [31:0] d;
        str_rd(8'hAC, d); s_ev = d; str_rd(8'hB0, d); s_dr = d; axi_rd(8'h8C, d); s_disc = d;
        s_rx = n_ttl_recs; s_gap = ttl_gap_sum; s_dgap = ttl_dgap_sum;
    endtask
    task automatic ttl_identity(input string what, input bit discards, input bit gaps,
                                output longint disc);
        reg [31:0] d; longint ev, dr, rx;
        str_rd(8'hAC, d); ev = d - s_ev; str_rd(8'hB0, d); dr = d - s_dr;
        axi_rd(8'h8C, d); disc = d - s_disc;
        rx = n_ttl_recs - s_rx;
        $display("     %s: %0d events, %0d received in TTL status packets, %0d dropped (FIFO full), %0d discarded",
                 what, ev, rx, dr, disc);
        ttl_chk_ge({what, ": records received"}, rx, 1);
        ttl_chk({what, ": events = received + dropped + discarded"}, ev, rx + dr + disc);
        if (!discards) ttl_chk({what, ": nothing discarded"}, disc, 0);
        if (gaps) ttl_chk({what, ": index gaps = the drops fields' increase + discards"},
                          ttl_gap_sum - s_gap, (ttl_dgap_sum - s_dgap) + disc);
    endtask
`endif
`ifndef OLD_RTL
`ifndef INTEG
    // FC wait: from the cycle a flow-control update is due (the condition
    // fc_need registers) to its grant; a TTL packet's time in the sender
    int fcw_cur = -1, fcw_max = 0, tpk_cyc = 0, tpk_max = 0;
    always @(posedge tx_clk) if (tx_rstn) begin
        automatic bit need = dut.en_t && !dut.flush_busy && (dut.consumed_t != dut.last_rep) &&
                             ((dut.consumed_t - dut.last_rep >= dut.fcint_t) || dut.eob_fc);
        if (need) begin
            fcw_cur = (fcw_cur < 0) ? 0 : fcw_cur + 1;
            if (fcw_cur > fcw_max) fcw_max = fcw_cur;
        end else fcw_cur = -1;
        if (dut.st_c != 3'd0 && dut.s_ttl) begin
            tpk_cyc++;
            if (tpk_cyc > tpk_max) tpk_max = tpk_cyc;
        end else tpk_cyc = 0;
    end
`endif
`endif
    task log_burst(input int B, input int sizes[], input bit timed, input [63:0] tsf,
                   input bit late, input bit und);
        int n;
        begin
            n = 0;
            foreach (sizes[k]) n += sizes[k];
            $fwrite(fd, "# burst %0d n %0d timed %0d tsf %0d late %0d und %0d now %0d\n",
                    B, n, timed, tsf, late, und, adc_time);
        end
    endtask

    initial begin
        #8ms;
        $display("ERROR global timeout");
        $fatal(1, "timeout");
    end

    // ------------------------------------------------------------------
    // Test sequence
    // ------------------------------------------------------------------
    reg [31:0] rd;
    reg [63:0] t0;
    int sz[];
    int room, c0, wbig, fsz;
    int npark, cpark, lo, hi, nsweep;
    // every chain stage, its hops and the crossing FIFO empty (the flush sweep)
    function automatic bit sweep_empty();
        return dut.chain_empty === 1'b1 && dut.xq_empty === 1'b1;
    endfunction
    int n_mal = 2;
    initial begin
        fd = $fopen("player.log", "w");
        $fwrite(fd, "# tick_step %0d\n", TICK_STEP);
        $fwrite(fd, "# width %0d\n", M_WIDTH);
        $fwrite(fd, "# fmt %0d streamer_fmt %0d\n", FMT, SFMT);
        repeat (20) @(posedge axi_clk);
        adc_rstn = 1; axi_rstn = 1;          // tx_clk not running, tx_aresetn low
        repeat (50) @(posedge axi_clk);

        // ---- register defaults
        expect_rd(8'h00, 32'h5A503031, "ID");
        expect_rd(8'h08, 32'h43323136, "MY_MAC_LO default");
        expect_rd(8'h0C, 32'h0000025A, "MY_MAC_HI default");
        expect_rd(8'h10, 32'hC0A80502, "MY_IP default");
        expect_rd(8'h14, 49900, "TX_PORT default");
        expect_rd(8'h24, 49826, "ASYNC_PORT default");
        expect_rd(8'h28, 49801, "SRC_PORT default");
        expect_rd(8'h2C, TXBW / 8, "FC_INTERVAL default");
        expect_rd(8'h30, CREDIT, "TX_BUF_WORDS");
        expect_rd(8'h34, 32'h5A170000, "SID default");

        axi_wr(8'h08, MY_MAC[31:0]); axi_wr(8'h0C, MY_MAC[47:32]);
        axi_wr(8'h10, MY_IP);
        axi_wr(8'h18, HOST_MAC[31:0]); axi_wr(8'h1C, HOST_MAC[47:32]);
        axi_wr(8'h20, HOST_IP);
`ifndef INTEG
        axi_wr(8'h24, ASYNC_PORT);           // commits MAC, IP and port as one unit
`endif
        axi_wr(8'h2C, FCI);
        axi_wr(8'h34, SID);
        if (FMT != 0) begin
            axi_wr(8'h74, FMT);
            expect_rd(8'h74, FMT, "FMT readback");
        end
        $fwrite(fd, "# cfg credit %0d fci %0d\n", CREDIT, FCI);

        // ---- DMA pass-through (dac_src = 0), DAC tready toggling, while the
        // CMAC user clock is still stopped: must not depend on tx_clk at all.
        axi_wr(8'h04, 32'h1);
        repeat (50) @(posedge adc_clk);
        rand_ready = 1; chk_dma = 1;
        repeat (500) @(posedge adc_clk);
        chk_dma = 0; rand_ready = 0;
        repeat (4) @(posedge adc_clk);
        $display("DMA pass-through (tx_clk stopped): %0d beats, %0d mismatches", dma_beats, dma_err);
        axi_wr(8'h04, 32'h3);                // player selected, still no tx_clk: zeros
        repeat (50) @(posedge adc_clk);
        chk_player = 1; log_dac = 1;
        repeat (300) @(posedge adc_clk);
        chk_player = 0;
        axi_wr(8'h04, 32'h1);
        // ---- now the CMAC comes up: clock first, reset released later
        tx_run = 1;
        repeat (200) @(posedge tx_clk);
        tx_rstn = 1;
        repeat (200) @(posedge tx_clk);
        $fwrite(fd, "# tx_clk started\n");

`ifdef INTEG
        // ================= TTL events in the status packet (INTEG: the
        // streamer's TTL inputs -> m_axis_ttl -> the player). No TX or RX
        // stream exists in these phases.
        begin
            reg [31:0] d; longint disc; int d2a, d2b;
            // ---- delivery with no stream ever set up: the player enabled
            // (bring-up), the subscribe sequence (destination commit by
            // the ASYNC_PORT write, session, TTL_SEND), events from the test
            // generator. TTL_GAP writes below the floor read the floor (640).
            $fwrite(fd, "# phase ttl_nostream\n");
            axi_wr(8'h24, ASYNC_PORT); axi_wr(8'h04, 32'h1);
            axsel = 1; axi_wr(8'hCC, TTL_SESSION); axi_wr(8'hC8, 64);
            axi_rd(8'hC8, d); axsel = 0; ttl_chk("TTL_GAP 64 reads the floor", d, 640); axsel = 1;
            axi_wr(8'h98, 32'h1); axi_wr(8'hA4, 20); axsel = 0;
            ttl_snap();
            str_wr(8'hC4, TTL_SEND_ON);
            repeat (20) @(posedge axi_clk);
            str_wr(8'hA0, 32'h1);
            repeat (20000) @(posedge tx_clk);
            str_wr(8'hA0, 32'h0);
            ttl_wait_quiet();
            ttl_identity("no stream", 0, 1, disc);
            // the test generator toggles every 20 beats: ~94 events in the
            // window at the 512-bit beat's converter clock, ~470 at 128
            ttl_chk_ge("no stream: records delivered as TTL status packets", n_ttl_recs - s_rx, 50);

            // ---- a storm (an event every 2 beats, TTL_GAP at its floor) through
            // stream_stop_tx (the TX flush, player enabled) and
            // stream_setup_tx (flush, the same destination committed,
            // enable | clear): nothing lost, nothing unaccounted
            $fwrite(fd, "# phase ttl_flush\n");
            str_wr(8'hC8, 8);
            ttl_snap();
            str_wr(8'hA4, 1); str_wr(8'hA0, 32'h1);
            for (int k = 0; k < 4; k++) begin
                repeat (1500) @(posedge tx_clk);
                axi_wr(8'h04, 32'h1 | 32'h8);
            end
            axi_wr(8'h04, 32'h1 | 32'h8);
            axi_wr(8'h18, HOST_MAC[31:0]); axi_wr(8'h1C, HOST_MAC[47:32]);
            axi_wr(8'h20, HOST_IP); axi_wr(8'h24, ASYNC_PORT);
            axi_wr(8'h04, 32'h1 | 32'h4); axi_wr(8'h04, 32'h1);
            repeat (1500) @(posedge tx_clk);
            str_wr(8'hA0, 32'h0);
            ttl_wait_quiet();
            ttl_identity("flush / stop / setup during a storm", 0, 1, disc);

            // ---- a destination change during a storm: MAC and IP written,
            // nothing changes until the port write commits the three; then
            // back. Every packet's header is one committed pair (ttl_pkt).
            $fwrite(fd, "# phase ttl_dest\n");
            str_wr(8'hC8, 64);
            ttl_snap(); d2a = n_ttl_d2;
            str_wr(8'hA4, 4); str_wr(8'hA0, 32'h1);
            repeat (3000) @(posedge tx_clk);
            axi_wr(8'h18, HOST_MAC2[31:0]); axi_wr(8'h1C, HOST_MAC2[47:32]); axi_wr(8'h20, HOST_IP2);
            repeat (3000) @(posedge tx_clk);
            ttl_chk("dest: MAC / IP written, not committed: nothing to the new one", n_ttl_d2 - d2a, 0);
            axi_wr(8'h24, ASYNC_PORT2);
            repeat (4000) @(posedge tx_clk);
            d2b = n_ttl_d2;
            ttl_chk_ge("dest: packets to the new destination after the commit", d2b - d2a, 5);
            axi_wr(8'h18, HOST_MAC[31:0]); axi_wr(8'h1C, HOST_MAC[47:32]); axi_wr(8'h20, HOST_IP);
            axi_wr(8'h24, ASYNC_PORT);
            repeat (2000) @(posedge tx_clk);
            d = n_ttl;
            repeat (3000) @(posedge tx_clk);
            ttl_chk("dest: back to the first destination", n_ttl_d2 - d2b <= 2 && n_ttl > d, 1);
            str_wr(8'hA0, 32'h0);
            ttl_wait_quiet();
            ttl_identity("destination change during a storm", 0, 1, disc);

            // ---- the release with records staged: one credit per 65535
            // cycles, so after the banked ones records stage (6) and queue in
            // the FIFO; TTL_SEND 0 discards them all, counted exactly
            $fwrite(fd, "# phase ttl_release\n");
            str_wr(8'hC8, 16'hFFFF);
            ttl_snap();
            str_wr(8'hA4, 50); str_wr(8'hA0, 32'h1);
            repeat (6000) @(posedge tx_clk);
            str_wr(8'hC4, TTL_SEND_OFF);
            d = 32'h80000000;
            for (int k = 0; k < 100 && d[31]; k++) str_rd(8'hC4, d);
            ttl_chk("release: TTL_SEND crossing done", d[31], 0);
            repeat (1000) @(posedge tx_clk);
            str_wr(8'hA0, 32'h0);
            repeat (3000) @(posedge tx_clk);
            ttl_identity("release with records staged", 1, 0, disc);
            ttl_chk_ge("release: records discarded (staged + queued)", disc, 7);
            str_wr(8'hC8, 1024);
            $display("     TTL (INTEG): %0d packets, %0d records, %0d to the second destination",
                     n_ttl, n_ttl_recs, n_ttl_d2);
        end
`endif
`ifdef INTEG
        // ---- streamer: continuous test pattern, 64-sample packets
        axsel = 1;
        axi_wr(8'h30, 32'hddeeff01); axi_wr(8'h34, 32'h0000aabb);
        axi_wr(8'h38, 32'h5c6d7e8f); axi_wr(8'h3C, 32'h00001a2b);
        axi_wr(8'h40, 32'hC0A80502); axi_wr(8'h44, 32'hC0A80501);
        axi_wr(8'h48, 49800); axi_wr(8'h4C, 49810); axi_wr(8'h50, 3);
        if (SFMT != 0) axi_wr(8'h78, SFMT);
        axi_wr(8'h54, 64); axi_wr(8'h58, 32'h5A160000);
        axi_wr(8'h04, 32'h3);
        axi_wr(8'h08, 32'h101);
        axsel = 0;
        axi_wr(8'h04, 32'h3 | 32'h8);
        repeat (400) @(posedge adc_clk);
        $fwrite(fd, "# phase integ\n");
        for (int k = 0; k < 3; k++) begin
            arp_req(48'hFFFFFFFFFFFF, HOST_MAC, HOST_IP, MY_IP, 0);
            repeat (300) @(posedge tx_clk);
        end
        sz = '{256, 512, 256, 1024};
        send_burst(1, sz, 0, 0);
        wait_ev(1, 1);
        arp_req(MY_MAC, HOST_MAC, HOST_IP, MY_IP, 0);
        repeat (3000) @(posedge adc_clk);
        axsel = 1; axi_wr(8'h08, 32'h100); axsel = 0;     // stop the streamer
        repeat (3000) @(posedge adc_clk);
        $fwrite(fd, "# integ arp %0d status %0d streamer %0d bubbles %0d\n",
                n_arp_rx, n_status, n_str, bubbles);
        $display("INTEG: ARP=%0d STATUS=%0d STREAMER_FRAMES=%0d BUBBLES=%0d",
                 n_arp_rx, n_status, n_str, bubbles);
        if (bubbles != 0) begin $display("ERROR bubbles inside frames"); errors++; end
        if (n_arp_rx != 4 || n_ev[1] != 1 || n_str < 100) begin
            $display("ERROR integ counts"); errors++;
        end
`else
`ifndef OLD_RTL
        // ---- TTL delivery with no stream ever set up: the player enabled
        // (bring-up), the destination committed; records from the source
        $fwrite(fd, "# phase ttl_nostream\n");
        src_send = 1; src_gap = 64; src_rate = 30;
        fork
            wait (src_k >= 120);
            begin repeat (100000) @(posedge tx_clk); $display("ERROR TTL source stuck"); errors++; end
        join_any
        disable fork;
        src_rate = 0; wait (!src_tvalid);
        ttl_wait_quiet();
        ttl_chk("no stream: records delivered as TTL status packets", n_ttl_recs, src_k);
        ttl_chk("no stream: index gaps", ttl_gap_sum, 0);
        expect_rd(8'h88, n_ttl, "TTL_PKTS");
        expect_rd(8'h8C, 0, "TTL_DISCARDED");
`endif
        // ---- player on (stream_setup_tx: enable, dac_src, flush)
        axi_wr(8'h04, 32'h3 | 32'h8);
        expect_rd(8'h04, 32'h3, "CTRL readback");
        repeat (400) @(posedge adc_clk);
        chk_player = 1; log_dac = 1;

        // ---- ARP
        $fwrite(fd, "# phase arp\n");
        arp_req(48'hFFFFFFFFFFFF, HOST_MAC, HOST_IP, MY_IP, 0);               // reply
        arp_req(48'hFFFFFFFFFFFF, HOST_MAC, HOST_IP, 32'hC0A80509, 0);        // not ours
        arp_req(48'hFFFFFFFFFFFF, HOST_MAC, HOST_IP, MY_IP, 1);               // bad FCS
        arp_req(48'h02_00_00_00_00_99, HOST_MAC, HOST_IP, MY_IP, 0);          // other MAC
        repeat (300) @(posedge tx_clk);
        arp_req(MY_MAC, 48'h0a_0b_0c_0d_0e_0f, 32'hC0A80577, MY_IP, 0);       // unicast, reply
        repeat (500) @(posedge tx_clk);
        $fwrite(fd, "# arp_expect %012x %08x\n", HOST_MAC, HOST_IP);
        $fwrite(fd, "# arp_expect %012x %08x\n", 48'h0a_0b_0c_0d_0e_0f, 32'hC0A80577);

        // ---- 1: timed burst, larger than the credit (flow control while playing).
        // Every packet carries the timed bit; only the first may be honoured.
        $fwrite(fd, "# phase timed\n");
        case (FMT)
            0: sz = '{2048, 1024, 512, 2048, 256, 2048};
            1: sz = '{4096, 1024, 512, 2048, 256, 4096};
            2: sz = '{2688, 1024, 512, 2048, 256, 2688};
            default: sz = '{1024, 1016, 520, 1024, 8, 1000};   // odd-word packets
        endcase
        t0 = adc_time + 64'd3002 * TICK_STEP * K;
        log_burst(1, sz, 1, t0, 0, 0);
        send_burst(1, sz, 1, t0);
        wait_ev(1, 1);
        quiesce("timed");

        // ---- 2: untimed burst
        $fwrite(fd, "# phase untimed\n");
        if (FMT == 3) sz = '{512, 512, 504};     // ends on half a group: padded
        else          sz = '{512, 512, 512};
        t0 = MAXR ? adc_time + 64'd3002 * TICK_STEP * K : 0;   // MAXR: see burst 6
        log_burst(2, sz, MAXR, t0, 0, 0);
        send_burst(2, sz, MAXR, t0);
        wait_ev(1, 2);
        quiesce("untimed");

        // ---- 3: late burst -> TIME_ERROR, plays at once
        $fwrite(fd, "# phase late\n");
        // A late burst plays from its first packet's arrival, so the second
        // must arrive while the first plays. With MAXR (a group per cycle) a
        // 256-slot first packet plays in 16 converter cycles, about as long
        // as the second takes to arrive: sc12 at FAST 512 fell 1..3 cycles
        // short or not, by clock phase. There the first packet is 512 slots
        // (16 cycles more).
        if (MAXR) sz = '{512, 256};
        else      sz = '{256, 256};
        t0 = adc_time - 64'd401 * TICK_STEP * K;
        log_burst(3, sz, 1, t0, 1, 0);
        send_burst(3, sz, 1, t0);
        wait_ev(1, 3);
        quiesce("late");

        // ---- 4: starvation mid-burst -> UNDERFLOW once, zeros, resume, ACK
        $fwrite(fd, "# phase starve\n");
        // The play-out resumes as the third packet arrives, so the fourth
        // must arrive while the third plays: with MAXR the third is 512
        // slots (see burst 3).
        c0 = MAXR ? 512 : 256;
        sz = '{256, 256, c0, 256};
        t0 = adc_time + 64'd2000 * TICK_STEP * K;
        log_burst(4, sz, 1, t0, 0, 1);
        send_pkt(4, 0,   256, 1, 0, 1, t0);
        send_pkt(4, 256, 256, 0, 0, 1, t0 + 256 * TICK_STEP);
        wait_ev(2, 1);
        repeat (200) @(posedge adc_clk);
        send_pkt(4, 512, c0, 0, 0, 1, t0 + 512 * TICK_STEP);
        send_pkt(4, 512 + c0, 256, 0, 1, 1, t0 + (512 + c0) * TICK_STEP);
        wait_ev(1, 4);
        quiesce("starve");

        // ---- 5: packet-count gap -> SEQ_ERROR, burst still plays
        $fwrite(fd, "# phase seq\n");
        sz = '{256, 256, 256};
        t0 = MAXR ? adc_time + 64'd3002 * TICK_STEP * K : 0;   // MAXR: see burst 6
        log_burst(5, sz, MAXR, t0, 0, 0);
        send_burst(5, sz, MAXR, t0, 1);
        wait_ev(1, 5);
        wait_ev(4, 1);
        quiesce("seq");

        // ---- 6: bad FCS inside a burst: discarded (but consumed), the
        // retransmission with the same packet count is no sequence error.
        $fwrite(fd, "# phase badfcs\n");
        // An untimed burst plays from its first packet on, so that packet must
        // outlast the bad one plus its retransmission, and the bad packet's
        // credit only returns once the mover reaches it: at fc32 (twice the
        // sc16 bytes) the later packets are 256 slots.
        // With FAST (a group per cycle) no link can deliver a packet and its
        // retransmission while one small packet plays: there bursts 6 and 8
        // are timed, so they start from a pre-filled buffer.
        c0 = (FMT == 3) ? 256 : 512;
        sz = '{512, c0, c0};
        t0 = MAXR ? adc_time + 64'd3002 * TICK_STEP * K : 0;
        log_burst(6, sz, MAXR, t0, 0, 0);
        send_pkt(6, 0, 512, 1, 0, MAXR, t0);
        send_pkt(99, 512, c0, 0, 0, MAXR, t0 + 512 * TICK_STEP, 1);   // bad FCS: counts=1 advances pcnt and sent
        host_pcnt--;                                 // the retransmission reuses the count
        send_pkt(6, 512, c0, 0, 0, MAXR, t0 + 512 * TICK_STEP);
        send_pkt(6, 512 + c0, c0, 0, 1, MAXR, t0 + (512 + c0) * TICK_STEP);
        wait_ev(1, 6);
        quiesce("badfcs");

        // ---- malformed / not for us: nothing plays, no seq tracking
        $fwrite(fd, "# phase malformed\n");
        // 24 payload words (not whole 64-byte words)
        send_pkt(98, 0, GS, 1, 1, 0, 0, 0, 1, 24 - GS * BPS / 4, 0, TX_PORT, MY_MAC, MY_IP, 0);
        send_pkt(98, 0, 64, 1, 1, 0, 0, 0, 1, 0, 4, TX_PORT, MY_MAC, MY_IP, 0);       // UDP length off
        host_sent += 1 + BPS;     // rejected for us: credited as floor((vlen-4)/16) = 1 and 64 slots
        if (FMT == 2) begin       // sc12: one word is not a whole 3-word unit
            send_pkt(98, 0, GS, 1, 1, 0, 0, 0, 1, 16 - GS * BPS / 4, 0, TX_PORT, MY_MAC, MY_IP, 0);
            host_sent += 1;
            n_mal++;
        end
        send_pkt(98, 0, 64, 1, 1, 0, 0, 0, 1, 0, 0, 16'd49901, MY_MAC, MY_IP, 0);     // other port
        send_pkt(98, 0, 64, 1, 1, 0, 0, 0, 1, 0, 0, TX_PORT, 48'h020000000099, MY_IP, 0); // other MAC
        send_pkt(98, 0, 64, 1, 1, 0, 0, 0, 1, 0, 0, TX_PORT, MY_MAC, 32'hC0A80509, 0); // other IP
        repeat (2000) @(posedge tx_clk);
        expect_rd(8'h6C, n_mal, "udp_malformed");

        // ---- 7: overflow. A far-future timed burst parks the data; fill the
        // credit exactly (no drop), then one packet more (dropped whole).
        $fwrite(fd, "# phase overflow\n");
        t0 = adc_time + 64'd50000000 * TICK_STEP * K;
        $fwrite(fd, "# burst 7 flushed\n");
        // park enough to fill the crossing FIFO and the deep play-out chain
        // behind the URAM, so consumed stops moving, plus half the credit,
        // which then waits in the URAM. In consumed (wire) words: a chain /
        // crossing word is one wire word, but TWO for fc32 (the converter
        // pairs two fc32 words into one sc16 word). A FIFO fills to its
        // prog_full (depth - 16) plus the few words in flight, not to its
        // depth: its upstream reads only while it is below prog_full. The
        // park is credit-paced (fc = 1: send_pkt waits for the status
        // packets' consumed, as a host does) and consumed is read only once
        // it has stopped moving. Previously the park went out without
        // flow control and consumed was read after a fixed 2000 cycles; at
        // the shipped geometry (TXBW 32768, CHAIN 8 x 4096: the chain takes
        // ~32 k words, ~64 k at fc32) the chain was still filling then, the
        // rest was counted as overflow room (TB_ERRORS 4), and at fc32 the
        // unpaced park outran the frame memory (frames overwritten before
        // they were sent); fc32 at 8 x 64 read consumed early too
        axi_rd(8'h64, rd); cpark = rd;
        if (cpark != host_sent) begin
            $display("ERROR overflow: consumed %0d before the park, sent %0d (not drained)", cpark, host_sent);
            errors++;
        end
        npark = (WPC * (XD + CHAIN * (CHAIN_D - 16)) + CREDIT / 2 + 256 * BPS / 64 - 1) / (256 * BPS / 64);
        if (npark < ((FMT == 0) ? 4 : 8)) npark = (FMT == 0) ? 4 : 8;
        send_pkt(7, 0,  256, 1, 0, 1, t0, 0, 1);
        for (int k = 1; k < npark; k++) send_pkt(7, 256 * k, 256, 0, 0, 1, t0, 0, 1);
        while (fq.size() != 0 || cur_b >= 0) @(posedge tx_clk);
        // consumed steady: the same over 2000 tx_clk cycles (one word moves
        // per cycle while there is room), with words left in the URAM
        c0 = -1;
        for (int i = 0; i < 200; i++) begin
            repeat (2000) @(posedge tx_clk);
            axi_rd(8'h64, rd);
            if (rd == c0) break;
            c0 = rd;
        end
        if (rd != c0) begin $display("ERROR overflow: consumed never steady (%0d)", rd); errors++; end
        if (host_sent - c0 < 256 * BPS / 64) begin
            $display("ERROR overflow: the park left %0d words in the URAM (the chain not filled)", host_sent - c0);
            errors++;
        end
        // what the chain and the crossing FIFO took, from the geometry:
        // between every FIFO at prog_full and every FIFO full (+ the hops'
        // flops, the converter, the play-out engine's head: 64 words)
        lo = WPC * (CHAIN * (CHAIN_D - 16) + XD - 16);
        hi = WPC * (CHAIN * CHAIN_D + XD) + 64;
        $display("overflow: the chain + crossing took %0d words while parked (geometry: %0d..%0d)",
                 c0 - cpark, lo, hi);
        if (c0 - cpark < lo || c0 - cpark > hi) begin
            $display("ERROR overflow: parked %0d words outside %0d..%0d", c0 - cpark, lo, hi);
            errors++;
        end
        room = CREDIT - (host_sent - c0);
        $display("overflow: consumed %0d, sent %0d, room %0d words", c0, host_sent, room);
        fsz = (TXBW > 256) ? MAXS : 256;             // fill packet, slots
        wbig = fsz * BPS / 64;                       // ... and words
        for (int k = 0; room >= wbig; k++) begin
            send_pkt(7, 1024 + fsz * k, fsz, 0, 0, 1, t0, 0, 0);
            room -= wbig;
        end
        // the rest in one packet of whole units (exact for every format but sc12)
        if (room >= GW) send_pkt(7, 5000, (room / GW) * GS, 0, 0, 1, t0, 0, 0);
        while (fq.size() != 0 || cur_b >= 0) @(posedge tx_clk);          // a large TXBW takes a while to send
        repeat (2000) @(posedge tx_clk);
        expect_rd(8'h50, 0, "overflow before full");
        expect_rd(8'h64, c0, "consumed while parked");
        send_pkt(7, 6000, GS, 0, 0, 1, t0, 0, 0, 0, 0, TX_PORT, MY_MAC, MY_IP, 0);
        host_pcnt++;                                 // sent, will be dropped...
        host_sent += GW;                             // ...and credited back at once
        while (fq.size() != 0 || cur_b >= 0) @(posedge tx_clk);
        repeat (2000) @(posedge tx_clk);
        expect_rd(8'h50, 1, "overflow after full");
        expect_rd(8'h68, 32'h1, "status: playing (waiting), not empty");
        // stream_stop_tx / stream_setup_tx: flush
        $fwrite(fd, "# flush\n");
        axi_wr(8'h04, 32'h3 | 32'h8);
        repeat (1000) @(posedge adc_clk);
        expect_rd(8'h64, host_sent, "consumed after flush (monotonic: all sent words)");
        expect_rd(8'h68, 32'h2, "status after flush: idle, empty");
        // the flush swept across every hop phase. One parked
        // packet (timed far ahead, burst 7: never played); the flush lands
        // ph tx_clk cycles after its first word left the mover, ph from 0 to
        // past the time its last word needs to cross every stage (each hop:
        // a FIFO's first-word fall-through + two flops). After each: idle and
        // empty, consumed = every word sent, every stage and the crossing
        // FIFO empty, and burst 8 below plays clean (no word left behind)
        nsweep = 16 * WPC + 8 * (CHAIN + 1) + 24;
        for (int ph = 0; ph < nsweep; ph++) begin
            send_pkt(7, 8192 + 256 * ph, 256, 1, 1, 1, t0, 0, 0);
            @(posedge tx_clk iff dut.x_wr);
            repeat (ph) @(posedge tx_clk);
            $fwrite(fd, "# flush\n");               // (the checker: consumed steps at a flush)
            axi_wr(8'h04, 32'h3 | 32'h8);
            rd = 0;
            for (int i = 0; i < 100 && rd != 32'h2; i++) begin
                repeat (50) @(posedge adc_clk);
                axi_rd(8'h68, rd);
            end
            // the flush is over only when its adc-side window (fl_cnt_d, 255
            // adc_clk) and flush_busy have ended. Status reads idle / empty
            // and flush_busy falls (~245 ns after the write here) well before
            // the adc window ends (~890 ns). A packet accepted in between
            // crosses; sc16 / fc32 hold it until the window ends, but sc8 /
            // sc12 pop it through the expander's prefetch (pf_load is not
            // gated by the window, pf_v is held 0) and lose it whole, with no
            // event (known behaviour of the RTL, kept). A host
            // sends only after the stream_setup_tx / stream_stop_tx reply, so
            // the bench waits too. (Without this wait sc8 / sc12 burst 8
            // below arrived inside the last window: TB_ERRORS 5.)
            for (int i = 0; i < 4000 && (dut.fl_cnt_d != 8'd0 || dut.flush_busy !== 1'b0); i++)
                @(posedge adc_clk);
            if (dut.fl_cnt_d != 8'd0 || dut.flush_busy !== 1'b0) begin
                $display("ERROR flush at hop phase %0d: the flush window never ended", ph);
                errors++;
            end
            axi_rd(8'h68, rd);
            axi_rd(8'h64, c0);
            if (rd != 32'h2 || c0 != host_sent || !sweep_empty()) begin
                $display("ERROR flush at hop phase %0d: status %0d, consumed %0d of %0d sent, chain+crossing empty %0d",
                         ph, rd, c0, host_sent, sweep_empty());
                errors++;
            end
        end
        $display("flush sweep: %0d hop phases (packet of %0d words)", nsweep, 256 * BPS / 64);

        // ---- 8: normal burst after the flush
        $fwrite(fd, "# phase postflush\n");
        if (FMT == 3) sz = '{1024, 512};         // same reason as burst 6
        else          sz = '{512, 1024};
        t0 = MAXR ? adc_time + 64'd3002 * TICK_STEP * K : 0;
        log_burst(8, sz, MAXR, t0, 0, 0);
        send_burst(8, sz, MAXR, t0);
        wait_ev(1, 7);
        quiesce("postflush");

        // ---- 9-11: untimed-start gate (USTART / UTIMEOUT, off until now)
        // c0 slots per packet: 3 packets fit the 240-word credit in every
        // format (sc12: 48-word packets, whole 3-word units)
        c0 = (FMT == 3) ? 512 : 1024;
        // 9: released by the EOB packet. Pauses between the packets are far
        // longer than a packet plays: without the gate this underflows;
        // held whole, it plays back to back.
        $fwrite(fd, "# phase gate_eob\n");
        axi_wr(8'h78, 32'hFFFFFF);
        axi_wr(8'h7C, 32'd0);
        expect_rd(8'h78, 32'hFFFFFF, "USTART readback");
        sz = '{c0, c0, 512};
        log_burst(9, sz, 0, 0, 0, 0);
        send_pkt(9, 0, c0, 1, 0, 0, 0);
        repeat (3000) @(posedge tx_clk);
        expect_rd(8'h68, 32'h0, "gate: the first packet is held (not playing, not empty)");
        // a USTART / UTIMEOUT write while the head is held (the registered
        // gate takes it a cycle or two late; still above the occupancy)
        axi_wr(8'h78, 32'hFFFFF0);
        axi_wr(8'h7C, 32'd1000000);
        axi_wr(8'h7C, 32'd0);
        send_pkt(9, c0, c0, 0, 0, 0, 0);
        repeat (3000) @(posedge tx_clk);
        expect_rd(8'h68, 32'h0, "gate: two packets held");
        send_pkt(9, 2 * c0, 512, 0, 1, 0, 0);
        wait_ev(1, 8);
        quiesce("gate_eob");

        // 10: released by the threshold, before the EOB packet is sent
        $fwrite(fd, "# phase gate_threshold\n");
        axi_wr(8'h78, 3 * c0 * BPS / 64);
        sz = '{c0, c0, c0, 512};
        log_burst(10, sz, 0, 0, 0, 0);
        send_pkt(10, 0, c0, 1, 0, 0, 0);
        send_pkt(10, c0, c0, 0, 0, 0, 0);
        while (fq.size() != 0 || cur_b >= 0) @(posedge tx_clk);
        repeat (300) @(posedge tx_clk);
        expect_rd(8'h68, 32'h0, "gate: below the threshold, held");
        send_pkt(10, 2 * c0, c0, 0, 0, 0, 0);
        while (fq.size() != 0 || cur_b >= 0) @(posedge tx_clk);
        // released by the threshold: playing before the EOB packet is sent
        // (the playing bit crosses from adc_clk, slow at the wide beats)
        rd = 0;
        for (int k = 0; k < 400 && rd[0] !== 1'b1; k++) begin
            repeat (10) @(posedge tx_clk);
            axi_rd(8'h68, rd);
        end
        if (rd[0] !== 1'b1) begin
            $display("ERROR gate: threshold reached, not playing (status %0h)", rd);
            errors++;
        end
        send_pkt(10, 3 * c0, 512, 0, 1, 0, 0);
        wait_ev(1, 9);
        quiesce("gate_threshold");

        // 11: released by the timeout: one packet and no EOB plays after
        // UTIMEOUT cycles, then underflows (the EOB packet comes later)
        $fwrite(fd, "# phase gate_timeout\n");
        axi_wr(8'h78, 32'hFFFFFF);
        axi_wr(8'h7C, 32'd2000);
        sz = '{512, 512};
        log_burst(11, sz, 0, 0, 0, 1);
        send_pkt(11, 0, 512, 1, 0, 0, 0);
        repeat (1000) @(posedge tx_clk);
        expect_rd(8'h68, 32'h0, "gate: held before its timeout");
        wait_ev(2, 2);
        repeat (200) @(posedge adc_clk);
        send_pkt(11, 512, 512, 0, 1, 0, 0);
        wait_ev(1, 10);
        quiesce("gate_timeout");
        expect_rd(8'h80, 3, "UGATED");
        expect_rd(8'h84, 1, "UTIMEOUTS");
        axi_wr(8'h78, 32'd0);                        // gate off again

`ifndef OLD_RTL
`ifndef R4_RTL
        begin
            $display("untimed gate: %0d cycles compared, %0d held, %0d config writes while held",
                     ug_cmp, ug_gated, ug_cfg_held);
            if (ug_viol != 0) begin
                $display("ERROR untimed gate: registered form differs from the combinational one in %0d cycles", ug_viol);
                errors++;
            end
            if (ug_gated < 1000 || ug_cfg_held < 2) begin
                $display("ERROR untimed gate: not exercised (%0d held, %0d writes while held)", ug_gated, ug_cfg_held);
                errors++;
            end
            $display("flush_busy: %0d cycles compared, %0d with a FIFO reset-busy", fb_cmp, fb_busy);
            if (fb_viol != 0) begin
                $display("ERROR flush_busy: registered form wrong in %0d cycles", fb_viol);
                errors++;
            end
            if (fb_busy < 10) begin
                $display("ERROR flush_busy: no FIFO reset-busy seen (%0d cycles)", fb_busy);
                errors++;
            end
            if (CHAIN > 0) begin
                $display("chain: %0d stages x 4 slices, %0d stage writes, %0d stage-cycles reset-busy, %0d violations",
                         CHAIN, ch_wr, ch_busy, ch_viol);
                if (ch_viol != 0) begin $display("ERROR chain: %0d violations", ch_viol); errors++; end
                if (ch_busy < 10 || ch_wr < 1000) begin
                    $display("ERROR chain: not exercised (%0d busy, %0d writes)", ch_busy, ch_wr); errors++;
                end
            end
            begin
                automatic string s = "";
                automatic int top = 0;
                for (int k = 0; k < CHAIN; k++) begin
                    s = {s, $sformatf("%0d ", pf_max[k])};
                    if (pf_max[k] > top) top = pf_max[k];
                end
                $display("prog_full headroom: most writes after prog_full, per stage [ %s] crossing %0d (slack 16)",
                         s, pf_max[16]);
                if (top >= 16 || pf_max[16] >= 16) begin
                    $display("ERROR prog_full headroom: %0d / %0d writes after prog_full (>= the 16-word slack)",
                             top, pf_max[16]);
                    errors++;
                end
                if (top == 0 && CHAIN > 0) begin
                    $display("ERROR prog_full headroom: no stage ever reached prog_full (not exercised)");
                    errors++;
                end
            end
        end
`endif
`endif
        // ---- final stats
        expect_rd(8'h40, frames_sent, "rx_frames");
        expect_rd(8'h44, 2, "rx_bad_fcs");
        expect_rd(8'h48, 2, "arp_replies");
        expect_rd(8'h4C, n_acc, "udp_accepted");
        expect_rd(8'h50, 1, "udp_dropped_overflow");
        expect_rd(8'h54, 1, "seq_errors");
        expect_rd(8'h58, 2, "underflows");
        expect_rd(8'h5C, 1, "late");
        expect_rd(8'h60, 10, "bursts_acked");
        expect_rd(8'h64, host_sent, "consumed_words");
        expect_rd(8'h68, 32'h2, "status idle+empty");
        expect_rd(8'h6C, n_mal, "udp_malformed");
        expect_rd(8'h70, n_status, "status_pkts");
        $fwrite(fd, "# events ack %0d und %0d seq %0d late %0d fc %0d\n",
                n_ev[1], n_ev[2], n_ev[4], n_ev[8], n_ev[0]);
        axi_wr(8'h04, 32'h3 | 32'h4);                // clear stats
        repeat (20) @(posedge axi_clk);
        expect_rd(8'h40, 0, "rx_frames after clear");
        expect_rd(8'h60, 0, "bursts_acked after clear");
        expect_rd(8'h80, 0, "UGATED after clear");
        expect_rd(8'h04, 32'h3, "CTRL after clear");
        if (dma_err != 0) begin $display("ERROR DMA/player DAC mux: %0d", dma_err); errors++; end
`ifndef OLD_RTL
        // ================= TTL status packets against the TX path
        begin
            int k0, rx0, p0, k1, g0, und0, a0, fc0, cf0;
            int fcw [4], cst [4], tpk [4], nfc [4], ntp [4];
            reg [31:0] disc0, d;
            // ---- FC with a TTL storm: the same timed burst (larger than
            // the credit) without TTL, with a storm at gap 8 (a stress below
            // the streamer's floor: the sideband is driven here) and at 640
            // (the floor). The worst FC wait in the sender and the consumed
            // step between status packets may grow by at most one TTL packet
            // in the sender; the FC packets are not thinned out beyond that
            // (a TTL packet is not an FC update); no underflow. Then (m = 3,
            // B1) gap 8 again with the output stalled while a packet is in
            // the sender until an FC update and a TTL packet are due
            // together (b1_stall): at idle the FC update goes first (its
            // waits include the stalls: not compared).
            $fwrite(fd, "# phase ttl_storm\n");
            k0 = src_k; rx0 = n_ttl_recs; g0 = ttl_gap_sum; cf0 = b1_conf;
            for (int m = 0; m < 4; m++) begin
                // (the checker: the stalls hold FC updates up to 1024 cycles,
                // so the consumed step between them is not bounded here)
                if (m == 3) begin cf0 = b1_conf; b1_stall = 1; $fwrite(fd, "# fc_stall on\n"); end
                src_gap = (m == 2) ? 16'd640 : 16'd8; src_send = 1;
                src_rate = (m == 0) ? 0 : 100;
                repeat (200) @(posedge tx_clk);
                fcw_max = 0; cst_max = 0; tpk_max = 0; und0 = n_ev[2]; a0 = n_ev[1]; fc0 = n_ev[0];
                p0 = n_ttl;
                case (FMT)
                    0: sz = '{2048, 1024, 512, 2048, 256, 2048};
                    1: sz = '{4096, 1024, 512, 2048, 256, 4096};
                    2: sz = '{2688, 1024, 512, 2048, 256, 2688};
                    default: sz = '{1024, 1016, 520, 1024, 8, 1000};
                endcase
                t0 = adc_time + 64'd3002 * TICK_STEP * K;
                log_burst(12 + m, sz, 1, t0, 0, 0);
                send_burst(12 + m, sz, 1, t0);
                wait_ev(1, a0 + 1);
                quiesce($sformatf("ttl_storm%0d", m));
                if (b1_stall) $fwrite(fd, "# fc_stall off\n");
                b1_stall = 0;
                fcw[m] = fcw_max; cst[m] = cst_max; tpk[m] = tpk_max;
                nfc[m] = n_ev[0] - fc0; ntp[m] = n_ttl - p0;
                ttl_chk($sformatf("storm %0d: no underflow", m), n_ev[2] - und0, 0);
            end
            src_rate = 0; wait (!src_tvalid);
            ttl_wait_quiet();
            $display("     TTL storm vs FC: worst FC wait %0d / %0d / %0d tx_clk (none / gap 8 / gap 640), largest consumed step %0d / %0d / %0d words, FC packets %0d / %0d / %0d, TTL packets - / %0d / %0d, TTL packet in the sender <= %0d / %0d cycles",
                     fcw[0], fcw[1], fcw[2], cst[0], cst[1], cst[2], nfc[0], nfc[1], nfc[2], ntp[1], ntp[2], tpk[1], tpk[2]);
            $fwrite(fd, "# ttl_storm fcw %0d %0d %0d cst %0d %0d %0d tpk %0d %0d\n",
                    fcw[0], fcw[1], fcw[2], cst[0], cst[1], cst[2], tpk[1], tpk[2]);
            ttl_chk_ge("storm: TTL records sent during the bursts", n_ttl_recs - rx0, 100);
            ttl_chk("storm: worst added FC wait within one TTL packet in the sender",
                    (fcw[1] <= fcw[0] + tpk[1] + 1) && (fcw[2] <= fcw[0] + tpk[2] + 1), 1);
            // B2: a TTL packet does not move the FC reference: the step
            // between two status packets grows by at most the words consumed
            // while one TTL packet is in the sender, and the FC updates are
            // not thinned out (within 1/8: the burst's timing shifts a little)
            ttl_chk("storm: consumed step between status packets within one TTL packet in the sender",
                    (cst[1] <= cst[0] + tpk[1] + 1) && (cst[2] <= cst[0] + tpk[2] + 1), 1);
            // At the floor (640) the FC packets are as many as without TTL
            // (within 1/8). At gap 8 (a TTL packet ready all the time) an FC
            // update may wait for the TTL packet already in the sender at
            // every step, so the steps grow (checked just above) and the
            // packets get fewer: there the bound follows from the burst's W
            // words, FC_INTERVAL and a TTL packet in the sender for at most
            // 16 cycles (9 + output stalls) at <= 1 word per cycle: every
            // step <= FCI + 1 + 16, so (n + 2) * (FCI + 17) >= W. (A TTL
            // packet that moves the FC reference leaves ~1.)
            begin
                int wb = 0;
                foreach (sz[i]) wb += sz[i];
                wb = wb * BPS / 64;
                $display("     TTL storm FC packets: %0d without TTL, %0d at gap 8 (>= %0d: %0d words, every step <= %0d), %0d at 640 (>= 7/8)",
                         nfc[0], nfc[1], (wb + FCI + 16) / (FCI + 17) - 2, wb, FCI + 17, nfc[2]);
                ttl_chk("storm: FC packets at gap 640 as many as without TTL (>= 7/8)",
                        8 * nfc[2] >= 7 * nfc[0], 1);
                ttl_chk("storm: FC packets at gap 8 >= burst words / (FC_INTERVAL + 1 + one TTL packet) - 2",
                        (nfc[1] + 2) * (FCI + 17) >= wb, 1);
            end
            ttl_chk("storm: no TTL packet moved the FC reference", b2_viol, 0);
            // B1: never granted while a higher-priority packet was due, and
            // the case happened
            ttl_chk("storm: no TTL grant while an FC update / event / ARP was due", b1_viol, 0);
            $display("     TTL storm, B1 (output stalled until both are due): %0d cycles at idle with a TTL packet ready and an FC update / event / ARP due, %0d FC packets", b1_conf - cf0, nfc[3]);
            ttl_chk_ge("storm (stalled output): cycles with a TTL packet ready while an FC update / event was due", b1_conf - cf0, 1);
            ttl_chk("storm: every record delivered", n_ttl_recs - rx0, src_k - k0);
            ttl_chk("storm: index gaps", ttl_gap_sum - g0, 0);

            // ---- CTRL[0] off: the sender stops, the records back up (the
            // source sees tready low), nothing is lost when it comes back
            $fwrite(fd, "# phase ttl_ctrl_off\n");
            k0 = src_k; rx0 = n_ttl_recs; g0 = ttl_gap_sum;
            src_gap = 8; src_rate = 100;
            repeat (300) @(posedge tx_clk);
            axi_wr(8'h04, 32'h2);
            repeat (100) @(posedge tx_clk);
            p0 = n_ttl; k1 = src_k;
            repeat (3000) @(posedge tx_clk);
            ttl_chk("CTRL[0] off: no TTL packet", n_ttl - p0, 0);
            ttl_chk("CTRL[0] off: no record taken (backpressure)", src_k - k1, 0);
            axi_wr(8'h04, 32'h3);
            repeat (1000) @(posedge tx_clk);
            src_rate = 0; wait (!src_tvalid);
            ttl_wait_quiet();
            ttl_chk("CTRL[0] off: every record delivered", n_ttl_recs - rx0, src_k - k0);
            ttl_chk("CTRL[0] off: index gaps", ttl_gap_sum - g0, 0);

            // ---- the TX flush (stream_stop_tx) and stream_setup_tx during
            // a storm
            $fwrite(fd, "# phase ttl_flush\n");
            k0 = src_k; rx0 = n_ttl_recs; g0 = ttl_gap_sum;
            src_rate = 100;
            for (int k = 0; k < 4; k++) begin
                repeat (500) @(posedge tx_clk);
                axi_wr(8'h04, 32'h3 | 32'h8);
            end
            axi_wr(8'h04, 32'h3 | 32'h8);
            axi_wr(8'h18, HOST_MAC[31:0]); axi_wr(8'h1C, HOST_MAC[47:32]);
            axi_wr(8'h20, HOST_IP); axi_wr(8'h24, ASYNC_PORT);
            axi_wr(8'h04, 32'h3 | 32'h4); axi_wr(8'h04, 32'h3);
            repeat (500) @(posedge tx_clk);
            src_rate = 0; wait (!src_tvalid);
            ttl_wait_quiet();
            ttl_chk("flush / setup during a storm: every record delivered", n_ttl_recs - rx0, src_k - k0);
            ttl_chk("flush / setup during a storm: index gaps", ttl_gap_sum - g0, 0);

            // ---- the release (TTL_SEND 0) with records staged: one credit
            // per 65535 cycles, so after the banked ones 6 records stage and
            // the source is held; every record taken is delivered or counted
            // in TTL_DISCARDED; after a new subscribe the index jumps by
            // exactly the discarded count
            $fwrite(fd, "# phase ttl_release\n");
            axi_rd(8'h8C, disc0);
            k0 = src_k; rx0 = n_ttl_recs; g0 = ttl_gap_sum;
            src_gap = 16'hFFFF; src_rate = 100;
            repeat (2000) @(posedge tx_clk);
            ttl_chk("release: records staged (the source held)", `TTLU.n, 6);
            src_send = 0;
            repeat (500) @(posedge tx_clk);
            src_rate = 0; wait (!src_tvalid);
            repeat (200) @(posedge tx_clk);
            axi_rd(8'h8C, d);
            $display("     release: %0d records taken, %0d delivered, %0d discarded", src_k - k0, n_ttl_recs - rx0, d - disc0);
            ttl_chk_ge("release: discarded (6 staged + the rest)", d - disc0, 7);
            ttl_chk("release: taken = delivered + TTL_DISCARDED", src_k - k0, (n_ttl_recs - rx0) + (d - disc0));
            src_gap = 16'd1024; src_send = 1; src_rate = 50;
            repeat (500) @(posedge tx_clk);
            src_rate = 0; wait (!src_tvalid);
            ttl_wait_quiet();
            ttl_chk("release: the index gap after it = TTL_DISCARDED", ttl_gap_sum - g0, d - disc0);
            expect_rd(8'h88, n_ttl, "TTL_PKTS (free-running: not cleared with the stats)");

            // ---- R1: TTL_SEND drops (send_q falls) from 3 cycles before to
            // 3 after a grant with 6 records staged and the source still
            // offering, at gap 640 (the floor) and 1024 (the default). The
            // grant is planned from the credit tick (C: tick, C+1: credit,
            // C+2: rdy and the grant); the drop is placed so send_q falls at
            // C+2+offs, and the offset actually reached is measured. Every
            // record taken is in a packet or counted in TTL_DISCARDED.
            $fwrite(fd, "# phase ttl_race\n");
            begin
                int gaps [2] = '{640, 1024};
                int hit = 0, okid = 0, plan_ok = 0;
                longint g0r = ttl_gap_sum, dsum = 0;
                foreach (gaps[gi]) for (int offs = -3; offs <= 3; offs++) begin
                    int tgt, c, ach; longint kk0, rr0; reg [31:0] q0, q1;
                    src_send = 0; src_rate = 0; wait (!src_tvalid);
                    repeat (100) @(posedge tx_clk);
                    ttl_wait_quiet(300);
                    repeat (30) @(posedge axi_clk);
                    axi_rd(8'h8C, q0); kk0 = src_k; rr0 = n_ttl_recs;
                    src_gap = gaps[gi]; src_send = 1; src_rate = 100;
                    c = 0;
                    do begin @(posedge tx_clk); #0.2; c++; end
                    while (!(`TTLU.n == 3'd6 && `TTLU.tok == 3'd0 && `TTLU.send_q) && c < 20000);
                    tgt = (offs + 1 <= 0) ? gaps[gi] - 1 + (offs + 1) : offs;
                    c = 0;
                    do begin @(posedge tx_clk); #0.2; c++; end while (`TTLU.gcnt != tgt && c < 70000);
                    src_send = 0;                    // send_q falls in the next cycle
                    repeat (12) @(posedge tx_clk); #0.3;
                    ach = sq_fall_cyc - (tick_cyc + 2);
                    if (ach == offs) hit++;
                    if (ach < 0 || take_cyc == tick_cyc + 2) plan_ok++;
                    repeat (50) @(posedge tx_clk);
                    src_rate = 0; wait (!src_tvalid);
                    repeat (50) @(posedge tx_clk);
                    ttl_wait_quiet(600);
                    repeat (30) @(posedge axi_clk);
                    axi_rd(8'h8C, q1);
                    $display("     race gap %0d offset %0d (reached %0d): %0d taken, %0d in packets, %0d discarded",
                             gaps[gi], offs, ach, src_k - kk0, n_ttl_recs - rr0, q1 - q0);
                    dsum += q1 - q0;
                    if (src_k - kk0 == (n_ttl_recs - rr0) + (q1 - q0)) okid++;
                    else begin
                        errors++;
                        $display("ERROR TTL race gap %0d offset %0d: %0d records unaccounted", gaps[gi], offs,
                                 (src_k - kk0) - (n_ttl_recs - rr0) - (q1 - q0));
                    end
                end
                ttl_chk("race: every offset -3..+3 reached at both gaps", hit, 14);
                ttl_chk("race: the grant came where planned (offsets >= 0)", plan_ok, 14);
                ttl_chk("race: taken = in packets + TTL_DISCARDED at every offset", okid, 14);
                ttl_chk("race: never more than 6 records staged", n_viol, 0);
                // records after the last drop close the index gap
                src_send = 1; src_gap = 640; src_rate = 50;
                repeat (300) @(posedge tx_clk);
                src_rate = 0; wait (!src_tvalid);
                ttl_wait_quiet();
                ttl_chk("race: index gaps = the records discarded", ttl_gap_sum - g0r, dsum);
            end

            // ---- R7c: one record offered k cycles before a credit tick
            // with 4 credits banked, k = 0..12: one k puts the grant's
            // take_q on the tick (the monitor above checks the credit stays)
            $fwrite(fd, "# phase ttl_tick_take\n");
            begin
                for (int k = 0; k < 13; k++) begin
                    int c; longint k0r;
                    src_rate = 0; wait (!src_tvalid);
                    src_gap = 640; src_send = 1;
                    repeat (5 * 640) @(posedge tx_clk);        // 4 credits banked
                    c = 0;
                    do begin @(posedge tx_clk); #0.2; c++; end while (`TTLU.gcnt != 640 - 1 - k && c < 2000);
                    k0r = src_k; src_rate = 100;
                    do @(posedge tx_clk); while (src_k == k0r);
                    src_rate = 0;
                    repeat (40) @(posedge tx_clk);
                end
                ttl_wait_quiet();
                ttl_chk_ge("tick/take: a tick in the cycle of a spent credit, 4 banked (exercised)", r7_hit, 1);
                ttl_chk("tick/take: that credit is kept (whole run)", r7_viol, 0);
            end

            // ---- R3 / B3: the destination commit. A CTRL write with [4]
            // set commits nothing and keeps [1:0]; then commits A / B
            // alternately, at random cycles, against a TTL storm (gap 8:
            // packets back to back), until the commit has reached tx_clk in
            // every phase of the sender at least 3 times. Every packet's
            // header is one destination (ttl_pkt), and a packet granted after
            // CTRL R[4] read 0 has the destination just committed.
            $fwrite(fd, "# phase ttl_commit\n");
            begin
                int d2c, nc, k0c, r0c, g0c;
                bit full;
                k0c = src_k; r0c = n_ttl_recs; g0c = ttl_gap_sum;
                src_gap = 8; src_send = 1; src_rate = 100;
                repeat (300) @(posedge tx_clk);
                d2c = n_ttl_d2;
                axi_wr(8'h18, HOST_MAC2[31:0]); axi_wr(8'h1C, HOST_MAC2[47:32]); axi_wr(8'h20, HOST_IP2);
                axi_wr(8'h04, 32'h3 | 32'h10);
                repeat (3000) @(posedge tx_clk);
                ttl_chk("commit: a CTRL write with [4] commits nothing", n_ttl_d2 - d2c, 0);
                expect_rd(8'h04, 32'h3, "commit: CTRL [1:0] kept by a write with [4]");
                foreach (dph[i]) dph[i] = 0;
                nc = 0; full = 0;
                while (!full && nc < 400) begin
                    repeat ($urandom_range(0, 12)) @(posedge tx_clk);
                    commit_dst(nc % 2 == 0);
                    nc++;
                    full = 1;
                    for (int i = 0; i < 8; i++) if (dph[i] < 3) full = 0;
                end
                commit_dst(0);
                repeat (500) @(posedge tx_clk);
                src_rate = 0; wait (!src_tvalid);
                ttl_wait_quiet();
                $display("     commit sweep: %0d commits; reached tx_clk in idle %0d, sum %0d, fold %0d, beat 0 %0d, TTL beats %0d %0d %0d %0d (status beat 1 %0d, ARP %0d); %0d packets checked against the read-back",
                         nc, dph[0], dph[1], dph[2], dph[3], dph[4], dph[5], dph[6], dph[7], dph[8], dph[9], dw_checked);
                ttl_chk("commit: every sender phase reached (>= 3 each)", full, 1);
                ttl_chk_ge("commit: packets granted after a commit read done, checked", dw_checked, 50);
                ttl_chk("commit: every record delivered", n_ttl_recs - r0c, src_k - k0c);
                ttl_chk("commit: index gaps", ttl_gap_sum - g0c, 0);
            end

            // ---- R3: an s_axi reset: HOST_MAC / HOST_IP / ASYNC_PORT read
            // their reset values and the packets go there (committed by the
            // reset); the sender stays off until CTRL[0] again
            $fwrite(fd, "# phase ttl_axi_reset\n");
            begin
                int r0, nr0;
                reg [31:0] d;
                chk_player = 0;
                @(posedge axi_clk); axi_rstn = 0;
                repeat (10) @(posedge axi_clk); axi_rstn = 1;
                repeat (10) @(posedge axi_clk);
                expect_rd(8'h18, 32'hFFFFFFFF, "after an s_axi reset: HOST_MAC lo");
                expect_rd(8'h1C, 32'h0000FFFF, "after an s_axi reset: HOST_MAC hi");
                expect_rd(8'h20, HOST_IP, "after an s_axi reset: HOST_IP");
                expect_rd(8'h24, ASYNC_PORT, "after an s_axi reset: ASYNC_PORT");
                d = 32'h10;
                for (int k = 0; k < 1000 && d[4]; k++) axi_rd(8'h04, d);
                ttl_chk("after an s_axi reset: the reset destination in effect (CTRL R[4] 0)", d[4], 0);
                if (dw_end.size() > 0 && dw_end[dw_end.size() - 1] < 0) dw_end[dw_end.size() - 1] = $realtime;
                dw_start.push_back($realtime); dw_end.push_back(-1); dw_which.push_back(2);
                axi_wr(8'h08, MY_MAC[31:0]); axi_wr(8'h0C, MY_MAC[47:32]); axi_wr(8'h10, MY_IP);
                axi_wr(8'h2C, FCI); axi_wr(8'h34, SID);
                if (FMT != 0) axi_wr(8'h74, FMT);
                r0 = n_ttl; nr0 = n_ttl_rst;
                axi_wr(8'h04, 32'h3);
                src_gap = 640; src_send = 1; src_rate = 50;
                repeat (3000) @(posedge tx_clk);
                src_rate = 0; wait (!src_tvalid);
                ttl_wait_quiet();
                ttl_chk_ge("after an s_axi reset: packets to the reset destination", n_ttl_rst - nr0, 3);
                ttl_chk("after an s_axi reset: every packet to the reset destination", n_ttl - r0, n_ttl_rst - nr0);
                commit_dst(0);
                repeat (20) @(posedge axi_clk);
                chk_player = 1;
            end
            // ---- H1: TTL_EPOCH counts the tx_clk resets; TTL_PKTS and
            // TTL_DISCARDED restart with one (the host re-baselines on it)
            $fwrite(fd, "# phase ttl_epoch\n");
            begin
                reg [31:0] e0, e1, p0, p1, d1;
                src_rate = 0; wait (!src_tvalid);
                ttl_wait_quiet();
                repeat (30) @(posedge axi_clk);
                axi_rd(8'h90, e0); axi_rd(8'h88, p0);
                ttl_chk("TTL_EPOCH after the bring-up reset", e0, 1);
                ttl_chk_ge("TTL_PKTS before the tx_clk reset", p0, 100);
                chk_player = 0;
                tx_rstn = 0; repeat (40) @(posedge tx_clk); tx_rstn = 1;
                repeat (400) @(posedge axi_clk);
                axi_rd(8'h90, e1); axi_rd(8'h88, p1); axi_rd(8'h8C, d1);
                ttl_chk("TTL_EPOCH +1 at a tx_clk reset", e1, e0 + 1);
                ttl_chk("TTL_PKTS restarted by the tx_clk reset", p1, 0);
                ttl_chk("TTL_DISCARDED restarted by the tx_clk reset", d1, 0);
            end
            ttl_chk("tick/take: credit kept (whole run, after the reset)", r7_viol, 0);
            ttl_chk("no TTL grant while a higher-priority packet was due (whole run)", b1_viol, 0);
            ttl_chk("no TTL packet moved the FC reference (whole run)", b2_viol, 0);
            $display("TTL: %0d packets, %0d records checked", n_ttl, n_ttl_recs);
        end
`endif
        if (bubbles != 0) begin $display("ERROR ctl frame bubbles: %0d", bubbles); errors++; end
        if (buf_ovf != 0) begin $display("ERROR URAM buffer written while full: %0d", buf_ovf); errors++; end
        $display("FRAMES_SENT=%0d ACCEPTED=%0d STATUS=%0d ARP=%0d EV ack=%0d und=%0d seq=%0d late=%0d fc=%0d",
                 frames_sent, n_acc, n_status, n_arp_rx, n_ev[1], n_ev[2], n_ev[4], n_ev[8], n_ev[0]);
`endif
        $fwrite(fd, "# end errors %0d\n", errors);
        $fclose(fd);
        $display("TB_ERRORS=%0d", errors);
        $finish;
    end
endmodule
