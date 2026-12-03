// tb_rate_loop -- the TX -> RX timing of the low-rate chains, end to end with
// the real cores: udp_player -> tx_slice (axis_register_slice, as in the
// designs) -> tx_rate -> "DAC" -> a fixed LOOP_D-cycle wire -> "ADC" ->
// rx_rate -> udp_streamer (the timekeeper: adc_time / adc_tick), every FIR
// Compiler stage real (sim/rate_fir_ip.tcl loop ...).
//
// Per chain release (NREL, each after a random hold) NB timed bursts: one
// packet, an impulse in slot 0 (channel 0 I), at a beat-aligned TSF a random
// number of beats ahead, sent at a random cycle. Logged to loop.txt:
//   B <rel> <burst> <tsf>          a burst
//   R <tick> <v>                   an RX sample of channel 0 I (|v| > 64) with its tick
//   T <cyc> <adc_time> <tick>      TX: the DAC beat that carries the impulse's
//                                  first non-zero sample (cycle, adc_time then)
//   X <cyc> <adc_time>             the ADC beat that carries it (rx_rate input)
//   K <rel> <tick_phase> <take_phase>  cycle phases (mod 2^DEPTH) after a release
//   G <rel> <burst> <take gap min max> <take - tick min max> <tick gap min max>
//     <take acc min max> <late>   per burst: tx_rate's take cadence (a take =
//                                  its tready), the player's late count
// TOGGLE 1 / 2: the daemon's stream_setup_tx register sequence as it was
// (player_setup: dac_src low during its writes) once per release / before
// every burst; 3 / 4: the same with dac_src kept (CTRL = 0xB).
// check: sim/check_loop.py (every burst of every release at the same delay,
// takes 2^DEPTH cycles apart at a fixed cycle after the tick, nothing late).
`timescale 1ns / 1ps
module tb_rate_loop #(parameter int N_CH = 1, parameter int SPC = 8, parameter int K = 6,
                      parameter int G = 1, parameter int DEPTH = 5, parameter int LOOP_D = 37,
                      parameter int NB = 8, parameter int NREL = 4, parameter int SEED = 1,
                      parameter int TOGGLE = 0);
    localparam int MW = N_CH * SPC * 32, SLOTS = N_CH * SPC, GSC = 1 << DEPTH;
    localparam [47:0] MY_MAC   = 48'h02_11_22_33_44_55;
    localparam [47:0] HOST_MAC = 48'h1a_2b_3c_4d_5e_6f;
    localparam [31:0] MY_IP    = 32'hC0A80502;
    localparam [31:0] HOST_IP  = 32'hC0A80501;

    reg aclk = 0, tx_clk = 0, axi_clk = 0;
    always #2.0    aclk    = ~aclk;      // 250 MHz
    always #1.5515 tx_clk  = ~tx_clk;    // 322.27 MHz
    always #5.0    axi_clk = ~axi_clk;
    reg aresetn = 0, tx_rstn = 0, axi_rstn = 0;
    longint cyc = 0;
    always @(posedge aclk) cyc <= cyc + 1;

    localparam int FI1 = ((SPC >> 1) > 1 ? (SPC >> 1) : 1) * (2 * N_CH / G) * 16, FO1 = FI1 / 16 * 40;
    wire [FI1-1:0] rx10_mt; wire rx10_mv, rx10_mr; wire [FO1-1:0] rx10_st; wire rx10_sv, rx10_sr;
    wire [FI1-1:0] tx10_mt; wire tx10_mv, tx10_mr; wire [FO1-1:0] tx10_st; wire tx10_sv, tx10_sr;
    wire [FI1-1:0] rx11_mt; wire rx11_mv, rx11_mr; wire [FO1-1:0] rx11_st; wire rx11_sv, rx11_sr;
    wire [FI1-1:0] tx11_mt; wire tx11_mv, tx11_mr; wire [FO1-1:0] tx11_st; wire tx11_sv, tx11_sr;
    localparam int FI2 = ((SPC >> 2) > 1 ? (SPC >> 2) : 1) * (2 * N_CH / G) * 16, FO2 = FI2 / 16 * 40;
    wire [FI2-1:0] rx20_mt; wire rx20_mv, rx20_mr; wire [FO2-1:0] rx20_st; wire rx20_sv, rx20_sr;
    wire [FI2-1:0] tx20_mt; wire tx20_mv, tx20_mr; wire [FO2-1:0] tx20_st; wire tx20_sv, tx20_sr;
    wire [FI2-1:0] rx21_mt; wire rx21_mv, rx21_mr; wire [FO2-1:0] rx21_st; wire rx21_sv, rx21_sr;
    wire [FI2-1:0] tx21_mt; wire tx21_mv, tx21_mr; wire [FO2-1:0] tx21_st; wire tx21_sv, tx21_sr;
    localparam int FI3 = ((SPC >> 3) > 1 ? (SPC >> 3) : 1) * (2 * N_CH / G) * 16, FO3 = FI3 / 16 * 40;
    wire [FI3-1:0] rx30_mt; wire rx30_mv, rx30_mr; wire [FO3-1:0] rx30_st; wire rx30_sv, rx30_sr;
    wire [FI3-1:0] tx30_mt; wire tx30_mv, tx30_mr; wire [FO3-1:0] tx30_st; wire tx30_sv, tx30_sr;
    wire [FI3-1:0] rx31_mt; wire rx31_mv, rx31_mr; wire [FO3-1:0] rx31_st; wire rx31_sv, rx31_sr;
    wire [FI3-1:0] tx31_mt; wire tx31_mv, tx31_mr; wire [FO3-1:0] tx31_st; wire tx31_sv, tx31_sr;
    localparam int FI4 = ((SPC >> 4) > 1 ? (SPC >> 4) : 1) * (2 * N_CH / G) * 16, FO4 = FI4 / 16 * 40;
    wire [FI4-1:0] rx40_mt; wire rx40_mv, rx40_mr; wire [FO4-1:0] rx40_st; wire rx40_sv, rx40_sr;
    wire [FI4-1:0] tx40_mt; wire tx40_mv, tx40_mr; wire [FO4-1:0] tx40_st; wire tx40_sv, tx40_sr;
    wire [FI4-1:0] rx41_mt; wire rx41_mv, rx41_mr; wire [FO4-1:0] rx41_st; wire rx41_sv, rx41_sr;
    wire [FI4-1:0] tx41_mt; wire tx41_mv, tx41_mr; wire [FO4-1:0] tx41_st; wire tx41_sv, tx41_sr;
    localparam int FI5 = ((SPC >> 5) > 1 ? (SPC >> 5) : 1) * (2 * N_CH / G) * 16, FO5 = FI5 / 16 * 40;
    wire [FI5-1:0] rx50_mt; wire rx50_mv, rx50_mr; wire [FO5-1:0] rx50_st; wire rx50_sv, rx50_sr;
    wire [FI5-1:0] tx50_mt; wire tx50_mv, tx50_mr; wire [FO5-1:0] tx50_st; wire tx50_sv, tx50_sr;
    wire [FI5-1:0] rx51_mt; wire rx51_mv, rx51_mr; wire [FO5-1:0] rx51_st; wire rx51_sv, rx51_sr;
    wire [FI5-1:0] tx51_mt; wire tx51_mv, tx51_mr; wire [FO5-1:0] tx51_st; wire tx51_sv, tx51_sr;
    localparam int FI6 = ((SPC >> 6) > 1 ? (SPC >> 6) : 1) * (2 * N_CH / G) * 16, FO6 = FI6 / 16 * 40;
    wire [FI6-1:0] rx60_mt; wire rx60_mv, rx60_mr; wire [FO6-1:0] rx60_st; wire rx60_sv, rx60_sr;
    wire [FI6-1:0] tx60_mt; wire tx60_mv, tx60_mr; wire [FO6-1:0] tx60_st; wire tx60_sv, tx60_sr;
    wire [FI6-1:0] rx61_mt; wire rx61_mv, rx61_mr; wire [FO6-1:0] rx61_st; wire rx61_sv, rx61_sr;
    wire [FI6-1:0] tx61_mt; wire tx61_mv, tx61_mr; wire [FO6-1:0] tx61_st; wire tx61_sv, tx61_sr;

    // ---- rx_rate (the depth and the chain reset for both chains)
    wire [MW-1:0] adc_d; wire [MW-1:0] rxo_d; wire rxo_v;
    wire [3:0] depth_o; wire fir_rstn;
    reg  [15:0] r_awaddr = 0, r_araddr = 0; reg [31:0] r_wdata = 0;
    reg r_awvalid = 0, r_wvalid = 0, r_arvalid = 0;
    wire r_awready, r_wready, r_bvalid, r_arready, r_rvalid; wire [31:0] r_rdata;
    rx_rate #(.N_CH(N_CH), .SPC(SPC), .K(K), .G(G)) u_rx (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_tdata(adc_d), .s_axis_tvalid(aresetn), .s_axis_tready(),
        .m_axis_tdata(rxo_d), .m_axis_tvalid(rxo_v), .m_axis_tready(1'b1),
        .m_st1g0_tdata(rx10_mt), .m_st1g0_tvalid(rx10_mv), .m_st1g0_tready(rx10_mr),
        .s_st1g0_tdata(rx10_st), .s_st1g0_tvalid(rx10_sv), .s_st1g0_tready(rx10_sr),
        .m_st1g1_tdata(rx11_mt), .m_st1g1_tvalid(rx11_mv), .m_st1g1_tready(rx11_mr),
        .s_st1g1_tdata(rx11_st), .s_st1g1_tvalid(rx11_sv), .s_st1g1_tready(rx11_sr),
        .m_st2g0_tdata(rx20_mt), .m_st2g0_tvalid(rx20_mv), .m_st2g0_tready(rx20_mr),
        .s_st2g0_tdata(rx20_st), .s_st2g0_tvalid(rx20_sv), .s_st2g0_tready(rx20_sr),
        .m_st2g1_tdata(rx21_mt), .m_st2g1_tvalid(rx21_mv), .m_st2g1_tready(rx21_mr),
        .s_st2g1_tdata(rx21_st), .s_st2g1_tvalid(rx21_sv), .s_st2g1_tready(rx21_sr),
        .m_st3g0_tdata(rx30_mt), .m_st3g0_tvalid(rx30_mv), .m_st3g0_tready(rx30_mr),
        .s_st3g0_tdata(rx30_st), .s_st3g0_tvalid(rx30_sv), .s_st3g0_tready(rx30_sr),
        .m_st3g1_tdata(rx31_mt), .m_st3g1_tvalid(rx31_mv), .m_st3g1_tready(rx31_mr),
        .s_st3g1_tdata(rx31_st), .s_st3g1_tvalid(rx31_sv), .s_st3g1_tready(rx31_sr),
        .m_st4g0_tdata(rx40_mt), .m_st4g0_tvalid(rx40_mv), .m_st4g0_tready(rx40_mr),
        .s_st4g0_tdata(rx40_st), .s_st4g0_tvalid(rx40_sv), .s_st4g0_tready(rx40_sr),
        .m_st4g1_tdata(rx41_mt), .m_st4g1_tvalid(rx41_mv), .m_st4g1_tready(rx41_mr),
        .s_st4g1_tdata(rx41_st), .s_st4g1_tvalid(rx41_sv), .s_st4g1_tready(rx41_sr),
        .m_st5g0_tdata(rx50_mt), .m_st5g0_tvalid(rx50_mv), .m_st5g0_tready(rx50_mr),
        .s_st5g0_tdata(rx50_st), .s_st5g0_tvalid(rx50_sv), .s_st5g0_tready(rx50_sr),
        .m_st5g1_tdata(rx51_mt), .m_st5g1_tvalid(rx51_mv), .m_st5g1_tready(rx51_mr),
        .s_st5g1_tdata(rx51_st), .s_st5g1_tvalid(rx51_sv), .s_st5g1_tready(rx51_sr),
        .m_st6g0_tdata(rx60_mt), .m_st6g0_tvalid(rx60_mv), .m_st6g0_tready(rx60_mr),
        .s_st6g0_tdata(rx60_st), .s_st6g0_tvalid(rx60_sv), .s_st6g0_tready(rx60_sr),
        .m_st6g1_tdata(rx61_mt), .m_st6g1_tvalid(rx61_mv), .m_st6g1_tready(rx61_mr),
        .s_st6g1_tdata(rx61_st), .s_st6g1_tvalid(rx61_sv), .s_st6g1_tready(rx61_sr),
        .depth_o(depth_o), .fir_aresetn_o(fir_rstn),
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr(r_awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(r_awvalid), .s_axi_awready(r_awready),
        .s_axi_wdata(r_wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(r_wvalid), .s_axi_wready(r_wready),
        .s_axi_bresp(), .s_axi_bvalid(r_bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(r_araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(r_arvalid), .s_axi_arready(r_arready),
        .s_axi_rdata(r_rdata), .s_axi_rresp(), .s_axi_rvalid(r_rvalid), .s_axi_rready(1'b1));

    // ---- udp_streamer: the timekeeper behind rx_rate
    wire [63:0] adc_time; wire adc_tick;
    udp_streamer #(.DATA_FIFO_DEPTH(512), .TICK_STEP(1), .S_WIDTH(MW)) u_str (
        .adc_clk(aclk), .adc_aresetn(aresetn),
        .s_axis_tdata(rxo_d), .s_axis_tvalid(rxo_v), .s_axis_tready(),
        .m_axis_adc_tdata(), .m_axis_adc_tvalid(), .m_axis_adc_tready(1'b1),
        .adc_time(adc_time), .adc_tick(adc_tick),
        .tx_clk(tx_clk), .tx_aresetn(tx_rstn),
        .m_axis_tdata(), .m_axis_tkeep(), .m_axis_tvalid(), .m_axis_tlast(), .m_axis_tuser(),
        .m_axis_tready(1'b1), .cmac_rx_aligned(1'b1), .cmac_tx_ready(1'b1),
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr(16'd0), .s_axi_awprot(3'd0), .s_axi_awvalid(1'b0), .s_axi_awready(),
        .s_axi_wdata(32'd0), .s_axi_wstrb(4'hF), .s_axi_wvalid(1'b0), .s_axi_wready(),
        .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1),
        .s_axi_araddr(16'd0), .s_axi_arprot(3'd0), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(), .s_axi_rready(1'b1));

    // ---- udp_player
    reg  [511:0] rx_tdata = 0; reg [63:0] rx_tkeep = 0; reg rx_tvalid = 0, rx_tlast = 0;
    wire [MW-1:0] dac_d; wire dac_v, dac_r;
    reg  [7:0]  p_awaddr = 0; reg [31:0] p_wdata = 0; reg p_awvalid = 0, p_wvalid = 0;
    wire p_awready, p_wready, p_bvalid;
    udp_player #(.TX_BUF_WORDS(256), .TX_BUF_RESERVE(16), .META_DEPTH(64), .XFER_DEPTH(32),
                 .URAM_RD_LATENCY(4), .TICK_STEP(1), .M_WIDTH(MW)) u_ply (
        .tx_clk(tx_clk), .tx_aresetn(tx_rstn),
        .s_axis_rx_tdata(rx_tdata), .s_axis_rx_tkeep(rx_tkeep), .s_axis_rx_tvalid(rx_tvalid),
        .s_axis_rx_tlast(rx_tlast), .s_axis_rx_tuser(1'b0),
        .m_axis_ctl_tdata(), .m_axis_ctl_tkeep(), .m_axis_ctl_tvalid(),
        .m_axis_ctl_tlast(), .m_axis_ctl_tuser(), .m_axis_ctl_tready(1'b1),
        .adc_clk(aclk), .adc_aresetn(aresetn), .adc_time(adc_time), .adc_tick(adc_tick),
        .s_axis_dma_tdata({MW{1'b0}}), .s_axis_dma_tvalid(1'b0), .s_axis_dma_tready(),
        .m_axis_dac_tdata(dac_d), .m_axis_dac_tvalid(dac_v), .m_axis_dac_tready(dac_r),
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr({8'd0, p_awaddr}), .s_axi_awprot(3'd0), .s_axi_awvalid(p_awvalid), .s_axi_awready(p_awready),
        .s_axi_wdata(p_wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(p_wvalid), .s_axi_wready(p_wready),
        .s_axi_bresp(), .s_axi_bvalid(p_bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(16'd0), .s_axi_arprot(3'd0), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(), .s_axi_rready(1'b1));

    // ---- tx_slice (the designs' axis_register_slice) -> tx_rate
    wire [MW-1:0] sl_d; wire sl_v, sl_r;
    tx_slice u_sl (.aclk(aclk), .aresetn(aresetn),
        .s_axis_tvalid(dac_v), .s_axis_tready(dac_r), .s_axis_tdata(dac_d),
        .m_axis_tvalid(sl_v), .m_axis_tready(sl_r), .m_axis_tdata(sl_d));
    wire [MW-1:0] dacq_d; wire dacq_v;
    tx_rate #(.N_CH(N_CH), .SPC(SPC), .K(K), .G(G)) u_tx (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_tdata(sl_d), .s_axis_tvalid(sl_v), .s_axis_tready(sl_r),
        .m_axis_tdata(dacq_d), .m_axis_tvalid(dacq_v), .m_axis_tready(1'b1),
        .m_st1g0_tdata(tx10_mt), .m_st1g0_tvalid(tx10_mv), .m_st1g0_tready(tx10_mr),
        .s_st1g0_tdata(tx10_st), .s_st1g0_tvalid(tx10_sv), .s_st1g0_tready(tx10_sr),
        .m_st1g1_tdata(tx11_mt), .m_st1g1_tvalid(tx11_mv), .m_st1g1_tready(tx11_mr),
        .s_st1g1_tdata(tx11_st), .s_st1g1_tvalid(tx11_sv), .s_st1g1_tready(tx11_sr),
        .m_st2g0_tdata(tx20_mt), .m_st2g0_tvalid(tx20_mv), .m_st2g0_tready(tx20_mr),
        .s_st2g0_tdata(tx20_st), .s_st2g0_tvalid(tx20_sv), .s_st2g0_tready(tx20_sr),
        .m_st2g1_tdata(tx21_mt), .m_st2g1_tvalid(tx21_mv), .m_st2g1_tready(tx21_mr),
        .s_st2g1_tdata(tx21_st), .s_st2g1_tvalid(tx21_sv), .s_st2g1_tready(tx21_sr),
        .m_st3g0_tdata(tx30_mt), .m_st3g0_tvalid(tx30_mv), .m_st3g0_tready(tx30_mr),
        .s_st3g0_tdata(tx30_st), .s_st3g0_tvalid(tx30_sv), .s_st3g0_tready(tx30_sr),
        .m_st3g1_tdata(tx31_mt), .m_st3g1_tvalid(tx31_mv), .m_st3g1_tready(tx31_mr),
        .s_st3g1_tdata(tx31_st), .s_st3g1_tvalid(tx31_sv), .s_st3g1_tready(tx31_sr),
        .m_st4g0_tdata(tx40_mt), .m_st4g0_tvalid(tx40_mv), .m_st4g0_tready(tx40_mr),
        .s_st4g0_tdata(tx40_st), .s_st4g0_tvalid(tx40_sv), .s_st4g0_tready(tx40_sr),
        .m_st4g1_tdata(tx41_mt), .m_st4g1_tvalid(tx41_mv), .m_st4g1_tready(tx41_mr),
        .s_st4g1_tdata(tx41_st), .s_st4g1_tvalid(tx41_sv), .s_st4g1_tready(tx41_sr),
        .m_st5g0_tdata(tx50_mt), .m_st5g0_tvalid(tx50_mv), .m_st5g0_tready(tx50_mr),
        .s_st5g0_tdata(tx50_st), .s_st5g0_tvalid(tx50_sv), .s_st5g0_tready(tx50_sr),
        .m_st5g1_tdata(tx51_mt), .m_st5g1_tvalid(tx51_mv), .m_st5g1_tready(tx51_mr),
        .s_st5g1_tdata(tx51_st), .s_st5g1_tvalid(tx51_sv), .s_st5g1_tready(tx51_sr),
        .m_st6g0_tdata(tx60_mt), .m_st6g0_tvalid(tx60_mv), .m_st6g0_tready(tx60_mr),
        .s_st6g0_tdata(tx60_st), .s_st6g0_tvalid(tx60_sv), .s_st6g0_tready(tx60_sr),
        .m_st6g1_tdata(tx61_mt), .m_st6g1_tvalid(tx61_mv), .m_st6g1_tready(tx61_mr),
        .s_st6g1_tdata(tx61_st), .s_st6g1_tvalid(tx61_sv), .s_st6g1_tready(tx61_sr),
        .depth_i(depth_o), .fir_aresetn_i(fir_rstn));

    generate
        if (1 <= K && 0 < G) begin : g_rx10
            rfir_1 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx10_mv), .s_axis_data_tready(rx10_mr), .s_axis_data_tdata(rx10_mt),
                .m_axis_data_tvalid(rx10_sv), .m_axis_data_tready(rx10_sr), .m_axis_data_tdata(rx10_st));
        end else begin : g_nrx10
            assign rx10_mr = 1'b1; assign rx10_sv = 1'b0; assign rx10_st = '0;
        end
        if (1 <= K && 0 < G) begin : g_tx10
            rfir_1 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx10_mv), .s_axis_data_tready(tx10_mr), .s_axis_data_tdata(tx10_mt),
                .m_axis_data_tvalid(tx10_sv), .m_axis_data_tready(tx10_sr), .m_axis_data_tdata(tx10_st));
        end else begin : g_ntx10
            assign tx10_mr = 1'b1; assign tx10_sv = 1'b0; assign tx10_st = '0;
        end
        if (1 <= K && 1 < G) begin : g_rx11
            rfir_1 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx11_mv), .s_axis_data_tready(rx11_mr), .s_axis_data_tdata(rx11_mt),
                .m_axis_data_tvalid(rx11_sv), .m_axis_data_tready(rx11_sr), .m_axis_data_tdata(rx11_st));
        end else begin : g_nrx11
            assign rx11_mr = 1'b1; assign rx11_sv = 1'b0; assign rx11_st = '0;
        end
        if (1 <= K && 1 < G) begin : g_tx11
            rfir_1 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx11_mv), .s_axis_data_tready(tx11_mr), .s_axis_data_tdata(tx11_mt),
                .m_axis_data_tvalid(tx11_sv), .m_axis_data_tready(tx11_sr), .m_axis_data_tdata(tx11_st));
        end else begin : g_ntx11
            assign tx11_mr = 1'b1; assign tx11_sv = 1'b0; assign tx11_st = '0;
        end
        if (2 <= K && 0 < G) begin : g_rx20
            rfir_2 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx20_mv), .s_axis_data_tready(rx20_mr), .s_axis_data_tdata(rx20_mt),
                .m_axis_data_tvalid(rx20_sv), .m_axis_data_tready(rx20_sr), .m_axis_data_tdata(rx20_st));
        end else begin : g_nrx20
            assign rx20_mr = 1'b1; assign rx20_sv = 1'b0; assign rx20_st = '0;
        end
        if (2 <= K && 0 < G) begin : g_tx20
            rfir_2 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx20_mv), .s_axis_data_tready(tx20_mr), .s_axis_data_tdata(tx20_mt),
                .m_axis_data_tvalid(tx20_sv), .m_axis_data_tready(tx20_sr), .m_axis_data_tdata(tx20_st));
        end else begin : g_ntx20
            assign tx20_mr = 1'b1; assign tx20_sv = 1'b0; assign tx20_st = '0;
        end
        if (2 <= K && 1 < G) begin : g_rx21
            rfir_2 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx21_mv), .s_axis_data_tready(rx21_mr), .s_axis_data_tdata(rx21_mt),
                .m_axis_data_tvalid(rx21_sv), .m_axis_data_tready(rx21_sr), .m_axis_data_tdata(rx21_st));
        end else begin : g_nrx21
            assign rx21_mr = 1'b1; assign rx21_sv = 1'b0; assign rx21_st = '0;
        end
        if (2 <= K && 1 < G) begin : g_tx21
            rfir_2 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx21_mv), .s_axis_data_tready(tx21_mr), .s_axis_data_tdata(tx21_mt),
                .m_axis_data_tvalid(tx21_sv), .m_axis_data_tready(tx21_sr), .m_axis_data_tdata(tx21_st));
        end else begin : g_ntx21
            assign tx21_mr = 1'b1; assign tx21_sv = 1'b0; assign tx21_st = '0;
        end
        if (3 <= K && 0 < G) begin : g_rx30
            rfir_3 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx30_mv), .s_axis_data_tready(rx30_mr), .s_axis_data_tdata(rx30_mt),
                .m_axis_data_tvalid(rx30_sv), .m_axis_data_tready(rx30_sr), .m_axis_data_tdata(rx30_st));
        end else begin : g_nrx30
            assign rx30_mr = 1'b1; assign rx30_sv = 1'b0; assign rx30_st = '0;
        end
        if (3 <= K && 0 < G) begin : g_tx30
            rfir_3 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx30_mv), .s_axis_data_tready(tx30_mr), .s_axis_data_tdata(tx30_mt),
                .m_axis_data_tvalid(tx30_sv), .m_axis_data_tready(tx30_sr), .m_axis_data_tdata(tx30_st));
        end else begin : g_ntx30
            assign tx30_mr = 1'b1; assign tx30_sv = 1'b0; assign tx30_st = '0;
        end
        if (3 <= K && 1 < G) begin : g_rx31
            rfir_3 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx31_mv), .s_axis_data_tready(rx31_mr), .s_axis_data_tdata(rx31_mt),
                .m_axis_data_tvalid(rx31_sv), .m_axis_data_tready(rx31_sr), .m_axis_data_tdata(rx31_st));
        end else begin : g_nrx31
            assign rx31_mr = 1'b1; assign rx31_sv = 1'b0; assign rx31_st = '0;
        end
        if (3 <= K && 1 < G) begin : g_tx31
            rfir_3 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx31_mv), .s_axis_data_tready(tx31_mr), .s_axis_data_tdata(tx31_mt),
                .m_axis_data_tvalid(tx31_sv), .m_axis_data_tready(tx31_sr), .m_axis_data_tdata(tx31_st));
        end else begin : g_ntx31
            assign tx31_mr = 1'b1; assign tx31_sv = 1'b0; assign tx31_st = '0;
        end
        if (4 <= K && 0 < G) begin : g_rx40
            rfir_4 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx40_mv), .s_axis_data_tready(rx40_mr), .s_axis_data_tdata(rx40_mt),
                .m_axis_data_tvalid(rx40_sv), .m_axis_data_tready(rx40_sr), .m_axis_data_tdata(rx40_st));
        end else begin : g_nrx40
            assign rx40_mr = 1'b1; assign rx40_sv = 1'b0; assign rx40_st = '0;
        end
        if (4 <= K && 0 < G) begin : g_tx40
            rfir_4 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx40_mv), .s_axis_data_tready(tx40_mr), .s_axis_data_tdata(tx40_mt),
                .m_axis_data_tvalid(tx40_sv), .m_axis_data_tready(tx40_sr), .m_axis_data_tdata(tx40_st));
        end else begin : g_ntx40
            assign tx40_mr = 1'b1; assign tx40_sv = 1'b0; assign tx40_st = '0;
        end
        if (4 <= K && 1 < G) begin : g_rx41
            rfir_4 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx41_mv), .s_axis_data_tready(rx41_mr), .s_axis_data_tdata(rx41_mt),
                .m_axis_data_tvalid(rx41_sv), .m_axis_data_tready(rx41_sr), .m_axis_data_tdata(rx41_st));
        end else begin : g_nrx41
            assign rx41_mr = 1'b1; assign rx41_sv = 1'b0; assign rx41_st = '0;
        end
        if (4 <= K && 1 < G) begin : g_tx41
            rfir_4 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx41_mv), .s_axis_data_tready(tx41_mr), .s_axis_data_tdata(tx41_mt),
                .m_axis_data_tvalid(tx41_sv), .m_axis_data_tready(tx41_sr), .m_axis_data_tdata(tx41_st));
        end else begin : g_ntx41
            assign tx41_mr = 1'b1; assign tx41_sv = 1'b0; assign tx41_st = '0;
        end
        if (5 <= K && 0 < G) begin : g_rx50
            rfir_5 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx50_mv), .s_axis_data_tready(rx50_mr), .s_axis_data_tdata(rx50_mt),
                .m_axis_data_tvalid(rx50_sv), .m_axis_data_tready(rx50_sr), .m_axis_data_tdata(rx50_st));
        end else begin : g_nrx50
            assign rx50_mr = 1'b1; assign rx50_sv = 1'b0; assign rx50_st = '0;
        end
        if (5 <= K && 0 < G) begin : g_tx50
            rfir_5 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx50_mv), .s_axis_data_tready(tx50_mr), .s_axis_data_tdata(tx50_mt),
                .m_axis_data_tvalid(tx50_sv), .m_axis_data_tready(tx50_sr), .m_axis_data_tdata(tx50_st));
        end else begin : g_ntx50
            assign tx50_mr = 1'b1; assign tx50_sv = 1'b0; assign tx50_st = '0;
        end
        if (5 <= K && 1 < G) begin : g_rx51
            rfir_5 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx51_mv), .s_axis_data_tready(rx51_mr), .s_axis_data_tdata(rx51_mt),
                .m_axis_data_tvalid(rx51_sv), .m_axis_data_tready(rx51_sr), .m_axis_data_tdata(rx51_st));
        end else begin : g_nrx51
            assign rx51_mr = 1'b1; assign rx51_sv = 1'b0; assign rx51_st = '0;
        end
        if (5 <= K && 1 < G) begin : g_tx51
            rfir_5 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx51_mv), .s_axis_data_tready(tx51_mr), .s_axis_data_tdata(tx51_mt),
                .m_axis_data_tvalid(tx51_sv), .m_axis_data_tready(tx51_sr), .m_axis_data_tdata(tx51_st));
        end else begin : g_ntx51
            assign tx51_mr = 1'b1; assign tx51_sv = 1'b0; assign tx51_st = '0;
        end
        if (6 <= K && 0 < G) begin : g_rx60
            rfir_6 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx60_mv), .s_axis_data_tready(rx60_mr), .s_axis_data_tdata(rx60_mt),
                .m_axis_data_tvalid(rx60_sv), .m_axis_data_tready(rx60_sr), .m_axis_data_tdata(rx60_st));
        end else begin : g_nrx60
            assign rx60_mr = 1'b1; assign rx60_sv = 1'b0; assign rx60_st = '0;
        end
        if (6 <= K && 0 < G) begin : g_tx60
            rfir_6 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx60_mv), .s_axis_data_tready(tx60_mr), .s_axis_data_tdata(tx60_mt),
                .m_axis_data_tvalid(tx60_sv), .m_axis_data_tready(tx60_sr), .m_axis_data_tdata(tx60_st));
        end else begin : g_ntx60
            assign tx60_mr = 1'b1; assign tx60_sv = 1'b0; assign tx60_st = '0;
        end
        if (6 <= K && 1 < G) begin : g_rx61
            rfir_6 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(rx61_mv), .s_axis_data_tready(rx61_mr), .s_axis_data_tdata(rx61_mt),
                .m_axis_data_tvalid(rx61_sv), .m_axis_data_tready(rx61_sr), .m_axis_data_tdata(rx61_st));
        end else begin : g_nrx61
            assign rx61_mr = 1'b1; assign rx61_sv = 1'b0; assign rx61_st = '0;
        end
        if (6 <= K && 1 < G) begin : g_tx61
            rfir_6 u (.aclk(aclk), .aresetn(fir_rstn),
                .s_axis_data_tvalid(tx61_mv), .s_axis_data_tready(tx61_mr), .s_axis_data_tdata(tx61_mt),
                .m_axis_data_tvalid(tx61_sv), .m_axis_data_tready(tx61_sr), .m_axis_data_tdata(tx61_st));
        end else begin : g_ntx61
            assign tx61_mr = 1'b1; assign tx61_sv = 1'b0; assign tx61_st = '0;
        end
    endgenerate

    // ---- the loop: the DAC beat LOOP_D cycles later at the ADC
    reg [MW-1:0] dl [0:LOOP_D-1];
    integer di;
    always @(posedge aclk) begin
        dl[0] <= dacq_v ? dacq_d : {MW{1'b0}};
        for (di = 1; di < LOOP_D; di = di + 1) dl[di] <= dl[di - 1];
    end
    assign adc_d = dl[LOOP_D - 1];

    // ---- logs
    integer fd;
    bit seek_t = 0, seek_x = 0;
    int rel = 0;
    always @(posedge aclk) if (fd != 0) begin
        if (rxo_v)
            for (int s = 0; s < SPC; s++)                               // channel 0 I, sample s
                if ($signed(rxo_d[32*s +: 16]) > 64 || $signed(rxo_d[32*s +: 16]) < -64)
                    $fwrite(fd, "R %0d %0d\n", adc_time + s * N_CH, $signed(rxo_d[32*s +: 16]));
        if (seek_t && dacq_v && dacq_d != '0) begin
            for (int s = 0; s < SPC; s++)
                if (dacq_d[32*s +: 32] != 0 && seek_t) begin
                    $fwrite(fd, "T %0d %0d %0d\n", cyc, adc_time, s);
                    seek_t = 0;
                end
        end
        if (seek_x && adc_d != '0) begin
            $fwrite(fd, "X %0d %0d\n", cyc, adc_time);
            seek_x = 0;
        end
    end
    // tick / take phases after a release
    longint last_tick = -1, last_take = -1;
    int gmin = 1 << 30, gmax = 0, dmin = 1 << 30, dmax = -(1 << 30);   // take gaps, take - tick
    int tmin = 1 << 30, tmax = 0;                                       // tick gaps
    // take accounting: acc = takes * 2^DEPTH - cycles since the first take
    // after a release (its start-up jump = beats the chain swallows, its
    // steady peak-to-peak = the take jitter)
    longint ntk = 0, cyc0 = -1, amin = 1 << 30, amax = -(1 << 30);
    always @(posedge aclk) begin
        if (adc_tick && !u_tx.crst) begin
            if (last_tick >= 0) begin
                if (cyc - last_tick < tmin) tmin <= cyc - last_tick;
                if (cyc - last_tick > tmax) tmax <= cyc - last_tick;
            end
            last_tick <= cyc;
        end
        if (u_tx.crst) begin ntk <= 0; cyc0 <= -1; end
        // a take = tx_rate's tready (its take strobe, whether or not the
        // player offers a beat then: with dac_src dropped it does not)
        if (sl_r && !u_tx.crst) begin
            if (cyc0 < 0) cyc0 <= cyc;
            else begin
                if ((ntk + 1) * GSC - (cyc - cyc0) < amin) amin <= (ntk + 1) * GSC - (cyc - cyc0);
                if ((ntk + 1) * GSC - (cyc - cyc0) > amax) amax <= (ntk + 1) * GSC - (cyc - cyc0);
            end
            ntk <= ntk + 1;
            if (last_take >= 0) begin
                if (cyc - last_take < gmin) gmin <= cyc - last_take;
                if (cyc - last_take > gmax) gmax <= cyc - last_take;
            end
            if (cyc - last_tick < dmin) dmin <= cyc - last_tick;
            if (cyc - last_tick > dmax) dmax <= cyc - last_tick;
            last_take <= cyc;
        end
    end

    // ---- AXI
    task automatic r_wr(input [15:0] a, input [31:0] d);
        @(posedge axi_clk); r_awaddr <= a; r_wdata <= d; r_awvalid <= 1; r_wvalid <= 1;
        fork
            begin wait (r_awready); @(posedge axi_clk); r_awvalid <= 0; end
            begin wait (r_wready);  @(posedge axi_clk); r_wvalid  <= 0; end
        join
        wait (r_bvalid); @(posedge axi_clk);
    endtask
    task automatic p_wr(input [7:0] a, input [31:0] d);
        @(posedge axi_clk); p_awaddr <= a; p_wdata <= d; p_awvalid <= 1; p_wvalid <= 1;
        fork
            begin wait (p_awready); @(posedge axi_clk); p_awvalid <= 0; end
            begin wait (p_wready);  @(posedge axi_clk); p_wvalid  <= 0; end
        join
        wait (p_bvalid); @(posedge axi_clk);
    endtask

    // ---- one TX packet: ETH / IPv4 / UDP to 49900, VRT header, SLOTS*... slots
    byte unsigned fr [0:9999];
    int flen, pcnt = 0;
    task automatic send_burst(input [63:0] tsf, input int nsl);
        int bp, vlen, ulen, s;
        reg [31:0] w0, smp;
        bp = 0;
        vlen = 4 + nsl; ulen = 8 + 4 * vlen;
        for (int i = 5; i >= 0; i--) fr[bp++] = MY_MAC[8*i +: 8];
        for (int i = 5; i >= 0; i--) fr[bp++] = HOST_MAC[8*i +: 8];
        fr[bp++] = 8'h08; fr[bp++] = 8'h00;
        begin
            int ip0; ip0 = bp;
            fr[bp++] = 8'h45; fr[bp++] = 0; fr[bp++] = (ulen + 20) >> 8; fr[bp++] = (ulen + 20) & 255;
            fr[bp++] = 0; fr[bp++] = pcnt & 255; fr[bp++] = 8'h40; fr[bp++] = 0; fr[bp++] = 64; fr[bp++] = 17;
            fr[bp++] = 0; fr[bp++] = 0;
            for (int i = 3; i >= 0; i--) fr[bp++] = HOST_IP[8*i +: 8];
            for (int i = 3; i >= 0; i--) fr[bp++] = MY_IP[8*i +: 8];
            s = 0;
            for (int i = 0; i < 20; i += 2) s += {fr[ip0 + i], fr[ip0 + i + 1]};
            while (s >> 16) s = (s & 16'hFFFF) + (s >> 16);
            s = ~s & 16'hFFFF;
            fr[ip0 + 10] = s[15:8]; fr[ip0 + 11] = s[7:0];
        end
        fr[bp++] = 8'hC3; fr[bp++] = 8'h50; fr[bp++] = 8'hC2; fr[bp++] = 8'hEC;   // 50000 -> 49900
        fr[bp++] = ulen >> 8; fr[bp++] = ulen & 255; fr[bp++] = 0; fr[bp++] = 0;
        w0 = (32'h1 << 28) | (1 << 25) | (1 << 24) | (1 << 20) | ((pcnt & 15) << 16) | vlen;
        pcnt++;
        for (int i = 0; i < 4; i++) fr[bp++] = w0[8*i +: 8];
        for (int i = 0; i < 4; i++) fr[bp++] = 8'h00 + ((i == 3) ? 8'h5A : (i == 2) ? 8'h17 : 8'h00);
        for (int i = 0; i < 4; i++) fr[bp++] = tsf[32 + 8*i +: 8];
        for (int i = 0; i < 4; i++) fr[bp++] = tsf[8*i +: 8];
        for (int n = 0; n < nsl; n++) begin
            smp = (n == 0) ? 32'h0000_4000 : 32'h0;          // slot 0: channel 0 I = 16384
            for (int i = 0; i < 4; i++) fr[bp++] = smp[8*i +: 8];
        end
        flen = bp;
        // out over the CMAC RX AXIS, one 64-byte word per tx_clk
        for (int b = 0; b * 64 < flen; b++) begin
            @(posedge tx_clk);
            for (int i = 0; i < 64; i++) begin
                rx_tdata[8*i +: 8] <= (b * 64 + i < flen) ? fr[b * 64 + i] : 8'h00;
                rx_tkeep[i]        <= (b * 64 + i < flen);
            end
            rx_tvalid <= 1; rx_tlast <= ((b + 1) * 64 >= flen);
        end
        @(posedge tx_clk); rx_tvalid <= 0; rx_tlast <= 0;
    endtask

    initial begin
        #(50ms);
        $fatal(1, "global timeout");
    end

    // the daemon's player_setup (stream_setup_tx): CTRL = ENABLE | FLUSH (dac_src
    // 0: the player's m_axis_dac tvalid low), ~12 register writes, CTRL = ENABLE |
    // DAC_SRC | CLEAR_STATS, CTRL = ENABLE | DAC_SRC
    task automatic player_setup();
        int n;
        p_wr(8'h04, (TOGGLE >= 3) ? 32'hB : 32'h9);      // 3, 4: dac_src kept (0xB)
        n = 8 + rnd32() % 8;
        for (int i = 0; i < n; i++) p_wr(8'h2C, 32'd32);
        p_wr(8'h04, 32'h7); p_wr(8'h04, 32'h3);
    endtask
    longint w;
    int rnd;
    int unsigned lcg = SEED * 2654435761 + 12345;
    function automatic int unsigned rnd32();
        lcg = lcg * 1664525 + 1013904223;
        return lcg >> 8;
    endfunction
    initial begin
        fd = $fopen("loop.txt", "w");
        $fwrite(fd, "# nch %0d spc %0d depth %0d loop_d %0d\n", N_CH, SPC, DEPTH, LOOP_D);
        repeat (10) @(posedge axi_clk);
        aresetn = 1; axi_rstn = 1;
        repeat (100) @(posedge tx_clk); tx_rstn = 1;
        repeat (50) @(posedge axi_clk);
        p_wr(8'h08, MY_MAC[31:0]); p_wr(8'h0C, MY_MAC[47:32]); p_wr(8'h10, MY_IP);
        p_wr(8'h18, HOST_MAC[31:0]); p_wr(8'h1C, HOST_MAC[47:32]); p_wr(8'h20, HOST_IP);
        p_wr(8'h34, 32'h5A170000);
        p_wr(8'h04, 32'h3);                                   // enable, the player feeds the DAC
        repeat (500) @(posedge aclk);
        for (rel = 0; rel < NREL; rel++) begin
            r_wr(16'h04, 1); r_wr(16'h08, DEPTH);              // hold, depth
            rnd = rnd32() % (4 * GSC + 37);
            repeat (100 + rnd) @(posedge aclk);
            r_wr(16'h04, 0);                                   // release
            repeat (200 * GSC) @(posedge aclk);                // the chains fill
            $fwrite(fd, "K %0d %0d %0d\n", rel, last_tick % GSC, last_take % GSC);
            $display("release %0d at cycle %0d: tick phase %0d take phase %0d", rel, cyc, last_tick % GSC, last_take % GSC);
            if (TOGGLE == 1 || TOGGLE == 3) begin player_setup(); repeat (100 * GSC) @(posedge aclk); end
            for (int b = 0; b < NB; b++) begin
                if (TOGGLE == 2 || TOGGLE == 4) begin player_setup(); repeat (100 * GSC) @(posedge aclk); end
                rnd = rnd32() % GSC;
                repeat (rnd) @(posedge aclk);
                w = ((adc_time / SLOTS) + 40 + (rnd32() % 17)) * SLOTS;
                $fwrite(fd, "B %0d %0d %0d\n", rel, b, w);
                $display("  burst %0d: tick phase %0d take phase %0d", b, last_tick % GSC, last_take % GSC);
                seek_t = 1; seek_x = 1;
                send_burst(w, 4 * SLOTS);
                wait (adc_time > w + 160 * SLOTS);
                $display("  burst %0d done at cycle %0d: take gaps %0d..%0d, take - tick %0d..%0d, tick gaps %0d..%0d, take acc %0d..%0d cycles, late %0d",
                         b, cyc, gmin, gmax, dmin, dmax, tmin, tmax, amin, amax, u_ply.c_late);
                $fwrite(fd, "G %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d\n", rel, b, gmin, gmax, dmin, dmax, tmin, tmax,
                        amin, amax, u_ply.c_late);
                gmin = 1 << 30; gmax = 0; dmin = 1 << 30; dmax = -(1 << 30); tmin = 1 << 30; tmax = 0;
                amin = 1 << 30; amax = -(1 << 30);
            end
        end
        $fclose(fd); fd = 0;
        $display("LOOP_DONE");
        $finish;
    end
endmodule
