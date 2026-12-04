// tb_player_ttl_en0 -- udp_player built with TTL_EN = 0 (the RFSoC 4x2's
// block designs: no TTL inputs, no TTL status sender), self-checking:
//   * s_axis_ttl_tready stays 0 with records offered and TTL_SEND on in the
//     sideband (the records are never taken);
//   * TTL_PKTS / TTL_DISCARDED / TTL_EPOCH (0x88..0x90) read 0;
//   * the status sender still works: ARP requests are answered (60-byte
//     replies on m_axis_ctl), and no TTL packet (288 bytes) is ever sent.
`timescale 1ns / 1ps
module tb_player_ttl_en0;
    reg tx_clk = 0, adc_clk = 0, axi_clk = 0;
    always #1.5515 tx_clk = ~tx_clk;
    always #1.6667 adc_clk = ~adc_clk;
    always #5.0 axi_clk = ~axi_clk;
    reg tx_rstn = 0, adc_rstn = 0, axi_rstn = 0;

    reg  [15:0] awaddr, araddr; reg awvalid = 0, wvalid = 0, bready = 1, arvalid = 0, rready = 1;
    reg  [31:0] wdata;
    wire awready, wready, bvalid, arready, rvalid; wire [31:0] rdata;
    reg  [511:0] rx_tdata = 0; reg [63:0] rx_tkeep = 0; reg rx_tvalid = 0, rx_tlast = 0;
    wire [511:0] ctl_tdata; wire [63:0] ctl_tkeep; wire ctl_tvalid, ctl_tlast;
    wire ttl_tready;
    // TTL_SEND on, gap 640, session, N 8, 4 ticks per beat: what a streamer would send
    wire [72:0] ttl_cfg = {16'd4, 8'd8, 32'h5E5510A1, 16'd640, 1'b1};

    udp_player #(.TX_BUF_WORDS(256), .TX_BUF_RESERVE(16), .META_DEPTH(64), .XFER_DEPTH(32),
                 .TICK_STEP(1), .M_WIDTH(128), .TTL_EN(0)) dut (
        .tx_clk(tx_clk), .tx_aresetn(tx_rstn),
        .s_axis_rx_tdata(rx_tdata), .s_axis_rx_tkeep(rx_tkeep), .s_axis_rx_tvalid(rx_tvalid),
        .s_axis_rx_tlast(rx_tlast), .s_axis_rx_tuser(1'b0),
        .m_axis_ctl_tdata(ctl_tdata), .m_axis_ctl_tkeep(ctl_tkeep), .m_axis_ctl_tvalid(ctl_tvalid),
        .m_axis_ctl_tlast(ctl_tlast), .m_axis_ctl_tuser(), .m_axis_ctl_tready(1'b1),
        .s_axis_ttl_tdata(256'h1), .s_axis_ttl_tvalid(1'b1), .s_axis_ttl_tready(ttl_tready),
        .ttl_cfg(ttl_cfg),
        .adc_clk(adc_clk), .adc_aresetn(adc_rstn), .adc_time(64'd0),
        .s_axis_dma_tdata(128'd0), .s_axis_dma_tvalid(1'b0), .s_axis_dma_tready(),
        .m_axis_dac_tdata(), .m_axis_dac_tvalid(), .m_axis_dac_tready(1'b1),
        .s_axi_aclk(axi_clk), .s_axi_aresetn(axi_rstn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(), .s_axi_rvalid(rvalid), .s_axi_rready(rready));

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

    integer errors = 0;
    task check(input string what, input longint got, input longint want);
        if (got !== want) begin
            errors++; $display("FAIL %s: got %0d, want %0d", what, got, want);
        end else $display("ok   %s = %0d", what, got);
    endtask

    // m_axis_ctl: frame lengths
    int len = 0, n_arp = 0, n_other = 0, n_ready = 0;
    always @(posedge tx_clk) begin
        if (ttl_tready) n_ready++;
        if (ctl_tvalid) begin
            len += $countones(ctl_tkeep);
            if (ctl_tlast) begin
                if (len == 60) n_arp++; else n_other++;
                len = 0;
            end
        end
    end

    localparam [47:0] MY_MAC = 48'h02_11_22_33_44_55, HMAC = 48'h1a_2b_3c_4d_5e_6f;
    localparam [31:0] MY_IP = 32'hC0A80502, HIP = 32'hC0A80501;
    function automatic [479:0] arp_req();
        byte unsigned b [60];
        b = '{default: 0};
        for (int i = 0; i < 6; i++) begin
            b[i] = 8'hFF; b[6 + i] = HMAC[47 - 8*i -: 8]; b[22 + i] = HMAC[47 - 8*i -: 8];
        end
        b[12] = 8'h08; b[13] = 8'h06; b[14] = 8'h00; b[15] = 8'h01; b[16] = 8'h08; b[17] = 8'h00;
        b[18] = 8'h06; b[19] = 8'h04; b[20] = 8'h00; b[21] = 8'h01;
        for (int i = 0; i < 4; i++) begin
            b[28 + i] = HIP[31 - 8*i -: 8]; b[38 + i] = MY_IP[31 - 8*i -: 8];
        end
        for (int i = 0; i < 60; i++) arp_req[8*i +: 8] = b[i];
    endfunction

    reg [31:0] r;
    initial begin
        repeat (20) @(posedge axi_clk);
        axi_rstn = 1; tx_rstn = 1; adc_rstn = 1;
        repeat (20) @(posedge axi_clk);
        axi_wr(8'h08, MY_MAC[31:0]); axi_wr(8'h0C, MY_MAC[47:32]); axi_wr(8'h10, MY_IP);
        axi_wr(8'h18, HMAC[31:0]); axi_wr(8'h1C, HMAC[47:32]); axi_wr(8'h20, HIP);
        axi_wr(8'h24, 49826);
        axi_wr(8'h04, 32'h1);
        for (int k = 0; k < 5; k++) begin
            repeat (2000) @(posedge tx_clk);
            @(posedge tx_clk);
            rx_tdata <= {32'd0, arp_req()}; rx_tkeep <= {4'h0, {60{1'b1}}}; rx_tvalid <= 1; rx_tlast <= 1;
            @(posedge tx_clk);
            rx_tvalid <= 0; rx_tlast <= 0;
        end
        repeat (5000) @(posedge tx_clk);
        check("TTL_EN 0: s_axis_ttl_tready never high (records offered, TTL_SEND on)", n_ready, 0);
        axi_rd(8'h88, r); check("TTL_EN 0: TTL_PKTS reads 0", r, 0);
        axi_rd(8'h8C, r); check("TTL_EN 0: TTL_DISCARDED reads 0", r, 0);
        axi_rd(8'h90, r); check("TTL_EN 0: TTL_EPOCH reads 0", r, 0);
        check("TTL_EN 0: ARP requests answered", n_arp, 5);
        check("TTL_EN 0: no other packet (no TTL status packet)", n_other, 0);
        axi_rd(8'h48, r); check("TTL_EN 0: arp_replies", r, 5);
        if (errors == 0) $display("TTL_EN0_PASS");
        else $display("TTL_EN0_FAIL %0d errors", errors);
        $finish;
    end
    initial begin #2ms; $display("TTL_EN0_FAIL timeout"); $finish; end
endmodule
