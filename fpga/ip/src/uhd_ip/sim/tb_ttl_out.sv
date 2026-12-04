// tb_ttl_out -- unit bench of ttl_out.v: every pin change is
// checked against the rule "the pin changes D_OUT = 2 beats after the start
// of the beat containing T"; late / order / full / flush / time-base change
// / hold / OE / SET. Prints TTL_OUT_PASS or errors. TB = ticks per beat (4:
// 1 ch at 128 bits, 16: 16 ch at 512 bits), AH = adc_clk half period (ns).
`timescale 1ns / 1ps
module tb_ttl_out #(parameter integer TB = 4, parameter real AH = 1.6);
    localparam integer DOUT = 2;
    reg aclk = 0, adc = 0, arstn = 0, drstn = 0;
    always #5    aclk = ~aclk;            // 100 MHz
    always #(AH) adc  = ~adc;             // 312.5 MHz at 1.6
    reg  [63:0] now = 64'd1024;           // a multiple of TB, as in the streamer
    reg  [31:0] tbgen = 32'd0;
    reg         hold = 0;
    reg         wr_en = 0, rd_en = 0;
    reg  [5:0]  wr_idx = 0, rd_idx = 0;
    reg  [31:0] wr_data = 0;
    wire [31:0] rd_data;
    wire [7:0]  out_o, out_t;
    reg  [7:0]  ext = 8'h00;              // what the far end drives when high-Z
    wire [7:0]  pin;
    genvar g;
    generate for (g = 0; g < 8; g = g + 1) begin : g_pin
        assign pin[g] = out_t[g] ? ext[g] : out_o[g];
    end endgenerate

    ttl_out #(.N(8), .DEPTH(512), .BEAT_TICKS(TB)) dut (
        .s_axi_aclk(aclk), .s_axi_aresetn(arstn), .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data),
        .rd_en(rd_en), .rd_idx(rd_idx), .rd_data(rd_data),
        .adc_clk(adc), .adc_aresetn(drstn), .now(now), .adv(1'b1), .tbgen(tbgen), .hold(hold),
        .out_o(out_o), .out_t(out_t), .out_i(pin));

    // the timekeeper: +TB per beat; a load (set_time) jumps and changes the generation
    reg         ld = 0;
    reg  [63:0] ld_val = 0;
    always @(posedge adc) begin
        if (ld) begin now <= ld_val; tbgen <= tbgen + 1; ld <= 0; end
        else now <= now + TB;
    end

    int errors = 0;
    task automatic chk(input string what, input longint got, input longint want);
        if (got !== want) begin errors++; $display("ERROR %s: got %0d, want %0d", what, got, want); end
        else $display("ok   %s = %0d", what, got);
    endtask

    // pin-change log: (time of the beat the new level first appears in, levels)
    longint ch_t [$];
    int     ch_v [$];
    reg [7:0] o_prev = 0;
    always @(posedge adc) begin
        if (out_o !== o_prev) begin ch_t.push_back(now); ch_v.push_back(out_o); end
        o_prev <= out_o;
    end
    // note: sampled before the edge: `now` is the beat out_o has held since
    // the previous edge, so a change seen here began at the start of `now`'s beat

    task automatic wr(input [5:0] i, input [31:0] d);
        @(posedge aclk); wr_en <= 1; wr_idx <= i; wr_data <= d;
        @(posedge aclk); wr_en <= 0;
    endtask
    task automatic rd(input [5:0] i, output [31:0] d);
        @(posedge aclk); rd_en <= 1; rd_idx <= i;
        @(posedge aclk); rd_en <= 0;
        #0.1 d = rd_data;
    endtask
    task automatic push(input longint t, input [7:0] m, input [7:0] v);
        wr(6'h04, t[31:0]); wr(6'h05, t[63:32]); wr(6'h06, {16'd0, v, m});
    endtask
    // the start of the beat T is in (the timekeeper is a multiple of BEAT_TICKS:
    // the streamer aligns every load down to one)
    function automatic longint beat_of(input longint t); return t - (t % TB); endfunction
    // the status snapshot catches up (it crosses from adc_clk: a few cycles of both clocks)
    task automatic settle(); repeat (60) @(posedge aclk); repeat (16) @(posedge adc); endtask
    // a change on the adc side reaches s_axi with the snapshot: wait for the
    // purge COUNT (EPOCH [23:16]) to move past p and busy (CTRL [17]) to clear
    task automatic wait_purged(input string nm, input [7:0] p);
        reg [31:0] e; int n = 0;
        do begin rd(6'h10, e); n++; repeat (10) @(posedge adc); end while ((e[23:16] == p || e[24]) && n < 4000);
        chk({nm, ": purged (EPOCH purges moved, busy clear)"}, e[23:16] != p && !e[24], 1);
    endtask
    function automatic longint nowv(); return now; endfunction

    reg [31:0] d, e0, l0, f0, s0, u0, p0;
    longint t0, t_old;
    int n0;
    initial begin
        repeat (5) @(posedge aclk); arstn = 1; drstn = 1;
        repeat (40) @(posedge aclk);           // the FIFO leaves reset
        rd(6'h00, d); chk("INFO N", d[3:0], 8); chk("INFO revision", d[7:4], 2);
        chk("INFO D_OUT", d[15:8], DOUT); chk("INFO depth", d[31:16], 512);
        chk("reset: every pin high-Z", out_t, 8'hFF);
        chk("reset: levels 0", out_o, 0);

        // ---- OE off: the far end's level is on the pin, the levels are not
        ext = 8'h5A; wr(6'h02, 32'h0000_FFFF);  // SET all 1 (OE still 0)
        settle(); rd(6'h02, d);
        chk("OE off: pins read back the far end", d[23:16], 8'h5A);
        chk("OE off: levels set (not driven)", d[7:0], 8'hFF);
        chk("OE off: pin = far end", pin, 8'h5A);
        wr(6'h01, 32'h0F); settle();
        chk("OE 0x0F: t", out_t, 8'hF0);
        chk("OE 0x0F: pin = levels on 0..3, far end on 4..7", pin, 8'h5F);
        wr(6'h02, 32'h0000_00FF); settle();     // SET all 0
        wr(6'h01, 32'hFF); ext = 8'h00; settle();
        chk("SET 0: levels", out_o, 0);
        rd(6'h02, d); chk("SET 0: pins read back", d[23:16], 0);

        // ---- single events, T at every phase of a beat
        for (int ph = 0; ph < TB; ph++) begin
            ch_t.delete(); ch_v.delete();
            t0 = nowv() + 100 * TB + ph;
            push(t0, 8'h01, 8'h01);
            push(t0 + 50 * TB, 8'h01, 8'h00);
            wait (now > t0 + 75 * TB);
            chk($sformatf("phase %0d: two changes", ph), ch_t.size(), 2);
            if (ch_t.size() == 2) begin
                chk($sformatf("phase %0d: rise at beat(T) + D_OUT", ph), ch_t[0], beat_of(t0) + DOUT * TB);
                chk($sformatf("phase %0d: fall at beat(T+50 beats) + D_OUT", ph), ch_t[1], beat_of(t0 + 50 * TB) + DOUT * TB);
            end
        end

        // ---- pulses of 1 and 2 beats, several bits in one event
        ch_t.delete(); ch_v.delete();
        t0 = beat_of(nowv() + 100 * TB);
        push(t0, 8'h06, 8'h06); push(t0 + TB, 8'h06, 8'h00);           // 1 beat
        push(t0 + 10 * TB, 8'h80, 8'h80); push(t0 + 12 * TB, 8'h80, 8'h00);   // 2 beats
        wait (now > t0 + 30 * TB);
        chk("pulses: 4 changes", ch_t.size(), 4);
        if (ch_t.size() == 4) begin
            chk("1-beat pulse: width", ch_t[1] - ch_t[0], TB);
            chk("1-beat pulse: levels", ch_v[0], 8'h06);
            chk("2-beat pulse: width", ch_t[3] - ch_t[2], 2 * TB);
        end

        // ---- 512 back-to-back events at one beat spacing (bit 0 toggles)
        settle(); rd(6'h08, e0); rd(6'h09, l0);
        ch_t.delete(); ch_v.delete();
        t0 = beat_of(nowv() + 64'd10000 * TB);  // after all 3 x 512 writes (~15 us)
        for (int k = 0; k < 512; k++) push(t0 + k * TB, 8'h01, k[0] ? 8'h00 : 8'h01);
        settle(); rd(6'h07, d); chk("512 queued: QUEUED = 512 (FIFO + staged: none resolved yet)", d, 512);
        wait (now > t0 + 600 * TB); settle();
        rd(6'h08, d); chk("512 back to back: executed", d - e0, 512);
        rd(6'h09, d); chk("512 back to back: none late", d - l0, 0);
        chk("512 back to back: changes", ch_t.size(), 512);
        n0 = 0;
        foreach (ch_t[k]) if (ch_t[k] != t0 + k * TB + DOUT * TB) n0++;
        chk("512 back to back: every change at its beat + D_OUT", n0, 0);
        rd(6'h0D, d); rd(6'h0E, e0);
        chk("LAST = the last T", {e0, d}, t0 + 511 * TB);

        // ---- late: dropped (default), then apply_late
        settle(); rd(6'h09, l0); rd(6'h08, e0); rd(6'h03, d);
        chk("late flag clear before", d[16], 0);
        ch_t.delete(); ch_v.delete();
        push(nowv() - 25 * TB, 8'h10, 8'h10);
        settle(); settle();
        rd(6'h09, d); chk("late: counted", d - l0, 1);
        rd(6'h08, d); chk("late: not executed", d - e0, 0);
        chk("late: no pin change", ch_t.size(), 0);
        rd(6'h03, d); chk("late: sticky flag", d[16], 1);
        wr(6'h03, 32'h1);                         // apply_late
        push(nowv() - 12 * TB, 8'h10, 8'h10);
        settle(); settle();
        rd(6'h09, d); chk("apply_late: counted late", d - l0, 2);
        rd(6'h08, d); chk("apply_late: executed", d - e0, 1);
        chk("apply_late: applied at once", out_o[4], 1);
        wr(6'h03, 32'h0);
        wr(6'h02, 32'h0000_00FF);                 // all low again

        // ---- out of order and a second event in one beat: refused (SEQ_ERR),
        //      never reordered, never dropped as late
        settle(); rd(6'h0A, s0); rd(6'h0F, p0); rd(6'h09, l0);
        t0 = beat_of(nowv() + 1250 * TB);
        push(t0, 8'h01, 8'h01); push(t0 - TB, 8'h01, 8'h00);   // an earlier beat
        push(t0, 8'h02, 8'h02); push(t0 + TB - 1, 8'h02, 8'h02); // the same beat
        push(t0 + TB, 8'h01, 8'h00);                           // the next beat: in order
        rd(6'h0A, d); chk("out of order / same beat: SEQ_ERR", d - s0, 3);
        rd(6'h0F, d); chk("out of order / same beat: 2 accepted", d - p0, 2);
        wait (now > t0 + 100 * TB); settle();
        rd(6'h09, d); chk("same beat: nothing late", d - l0, 0);

        // ---- full, then FLUSH discards everything
        wr(6'h03, 32'h100);                        // clear the counters
        settle();
        t0 = nowv() + 64'd10000000;
        for (int k = 0; k < 520; k++) push(t0 + k * TB, 8'h01, 8'h01);   // one beat apart (one event per beat)
        // capacity DEPTH + 3: the FIFO memory, its FWFT output register, P and H
        rd(6'h0B, d); chk("full: refused writes", d, 5);
        rd(6'h0F, d); chk("full: accepted (DEPTH + 3)", d, 515);
        settle(); rd(6'h07, d); chk("full: QUEUED 515", d, 515);
        rd(6'h10, e0);
        wr(6'h03, 32'h200);                        // FLUSH
        rd(6'h03, d); chk("flush: busy at once", d[17], 1);
        // a PUSH right after the FLUSH is refused (BUSY), counted
        rd(6'h11, u0); push(nowv() + 3000 * TB, 8'h02, 8'h02);
        rd(6'h11, d); chk("push during the purge: refused (BUSY)", d - u0, 1);
        wait_purged("flush", e0[23:16]);         // read out at one entry per adc cycle
        rd(6'h03, d); chk("flush: busy clear after", d[17], 0);
        rd(6'h0C, d); chk("flush: all discarded", d, 515);
        rd(6'h07, d); chk("flush: queue empty", d, 0);
        rd(6'h10, d); chk("EPOCH: one FLUSH sent", d[3:0] - e0[3:0], 1);
        chk("EPOCH: one purge more", d[23:16] - e0[23:16], 1);
        // the order check restarted: an early T (below the discarded ones) is taken
        t0 = beat_of(nowv() + 750 * TB);
        push(t0, 8'h02, 8'h02);
        wait (now > t0 + 25 * TB); settle();
        chk("push after the purge: executed", out_o[1], 1);
        rd(6'h0C, d); chk("push after the purge: not discarded", d, 515);

        // ---- a time-base change discards what was queued (never fires)
        wr(6'h03, 32'h100); settle();
        ch_t.delete(); ch_v.delete();
        t0 = nowv() + 1500 * TB; t_old = t0;
        push(t0, 8'h04, 8'h04); push(t0 + 10 * TB, 8'h08, 8'h08);
        rd(6'h10, e0);
        ld_val = 64'd48; @(posedge adc) ld <= 1;    // set_time 48: t0 comes again later
        wait_purged("time-base change", e0[23:16]);
        rd(6'h0C, d); chk("time-base change: both discarded", d, 2);
        rd(6'h10, d); chk("EPOCH r: one change more (the load)", 4'(d[11:8] - e0[11:8]), 1);
        t0 = nowv() + 750 * TB;
        push(t0, 8'h20, 8'h20);                     // queued after the change: fires
        wait (now > t0 + 100);
        wait (now > t_old + 100);                // the old T values pass again
        chk("time-base change: old events never fired, the new one did", ch_t.size(), 1);
        if (ch_t.size() == 1) chk("time-base change: new event at beat + D_OUT", ch_t[0], beat_of(t0) + DOUT * TB);

        // ---- hold: discards, nothing executes while held
        wr(6'h03, 32'h100); settle();
        ch_t.delete(); ch_v.delete();
        t0 = nowv() + 1250 * TB;
        push(t0, 8'h40, 8'h40);
        rd(6'h10, e0);
        @(posedge adc) hold <= 1;
        wait_purged("hold", e0[23:16]);
        t0 = nowv() + 500 * TB;
        push(t0, 8'h40, 8'h40);                     // queued during the hold
        wait (now > t0 + 100); settle();
        chk("hold: nothing executed while held", ch_t.size(), 0);
        rd(6'h0C, d); chk("hold: the event queued before it discarded", d, 1);
        rd(6'h10, e0);
        ld_val = beat_of(nowv() + 250 * TB); @(posedge adc) ld <= 1;   // the retune loads the time while held
        wait_purged("hold load", e0[23:16]);
        @(posedge adc) hold <= 0;                  // then releases
        settle(); settle();
        rd(6'h0C, d); chk("hold: the event queued during it discarded at the load", d, 2);
        chk("hold: still no change", ch_t.size(), 0);

        // ---- the converter-side reset (reload): everything queued discarded
        //      and counted, levels hold, the counts add up
        wr(6'h03, 32'h100); settle();
        wr(6'h02, 32'h0000_0101);
        settle(); d = out_o;
        ch_t.delete(); ch_v.delete();
        t0 = beat_of(nowv() + 64'd100000 * TB);
        for (int k = 0; k < 40; k++) push(t0 + k * TB, 8'h01, k[0] ? 8'h01 : 8'h00);
        settle(); rd(6'h10, e0);
        @(posedge adc) drstn <= 0; repeat (10) @(posedge adc); drstn <= 1;
        @(posedge adc) begin tbgen <= tbgen + 1; end            // the generation moves as the reset ends
        wait_purged("adc reset", e0[23:16]);
        chk("adc reset: levels hold", out_o, d);
        chk("adc reset: no pin change", ch_t.size(), 0);
        rd(6'h0F, p0); rd(6'h08, e0); rd(6'h09, l0); rd(6'h0C, f0); rd(6'h07, u0);
        chk("adc reset: the 40 queued discarded (FLUSHED)", f0, 40);
        chk("adc reset: PUSHED = EXECUTED + LATE + FLUSHED + QUEUED", p0, e0 + l0 + f0 + u0);

        $display("TB_ERRORS=%0d", errors);
        if (errors == 0) $display("TTL_OUT_PASS");
        $finish;
    end
    initial begin #20ms; $display("ERROR timeout"); $finish; end
endmodule
