// tb_ttl -- udp_streamer's TTL event inputs and their TTL status packets on
// the 100G link (TTL revision 2), self-checking.
//
// DUT: udp_streamer (TTL_N = 8): sample frames -> axis_pkt_arb s0; its event
// records (m_axis_ttl, ttl_cfg) -> udp_player, whose status sender makes TTL
// status packets -> s1; the arbiter's output is the CMAC TX interface (tready
// random, ~70 %: about the 100G line rate against 512 bits at 322 MHz). The
// player also answers ARP requests injected at random into its RX (the other
// traffic of its sender: replies win over TTL packets). Subscribing is the
// player's destination (HOST_MAC, HOST_IP, ASYNC_PORT, committed by the port
// write) and TTL_SEND. Every frame out of the arbiter is parsed:
//   * TTL status packets (288 bytes to the async port, word 1 0x5A177710):
//     checked byte for byte against a model built here (header, checksum,
//     words 0..5, the TTL header, every event record);
//   * sample frames (RX streaming with the §5 test pattern): every slot of the
//     payload against its timestamp, TSF continuity across frames;
//   * the ARP replies: byte-exact, one per request.
// Edges are driven 0.1 ns after an adc_clk edge, so the
// expected event time is the timekeeper (dut.now_d) of that beat. Latency =
// from the pin edge to the tlast handshake of the frame carrying the event,
// on the arbiter output. Phases: disabled inputs; rise / fall / both; two
// inputs in one beat; the test generator (exact
// spacing); TTL_SEND 0 (discard, counted); an event storm (FIFO overflow,
// drop accounting, the rate limit) idle and while RX streams at the full SPP;
// lone events while streaming (latency); recovery; the counters; the time
// base generation and the hold count of every event (a load now: edges in its
// beat and the next, a generator stream across it, a load of 0; the end of a
// reset); a retune under TTL_HOLD (tvalid
// low, runt clock pulses, a corrupted generator counter, a stop, a new
// period, the time loaded, the release: as in a retune on hardware).
`timescale 1ns / 1ps
// LINE = 1 (S_WIDTH 512 only): the link-saturation run instead. adc_clk
// 190.1 MHz, so sc16 at 512 bits is 12.17 GB/s of samples (8 KB frames:
// ~98.3 % of the 100G line with the Ethernet overhead), the CMAC modelled at the line
// rate (12.5 GB/s, 24 bytes of FCS + preamble + gap per frame), ARP replies
// on s1: no sample packet may be dropped without TTL, nor with an event storm
// at the default TTL_GAP, nor at its floor (640: 1.26 % of the line). TX
// sample packets to the player (bursts, within the host credit) make FC
// updates, whose delay through the arbiter is measured with no storm, the
// default gap and the floor. Lone events during the saturated stream give
// the latency there.
// TTL_NP (default 8): the core's TTL_N; any other value runs the reduced
// checks of a smaller build (mask cut, inputs >= N ignored, counts, frames).
// With TTL_NP = 8 the streamer has the ZCU216 designs' pin roles: 8 TTL
// inputs (PMOD0) and 8 timed TTL outputs (PMOD1); the smaller build has no
// outputs.
module tb_ttl #(parameter int S_WIDTH = 512, parameter int LINE = 0, parameter int TTL_NP = 8,
                parameter int TOUT = 0);
    localparam longint BT = S_WIDTH / 32;            // ticks per beat (TICK_STEP 1)
    localparam longint LAT = 4;                       // TTL_LAT: beats from an edge to its detection
    localparam real ADC_HALF = LINE ? 2.630 :
                               (S_WIDTH == 512) ? 8.3333 : (S_WIDTH == 256) ? 3.3333 : 1.6667;
    localparam int  TTL_PORT = 49826, TTL_PORT2 = 50000, SAMP_PORT = 49810;   // TTL_PORT: the async port
    localparam bit [31:0] TTL_SEND_ON = 32'h5E4D0001, TTL_SEND_OFF = 32'h5E4D0000;
    localparam bit [47:0] HMAC = 48'h0A1B2C3D4E5F, FMAC = 48'h025A43323136, HMAC2 = 48'h0A0000000002;
    localparam bit [31:0] HIP = 32'hC0A80501, FIP = 32'hC0A80502, HIP2 = 32'hC0A80509;
    localparam bit [31:0] SESSION = 32'h5E5510A1;
    localparam int  EPF = 6;                          // events per frame
    localparam bit [7:0] NMASK = (TTL_NP >= 8) ? 8'hFF : 8'((1 << TTL_NP) - 1);
    reg adc_clk = 0, tx_clk = 0, axi_clk = 0;
    // adc_clk: its half period can change and it can stop (phase 15 models
    // the MMCM reconfiguration of a retune); s_axis_tvalid can drop (the
    // RFDC's tiles in reset)
    real adc_half = ADC_HALF;
    bit  adc_run = 1, adc_tvalid = 1;
    always begin #(adc_half); if (adc_run) adc_clk = ~adc_clk; end
    always #1.5515 tx_clk = ~tx_clk;
    always #5.0 axi_clk = ~axi_clk;
    reg adc_rstn = 0, tx_rstn = 0, axi_rstn = 0;
    reg [7:0] pins = 8'h00;
    // the ZCU216 geometry: the eight timed TTL outputs (PMOD1; high-Z unless
    // TOUT)
    localparam int TOUT_N = (TTL_NP == 8) ? 8 : 0;
    localparam int FEAT = (TOUT_N > 0) ? 18 : 2;   // FEATURES: [1] TTL inputs, [4] TTL outputs
    // TOUT = 1: output k jumpered to input 7 - k (the hardware loopback)
    wire [7:0] tout_o, tout_t, tout_pin, loop;
    for (genvar k = 0; k < 8; k++) begin : g_loop
        assign tout_pin[k] = tout_t[k] ? 1'b1 : tout_o[k];      // high-Z reads high (zcu216-1: an open PMOD pin does)
        assign loop[7 - k] = TOUT ? tout_pin[k] : 1'b0;
    end

    reg  [15:0] awaddr, araddr; reg awvalid = 0, wvalid = 0, bready = 1, arvalid = 0, rready = 1;
    reg  [31:0] wdata;
    wire awready, wready, bvalid, arready, rvalid; wire [31:0] rdata; wire [1:0] bresp, rresp;

    wire [511:0] s0_tdata; wire [63:0] s0_tkeep; wire s0_tvalid, s0_tlast, s0_tuser, s0_tready;
    wire [511:0] s1_tdata; wire [63:0] s1_tkeep; wire s1_tvalid, s1_tlast, s1_tuser, s1_tready;
    wire [255:0] ttl_tdata; wire ttl_tvalid, ttl_tready; wire [72:0] ttl_cfg;
    wire [63:0]  adc_time;
    // AXI-Lite: address bit 15 selects udp_player (its 0x00..0xFF at 0x8000..)
    wire awready_s, wready_s, bvalid_s, arready_s, rvalid_s; wire [31:0] rdata_s;
    wire awready_p, wready_p, bvalid_p, arready_p, rvalid_p; wire [31:0] rdata_p;
    wire wsel = awaddr[15], rsel = araddr[15];
    assign awready = wsel ? awready_p : awready_s; assign wready = wsel ? wready_p : wready_s;
    assign bvalid = wsel ? bvalid_p : bvalid_s; assign bresp = 2'b00;
    assign arready = rsel ? arready_p : arready_s; assign rvalid = rsel ? rvalid_p : rvalid_s;
    assign rdata = rsel ? rdata_p : rdata_s; assign rresp = 2'b00;
    // the player's CMAC RX: ARP requests
    reg  [511:0] prx_tdata = 0; reg [63:0] prx_tkeep = 0; reg prx_tvalid = 0, prx_tlast = 0;
    wire [511:0] m_tdata; wire [63:0] m_tkeep; wire m_tvalid, m_tlast, m_tuser;
    reg          m_tready = 1;

    udp_streamer #(.DATA_FIFO_DEPTH(1024), .TICK_STEP(1), .S_WIDTH(S_WIDTH), .TTL_N(TTL_NP),
                   .TTL_OUT_N(TOUT_N)) dut (
        .adc_clk(adc_clk), .adc_aresetn(adc_rstn),
        .s_axis_tdata({S_WIDTH{1'b0}}), .s_axis_tvalid(adc_tvalid), .s_axis_tready(), .adc_time(adc_time),
        .ttl_in(pins | loop), .ttl_out_o(tout_o), .ttl_out_t(tout_t), .ttl_out_i(tout_pin),
        .m_axis_ttl_tdata(ttl_tdata), .m_axis_ttl_tvalid(ttl_tvalid), .m_axis_ttl_tready(ttl_tready),
        .ttl_cfg(ttl_cfg),
        .m_axis_adc_tdata(), .m_axis_adc_tvalid(), .m_axis_adc_tready(1'b1),
        .tx_clk(tx_clk), .tx_aresetn(tx_rstn),
        .m_axis_tdata(s0_tdata), .m_axis_tkeep(s0_tkeep), .m_axis_tvalid(s0_tvalid),
        .m_axis_tlast(s0_tlast), .m_axis_tuser(s0_tuser), .m_axis_tready(s0_tready),
        .cmac_rx_aligned(1'b1), .cmac_tx_ready(1'b1),
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid && !wsel), .s_axi_awready(awready_s),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid && !wsel), .s_axi_wready(wready_s),
        .s_axi_bresp(), .s_axi_bvalid(bvalid_s), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid && !rsel), .s_axi_arready(arready_s),
        .s_axi_rdata(rdata_s), .s_axi_rresp(), .s_axi_rvalid(rvalid_s), .s_axi_rready(rready));

    // udp_player: the sender of the TTL status packets (and ARP replies)
    udp_player #(.TX_BUF_WORDS(256), .TX_BUF_RESERVE(16), .META_DEPTH(64), .XFER_DEPTH(32),
                 .TICK_STEP(1), .M_WIDTH(S_WIDTH)) ply (
        .tx_clk(tx_clk), .tx_aresetn(tx_rstn),
        .s_axis_rx_tdata(prx_tdata), .s_axis_rx_tkeep(prx_tkeep), .s_axis_rx_tvalid(prx_tvalid),
        .s_axis_rx_tlast(prx_tlast), .s_axis_rx_tuser(1'b0),
        .m_axis_ctl_tdata(s1_tdata), .m_axis_ctl_tkeep(s1_tkeep), .m_axis_ctl_tvalid(s1_tvalid),
        .m_axis_ctl_tlast(s1_tlast), .m_axis_ctl_tuser(s1_tuser), .m_axis_ctl_tready(s1_tready),
        .s_axis_ttl_tdata(ttl_tdata), .s_axis_ttl_tvalid(ttl_tvalid), .s_axis_ttl_tready(ttl_tready),
        .ttl_cfg(ttl_cfg),
        .adc_clk(adc_clk), .adc_aresetn(adc_rstn), .adc_time(adc_time),
        .s_axis_dma_tdata({S_WIDTH{1'b0}}), .s_axis_dma_tvalid(1'b0), .s_axis_dma_tready(),
        .m_axis_dac_tdata(), .m_axis_dac_tvalid(), .m_axis_dac_tready(1'b1),
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid && wsel), .s_axi_awready(awready_p),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid && wsel), .s_axi_wready(wready_p),
        .s_axi_bresp(), .s_axi_bvalid(bvalid_p), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid && rsel), .s_axi_arready(arready_p),
        .s_axi_rdata(rdata_p), .s_axi_rresp(), .s_axi_rvalid(rvalid_p), .s_axi_rready(rready));

    axis_pkt_arb #(.REG_OUT(1)) arb (
        .clk(tx_clk), .aresetn(tx_rstn),
        .s0_axis_tdata(s0_tdata), .s0_axis_tkeep(s0_tkeep), .s0_axis_tvalid(s0_tvalid),
        .s0_axis_tlast(s0_tlast), .s0_axis_tuser(s0_tuser), .s0_axis_tready(s0_tready),
        .s1_axis_tdata(s1_tdata), .s1_axis_tkeep(s1_tkeep), .s1_axis_tvalid(s1_tvalid),
        .s1_axis_tlast(s1_tlast), .s1_axis_tuser(s1_tuser), .s1_axis_tready(s1_tready),
        .m_axis_tdata(m_tdata), .m_axis_tkeep(m_tkeep), .m_axis_tvalid(m_tvalid),
        .m_axis_tlast(m_tlast), .m_axis_tuser(m_tuser), .m_axis_tready(m_tready));

    // ---- AXI-Lite
    task axi_wr(input [15:0] a, input [31:0] d);
        begin
            @(posedge axi_clk); awaddr <= a; wdata <= d; awvalid <= 1; wvalid <= 1;
            fork
                begin wait (awready); @(posedge axi_clk); awvalid <= 0; end
                begin wait (wready);  @(posedge axi_clk); wvalid  <= 0; end
            join
            wait (bvalid); @(posedge axi_clk);
        end
    endtask
    task axi_rd(input [15:0] a, output [31:0] d);
        begin
            @(posedge axi_clk); araddr <= a; arvalid <= 1;
            wait (arready); @(posedge axi_clk); arvalid <= 0;
            wait (rvalid); d = rdata; @(posedge axi_clk);
        end
    endtask

    integer errors = 0;
    task check(input string what, input longint got, input longint want);
        begin
            if (got !== want) begin
                errors = errors + 1;
                $display("FAIL %s: got %0d (0x%0h), want %0d (0x%0h)", what, got, got, want, want);
            end else $display("ok   %s = %0d", what, got);
        end
    endtask
    task settle; begin repeat (60) @(posedge axi_clk); end endtask
    // subscribe (TTL revision 2): the player's status destination
    // (the ASYNC_PORT write commits MAC, IP and port as one unit), TTL_SEND
    task automatic subscribe(input bit [47:0] mac, input bit [31:0] ip, input int port);
        axi_wr(16'h8018, mac[31:0]); axi_wr(16'h801C, mac[47:32]); axi_wr(16'h8020, ip);
        axi_wr(16'h8024, port);
        axi_wr(16'hC4, TTL_SEND_ON);
    endtask

    // ---- CMAC side: tready. 0 always ready, 1 random ~70 %, 2 the line rate:
    // 12.5 GB/s = 38.79 bytes per tx_clk cycle of credit; a beat costs 64
    // bytes, a frame 24 more (FCS, preamble, inter-frame gap)
    reg rnd_ready = 0;
    int link_mode = 0;
    real credit = 0.0;
    always @(posedge tx_clk) begin
        if (m_tvalid && m_tready) credit = credit - 64.0 - (m_tlast ? 24.0 : 0.0);
        credit = credit + 12.5 * 3.103;
        if (credit > 128.0) credit = 128.0;
        m_tready <= (link_mode == 2) ? (credit > 0.0) :
                    (link_mode == 1 || rnd_ready) ? (($urandom % 100) < 70) : 1'b1;
    end

    // ---- the player's other traffic: ARP requests (who-has FIP from HMAC /
    // HIP) injected at random into its RX; every one must be answered (60
    // bytes, byte-exact), the reply competing with the TTL packets in its
    // sender and with the sample frames in the arbiter
    reg        stat_on = 0;
    int        stat_sent = 0, stat_got = 0;
    realtime   stat_t0 [$];
    realtime   stat_max_wait = 0;
    int        n_long_arp = 0;
    // where an ARP reply's wait goes: request queued -> in the player
    // (arp_new) -> granted (C_ARP) -> tlast on the arbiter output
    realtime   arp_in_q [$], arp_gr_q [$], arp_drv_q [$];
    realtime   arp_drv_max = 0;
    realtime   arp_w_max [3] = '{0, 0, 0}, arp_w_of_max [3] = '{0, 0, 0};
    bit        arp_c_q = 0;
    always @(posedge tx_clk) begin
        if (ply.arp_new) arp_in_q.push_back($realtime);
        if (ply.st_c == 3'd5 && !arp_c_q) arp_gr_q.push_back($realtime);
        arp_c_q = (ply.st_c == 3'd5);
    end
    function automatic [479:0] arp_frame(input bit reply);
        byte unsigned b [60];
        b = '{default: 0};
        for (int i = 0; i < 6; i++) begin
            b[i]      = reply ? HMAC[47 - 8*i -: 8] : 8'hFF;
            b[6 + i]  = reply ? FMAC[47 - 8*i -: 8] : HMAC[47 - 8*i -: 8];
        end
        b[12] = 8'h08; b[13] = 8'h06; b[14] = 8'h00; b[15] = 8'h01; b[16] = 8'h08; b[17] = 8'h00;
        b[18] = 8'h06; b[19] = 8'h04; b[20] = 8'h00; b[21] = reply ? 8'h02 : 8'h01;
        for (int i = 0; i < 6; i++) begin
            b[22 + i] = reply ? FMAC[47 - 8*i -: 8] : HMAC[47 - 8*i -: 8];
            b[32 + i] = reply ? HMAC[47 - 8*i -: 8] : 8'h00;
        end
        for (int i = 0; i < 4; i++) begin
            b[28 + i] = reply ? FIP[31 - 8*i -: 8] : HIP[31 - 8*i -: 8];
            b[38 + i] = reply ? HIP[31 - 8*i -: 8] : FIP[31 - 8*i -: 8];
        end
        for (int i = 0; i < 60; i++) arp_frame[8*i +: 8] = b[i];
    endfunction
    // ---- the player's RX (CMAC RX, no backpressure): ONE driver sends the
    // queued frames back to back, 64 bytes a beat -- the ARP requests and,
    // in the LINE run, the TX sample packets of the FC measurement
    typedef byte unsigned frame_t [$];
    frame_t prx_q [$];
    initial begin
        forever begin
            @(posedge tx_clk);
            while (prx_q.size() > 0 && tx_rstn) begin
                frame_t f = prx_q.pop_front();
                if (f.size() == 60) arp_drv_q.push_back($realtime);
                for (int o = 0; o < f.size(); o += 64) begin
                    for (int i = 0; i < 64; i++) begin
                        prx_tdata[8*i +: 8] <= (o + i < f.size()) ? f[o + i] : 8'h00;
                        prx_tkeep[i]        <= (o + i < f.size());
                    end
                    prx_tvalid <= 1; prx_tlast <= (o + 64 >= f.size());
                    @(posedge tx_clk);
                end
                prx_tvalid <= 0; prx_tlast <= 0;
            end
        end
    end
    // ARP requests: one every 400..1500 tx_clk cycles, whether or not the
    // last one was answered (the player keeps ONE reply pending, so every
    // reply must leave within 400 cycles of its request for the count check)
    initial begin
        forever begin
            @(posedge tx_clk);
            if (stat_on && tx_rstn) begin
                frame_t f;
                logic [479:0] a;
                repeat ($urandom_range(400, 1500)) @(posedge tx_clk);
                a = arp_frame(0);
                for (int i = 0; i < 60; i++) f.push_back(a[8*i +: 8]);
                stat_t0.push_back($realtime);
                prx_q.push_back(f);
                stat_sent++;
            end
        end
    end

    // ---- LINE: TX sample packets to the player (Protocol §6, sc16) for the
    // flow-control measurement: a burst of TXB_PKTS packets of 16 words
    // every TXB_US us while tx_on, within the host credit (consumed as the
    // status packets report it). The player plays them (CTRL dac_src 1);
    // its FC updates (FC_INTERVAL 32 words) cross the arbiter against the
    // saturating sample stream (and the TTL storm).
    localparam int TXB_PKTS = 4, TXB_NS = 256, TXB_US = 20;   // 64 words a burst
    bit  tx_on = 0;
    int  tx_ipid = 0, tx_pcnt = 0;
    longint tx_sent = 0, tx_cons = 0;                 // words: sent, consumed (from status packets)
    int  tx_bursts = 0;
    function automatic frame_t tx_frame(input bit sob, input bit eob, input int n0);
        frame_t f;
        int vlen = 4 + TXB_NS, ulen = 8 + 4 * (4 + TXB_NS);
        bit [31:0] sum = 0, w0;
        byte unsigned ip [20];
        for (int i = 0; i < 6; i++) f.push_back(FMAC[47 - 8*i -: 8]);
        for (int i = 0; i < 6; i++) f.push_back(HMAC[47 - 8*i -: 8]);
        f.push_back(8'h08); f.push_back(8'h00);
        ip = '{8'h45, 8'h00, 8'((ulen + 20) >> 8), 8'(ulen + 20), 8'(tx_ipid >> 8), 8'(tx_ipid),
               8'h40, 8'h00, 8'd64, 8'd17, 8'h00, 8'h00,
               HIP[31:24], HIP[23:16], HIP[15:8], HIP[7:0], FIP[31:24], FIP[23:16], FIP[15:8], FIP[7:0]};
        for (int i = 0; i < 20; i += 2) sum += {ip[i], ip[i+1]};
        sum = (sum & 16'hFFFF) + (sum >> 16); sum = (sum & 16'hFFFF) + (sum >> 16);
        ip[10] = ~sum[15:8]; ip[11] = ~sum[7:0];
        foreach (ip[i]) f.push_back(ip[i]);
        tx_ipid++;
        f.push_back(8'hC3); f.push_back(8'h50);                       // sport 50000
        f.push_back(8'hC2); f.push_back(8'hEC);                       // dport 49900 (TX_PORT)
        f.push_back(8'(ulen >> 8)); f.push_back(8'(ulen)); f.push_back(0); f.push_back(0);
        w0 = (32'h1 << 28) | (32'(sob) << 25) | (32'(eob) << 24) | ((tx_pcnt & 15) << 16) | vlen;
        tx_pcnt++;
        for (int i = 0; i < 4; i++) f.push_back(w0[8*i +: 8]);
        for (int i = 0; i < 4; i++) f.push_back(8'h00);               // SID
        for (int i = 0; i < 8; i++) f.push_back(8'h00);               // TSF (untimed)
        for (int k = 0; k < TXB_NS; k++) begin
            bit [31:0] v = 32'(n0 + k) * 32'h00010001;
            for (int i = 0; i < 4; i++) f.push_back(v[8*i +: 8]);
        end
        return f;
    endfunction
    initial begin
        forever begin
            @(posedge tx_clk);
            if (tx_on && tx_rstn) begin
                while (tx_sent + TXB_PKTS * TXB_NS / 16 - tx_cons > 240) @(posedge tx_clk);
                for (int k = 0; k < TXB_PKTS; k++)
                    prx_q.push_back(tx_frame(k == 0, k == TXB_PKTS - 1, k * TXB_NS));
                tx_sent += TXB_PKTS * TXB_NS / 16;
                tx_bursts++;
                #(TXB_US * 1000.0);
            end
        end
    end
    // FC delay through the arbiter: from the cycle an FC update becomes due
    // in the player (fc_need, the condition its sender grants on) to the
    // tlast, on the arbiter output, of the status packet that served it (the
    // next non-TTL status packet granted: an FC update, or an event packet,
    // which also carries consumed). Per condition (fc_cond: 0 none, 1 the
    // default TTL_GAP, 2 the floor): count, max, mean.
    int  fc_cond = 0;
    realtime fc_due_t = -1;
    realtime fc_q [$];                                // per granted non-TTL status packet: due time or -1
    int  fc_n [3] = '{0, 0, 0};
    realtime fc_max [3] = '{0, 0, 0}, fc_sum [3] = '{0, 0, 0};
    int  st_pkts = 0;                                 // non-TTL status packets received
    longint st_last_cons = 0;
    always @(posedge tx_clk) if (tx_rstn) begin
        // due: the condition fc_need registers (it lags a cycle), as tb_udp_player's B1 monitor
        automatic bit due = ply.en_t && !ply.flush_busy && (ply.consumed_t != ply.last_rep) &&
                            ((ply.consumed_t - ply.last_rep >= ply.fcint_t) || ply.eob_fc);
        if (due && fc_due_t < 0) fc_due_t = $realtime;
        if (ply.st_c == 3'd0 && !ply.arp_pend && (ply.go_ev || ply.go_seq || ply.go_fc)) begin
            fc_q.push_back(fc_due_t);
            fc_due_t = -1;
        end
    end

    // ---- expected events (driven pins) and the model counters
    typedef struct { longint t; int idx; longint drops; byte unsigned edges, lvl; byte unsigned cnt [8]; realtime pin;
                     int gen; byte unsigned holds; } ev_t;
    ev_t exp_q [$];
    int  nev_model = 0;                              // TTL_EVENTS model (driven phases)
    int  gen_model = 1;                              // TTL_TBGEN: 1 after the first reset
    byte unsigned holds_model = 0;                   // TTL_HOLD [15:8]
    longint drops_model = 0;                         // TTL_DROPS model (driven phases)
    int  cnt_model [8] = '{default: 0};
    bit [7:0] rise_m = 0, fall_m = 0;

    // ---- frame monitor on the arbiter output
    byte unsigned fb [$];
    realtime f_t0;
    int  ttl_frames = 0, samp_frames = 0, samp_bad = 0, ttl_events_rx = 0;
    longint samp_next_tsf = -1;
    int  samp_gaps = 0, samp_gaps_allowed = 0;
    bit  allow_samp_gaps = 0;                        // LINE: the GAP = 1 run may overflow
    int  last_seq = -1, seq_errs = 0;
    int  last_idx = -1, idx_gap_sum = 0;
    longint last_drops = 0;                          // drops field of the last event received
    realtime lat_max = 0, lat_sum = 0; int lat_n = 0;
    bit  check_exact = 1;                            // compare every event with exp_q
    // storm bookkeeping: every received event (for the accounting checks)
    int  rx_idx [$]; longint rx_t [$]; byte unsigned rx_edges [$]; byte unsigned rx_c7 [$];
    longint rx_drops [$]; byte unsigned rx_epoch [$]; int rx_port [$];
    int rx_gen [$]; byte unsigned rx_holds [$];
    realtime ttl_frame_times [$];

    function automatic int u16be(int o); return {fb[o], fb[o+1]}; endfunction
    function automatic longint ule(int o, int n);
        longint v = 0;
        for (int i = n - 1; i >= 0; i--) v = (v << 8) | fb[o + i];
        return v;
    endfunction

    task automatic frame_done();
        int dport, n;
        bit [31:0] sum;
        dport = (fb.size() >= 38 && u16be(12) == 16'h0800) ? u16be(36) : -1;
        if ((dport == TTL_PORT || dport == TTL_PORT2) && fb.size() >= 50 && ule(46, 4) == 32'h5A177710) begin
            bit [47:0] dmac = (dport == TTL_PORT) ? HMAC : HMAC2;
            bit [31:0] dip  = (dport == TTL_PORT) ? HIP : HIP2;
            ttl_frames++;
            ttl_frame_times.push_back($realtime);
            if (ttl_frames == 1) begin            // the first packet's UDP payload, for host/tools/rfsoc_ttl_check.cpp
                int fd = $fopen("ttl_status.hex", "w");
                for (int i = 42; i < fb.size(); i++) $fwrite(fd, "%02x", fb[i]);
                $fwrite(fd, "\n"); $fclose(fd);
            end
            if (fb.size() != 288) begin errors++; $display("FAIL TTL packet length %0d", fb.size()); end
            // header, byte for byte (a packet with half an old and half a new
            // destination fails here: MAC and IP must be the port's pair).
            // No TX stream here: the player sends no other IPv4 packet, so
            // its IP id is the TTL frame sequence; word 5 (consumed) is 0.
            begin
                byte unsigned h [96];
                int seq;
                h = '{default: 0};
                for (int i = 0; i < 6; i++) begin h[i] = dmac[47 - 8*i -: 8]; h[6 + i] = FMAC[47 - 8*i -: 8]; end
                h[12] = 8'h08; h[13] = 8'h00; h[14] = 8'h45; h[15] = 8'h00; h[16] = 8'h01; h[17] = 8'h12;
                seq = ule(70, 4);
                // one IP id counter for every status packet of the player:
                // the TTL sequence plus the non-TTL status packets before it
                begin
                    int id = seq + st_pkts;
                    h[18] = id[15:8]; h[19] = id[7:0];
                end h[20] = 8'h40; h[21] = 8'h00; h[22] = 8'h40; h[23] = 8'h11;
                for (int i = 0; i < 4; i++) begin h[26 + i] = FIP[31 - 8*i -: 8]; h[30 + i] = dip[31 - 8*i -: 8]; end
                sum = 0;
                for (int i = 14; i < 34; i += 2) if (i != 24) sum += {h[i], h[i+1]};
                sum = (sum & 16'hFFFF) + (sum >> 16); sum = (sum & 16'hFFFF) + (sum >> 16);
                h[24] = ~sum[15:8]; h[25] = ~sum[7:0];
                h[34] = 8'hC2; h[35] = 8'h89; h[36] = dport[15:8]; h[37] = dport[7:0];
                h[38] = 8'h00; h[39] = 8'hFE;
                h[42] = 8'hC0; h[43] = 8'hA5; h[44] = 8'h17; h[45] = 8'h5A;      // w0
                h[46] = 8'h10; h[47] = 8'h77; h[48] = 8'h17; h[49] = 8'h5A;      // w1: TTL
                for (int i = 50; i < 58; i++) h[i] = fb[i];                       // w2/w3 TSF
                h[58] = 8'h00; h[59] = 8'h00; h[60] = 8'h17; h[61] = 8'h77;      // w4
                // w5 consumed: 0 without a TX stream; with one (the LINE FC
                // measurement) not below the last status packet's
                if (tx_bursts > 0) begin
                    for (int i = 62; i < 66; i++) h[i] = fb[i];
                    if (ule(62, 4) < st_last_cons) begin errors++; $display("FAIL TTL packet consumed went back"); end
                end
                h[66] = 8'h1E; h[67] = 8'h77; h[68] = 8'h17; h[69] = 8'h5A;
                for (int i = 70; i < 74; i++) h[i] = fb[i];          // sequence: checked below
                for (int i = 0; i < 4; i++) h[74 + i] = SESSION[8*i +: 8];
                h[78] = fb[78]; h[79] = TTL_NP; h[80] = BT[7:0]; h[81] = BT[15:8]; h[82] = 8'd2;
                for (int i = 0; i < 96; i++)
                    if (fb[i] !== h[i]) begin
                        errors++; $display("FAIL TTL header byte %0d: got %02x want %02x", i, fb[i], h[i]);
                    end
                if (last_seq >= 0 && seq != last_seq + 1) begin seq_errs++; errors++;
                    $display("FAIL frame sequence %0d after %0d", seq, last_seq); end
                last_seq = seq;
            end
            n = fb[78];
            if (n < 1 || n > EPF) begin errors++; $display("FAIL event count %0d", n); end
            for (int k = 0; k < EPF; k++) begin
                int o = 96 + 32 * k;
                if (k >= n) begin
                    for (int i = 0; i < 32; i++) if (fb[o + i] != 0) begin
                        errors++; $display("FAIL unused event slot %0d byte %0d = %02x", k, i, fb[o + i]); break;
                    end
                end else begin
                    longint t = ule(o, 8);
                    int idx = ule(o + 8, 4);
                    longint dr = ule(o + 12, 4);
                    int gen = ule(o + 28, 4);
                    byte unsigned holds = fb[o + 19];
                    ttl_events_rx++;
                    for (int i = TTL_NP; i < 8; i++) if (fb[o + 20 + i] != 0) begin
                        errors++; $display("FAIL count byte of input %0d >= N", i); end
                    if (last_idx >= 0 && idx <= last_idx) begin errors++;
                        $display("FAIL event index %0d after %0d", idx, last_idx); end
                    if (rx_idx.size() > 0 && dr < last_drops) begin errors++; $display("FAIL drops went back"); end
                    if (last_idx >= 0) idx_gap_sum += idx - last_idx - 1;
                    last_idx = idx; last_drops = dr;
                    rx_idx.push_back(idx); rx_t.push_back(t); rx_edges.push_back(fb[o + 16]);
                    rx_c7.push_back(fb[o + 27]); rx_drops.push_back(dr); rx_epoch.push_back(fb[o + 18]);
                    rx_port.push_back(dport); rx_gen.push_back(gen); rx_holds.push_back(holds);
                    if (check_exact) begin
                        if (exp_q.size() == 0) begin errors++; $display("FAIL unexpected event idx %0d t %0d", idx, t); end
                        else begin
                            ev_t e = exp_q.pop_front();
                            realtime lat = $realtime - e.pin;
                            if (t != e.t || idx != e.idx || dr != e.drops || fb[o + 16] != e.edges || fb[o + 17] != e.lvl) begin
                                errors++;
                                $display("FAIL event: got t=%0d idx=%0d drops=%0d edges=%02x lvl=%02x, want t=%0d idx=%0d drops=%0d edges=%02x lvl=%02x",
                                         t, idx, dr, fb[o + 16], fb[o + 17], e.t, e.idx, e.drops, e.edges, e.lvl);
                            end
                            if (gen != e.gen || holds != e.holds) begin
                                errors++;
                                $display("FAIL event idx %0d: time base generation %0d holds %0d, want %0d %0d",
                                         idx, gen, holds, e.gen, e.holds);
                            end
                            for (int i = 0; i < 8; i++) if (fb[o + 20 + i] != e.cnt[i]) begin
                                errors++; $display("FAIL event idx %0d count[%0d] %0d want %0d", idx, i, fb[o + 20 + i], e.cnt[i]);
                            end
                            if (lat > lat_max) lat_max = lat;
                            lat_sum += lat; lat_n++;
                        end
                    end
                end
            end
        end else if ((dport == TTL_PORT || dport == TTL_PORT2) && fb.size() == 66 && ule(42, 4) == 32'h5A17A5C0) begin
            // a §7 status packet (FC update / event) of the LINE FC measurement
            longint cons = ule(62, 4);
            st_pkts++;
            if (cons < st_last_cons) begin errors++; $display("FAIL status packet consumed went back"); end
            st_last_cons = cons;
            if (cons > tx_cons) tx_cons = cons;
            if (fc_q.size() == 0) begin errors++; $display("FAIL status packet without a grant"); end
            else begin
                realtime t0 = fc_q.pop_front();
                if (t0 >= 0) begin
                    realtime d = $realtime - t0;
                    fc_n[fc_cond]++; fc_sum[fc_cond] += d;
                    if (d > fc_max[fc_cond]) fc_max[fc_cond] = d;
                end
            end
        end else if (dport >= SAMP_PORT && dport < SAMP_PORT + 4) begin
            // VRT at 42: w0, sid, tsf hi, tsf lo; payload from 58
            longint tsf = (ule(50, 4) << 32) | ule(54, 4);
            int ns = (fb.size() - 58) / 4;
            samp_frames++;
            if (samp_next_tsf >= 0 && tsf != samp_next_tsf) begin
                if (allow_samp_gaps) samp_gaps_allowed++;
                else begin samp_gaps++; errors++;
                    $display("FAIL sample frame TSF %0d, want %0d", tsf, samp_next_tsf); end
            end
            samp_next_tsf = tsf + ns;
            for (int k = 0; k < ns; k++) begin
                bit [15:0] p = tsf + k;
                if (ule(58 + 4 * k, 4) != {~p, p}) begin samp_bad++; errors++;
                    $display("FAIL sample slot %0d of TSF %0d", k, tsf); break; end
            end
        end else if (fb.size() >= 14 && u16be(12) == 16'h0806) begin
            logic [479:0] f;
            int ok, want, got;
            f = arp_frame(1);
            ok = (fb.size() == 60);
            for (int i = 0; i < 60 && ok; i++) begin
                want = f[8*i +: 8]; got = fb[i];
                if (got != want) begin
                    ok = 0; $display("     ARP reply %0d byte %0d: %02x, want %02x", stat_got, i, got, want);
                end
            end
            if (!ok) begin errors++; $display("FAIL ARP reply %0d corrupted", stat_got); end
            if (stat_t0.size() > 0) begin
                realtime t0 = stat_t0.pop_front();
                realtime ti = arp_in_q.size() ? arp_in_q.pop_front() : t0;
                realtime td = arp_drv_q.size() ? arp_drv_q.pop_front() : t0;
                realtime tg = arp_gr_q.size() ? arp_gr_q.pop_front() : ti;
                realtime w = $realtime - t0;
                if (w > stat_max_wait) begin
                    stat_max_wait = w;
                    arp_w_of_max = '{ti - t0, tg - ti, $realtime - tg};
                end
                if (ti - t0 > arp_w_max[0]) arp_w_max[0] = ti - t0;
                if (td - t0 > arp_drv_max) arp_drv_max = td - t0;
                if (tg - ti > arp_w_max[1]) arp_w_max[1] = tg - ti;
                if ($realtime - tg > arp_w_max[2]) arp_w_max[2] = $realtime - tg;
                if (w > 2500.0 && n_long_arp++ < 12)
                    $display("     ARP reply %0d waited %0.1f ns = queued->player RX %0.1f (of it in the bench's RX queue %0.1f) + ->granted %0.1f + ->tlast %0.1f (phase %0d, %0d frames queued)",
                             stat_got, w, ti - t0, td - t0, tg - ti, $realtime - tg, fc_cond, prx_q.size());
            end
            stat_got++;
        end else begin
            errors++; $display("FAIL unknown frame, %0d bytes, port %0d", fb.size(), dport);
        end
        fb.delete();
    endtask

    always @(posedge tx_clk) begin
        if (!tx_rstn) begin
            fb.delete(); last_seq = -1;       // a link reset: the frame sequence restarts
        end else if (m_tvalid && m_tready) begin
            for (int i = 0; i < 64; i++) if (m_tkeep[i]) fb.push_back(m_tdata[8*i +: 8]);
            if (m_tlast) frame_done();
        end
    end

    // The documented stamp of a test-generator edge: the timekeeper at its
    // detection (LAT = 4 beats after the beat the generator level changed in)
    // minus LAT beats -- so an edge detected after a time load is in the new base.
    // A rise of the generator level is an edge of input 7 only while the mux
    // selects the generator for it (test_q[7] in the same cycle: the level
    // and the mask go through equal delays), so TTL_TEST crossing to adc_clk
    // after the write is modelled, not raced.
    longint gen_exp [$];
    bit gen_watch = 0, gen_prev = 0;
    initial forever begin
        @(posedge adc_clk); #0.2;
        if (gen_watch && dut.g_ttl_adc.tlev && !gen_prev && dut.g_ttl_adc.test_q[7])
            fork begin repeat (LAT) @(posedge adc_clk); #0.2; gen_exp.push_back(dut.now_d - LAT * BT); end join_none
        gen_prev = dut.g_ttl_adc.tlev;
    end

    reg [31:0] r, lo, hi;

    // ---- driving pins
    // Drive `pins` to `v` 0.1 ns after an adc_clk edge; record the expected
    // event (if a selected edge) with that beat's time.
    task automatic drive(input bit [7:0] v);
        bit [7:0] old, e;
        @(posedge adc_clk); #0.1;
        old = pins; pins = v;
        e = ((v & ~old & rise_m) | (~v & old & fall_m)) & NMASK;
        if (e != 0) begin
            ev_t x;
            x.t = dut.now_d; x.idx = nev_model; x.drops = drops_model; x.edges = e; x.lvl = v & NMASK; x.pin = $realtime;
            x.gen = gen_model; x.holds = holds_model;
            for (int i = 0; i < 8; i++) begin
                if (e[i]) cnt_model[i]++;
                x.cnt[i] = cnt_model[i] & 8'hFF;
            end
            nev_model++;
            exp_q.push_back(x);
        end
    endtask
    // an expected event with an explicit time (the time-load cases)
    task automatic expect_ev(input longint t, input bit [7:0] e, input bit [7:0] lvl);
        ev_t x;
        x.t = t; x.idx = nev_model; x.drops = drops_model; x.edges = e; x.lvl = lvl; x.pin = $realtime;
        x.gen = gen_model; x.holds = holds_model;
        for (int i = 0; i < 8; i++) begin
            if (e[i]) cnt_model[i]++;
            x.cnt[i] = cnt_model[i] & 8'hFF;
        end
        nev_model++;
        exp_q.push_back(x);
    endtask
    // TIME_CTRL: a write while the previous load is still crossing is
    // ignored (no read-back): wait until its handshake is idle
    task automatic time_ctrl(input [31:0] d);
        while (dut.tset_send_a || dut.tset_rcv_a) @(posedge axi_clk);
        axi_wr(16'h2C, d);
    endtask
    // Missed events the frames account for, among the received events from
    // position i0 on: each gap between two received events is the FIFO's
    // drops between them (the drops fields) plus, across an epoch change, the
    // events a reset discarded; what is left would be a loss on the wire.
    // drops0: TTL_DROPS when the window began (the gap before rx[i0]).
    longint acc_fifo, acc_reset;
    function automatic longint accounted(int i0, longint drops0);
        acc_fifo = rx_drops[i0] - drops0; acc_reset = 0;
        for (int k = i0 + 1; k < rx_idx.size(); k++) begin
            longint gap = rx_idx[k] - rx_idx[k - 1] - 1, fifo = rx_drops[k] - rx_drops[k - 1];
            acc_fifo += fifo;
            if (rx_epoch[k] != rx_epoch[k - 1]) acc_reset += gap - fifo;
        end
        return acc_fifo + acc_reset;
    endfunction
    task automatic sync_model();
        axi_rd(16'hB0, r); drops_model = r;
        axi_rd(16'hAC, r); nev_model = r;
        for (int i = 0; i < 8; i++) begin axi_rd(16'hD0 + 4 * i, r); cnt_model[i] = r; end
        axi_rd(16'hF4, r); gen_model = r;
        axi_rd(16'hF0, r); holds_model = r[15:8];
    endtask
    task automatic set_masks(input bit [7:0] r, input bit [7:0] f);
        axi_wr(16'h98, r); axi_wr(16'h9C, f); rise_m = r; fall_m = f; settle;
    endtask
    task automatic wait_drained(input int max_us = 200);
        realtime t0 = $realtime;
        while ((exp_q.size() != 0) && ($realtime - t0 < max_us * 1000.0)) #100;
        repeat (200) @(posedge tx_clk);
    endtask

    // ---- TTL_NP != 8: a smaller build
    task automatic small_test();
        int i0; bit ok = 1; reg [31:0] r0, c0;
        axi_rd(16'h90, r); check("small N: FEATURES", r, FEAT);
        axi_wr(16'h98, 8'hFF); axi_rd(16'h98, r); check("small N: TTL_RISE cut to the inputs", r, NMASK);
        axi_wr(16'h98, 8'h00);
        axi_wr(16'hA0, 8'hFF); axi_rd(16'hA0, r); check("small N: TTL_TEST cut to the inputs", r, NMASK);
        axi_wr(16'hA0, 8'h00); settle;
        axi_rd(16'hAC, r); check("small N: the generator with every edge off: no event", r, 0);
        subscribe(HMAC, HIP, TTL_PORT);
        set_masks(8'hFF, 8'hFF); rise_m = NMASK; fall_m = NMASK;
        // inputs >= N: ignored
        for (int k = 0; k < 4; k++) begin drive(~NMASK); repeat (9) @(posedge adc_clk); drive(8'h00); end
        settle;
        axi_rd(16'hAC, r); check("small N: inputs >= N produce nothing", r, 0);
        // no TTL outputs (TTL_OUT_N 0): page 1 reads 0 and a write there
        // reaches nothing -- not the page-0 register it would alias (0x104
        // -> CTRL 0x04, 0x108 -> STREAM_CMD 0x08)
        axi_rd(16'h04, r0); axi_rd(16'h74, c0);
        axi_wr(16'h104, 32'h3); axi_wr(16'h108, 32'h1); settle;
        axi_rd(16'h04, r); check("no outputs: a page-1 write leaves CTRL alone", r, r0);
        axi_rd(16'h08, r); check("no outputs: a page-1 write sends no stream command", r & 3, 0);
        axi_rd(16'h74, r); check("no outputs: no stream command accepted", r - c0, 0);
        begin
            int nz = 0;
            for (int a = 'h100; a <= 'h140; a += 4) begin axi_rd(a[15:0], r); if (r != 0) nz++; end
            check("no outputs: page 1 (0x100..0x140) reads 0", nz, 0);
        end
        exp_q.delete();
        // inputs < N: exact events, two in one beat, counts of inputs >= N zero
        set_masks(NMASK, 8'h00);
        drive(8'h01); repeat (20) @(posedge adc_clk);
        drive(NMASK); repeat (20) @(posedge adc_clk);
        drive(8'h00); repeat (20) @(posedge adc_clk);
        drive(NMASK | 8'hF0); repeat (20) @(posedge adc_clk);
        drive(8'h00);
        wait_drained();
        check("small N: every event as expected", exp_q.size(), 0);
        for (int i = 0; i < 8; i++) begin
            axi_rd(16'hD0 + 4 * i, r);
            check($sformatf("small N: TTL_COUNT[%0d]", i), r, (i < TTL_NP) ? cnt_model[i] : 0);
        end
        // the generator on the top input: exact spacing
        check_exact = 0; i0 = rx_idx.size();
        axi_wr(16'hA4, 7); axi_wr(16'h98, 8'h00); axi_wr(16'h98, 1 << (TTL_NP - 1));
        axi_wr(16'hA0, 1 << (TTL_NP - 1));
        repeat (3000) @(posedge adc_clk);
        axi_wr(16'hA0, 8'h00); axi_wr(16'h98, 8'h00);
        repeat (40000) @(posedge tx_clk);
        for (int k = i0 + 2; k < rx_idx.size() - 1; k++) if (rx_t[k] - rx_t[k - 1] != 14 * BT) ok = 0;
        check("small N: generator events (> 50)", rx_idx.size() - i0 > 50, 1);
        check("small N: generator spacing 2 x HALF exactly", ok, 1);
        if (errors == 0) $display("TTL_PASS S_WIDTH=%0d TTL_N=%0d", S_WIDTH, TTL_NP);
        else $display("TTL_FAIL %0d errors", errors);
    endtask

    // ---- TOUT = 1: the timed TTL outputs (ttl_out.v) looped back to the inputs
    //      (output k -> input 7 - k): every edge an output makes is stamped
    //      by the input path; C = stamp - (the first tick of T's beat)
    task automatic wait_rx(input int n, input int max_us = 3000);
        realtime t0 = $realtime;
        while ((rx_idx.size() < n) && ($realtime - t0 < max_us * 1000.0)) #200;
        if (rx_idx.size() < n) begin
            errors++; $display("ERROR TOUT: wait_rx timed out: %0d input events, want %0d", rx_idx.size(), n);
        end
        repeat (100) @(posedge tx_clk);
    endtask
    // the accounting identity: PUSHED = EXECUTED + LATE + FLUSHED + QUEUED
    // (after a settle with nothing in flight)
    task automatic tacct(input string nm);
        reg [31:0] p, e, l, f, q;
        settle;
        axi_rd(16'h13C, p); axi_rd(16'h120, e); axi_rd(16'h124, l); axi_rd(16'h130, f); axi_rd(16'h11C, q);
        $display("     %s: PUSHED %0d EXECUTED %0d LATE %0d FLUSHED %0d QUEUED %0d", nm, p, e, l, f, q);
        check({"TOUT: ", nm, ": PUSHED = EXECUTED + LATE + FLUSHED + QUEUED"}, p, e + l + f + q);
    endtask
    // a change of the time base (set_time, a hold) reaches the
    // register side with the status snapshot: what the daemon does -- wait
    // for the purge count (EPOCH [23:16]) to move and busy ([24]) to clear
    task automatic tpurged(input string nm, input [7:0] p);
        reg [31:0] e; int n = 0;
        do begin axi_rd(16'h140, e); n++; repeat (10) @(posedge adc_clk); end while ((e[23:16] == p || e[24]) && n < 4000);
        check({"TOUT: ", nm, ": purged (EPOCH purges moved, busy clear)"}, e[23:16] != p && !e[24], 1);
    endtask
    task automatic tpush(input longint t, input bit [7:0] m, input bit [7:0] v);
        axi_wr(16'h110, t[31:0]); axi_wr(16'h114, t[63:32]); axi_wr(16'h118, {16'd0, v, m});
    endtask
    function automatic longint bt_of(input longint t); return t - (t % BT); endfunction
    // C (input stamp - first tick of T's beat), measured by tout_test
    longint tC = -1;
    // output 2 -> input 5: an input event with bit 5
    function automatic int n_out2(input int from);
        int n = 0;
        for (int k = from; k < rx_idx.size(); k++) if (rx_edges[k] & 8'h20) n++;
        return n;
    endfunction
    // s_axis_tvalid low: device time stands still, an event is
    // never early: it lands on its beat (stamp T + C, device time) when the
    // time resumes; also with the stall beginning one beat before T's beat
    task automatic tout_stall();
        longint T; int i0, early;
        for (int j = 0; j < 2; j++) begin
            i0 = rx_idx.size(); early = 0;
            T = bt_of(dut.now_d + 600 * BT);
            tpush(T, 8'h04, 8'h04); tpush(T + 4 * BT, 8'h04, 8'h00);
            if (j == 0) while (dut.now_d < T - 300 * BT) @(posedge adc_clk);
            else        while (dut.now_d < T - BT) @(posedge adc_clk);
            #0.1 adc_tvalid = 0;
            repeat (1000) begin @(posedge adc_clk); if (tout_pin[2]) early++; end
            #0.1 adc_tvalid = 1;
            wait_rx(i0 + 1); settle;
            check($sformatf("TOUT: stall %0d: the output did not move while time stood still", j), early, 0);
            check($sformatf("TOUT: stall %0d: the event at T + C (device time)", j),
                  (rx_idx.size() >= i0 + 1) && (rx_t[i0] == T + tC) && (rx_edges[i0] == 8'h20), 1);
            repeat (3000) @(posedge tx_clk);
        end
        tacct("stall");
    endtask
    // the retune bracket with events queued (section 15 has none queued):
    // hold, tvalid low, runt pulses, a stop, a new period, the time loaded,
    // the release -- with an event before the hold (fires at T + C) and
    // events far ahead (flushed; their T comes again in the new base: none
    // fires), then a new event fires at its T + C in the new clock
    task automatic tout_retune();
        reg [31:0] f0, l0, e0, e1, r; longint T1, T2, V3; int i0;
        axi_rd(16'h130, f0); axi_rd(16'h124, l0); i0 = rx_idx.size();
        T1 = bt_of(dut.now_d + 400 * BT);
        T2 = bt_of(dut.now_d + 100000 * BT);
        tpush(T1, 8'h04, 8'h04); tpush(T1 + 4 * BT, 8'h04, 8'h00);
        for (int k = 0; k < 6; k++) tpush(T2 + k * 3 * BT, 8'h04, k[0] ? 8'h00 : 8'h04);
        wait_rx(i0 + 1);
        check("TOUT: retune: the event before the hold at T + C", (rx_idx.size() >= i0 + 1) && (rx_t[i0] == T1 + tC), 1);
        i0 = rx_idx.size();
        axi_rd(16'h140, e0);
        axi_wr(16'hF0, 1);
        r = 0; for (int k = 0; k < 100 && !r[1]; k++) axi_rd(16'hF0, r);
        check("TOUT: retune: TTL_HOLD applied", r[1], 1);
        tpurged("retune hold", e0[23:16]);
        adc_tvalid = 0; repeat (200) @(posedge adc_clk);
        for (int k = 0; k < 64; k++) begin adc_half = 0.05 * $urandom_range(2, 40); @(posedge adc_clk); end
        adc_run = 0; #3000; adc_half = 2 * ADC_HALF; adc_run = 1;
        adc_tvalid = 1; repeat (200) @(posedge adc_clk);
        V3 = T2 - 500 * BT;                                     // the old T2 values come again soon
        axi_rd(16'h140, e1);
        axi_wr(16'h24, V3[31:0]); axi_wr(16'h28, V3[63:32]); time_ctrl(1);
        tpurged("retune load", e1[23:16]);
        axi_wr(16'hF0, 0); settle;
        while (dut.now_d < T2 + 100 * BT) @(posedge adc_clk);
        repeat (3000) @(posedge tx_clk); settle;
        check("TOUT: retune: nothing fired from the hold on", n_out2(i0), 0);
        axi_rd(16'h130, r); check("TOUT: retune: the 6 queued far ahead flushed", r - f0, 6);
        axi_rd(16'h124, r); check("TOUT: retune: none late", r - l0, 0);
        tacct("retune");
        i0 = rx_idx.size();
        T1 = bt_of(dut.now_d + 400 * BT);
        tpush(T1, 8'h04, 8'h04); tpush(T1 + 4 * BT, 8'h04, 8'h00);
        wait_rx(i0 + 2);
        check("TOUT: retune: a new event at T + C in the new clock", (rx_idx.size() >= i0 + 1) && (rx_t[i0] == T1 + tC), 1);
        // back to the bench clock (the same bracket, unchecked)
        axi_rd(16'h140, e0); axi_wr(16'hF0, 1); tpurged("retune back: hold", e0[23:16]);
        adc_tvalid = 0; adc_run = 0; #3000; adc_half = ADC_HALF; adc_run = 1; adc_tvalid = 1;
        axi_wr(16'hF0, 0); settle; repeat (3000) @(posedge tx_clk);
        tacct("retune back");
    endtask
    task automatic tout_test();
        int i0, n0, bad; longint T, C, c1, W, tpu;
        reg [31:0] x, e0, l0, f0, s0, cnt0 [8], cnt1 [8];
        tpu = longint'(BT * 1000.0 / (2.0 * adc_half));          // ticks per us
        axi_rd(16'h90, x); check("TOUT: FEATURES [4] timed TTL outputs", (x >> 4) & 1, 1);
        axi_rd(16'h100, x);
        check("TOUT: TTL_OUT_INFO N 8, revision 2, D_OUT 2, depth 512", x, (512 << 16) | (2 << 8) | (2 << 4) | 8);
        subscribe(HMAC, HIP, TTL_PORT); axi_wr(16'hC8, 640); settle;
        check_exact = 0;
        set_masks(8'hFF, 8'hFF);
        // OE off (reset): the outputs drive nothing, the inputs see nothing
        i0 = rx_idx.size();
        axi_wr(16'h108, 32'h0000_FFFF); repeat (300) @(posedge adc_clk);
        axi_wr(16'h108, 32'h0000_00FF); repeat (300) @(posedge adc_clk);
        repeat (3000) @(posedge tx_clk);
        check("TOUT: OE off (high-Z): no input edge", rx_idx.size() - i0, 0);
        axi_rd(16'h108, x); check("TOUT: OE off: pins read back high (open)", (x >> 16) & 8'hFF, 8'hFF);
        axi_wr(16'h104, 8'hFF); settle;                   // OE on, levels 0: every input falls once
        repeat (20000) @(posedge tx_clk);
        // which input sees which output (what ttl_loop_check.py does on hardware)
        bad = 0;
        for (int k = 0; k < 8; k++) begin
            for (int i = 0; i < 8; i++) axi_rd(16'hD0 + 4 * i, cnt0[i]);
            axi_wr(16'h108, {16'd0, 8'(1 << k), 8'(1 << k)}); repeat (50) @(posedge adc_clk);
            axi_wr(16'h108, {16'd0, 8'h00, 8'(1 << k)}); repeat (50) @(posedge adc_clk);
            settle;
            for (int i = 0; i < 8; i++) begin
                axi_rd(16'hD0 + 4 * i, cnt1[i]);
                if ((cnt1[i] - cnt0[i]) != ((i == 7 - k) ? 2 : 0)) bad++;
            end
        end
        check("TOUT: SET on output k moves input 7 - k only (2 edges)", bad, 0);
        repeat (20000) @(posedge tx_clk);
        // C at every phase of T in the beat: output 2 -> input 5
        C = -1; bad = 0;
        for (int ph = 0; ph < BT; ph += (BT >= 4 ? BT / 4 : 1)) begin
            i0 = rx_idx.size();
            T = dut.now_d + 400 * BT + ph;
            tpush(T, 8'h04, 8'h04); tpush(T + 40 * BT, 8'h04, 8'h00);
            wait_rx(i0 + 2);
            if (rx_idx.size() < i0 + 2) begin bad++; continue; end
            c1 = rx_t[i0] - bt_of(T);
            if (C < 0) C = c1;
            if (c1 != C || rx_t[i0 + 1] - rx_t[i0] != 40 * BT || rx_edges[i0] != 8'h20) bad++;
        end
        $display("TTL_OUT_LOOP S_WIDTH=%0d: C = %0d ticks = %0d beats (beat %0d ticks): input stamp - first tick of T's beat",
                 S_WIDTH, C, C / BT, BT);
        check("TOUT: C the same at every phase of T (and 40-beat pulses exact)", bad, 0);
        tC = C;
        // pulses of 1 beat, 2 beats, 1 us, 1 ms
        for (int j = 0; j < 4; j++) begin
            int w [4] = '{1, 2, -1, -1000};           // beats (> 0) or us (< 0)
            W = (w[j] > 0) ? w[j] * BT : -w[j] * tpu;
            i0 = rx_idx.size();
            T = bt_of(dut.now_d + 400 * BT);
            tpush(T, 8'h04, 8'h04); tpush(T + W, 8'h04, 8'h00);
            wait_rx(i0 + 2, 3000);
            check($sformatf("TOUT: pulse %0d ticks: rise at T + C, fall at T + W + C", W),
                  (rx_idx.size() >= i0 + 2) && (rx_t[i0] == T + C) && (rx_t[i0 + 1] == bt_of(T + W) + C), 1);
        end
        // 512 back-to-back events, one beat apart (the minimum spacing):
        // output 2 toggles every beat; input 5 time-stamps its rising edges
        set_masks(8'h20, 8'h00);
        axi_rd(16'h120, e0); axi_rd(16'h124, l0);
        i0 = rx_idx.size();
        T = bt_of(dut.now_d + 200 * tpu);
        for (int k = 0; k < 512; k++) tpush(T + k * BT, 8'h04, k[0] ? 8'h00 : 8'h04);
        wait_rx(i0 + 256, 3000); settle;
        axi_rd(16'h120, x); check("TOUT: 512 back to back: executed", x - e0, 512);
        axi_rd(16'h124, x); check("TOUT: 512 back to back: none late", x - l0, 0);
        check("TOUT: 512 back to back: 256 rising edges stamped", rx_idx.size() - i0, 256);
        bad = 0;
        for (int k = 0; k < 256 && i0 + k < rx_t.size(); k++) if (rx_t[i0 + k] != T + 2 * k * BT + C) bad++;
        check("TOUT: 512 back to back: every edge at T + C exactly", bad, 0);
        set_masks(8'hFF, 8'hFF);
        // a full queue: DEPTH + 3 (FWFT register, prefetch, head) accepted,
        // the rest refused and counted (FULL); a FLUSH discards them all and
        // none fires
        begin
            reg [31:0] p0, fu0, fl0, ep0, b0;
            axi_rd(16'h13C, p0); axi_rd(16'h12C, fu0); axi_rd(16'h130, fl0); i0 = rx_idx.size();
            T = bt_of(dut.now_d + 4000000 * BT);
            for (int k = 0; k < 520; k++) tpush(T + k * BT, 8'h40, 8'h40);   // one event per beat
            axi_rd(16'h13C, x); check("TOUT: full: DEPTH + 3 = 515 accepted", x - p0, 515);
            axi_rd(16'h12C, x); check("TOUT: full: 5 refused (FULL)", x - fu0, 5);
            // QUEUED = accepted - resolved: the 515 held, exact once the
            // snapshot has caught up
            settle; axi_rd(16'h11C, x); check("TOUT: full: QUEUED 515", x, 515);
            tacct("full");
            axi_rd(16'h140, ep0); axi_rd(16'h144, b0);
            axi_wr(16'h10C, 32'h200);                       // FLUSH
            axi_rd(16'h10C, x); check("TOUT: FLUSH: busy (CTRL [17]) at once", (x >> 17) & 1, 1);
            tpush(bt_of(dut.now_d + 2000 * BT), 8'h40, 8'h40); // right after the FLUSH: refused, counted
            axi_rd(16'h144, x); check("TOUT: FLUSH: a push during the purge refused (BUSY)", x - b0, 1);
            tpurged("FLUSH", ep0[23:16]);
            axi_rd(16'h130, x); check("TOUT: full then FLUSH: 515 discarded", x - fl0, 515);
            axi_rd(16'h11C, x); check("TOUT: full then FLUSH: QUEUED 0", x, 0);
            axi_rd(16'h140, x); check("TOUT: FLUSH: EPOCH flush count one up", 4'(x[3:0] - ep0[3:0]), 1);
            check("TOUT: full then FLUSH: nothing fired", rx_idx.size() - i0, 0);
            tacct("FLUSH");
        end
        // late: not executed, counted; out of order: refused
        axi_rd(16'h124, l0); axi_rd(16'h128, s0); i0 = rx_idx.size();
        tpush(dut.now_d - 10 * BT, 8'h08, 8'h08);
        repeat (300) @(posedge adc_clk); repeat (5000) @(posedge tx_clk);
        axi_rd(16'h124, x); check("TOUT: late: counted", x - l0, 1);
        check("TOUT: late: not executed (no input edge)", rx_idx.size() - i0, 0);
        axi_rd(16'h10C, x); check("TOUT: late: sticky flag", (x >> 16) & 1, 1);
        T = bt_of(dut.now_d + 2000 * BT);
        tpush(T, 8'h08, 8'h08); tpush(T - BT, 8'h08, 8'h00);
        axi_rd(16'h128, x); check("TOUT: out of order: SEQ_ERR", x - s0, 1);
        wait_rx(i0 + 1); repeat (3000) @(posedge tx_clk);
        check("TOUT: out of order: the in-order event fired once, at T + C, on input 4",
              (rx_idx.size() == i0 + 1) && (rx_t[i0] == T + C) && (rx_edges[i0] == 8'h10), 1);
        // a second event in the same beat: refused (SEQ_ERR), never dropped as late
        axi_rd(16'h124, l0); axi_rd(16'h128, s0); axi_rd(16'h13C, x); n0 = x;
        T = bt_of(dut.now_d + 2000 * BT);
        tpush(T, 8'h08, 8'h00); tpush(T + BT - 1, 8'h10, 8'h10);
        axi_rd(16'h128, x); check("TOUT: same beat: the second refused (SEQ_ERR)", x - s0, 1);
        axi_rd(16'h13C, x); check("TOUT: same beat: the first accepted", x - n0, 1);
        while (dut.now_d < T + 100 * BT) @(posedge adc_clk);
        settle; axi_rd(16'h124, x); check("TOUT: same beat: nothing late", x - l0, 0);
        axi_wr(16'h108, 32'h0000_00FF); repeat (3000) @(posedge tx_clk);
        // a set_time (load now) flushes what is queued: it never fires
        axi_rd(16'h130, f0); i0 = rx_idx.size();
        T = dut.now_d + 3000 * BT;
        for (int k = 0; k < 4; k++) tpush(T + k * 10 * BT, 8'h10, k[0] ? 8'h00 : 8'h10);
        axi_rd(16'h140, e0);
        c1 = dut.now_d - 2000 * BT;                 // set_time 2000 beats back: T comes again soon
        axi_wr(16'h24, c1[31:0]); axi_wr(16'h28, c1[63:32]); time_ctrl(1);
        tpurged("set_time", e0[23:16]);
        while (dut.now_d < T + 100 * BT) @(posedge adc_clk);
        repeat (5000) @(posedge tx_clk);
        axi_rd(16'h130, x); check("TOUT: set_time: the 4 queued events discarded", x - f0, 4);
        check("TOUT: set_time: none fired (old or new base)", rx_idx.size() - i0, 0);
        axi_rd(16'h140, x); check("TOUT: EPOCH r: one time-base change more", 4'(x[11:8] - e0[11:8]), 1);
        check("TOUT: EPOCH purges: one more", 8'(x[23:16] - e0[23:16]), 1);
        tacct("set_time");
        // after it: a new event fires at its T in the new base
        i0 = rx_idx.size();
        T = bt_of(dut.now_d + 400 * BT);
        tpush(T, 8'h10, 8'h10); tpush(T + 4 * BT, 8'h10, 8'h00);
        wait_rx(i0 + 2);
        check("TOUT: after set_time: the new event at T + C", (rx_idx.size() >= i0 + 2) && (rx_t[i0] == T + C), 1);
        // a retune holds the inputs (TTL_HOLD): the queue is flushed
        axi_rd(16'h130, f0); i0 = rx_idx.size();
        T = dut.now_d + 4000 * BT;
        tpush(T, 8'h10, 8'h10); tpush(T + 4 * BT, 8'h10, 8'h00);
        axi_rd(16'h140, e0);
        axi_wr(16'hF0, 1); tpurged("TTL_HOLD", e0[23:16]);
        while (dut.now_d < T + 100 * BT) @(posedge adc_clk);
        axi_wr(16'hF0, 0); settle; repeat (5000) @(posedge tx_clk);
        axi_rd(16'h130, x); check("TOUT: TTL_HOLD (retune): the 2 queued events discarded", x - f0, 2);
        check("TOUT: TTL_HOLD: none fired", rx_idx.size() - i0, 0);
        tacct("TTL_HOLD");
        tout_stall();
        tout_retune();
        // apply_late: a late event is executed at once
        axi_wr(16'h10C, 1); i0 = rx_idx.size();
        tpush(dut.now_d - 10 * BT, 8'h10, 8'h10);
        wait_rx(i0 + 1);
        check("TOUT: apply_late: the late event executed at once", rx_idx.size() - i0, 1);
        axi_wr(16'h10C, 0); axi_wr(16'h108, 32'h0000_00FF);
        // OE off again: high-Z, the inputs see nothing
        repeat (3000) @(posedge tx_clk);
        axi_wr(16'h104, 0); settle;                       // levels 0 -> open: every input rises once
        repeat (20000) @(posedge tx_clk); i0 = rx_idx.size();
        axi_wr(16'h108, 32'h0000_FFFF); repeat (300) @(posedge adc_clk); repeat (3000) @(posedge tx_clk);
        check("TOUT: OE off again: no input edge", rx_idx.size() - i0, 0);
        if (errors == 0) $display("TTL_PASS S_WIDTH=%0d TOUT", S_WIDTH);
        else $display("TTL_FAIL %0d errors", errors);
    endtask

    // ---- LINE = 1: the link-saturation run
    task automatic storm(input int gap, input int adc_cycles, output int ev, output int dr, output int got);
        int i0, e0, d0;
        axi_wr(16'hC8, gap);
        axi_rd(16'hB0, r); d0 = r; axi_rd(16'hAC, r); e0 = r;
        i0 = rx_idx.size();
        axi_wr(16'h98, 8'h80); axi_wr(16'h9C, 8'h80); axi_wr(16'hA4, 1);
        axi_wr(16'hA0, 8'h80);
        repeat (adc_cycles) @(posedge adc_clk);
        axi_wr(16'hA0, 8'h00); axi_wr(16'h98, 8'h00); axi_wr(16'h9C, 8'h00);
        repeat (90000) @(posedge tx_clk);
        axi_rd(16'hAC, r); ev = r - e0; axi_rd(16'hB0, r); dr = r - d0;
        got = rx_idx.size() - i0;
    endtask
    task automatic line_test();
        int ovf0, ev, dr, got, hwm;
        check("LINE run: S_WIDTH 512", S_WIDTH, 512);
        subscribe(HMAC, HIP, TTL_PORT);
        axi_wr(16'h38, HMAC[31:0]); axi_wr(16'h3C, HMAC[47:32]); axi_wr(16'h44, HIP);
        axi_wr(16'h4C, SAMP_PORT); axi_wr(16'h50, 2); axi_wr(16'h54, 2048);
        // the player: TX stream playing (dac_src 1), FC every 32 words
        axi_wr(16'h802C, 32); axi_wr(16'h8004, 32'h3);
        link_mode = 2; stat_on = 1;
        axi_wr(16'h04, 32'h7);                         // enable + pattern + clear stats
        axi_wr(16'h08, 32'h101);                       // start_cont now
        // 1. no TTL: the stream alone fills the line
        repeat (40000) @(posedge tx_clk);
        axi_rd(16'h68, r); check("line: no TTL, OVERFLOWS", r, 0);
        axi_rd(16'h70, hwm);
        $display("     line: no TTL: %0d sample frames, data FIFO high-water mark %0d of 1024 words", samp_frames, hwm);
        // 2. lone events on the saturated line: latency
        check_exact = 1;
        sync_model();
        set_masks(8'h01, 8'h00);
        lat_max = 0; lat_sum = 0; lat_n = 0;
        for (int k = 0; k < 60; k++) begin
            drive(8'h01); #($urandom_range(2000, 4500));
            drive(8'h00); #($urandom_range(2000, 4500));
        end
        wait_drained();
        check("line: lone events all received", exp_q.size(), 0);
        check("line: 60 lone events measured", lat_n, 60);
        $display("TTL_LATENCY line-rate S_WIDTH=%0d: max %0.1f ns (%0.1f beats), mean %0.1f ns over %0d events",
                 S_WIDTH, lat_max, lat_max / (2 * ADC_HALF), lat_sum / lat_n, lat_n);
        set_masks(8'h00, 8'h00);
        check_exact = 0;
        // 3. the FC baseline: TX bursts to the player, its FC updates
        //    through the arbiter against the saturated line, no TTL storm
        fc_cond = 0; tx_on = 1;
        repeat (120000) @(posedge adc_clk);
        axi_rd(16'h68, r); check("line: TX bursts + FC updates, no storm: OVERFLOWS", r, 0);
        // 4. a storm at the default rate limit
        axi_wr(16'h04, 32'h7);                         // clear the high-water mark
        fc_cond = 1;
        storm(1024, 120000, ev, dr, got);
        axi_rd(16'h68, r); check("line: storm at TTL_GAP 1024, OVERFLOWS", r, 0);
        axi_rd(16'h70, hwm);
        $display("     line: storm at gap 1024: %0d events, %0d dropped, %0d received; data FIFO high-water mark %0d",
                 ev, dr, got, hwm);
        check("line: storm events = received + dropped", ev, got + dr);
        // 5. the same storm at the rate limit's floor (TTL_GAP 640: a write
        //    of 1 reads 640): 312 bytes of line per 640 cycles, 1.26 % of the
        //    line -- the stream (98.3 %) and the ARP replies still fit, so no
        //    sample packet may be dropped
        axi_wr(16'h04, 32'h7);                         // clear the high-water mark
        fc_cond = 2;
        storm(1, 120000, ev, dr, got);
        axi_rd(16'hC8, r); check("line: TTL_GAP 1 reads the floor 640", r, 640);
        axi_rd(16'h68, r); axi_rd(16'h70, hwm);
        $display("     line: storm at gap 640 (the floor): %0d events, %0d dropped, %0d received; data FIFO high-water mark %0d, %0d sample packets dropped",
                 ev, dr, got, hwm, r);
        check("line: storm events = received + dropped (gap 640)", ev, got + dr);
        check("line: at the floor no sample packet dropped (OVERFLOWS)", r, 0);
        tx_on = 0;
        axi_wr(16'h08, 32'h100);
        stat_on = 0;
        repeat (20000) @(posedge tx_clk);
        check("line: TSF gaps", samp_gaps, 0);
        check("line: bad payload", samp_bad, 0);
        check("line: ARP requests all answered", stat_got, stat_sent);
        $display("     line: ARP replies %0d, longest wait from the request to the reply's tlast %0.1f ns",
                 stat_got, stat_max_wait);
        $display("     line: that wait = queued -> in the player %0.1f + -> granted %0.1f + -> tlast %0.1f ns; maxima of each part %0.1f / %0.1f / %0.1f ns",
                 arp_w_of_max[0], arp_w_of_max[1], arp_w_of_max[2], arp_w_max[0], arp_w_max[1], arp_w_max[2]);
        $display("     line: longest wait of a request in the bench's RX queue (behind TX sample packets) %0.1f ns", arp_drv_max);
        check("line: TTL frame sequence errors", seq_errs, 0);
        check("line: TX bursts sent (>= 60)", tx_bursts >= 60, 1);
        axi_rd(16'h8058, r); check("line: no TX underflow inside a burst", r, 0);
        $display("FC_DELAY line-rate no storm      : %0d FC/status packets, max %0.1f ns, mean %0.1f ns (due in the player -> tlast on the arbiter output)",
                 fc_n[0], fc_max[0], fc_n[0] ? fc_sum[0] / fc_n[0] : 0.0);
        $display("FC_DELAY line-rate storm gap 1024: %0d FC/status packets, max %0.1f ns, mean %0.1f ns",
                 fc_n[1], fc_max[1], fc_n[1] ? fc_sum[1] / fc_n[1] : 0.0);
        $display("FC_DELAY line-rate storm gap 640 : %0d FC/status packets, max %0.1f ns, mean %0.1f ns",
                 fc_n[2], fc_max[2], fc_n[2] ? fc_sum[2] / fc_n[2] : 0.0);
        check("line: FC updates measured, no storm (>= 30)", fc_n[0] >= 30, 1);
        check("line: FC updates measured, storm gap 1024 (>= 30)", fc_n[1] >= 30, 1);
        check("line: FC updates measured, storm gap 640 (>= 30)", fc_n[2] >= 30, 1);
        if (errors == 0) $display("TTL_PASS S_WIDTH=%0d LINE", S_WIDTH);
        else $display("TTL_FAIL %0d errors", errors);
    endtask

    int drops0, ev0, frames0, c;

    initial begin
        repeat (20) @(posedge axi_clk);
        axi_rstn = 1; tx_rstn = 1; adc_rstn = 1;
        repeat (60) @(posedge axi_clk);

        axi_rd(16'h90, r); check("FEATURES = TTL inputs + TTL outputs", r, FEAT);
        axi_rd(16'h94, r); check("TTL_INFO = depth 512, 6 per packet, revision 2, N", r, (512 << 16) | (6 << 8) | (2 << 4) | TTL_NP);
        axi_rd(16'hC8, r); check("TTL_GAP reset", r, 1024);
        axi_wr(16'hC8, 3); axi_rd(16'hC8, r); check("TTL_GAP 3 reads the floor 640", r, 640);
        axi_wr(16'hC8, 639); axi_rd(16'hC8, r); check("TTL_GAP 639 reads the floor 640", r, 640);
        axi_wr(16'hC8, 641); axi_rd(16'hC8, r); check("TTL_GAP 641 reads 641", r, 641);
        axi_wr(16'hC8, 1024);
        axi_rd(16'hC4, r); check("TTL_SEND reset (not subscribed)", r, 0);
        axi_wr(16'hC4, 32'h0000C2A3); axi_rd(16'hC4, r); check("TTL_SEND without the key (a revision-1 port write) stays 0", r, 0);
        axi_rd(16'hB8, r); check("0xB8 (revision 1's destination) reads 0", r, 0);
        // the stream's source fields, and the player's (the TTL status packets use them)
        axi_wr(16'h30, FMAC[31:0]); axi_wr(16'h34, FMAC[47:32]); axi_wr(16'h40, FIP);
        axi_wr(16'h8008, FMAC[31:0]); axi_wr(16'h800C, FMAC[47:32]); axi_wr(16'h8010, FIP);
        axi_wr(16'h8004, 32'h1);                       // the player enabled (bring-up)
        axi_wr(16'hCC, SESSION); axi_rd(16'hCC, r); check("TTL_SESSION read-back", r, SESSION);
        if (LINE) begin line_test(); $finish; end
        if (TTL_NP != 8) begin small_test(); $finish; end
        if (TOUT) begin tout_test(); $finish; end

        // 1. reset: all disabled -- toggling pins produces nothing
        for (int k = 0; k < 6; k++) begin drive(8'hFF); repeat (7) @(posedge adc_clk); drive(8'h00); end
        settle;
        axi_rd(16'hAC, r); check("disabled inputs: no event", r, 0);
        axi_rd(16'hD0, r); check("disabled inputs: TTL_COUNT[0] 0", r, 0);
        check("disabled inputs: no frame", ttl_frames, 0);

        // subscribe: the host's 100G port
        subscribe(HMAC, HIP, TTL_PORT); settle;

        // 2. rising on input 0
        set_masks(8'h01, 8'h00);
        drive(8'h01); repeat (30) @(posedge adc_clk); drive(8'h00); repeat (30) @(posedge adc_clk);
        drive(8'h01); repeat (30) @(posedge adc_clk); drive(8'h00);
        wait_drained();
        check("rising on input 0: frames", ttl_frames, 2);
        check("all expected events received", exp_q.size(), 0);

        // 3. falling on input 1 (input 0 still rising only)
        set_masks(8'h01, 8'h02);
        drive(8'h02); repeat (20) @(posedge adc_clk); drive(8'h00); repeat (20) @(posedge adc_clk);
        drive(8'h01); repeat (20) @(posedge adc_clk); drive(8'h00);
        wait_drained();
        check("fall on 1 / rise on 0: all received", exp_q.size(), 0);

        // 4. two inputs with edges in the same beat: one event with both bits;
        //    both edges on input 4
        set_masks(8'h0D, 8'h10);
        drive(8'h0C); repeat (25) @(posedge adc_clk); drive(8'h10); repeat (25) @(posedge adc_clk);
        drive(8'h00);
        wait_drained();
        check("same-beat edges: all received", exp_q.size(), 0);
        set_masks(8'h00, 8'h00); axi_wr(16'h98, 8'h10); axi_wr(16'h9C, 8'h10); rise_m = 8'h10; fall_m = 8'h10; settle;
        drive(8'h10); repeat (9) @(posedge adc_clk); drive(8'h00);
        wait_drained();
        check("both edges on input 4: all received", exp_q.size(), 0);

        // latency of lone events, no streaming
        begin
            realtime idle_max;
            set_masks(8'h01, 8'h00);
            #15000;                                   // the rate limit's 4 credits banked again
            lat_max = 0; lat_sum = 0; lat_n = 0;
            for (int k = 0; k < 40; k++) begin
                drive(8'h01); #($urandom_range(2000, 4500));
                drive(8'h00); #($urandom_range(2000, 4500));
            end
            wait_drained();
            check("lone events, idle: all received", exp_q.size(), 0);
            check("lone events, idle: 40 measured", lat_n, 40);
            idle_max = lat_max;
            $display("TTL_LATENCY idle S_WIDTH=%0d: max %0.1f ns (%0.1f beats), mean %0.1f ns over %0d events",
                     S_WIDTH, idle_max, idle_max / (2 * ADC_HALF), lat_sum / lat_n, lat_n);
        end

        // counters against the model, then through the AXI snapshot
        settle;
        for (int i = 0; i < 8; i++) begin axi_rd(16'hD0 + 4 * i, r); check($sformatf("TTL_COUNT[%0d]", i), r, cnt_model[i]); end
        axi_rd(16'hAC, r); check("TTL_EVENTS", r, nev_model);
        axi_rd(16'hB0, r); check("TTL_DROPS", r, 0);
        axi_rd(16'h8088, r); check("udp_player TTL_PKTS = packets seen", r, ttl_frames);
        axi_rd(16'hB4, r); check("0xB4 (revision 1's TTL_FRAMES) reads 0", r, 0);
        axi_rd(16'hA8, r); check("TTL_LEVELS", r, pins);

        // 6. TTL_SEND 0 (not subscribed): events are discarded and counted
        //    (udp_player TTL_DISCARDED), nothing is sent
        axi_wr(16'hC4, TTL_SEND_OFF); settle;
        frames0 = ttl_frames;
        axi_rd(16'h808C, c);
        drive(8'h01); repeat (20) @(posedge adc_clk); drive(8'h00); settle;
        check("TTL_SEND 0: no packet", ttl_frames, frames0);
        axi_rd(16'h808C, r); check("TTL_SEND 0: the event counted in TTL_DISCARDED", r - c, 1);
        exp_q.delete();                               // that event is gone by design
        axi_wr(16'hC4, TTL_SEND_ON); settle;
        drive(8'h01); repeat (20) @(posedge adc_clk); drive(8'h00);
        wait_drained();
        check("TTL_SEND 1 again: the next event arrives", exp_q.size(), 0);

        // 7. test generator: input 6 rising, input 7 both edges, HALF beats
        begin
            int H = 37, i0;
            bit ok_sp = 1, ok_pat = 1;
            set_masks(8'h00, 8'h00);
            check_exact = 0;
            axi_wr(16'hA4, H); axi_wr(16'h98, 8'h40); axi_wr(16'h9C, 8'h80);
            axi_wr(16'h98, 8'hC0);
            i0 = rx_idx.size();
            axi_wr(16'hA0, 8'hC0);
            repeat (2 * 70 * H * 2 + 400) @(posedge adc_clk);
            axi_wr(16'hA0, 8'h00);
            repeat (90000) @(posedge tx_clk);             // drain at the rate limit
            // (the last event can be the switch back to the pin: not periodic)
            for (int k = i0 + 2; k < rx_idx.size() - 1; k++) begin
                if (rx_t[k] - rx_t[k - 1] != H * BT) begin
                    if (ok_sp) $display("     spacing %0d -> %0d: %0d ticks (idx %0d, %0d)", k - 1, k,
                                        rx_t[k] - rx_t[k - 1], rx_idx[k - 1], rx_idx[k]);
                    ok_sp = 0;
                end
                if (rx_edges[k] != 8'h80 && rx_edges[k] != 8'hC0) ok_pat = 0;
                if (rx_edges[k] == 8'hC0 && rx_edges[k - 1] == 8'hC0) ok_pat = 0;
            end
            check("test generator: events seen (> 100)", (rx_idx.size() - i0) > 100, 1);
            check("test generator: every spacing = HALF beats exactly", ok_sp, 1);
            check("test generator: edges alternate 7 / 6+7", ok_pat, 1);
        end

        // 8. event storm, no streaming: every beat (HALF 1, both edges, input 7)
        begin
            int i0, f0;
            realtime t0, t1;
            axi_rd(16'hB0, r); drops0 = r; axi_rd(16'hAC, r); ev0 = r;
            axi_wr(16'h98, 8'h00); axi_wr(16'h9C, 8'h00); axi_wr(16'hA4, 1);
            axi_wr(16'h98, 8'h80); axi_wr(16'h9C, 8'h80);
            i0 = rx_idx.size(); f0 = ttl_frames; t0 = $realtime;
            axi_wr(16'hA0, 8'h80);
            repeat (6000) @(posedge adc_clk);
            axi_wr(16'hA0, 8'h00); t1 = $realtime;
            repeat (90000) @(posedge tx_clk);             // drain at the rate limit
            begin
                int got = rx_idx.size() - i0, ev, dr, gaps = 0, nf = ttl_frames - f0, over = 0, badsp = 0;
                bit ok_c = 1, ok_d = 1;
                real gapt = 1024 * 3.103;
                axi_rd(16'hAC, r); ev = r - ev0;
                axi_rd(16'hB0, r); dr = r - drops0;
                for (int k = i0 + 1; k < rx_idx.size(); k++) begin
                    gaps += rx_idx[k] - rx_idx[k - 1] - 1;
                    // the count byte of input 7 advances with the index (input 7 only)
                    if (8'(rx_c7[k] - rx_c7[k - 1]) != 8'(rx_idx[k] - rx_idx[k - 1])) ok_c = 0;
                    // every gap is the FIFO's drops between the two events
                    if (rx_drops[k] - rx_drops[k - 1] != rx_idx[k] - rx_idx[k - 1] - 1) ok_d = 0;
                end
                // the rate limit, exactly: frames a..b (b - a + 1 of them) used
                // at most the 4 banked credits + the ones made in between
                // (floor(dt / GAP) + 1) ...
                for (int a = f0; a < ttl_frames; a++)
                    for (int b = a + 1; b < ttl_frames; b++)
                        if (b - a > 4 + int'($floor((ttl_frame_times[b] - ttl_frame_times[a]) / gapt))) over++;
                // ... and while backlogged one frame per GAP cycles, no slower
                for (int a = f0 + 6; a < ttl_frames - 2; a++) begin
                    real d = ttl_frame_times[a] - ttl_frame_times[a - 1];
                    if (d < gapt - 3 * 3.103 || d > gapt + 3 * 3.103) badsp++;
                end
                $display("     storm: %0d events, %0d dropped, %0d received in %0d frames", ev, dr, got, ttl_frames - f0);
                check("storm: the FIFO overflowed (drops > 0)", dr > 0, 1);
                check("storm: events = received + dropped", ev, got + dr);
                check("storm: index gaps (leading, inner, trailing) = drops",
                      gaps + (rx_idx[i0] - ev0) + (ev0 + ev - 1 - rx_idx[rx_idx.size() - 1]), dr);
                check("storm: count byte follows the index", ok_c, 1);
                check("storm: every gap = the drops fields' difference", ok_d, 1);
                check("storm: rate limit, windows above 4 + one per GAP", over, 0);
                check("storm: backlogged frames one per GAP (+-3 cycles)", badsp, 0);
                $display("     storm: %0d frames checked against the rate limit, %0d spacings at GAP", nf, nf - 8);
                check("storm: full frames (6 events) while backlogged", got >= EPF * (nf - 6), 1);
            end
        end

        // 9. recovery: a lone event after the storm
        set_masks(8'h01, 8'h00);
        check_exact = 1;
        sync_model();
        drive(8'h01); repeat (20) @(posedge adc_clk); drive(8'h00);
        wait_drained();
        check("recovery: the next event arrives with its index and drop count", exp_q.size(), 0);

        // a load-now (TIME_SET) during a test-generator stream: every stamp is
        // the documented one, monotonic in each base, one switch
        begin
            longint V2; int i0, nback = 0, ok = 1;
            check_exact = 0;
            gen_exp.delete(); i0 = rx_idx.size();
            axi_wr(16'hA4, 5); axi_wr(16'h98, 8'h80); axi_wr(16'h9C, 8'h00);
            gen_watch = 1; axi_wr(16'hA0, 8'h80);
            repeat (400) @(posedge adc_clk);
            V2 = 64'h1000 * BT;
            axi_wr(16'h24, V2[31:0]); axi_wr(16'h28, V2[63:32]); time_ctrl(1);
            repeat (400) @(posedge adc_clk);
            // stop watching once the generator has stopped in adc_clk (the
            // TTL_TEST write still crosses after the AXI response)
            axi_wr(16'hA0, 8'h00); wait (!dut.g_ttl_adc.ton); gen_watch = 0; axi_wr(16'h98, 8'h00);
            repeat (20000) @(posedge tx_clk);
            check("load-now: generator events received = edges seen", rx_idx.size() - i0, gen_exp.size());
            for (int k = 0; k < gen_exp.size() && i0 + k < rx_t.size(); k++)
                if (rx_t[i0 + k] != gen_exp[k]) begin
                    if (ok) $display("     load-now: event %0d stamped %0d, rule says %0d", k, rx_t[i0 + k], gen_exp[k]);
                    ok = 0;
                end
            for (int k = i0 + 1; k < rx_t.size(); k++) if (rx_t[k] < rx_t[k - 1]) nback++;
            check("load-now: every stamp follows the rule", ok, 1);
            check("load-now: one switch of base, monotonic otherwise", nback, 1);
            // the generation: the old one up to the switch, the new one after
            begin
                int sw = -1, okg = 1;
                for (int k = i0 + 1; k < rx_t.size(); k++) if (rx_t[k] < rx_t[k - 1]) sw = k;
                for (int k = i0; k < rx_t.size(); k++)
                    if (rx_gen[k] != gen_model + ((sw >= 0 && k >= sw) ? 1 : 0)) begin
                        if (okg) $display("     load-now: event %0d (t %0d) generation %0d, want %0d", k - i0, rx_t[k],
                                          rx_gen[k], gen_model + ((sw >= 0 && k >= sw) ? 1 : 0));
                        okg = 0;
                    end
                check("load-now: generation g before the load, g + 1 from it on", okg, 1);
                gen_model++;
                axi_rd(16'hF4, r); check("load-now: TTL_TBGEN", r, gen_model);
            end
        end
        // 11c. stamping across a load now: a TTL edge detected in the beat the
        //      load reaches adc_clk is stamped in the old base with the old
        //      generation, one detected in the next beat in the new base with
        //      the next generation. The edges are forced in the detector in
        //      exactly those beats.
        begin
            longint V4 = 64'h0000_0040_0000_0000, tc;
            check_exact = 1;
            sync_model();
            set_masks(8'h02, 8'h00);
            drive(8'h00);
            repeat (30) @(posedge adc_clk);
            axi_wr(16'h24, V4[31:0]); axi_wr(16'h28, V4[63:32]);
            fork
                time_ctrl(1);
                begin
                    do begin @(posedge adc_clk); #0.1; end while (!dut.tset_new);
                    force dut.g_ttl_adc.edges = 8'h02;
                    tc = dut.now_d;
                    expect_ev(tc - LAT * BT, 8'h02, 8'h00);
                    @(posedge adc_clk); #0.1;
                    gen_model++;
                    expect_ev(V4 - LAT * BT, 8'h02, 8'h00);
                    @(posedge adc_clk); #0.1;
                    release dut.g_ttl_adc.edges;
                end
            join
            wait_drained(); settle;
            check("load now: the edges in its beat and the next as the rule says", exp_q.size(), 0);
            axi_rd(16'h1C, lo); axi_rd(16'h20, hi);
            check("load now: the timekeeper is in the new base", ({hi, lo} >= V4) && ({hi, lo} < V4 + 64'd100000000), 1);
            axi_rd(16'hF4, r); check("load now: TTL_TBGEN advanced by one", r, gen_model);
            set_masks(8'h00, 8'h00);
            check_exact = 0;
        end
        // 11d. no stamp below 0: a load-now of 0, then a TTL edge detected in
        //      the first beat of that base -- its beat (LAT before) would be
        //      negative (2^64 - LAT beats without the clamp): it reads 0
        begin
            check_exact = 1;
            sync_model();
            set_masks(8'h02, 8'h00);
            drive(8'h00);
            repeat (30) @(posedge adc_clk);
            axi_wr(16'h24, 0); axi_wr(16'h28, 0);
            fork
                time_ctrl(1);
                begin
                    do begin @(posedge adc_clk); #0.1; end while (!dut.tset_new);
                    gen_model++;
                    @(posedge adc_clk); #0.1;              // now_d = 0
                    force dut.g_ttl_adc.edges = 8'h02;
                    expect_ev(0, 8'h02, 8'h00);
                    @(posedge adc_clk); #0.1;
                    release dut.g_ttl_adc.edges;
                end
            join
            wait_drained(); settle;
            check("below 0: the TTL event stamped 0", exp_q.size(), 0);
            set_masks(8'h00, 8'h00);
            check_exact = 0;
            // back to a time far from 0 for the phases below
            axi_wr(16'h24, 32'h0); axi_wr(16'h28, 32'h10); time_ctrl(1); settle;
            gen_model++;
        end

        // 12. an event-side (adc_clk) reset while events flow: the event
        //     index and the counters must go on, not restart
        begin
            int i0, ok = 1; reg [31:0] e0, c0, e1, c1;
            axi_rd(16'hAC, e0); axi_rd(16'hEC, c0);
            i0 = rx_idx.size();
            axi_wr(16'hA4, 20); axi_wr(16'h98, 8'h80); axi_wr(16'hA0, 8'h80);
            repeat (1000) @(posedge adc_clk);
            @(posedge adc_clk); adc_rstn = 0; repeat (20) @(posedge adc_clk); adc_rstn = 1;
            repeat (1000) @(posedge adc_clk);
            axi_wr(16'hA0, 8'h00); axi_wr(16'h98, 8'h00);
            repeat (20000) @(posedge tx_clk); settle;
            for (int k = i0 + 1; k < rx_idx.size(); k++) if (rx_idx[k] <= rx_idx[k - 1]) ok = 0;
            axi_rd(16'hAC, e1); axi_rd(16'hEC, c1);
            check("event-side reset: indexes keep increasing", ok, 1);
            // the timekeeper restarted at 0: a new time base generation
            begin
                int g0 = rx_gen[i0], ng = 0;
                for (int k = i0 + 1; k < rx_idx.size(); k++) if (rx_gen[k] != rx_gen[k - 1]) ng++;
                check("event-side reset: first event in the generation before", g0, gen_model);
                check("event-side reset: one generation change", ng, 1);
                check("event-side reset: the last event in the next generation", rx_gen[rx_gen.size() - 1], gen_model + 1);
                gen_model++;
            end
            check("event-side reset: TTL_EVENTS goes on", e1 > e0, 1);
            check("event-side reset: TTL_COUNT[7] goes on", c1 > c0, 1);
        end

        // 13. a link (tx_clk) reset with events queued:
        //     every event produced is received or accounted for as lost
        begin
            int i0, missed; longint d0; reg [31:0] e0, e1;
            check_exact = 0;
            axi_rd(16'hAC, e0); axi_rd(16'hB0, r); d0 = r; i0 = rx_idx.size();
            axi_wr(16'hA4, 1); axi_wr(16'h98, 8'h80); axi_wr(16'h9C, 8'h80); axi_wr(16'hA0, 8'h80);
            repeat (3000) @(posedge adc_clk);
            @(posedge tx_clk); tx_rstn = 0; repeat (30) @(posedge tx_clk); tx_rstn = 1;
            repeat (1000) @(posedge adc_clk);
            axi_wr(16'hA0, 8'h00); axi_wr(16'h98, 8'h00); axi_wr(16'h9C, 8'h00);
            repeat (90000) @(posedge tx_clk);
            // one marker event closes the count (the last storm events were dropped)
            axi_wr(16'h98, 8'h01); settle; drive(8'h01); repeat (20) @(posedge adc_clk);
            repeat (20000) @(posedge tx_clk); axi_wr(16'h98, 8'h00); drive(8'h00);
            exp_q.delete();
            axi_rd(16'hAC, e1);
            missed = 0;
            for (int k = i0 + 1; k < rx_idx.size(); k++) missed += rx_idx[k] - rx_idx[k - 1] - 1;
            missed += rx_idx[i0] - e0;
            $display("     link reset: %0d events produced, %0d received, %0d missed, %0d accounted for (%0d FIFO drops, %0d at the reset)",
                     e1 - e0, rx_idx.size() - i0, missed, accounted(i0, d0), acc_fifo, acc_reset);
            check("link reset: the reset discarded events and they are attributed to it", acc_reset > 0, 1);
            check("link reset: produced = received + missed", e1 - e0, rx_idx.size() - i0 + missed);
            check("link reset: every missed event accounted for", missed, accounted(i0, d0));
        end

        // 14. a destination change while packets flow: the player's MAC, IP,
        //     then the port commits; packets switch between two packets,
        //     nothing is lost
        begin
            int i0, gaps = 0, n1 = 0, n2 = 0, back = 0;
            i0 = rx_idx.size();
            // an event every 400 beats: below the rate limit, frames flow steadily
            axi_wr(16'hA4, 200); axi_wr(16'h98, 8'h40); axi_wr(16'h9C, 8'h00); axi_wr(16'hA0, 8'h40);
            repeat (6000) @(posedge adc_clk);
            axi_wr(16'h8018, HMAC2[31:0]); axi_wr(16'h801C, HMAC2[47:32]); axi_wr(16'h8020, HIP2);
            axi_wr(16'h8024, TTL_PORT2);
            repeat (6000) @(posedge adc_clk);
            axi_wr(16'h8018, HMAC[31:0]); axi_wr(16'h801C, HMAC[47:32]); axi_wr(16'h8020, HIP);
            axi_wr(16'h8024, TTL_PORT);
            repeat (6000) @(posedge adc_clk);
            axi_wr(16'hA0, 8'h00); axi_wr(16'h98, 8'h00);
            repeat (40000) @(posedge tx_clk);
            for (int k = i0 + 1; k < rx_idx.size(); k++) begin
                gaps += rx_idx[k] - rx_idx[k - 1] - 1;
                if (rx_port[k] != rx_port[k - 1]) back++;
            end
            for (int k = i0; k < rx_idx.size(); k++) if (rx_port[k] == TTL_PORT2) n2++; else n1++;
            $display("     destination change: %0d events to the first, %0d to the second destination, %0d switches", n1, n2, back);
            check("destination change: both destinations got events", n1 > 0 && n2 > 0, 1);
            check("destination change: two switches", back, 2);
            check("destination change: no event lost", gaps, 0);
        end

        // 15. a retune (as seen on hardware: the generator ran through two MMCM
        //     reconfigurations; the daemon reloaded the time in the new tick
        //     rate; nothing marked the new base, and events next to the
        //     reconfiguration had irregular spacings, two with the same
        //     stamp). Modelled here as the daemon now brackets it: the
        //     generator runs (an event every 2H beats, input 7 rising); hold
        //     (TTL_HOLD [0]) and wait for its ack ([1]); the RFDC's tiles in
        //     reset (tvalid low: the timekeeper stops, the generator does
        //     not), runt clock pulses, a stop, a new clock period; the time
        //     loaded in the new base; the hold released. Every event must be
        //     in one time base generation with exact spacing in it, the old
        //     generation before, the next one after, the hold count one up;
        //     nothing produced or counted during the hold.
        begin
            int i0, H = 30, nb = 0, na = 0, other = 0, badsp = 0, okh = 1;
            longint V3 = 64'h0000_0300_0000_0000, t_hold, d0;
            reg [31:0] e0, c0, e1, c1, g0, h0;
            check_exact = 0;
            sync_model();
            g0 = gen_model; h0 = holds_model;
            axi_rd(16'hAC, e0); axi_rd(16'hEC, c0); axi_rd(16'hB0, r); d0 = r;
            i0 = rx_idx.size();
            axi_wr(16'hA4, H); axi_wr(16'h98, 8'h80); axi_wr(16'h9C, 8'h00); axi_wr(16'hA0, 8'h80);
            repeat (40 * H) @(posedge adc_clk);
            // the daemon's bracket, before the MMCM is touched
            axi_wr(16'hF0, 1);
            r = 0;
            for (int k = 0; k < 100 && !r[1]; k++) axi_rd(16'hF0, r);
            check("retune: TTL_HOLD applied (read [1])", r[1], 1);
            axi_rd(16'h1C, lo); axi_rd(16'h20, hi); t_hold = {hi, lo};
            // the RFDC's tiles in reset: tvalid low, the generator runs on
            adc_tvalid = 0; repeat (8 * H) @(posedge adc_clk);
            // the MMCM: runt pulses, a stop, the new period (twice as long)
            for (int k = 0; k < 64; k++) begin adc_half = 0.05 * $urandom_range(2, 40); @(posedge adc_clk); end
            // a runt pulse violating timing can leave any register whose D
            // differs from its Q at anything: here the test generator's
            // counter (the hold must keep it at a constant, or the generator
            // would be silent for ~2^32 beats after the release)
            force dut.g_ttl_adc.tcnt = 32'hFFFF_0000; @(posedge adc_clk); #0.01; release dut.g_ttl_adc.tcnt;
            adc_run = 0; #3000; adc_half = 2 * ADC_HALF; adc_run = 1;
            adc_tvalid = 1; repeat (8 * H) @(posedge adc_clk);
            // the time in the new base (the daemon's rescale), then the release
            axi_wr(16'h24, V3[31:0]); axi_wr(16'h28, V3[63:32]); time_ctrl(1);
            repeat (4 * H) @(posedge adc_clk);
            axi_wr(16'hF0, 0);
            repeat (40 * H) @(posedge adc_clk);
            axi_wr(16'hA0, 8'h00); axi_wr(16'h98, 8'h00);
            repeat (20000) @(posedge tx_clk); settle;
            axi_rd(16'hAC, e1); axi_rd(16'hEC, c1);
            for (int k = i0; k < rx_idx.size(); k++) begin
                if (rx_gen[k] == g0 && rx_holds[k] == h0 && rx_t[k] <= t_hold) nb++;
                else if (rx_gen[k] == g0 + 1 && rx_holds[k] == 8'(h0 + 1) && rx_t[k] >= V3) na++;
                else begin
                    if (other == 0) $display("     retune: event %0d t %0d generation %0d holds %0d (before: %0d %0d, at the hold t %0d)",
                                             k - i0, rx_t[k], rx_gen[k], rx_holds[k], g0, h0, t_hold);
                    other++;
                end
                if (k > i0 && k < rx_idx.size() - 1 && rx_gen[k] == rx_gen[k - 1] && rx_t[k] - rx_t[k - 1] != 2 * H * BT) begin
                    if (badsp == 0) $display("     retune: spacing %0d ticks (want %0d) at event %0d", rx_t[k] - rx_t[k - 1], 2 * H * BT, k - i0);
                    badsp++;
                end
                if (k > i0 && rx_idx[k] != rx_idx[k - 1] + 1) okh = 0;
            end
            begin
                int same = 0;
                for (int k = i0 + 1; k < rx_idx.size(); k++) if (rx_t[k] == rx_t[k - 1]) same++;
                $display("     retune: %0d events before the hold, %0d after the release, %0d otherwise; %0d with the stamp of the one before",
                         nb, na, other, same);
            end
            check("retune: events before the hold (old generation, old hold count)", nb > 10, 1);
            check("retune: events after the release (next generation, hold count + 1, new base)", na > 10, 1);
            check("retune: no event in any other time base", other, 0);
            check("retune: spacing exact within each generation", badsp, 0);
            check("retune: index contiguous (nothing produced during the hold)", okh, 1);
            check("retune: TTL_EVENTS = events received", e1 - e0, rx_idx.size() - i0);
            check("retune: TTL_COUNT[7] = events received (nothing counted during the hold)", c1 - c0, rx_idx.size() - i0);
            axi_rd(16'hF4, r); check("retune: TTL_TBGEN one up (the load)", r, g0 + 1);
            axi_rd(16'hF0, r); check("retune: TTL_HOLD released, hold count one up", r, (8'(h0 + 1)) << 8);
            // back to the bench's clock, with nothing selected
            adc_half = ADC_HALF; repeat (100) @(posedge adc_clk);
            sync_model();
        end

        // 10. RX streaming at the full sc16 SPP + status frames on s1 + CMAC
        //     backpressure: lone events (latency), then a storm
        check_exact = 1;
        sync_model();
        axi_wr(16'h38, HMAC[31:0]); axi_wr(16'h3C, HMAC[47:32]); axi_wr(16'h44, HIP);
        axi_wr(16'h4C, SAMP_PORT); axi_wr(16'h50, 2); axi_wr(16'h54, 2048);
        axi_wr(16'h04, 32'h3);                         // enable + test pattern
        axi_wr(16'h08, 32'h101);                       // start_cont now
        rnd_ready = 1; stat_on = 1;
        repeat (3000) @(posedge tx_clk);
        begin
            realtime smax;
            set_masks(8'h01, 8'h00);
            #15000;
            lat_max = 0; lat_sum = 0; lat_n = 0;
            for (int k = 0; k < 150; k++) begin
                drive(8'h01); #($urandom_range(2000, 4500));
                drive(8'h00); #($urandom_range(2000, 4500));
            end
            wait_drained();
            check("streaming: lone events all received", exp_q.size(), 0);
            check("streaming: 150 lone events measured", lat_n, 150);
            smax = lat_max;
            $display("TTL_LATENCY streaming S_WIDTH=%0d: max %0.1f ns (%0.1f beats), mean %0.1f ns over %0d events",
                     S_WIDTH, smax, smax / (2 * ADC_HALF), lat_sum / lat_n, lat_n);
        end
        begin
            int i0, ev, dr, got;
            check_exact = 0;
            axi_rd(16'hB0, r); drops0 = r; axi_rd(16'hAC, r); ev0 = r;
            i0 = rx_idx.size();
            axi_wr(16'hA4, 1); axi_wr(16'h98, 8'h80); axi_wr(16'h9C, 8'h80);
            axi_wr(16'hA0, 8'h80);
            repeat (20000) @(posedge adc_clk);
            axi_wr(16'hA0, 8'h00);
            repeat (90000) @(posedge tx_clk);
            axi_rd(16'hAC, r); ev = r - ev0; axi_rd(16'hB0, r); dr = r - drops0;
            got = rx_idx.size() - i0;
            $display("     storm while streaming: %0d events, %0d dropped, %0d received", ev, dr, got);
            check("storm while streaming: events = received + dropped", ev, got + dr);
        end
        axi_wr(16'h08, 32'h100);                       // stop
        stat_on = 0;
        repeat (4000) @(posedge tx_clk);
        axi_rd(16'h68, r); check("streaming: no sample packet dropped (OVERFLOWS)", r, 0);
        check("streaming: sample frames seen", samp_frames > 50, 1);
        check("streaming: TSF gaps", samp_gaps, 0);
        check("streaming: bad payload", samp_bad, 0);
        check("ARP requests: all answered", stat_got, stat_sent);
        $display("     ARP replies: %0d, longest wait from the request to the reply's tlast %0.1f ns", stat_got, stat_max_wait);
        check("TTL frame sequence errors", seq_errs, 0);

        if (errors == 0) $display("TTL_PASS S_WIDTH=%0d", S_WIDTH);
        else $display("TTL_FAIL %0d errors", errors);
        $finish;
    end
    initial begin #50ms; $display("TTL_FAIL timeout"); $finish; end
endmodule
