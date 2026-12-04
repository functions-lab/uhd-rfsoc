// tb_ttl_out_rev -- ttl_out.v against its edge cases (the case IDs are
// kept from the bench this one was adopted from) and the revision 2
// additions. The timekeeper is modelled as udp_streamer's: it advances only
// while adv (s_axis_tvalid) is 1, a load changes the generation, the reset
// holds now at 0 and changes the generation as it ends. After every case the
// counts must add up: PUSHED = EXECUTED + LATE + FLUSHED + QUEUED.
// TB = ticks per beat (4 / 16), AH = adc_clk half period (ns): 1.6 = 312.5
// MHz, 32.55 = 15.36 MHz (the slowest retune). Prints TTL_OUT_REV_PASS.
`timescale 1ns / 1ps
module tb_ttl_out_rev #(parameter integer TB = 4, parameter real AH = 1.6);
    reg aclk = 0, adc = 0, arstn = 0, drstn = 0, adc_run = 1;
    always #5    aclk = ~aclk;            // 100 MHz
    always #(AH) if (adc_run) adc = ~adc; else adc = 1'b0;
    reg  [63:0] now = 64'd1024;           // a multiple of TB, as in the streamer
    reg  [31:0] tbgen = 32'd0;
    reg         hold = 0;
    reg         wr_en = 0, rd_en = 0;
    reg  [5:0]  wr_idx = 0, rd_idx = 0;
    reg  [31:0] wr_data = 0;
    wire [31:0] rd_data;
    wire [7:0]  out_o, out_t;
    reg         ld = 0, stall = 0; reg [63:0] ld_val = 0; reg in_rst = 0;
    wire        adv = !stall;
    ttl_out #(.N(8), .DEPTH(512), .BEAT_TICKS(TB)) dut (
        .s_axi_aclk(aclk), .s_axi_aresetn(arstn), .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data),
        .rd_en(rd_en), .rd_idx(rd_idx), .rd_data(rd_data),
        .adc_clk(adc), .adc_aresetn(drstn), .now(now), .adv(adv), .tbgen(tbgen), .hold(hold),
        .out_o(out_o), .out_t(out_t), .out_i(out_o));

    // the timekeeper (as udp_streamer): load (tbgen+1), stall (adv 0),
    // reset (now 0, tbgen+1 as it ends)
    always @(posedge adc) begin
        in_rst <= !drstn;
        if (!drstn) now <= 0;
        else begin
            if (in_rst) tbgen <= tbgen + 1;
            if (ld) begin now <= ld_val; tbgen <= tbgen + 1; ld <= 0; end
            else if (adv) now <= now + TB;
        end
    end
    longint cyc = 0; always @(posedge adc) cyc <= cyc + 1;
    // pin change log: the device time (now) of the beat the new level first shows in
    longint ch_t[$], ch_c[$]; int ch_v[$]; reg [7:0] o_prev = 0;
    always @(posedge adc) begin
        if (out_o !== o_prev) begin ch_t.push_back(now); ch_c.push_back(cyc); ch_v.push_back(out_o); end
        o_prev <= out_o;
    end

    int errors = 0;
    task automatic chk(input string what, input longint got, input longint want);
        if (got !== want) begin errors++; $display("ERROR %s: got %0d, want %0d", what, got, want); end
        else $display("ok   %s = %0d", what, got);
    endtask
    task automatic wr(input [5:0] i, input [31:0] d);
        @(posedge aclk); wr_en <= 1; wr_idx <= i; wr_data <= d; @(posedge aclk); wr_en <= 0;
    endtask
    task automatic rd(input [5:0] i, output [31:0] d);
        @(posedge aclk); rd_en <= 1; rd_idx <= i; @(posedge aclk); rd_en <= 0; #0.1 d = rd_data;
    endtask
    task automatic push(input longint t, input [7:0] m, input [7:0] v);
        wr(6'h04, t[31:0]); wr(6'h05, t[63:32]); wr(6'h06, {16'd0, v, m});
    endtask
    // settle: the snapshot catches up (a few handshakes at the slowest adc_clk)
    task automatic settle(); repeat (80) @(posedge aclk); repeat (40) @(posedge adc); endtask
    function automatic longint beat_of(input longint t); return t - (t % TB); endfunction
    task automatic wait_idle(input string nm);   // the purge done (busy clear)
        reg [31:0] c; int n = 0;
        do begin rd(6'h03, c); n++; repeat (10) @(posedge adc); end while (c[17] && n < 2000);
        chk({nm, ": busy clears"}, c[17], 0);
    endtask
    // a change on the adc side reaches the s_axi side with the status
    // snapshot: wait for the purge COUNT (EPOCH [23:16]) to move, then idle
    // (what the daemon does after set_time / a retune)
    task automatic purges(output [7:0] pc);
        reg [31:0] e; rd(6'h10, e); pc = e[23:16];
    endtask
    task automatic wait_purged(input string nm, input [7:0] p0);
        reg [31:0] e; int n = 0;
        do begin rd(6'h10, e); n++; repeat (10) @(posedge adc); end while ((e[23:16] == p0 || e[24]) && n < 4000);
        chk({nm, ": purged (EPOCH purges moved, busy clear)"}, e[23:16] != p0 && !e[24], 1);
    endtask
    task automatic acct(input string nm);
        reg [31:0] p, e, l, f, q;
        settle(); rd(6'h0F, p); rd(6'h08, e); rd(6'h09, l); rd(6'h0C, f); rd(6'h07, q);
        $display("     %s: PUSHED %0d EXECUTED %0d LATE %0d FLUSHED %0d QUEUED %0d", nm, p, e, l, f, q);
        chk({nm, ": PUSHED = EXECUTED + LATE + FLUSHED + QUEUED"}, p, e + l + f + q);
    endtask
    task automatic clrc(); wr(6'h03, 32'h100); settle(); endtask
    task automatic loadnow(input longint v);
        reg [7:0] p0;
        purges(p0);
        @(posedge adc) begin ld_val <= v; ld <= 1; end
        @(posedge adc); @(posedge adc);
        wait_purged("load", p0);
    endtask
    task automatic loadnow_nowait(input longint v);
        @(posedge adc) begin ld_val <= v; ld <= 1; end
        @(posedge adc); @(posedge adc);
    endtask
    task automatic low_all(); wr(6'h02, 32'h0000_00FF); settle(); endtask

    reg [31:0] d, x, y; longint t0, S, stall_c; int n, bad; bit ok;
    initial begin
        repeat (5) @(posedge aclk); arstn = 1; drstn = 1;
        repeat (60) @(posedge aclk); repeat (10) @(posedge adc);
        wait_idle("start");
        wr(6'h01, 32'hFF);                                 // OE on

        // ---- A: random schedule across the 2^32 carry (now loaded just below it)
        loadnow(64'h0000_0000_FFFF_0000 - 64'd7000 * TB);
        clrc(); ch_t.delete(); ch_c.delete(); ch_v.delete();
        begin
            longint ts[$]; int vs[$]; longint t;
            t = now + 7000 * TB;
            for (int k = 0; k < 300; k++) begin
                t = beat_of(t) + TB * (1 + $urandom_range(0, 2)) + $urandom_range(0, TB - 1);
                ts.push_back(t); vs.push_back((k + 1) & 8'hFF);
                push(t, 8'hFF, (k + 1) & 8'hFF);
            end
            wait (now > ts[299] + 20 * TB); settle();
            bad = 0;
            if (ch_t.size() != 300) bad = 1000;
            else foreach (ts[k]) if (ch_t[k] != beat_of(ts[k]) + 2 * TB || ch_v[k] != vs[k]) bad++;
            chk("A: random schedule across 2^32: 300 changes at beat(T) + 2 beats", bad, 0);
        end
        acct("A");

        // ---- A2: T far in the future (>= 2^32 ticks ahead) waits, does not block a SET, then is flushed
        clrc(); ch_t.delete();
        t0 = now + 64'h1_0000_0000 + 5;
        push(t0, 8'h01, 8'h00);
        repeat (2000) @(posedge adc); settle(); rd(6'h08, d);
        chk("A2: far future not fired early", d == 0 && ch_t.size() == 0, 1);
        wr(6'h03, 32'h200); wait_idle("A2 flush"); acct("A2");

        // ---- B: two events in one beat: the second is refused (SEQ_ERR), never
        //      late; one event with both masks takes effect on both outputs
        clrc(); low_all(); t0 = beat_of(now + 3000 * TB);
        push(t0, 8'h01, 8'h01); push(t0 + TB - 1, 8'h02, 8'h02);
        push(t0 + 10 * TB, 8'h30, 8'h30);                  // ttl4.on() and ttl5.on() at one time
        wait (now > t0 + 20 * TB); settle();
        rd(6'h09, d); chk("B: same beat: nothing late", d, 0);
        rd(6'h0A, d); chk("B: same beat: the second refused (SEQ_ERR)", d, 1);
        chk("B: the first applied", out_o[1:0], 2'b01);
        chk("B: one event, two outputs: both applied", out_o[5:4], 2'b11);
        acct("B"); low_all();

        // ---- C: converter-side reset with events queued: all counted
        clrc(); ch_t.delete();
        t0 = now + 64'd50_000_000;
        for (int k = 0; k < 40; k++) push(t0 + k * TB, 8'h01, k[0] ? 8'h00 : 8'h01);
        settle(); purges(y[7:0]);
        @(posedge adc) drstn <= 0; repeat (100) @(posedge adc); drstn <= 1;
        repeat (200) @(posedge adc); wait_purged("C", y[7:0]);
        rd(6'h0C, d); chk("C: adc reset: the 40 discarded (FLUSHED)", d, 40);
        chk("C: no pin change", ch_t.size(), 0);
        acct("C");

        // ---- D: 16 FLUSH writes while 515 events drain: none comes back
        clrc(); ch_t.delete();
        t0 = now + 30000 * TB;
        for (int k = 0; k < 520; k++) push(t0 + k * TB, 8'h80, k[0] ? 8'h00 : 8'h80);
        for (int k = 0; k < 16; k++) begin wr(6'h03, 32'h200); repeat (2) @(posedge aclk); end
        wait_idle("D");
        rd(6'h07, d); chk("D: QUEUED 0 after 16 flushes", d, 0);
        rd(6'h0C, d); chk("D: the 515 discarded", d, 515);
        wait (now > t0 + 600 * TB); settle();
        rd(6'h08, d); chk("D: none executed (no resurrection)", d, 0);
        chk("D: pin 7 never changed", ch_t.size(), 0);
        acct("D");

        // ---- D2: 9 FLUSH writes while 515 drain: the queue is not blocked
        clrc(); ch_t.delete();
        t0 = now + 1_000_000 * TB;
        for (int k = 0; k < 515; k++) push(t0 + k * TB, 8'h80, 8'h80);
        for (int k = 0; k < 9; k++) begin wr(6'h03, 32'h200); repeat (2) @(posedge aclk); end
        wait_idle("D2");
        t0 = now + 3000 * TB;                              // a new event after the purge
        push(t0, 8'h40, 8'h40);
        wait (now > t0 + 100 * TB); settle();
        chk("D2: after 9 flushes the new event executed", out_o[6], 1);
        acct("D2"); low_all();

        // ---- E: adv (s_axis_tvalid) low for 10 cycles: device time stops; every
        //      level appears at now = beat(T) + 2 beats, none late, none early
        clrc(); ch_t.delete(); ch_c.delete(); ch_v.delete();
        S = beat_of(now + 4000 * TB);
        for (int k = 1; k <= 6; k++) push(S + k * TB, 8'hFF, k);
        wait (now == S - TB);
        @(posedge adc) begin stall <= 1; stall_c = cyc; end   // now holds at S for 11 cycles
        repeat (10) @(posedge adc); stall <= 0;
        wait (now > S + 20 * TB); settle();
        rd(6'h09, d); chk("E: stall: nothing late", d, 0);
        ok = ch_t.size() == 6;
        foreach (ch_t[k]) if (ch_t[k] != S + (ch_v[k] + 2) * TB) ok = 0;
        foreach (ch_t[k]) $display("     E: event at S+%0d beats: level with now = S + %0d beats", ch_v[k], int'((longint'(ch_t[k]) - S) / TB));
        chk("E: stall: 6 changes, each at now = beat(T) + 2 beats", ok, 1);
        // E2: a stall that begins in the beat after an applied event (the level
        // register has it, the pin flop not yet): the pin waits for the time
        ch_t.delete(); ch_v.delete();
        S = beat_of(now + 4000 * TB);
        push(S, 8'hFF, 8'h55);
        wait (now == S);
        @(posedge adc) stall <= 1;                         // now holds at S + 1 beat
        repeat (30) @(posedge adc);
        chk("E2: during the stall at beat(T) + 1: the pin has not changed", ch_t.size(), 0);
        stall <= 0;
        wait (now > S + 10 * TB); settle();
        chk("E2: then at now = beat(T) + 2 beats", ch_t.size() == 1 && ch_t[0] == S + 2 * TB && ch_v[0] == 8'h55, 1);
        // E3: a SET during a long stall drives the pin at once
        @(posedge adc) stall <= 1; ch_t.delete();
        wr(6'h02, 32'h0000_AAFF); repeat (40) @(posedge adc);
        chk("E3: SET during a stall reaches the pin", out_o, 8'hAA);
        stall <= 0;
        acct("E"); low_all();

        // ---- G: an old-base event whose T is the beat right after a load-now
        clrc(); ch_t.delete(); ch_v.delete();
        S = beat_of(now + 3000 * TB);
        push(S + TB, 8'h01, 8'h01); purges(y[7:0]);
        wait (now == S);                                   // this cycle: the load (now -> V at the edge)
        ld_val = 64'd1_000_000_000; ld = 1;
        repeat (50) @(posedge adc); wait_purged("G", y[7:0]);
        rd(6'h08, d); chk("G: the old event never executes after the load", d, 0);
        rd(6'h0C, d); chk("G: it is discarded (FLUSHED)", d, 1);
        chk("G: no pin change", ch_t.size(), 0);
        acct("G");
        // G2: the same with the load one beat later (T's own beat is the last old one)
        ch_t.delete();
        S = beat_of(now + 3000 * TB);
        push(S + TB, 8'h02, 8'h02); purges(y[7:0]);
        wait (now == S + TB);
        ld_val = 64'd2_000_000_000; ld = 1;
        repeat (50) @(posedge adc); wait_purged("G2", y[7:0]);
        chk("G2: an event in the last old beat lands (old base): one change", ch_t.size(), 1);
        acct("G2"); low_all();

        // ---- H: after a load with a full queue: a push during the purge is
        //      refused (BUSY, never late); once busy clears, a new event with a
        //      short lead is on time
        clrc(); ch_t.delete();
        t0 = now + 1_000_000 * TB;
        for (int k = 0; k < 515; k++) push(t0 + k * TB, 8'h80, 8'h80);
        purges(n[7:0]); rd(6'h11, x); rd(6'h0F, d);
        loadnow_nowait(64'd5_000_000_000);
        repeat (20) @(posedge aclk);
        t0 = now + 300 * TB;
        push(t0, 8'h20, 8'h20);                            // during the purge (or before the s_axi side knows)
        rd(6'h11, y);
        $display("     H: the push in the purge: %0s", (y != x) ? "refused (BUSY)" : "accepted before the change was seen: discarded");
        wait_purged("H", n[7:0]);
        settle(); rd(6'h09, d); chk("H: the push in the purge: not late", d, 0);
        rd(6'h08, d); chk("H: the push in the purge: not executed", d, 0);
        chk("H: and not on the pin", out_o[5], 0);
        t0 = now + 300 * TB;                               // lead 300 beats, after busy clears
        push(t0, 8'h20, 8'h20);
        wait (now > t0 + 50 * TB); settle();
        rd(6'h09, d); chk("H: nothing late", d, 0);
        chk("H: the new event executed", out_o[5], 1);
        acct("H"); low_all();

        // ---- I: SET then OE in consecutive writes: the pin never shows the old level
        wr(6'h01, 32'h00); low_all(); clrc();
        begin
            int glitch = 0; bit watch = 1;
            fork
                while (watch) begin @(posedge adc); #0.01; if (out_t[3] == 0 && out_o[3] == 0) glitch++; end
                begin
                    wr(6'h02, 32'h0000_0808);              // level 1 on pin 3
                    wr(6'h01, 32'h08);                     // then drive it
                    repeat (200) @(posedge adc); watch = 0;
                end
            join
            chk($sformatf("I: SET(1) then OE: cycles with the old level driven (adc half period %0.2f ns)", AH), glitch, 0);
            chk("I: pin 3 driven high", out_t[3] == 0 && out_o[3] == 1, 1);
        end
        wr(6'h01, 32'hFF); low_all();

        // ---- J: T swept around the arrival: executed at beat(T)+2 or LATE without a change
        begin
            int nbad = 0, nexe = 0, nlate = 0; reg [31:0] e0, l0, e1, l1;
            for (int dd = 0; dd < 40 * TB; dd++) begin
                rd(6'h08, e0); rd(6'h09, l0); ch_t.delete(); ch_v.delete();
                t0 = now + dd;
                push(t0, 8'h01, 8'h01);
                repeat (100) @(posedge adc); settle();
                rd(6'h08, e1); rd(6'h09, l1);
                if (e1 - e0 == 1 && l1 == l0) begin nexe++; if (ch_t.size() != 1 || ch_t[0] != beat_of(t0) + 2 * TB) nbad++; end
                else if (l1 - l0 == 1 && e1 == e0) begin nlate++; if (ch_t.size() != 0) nbad++; end
                else nbad++;
                wr(6'h02, 32'h0000_0001); settle();
            end
            $display("     J: %0d pushes over 40 beats of lead: %0d executed, %0d late", 40 * TB, nexe, nlate);
            chk("J: boundary sweep: every push executed exactly or late without a change", nbad, 0);
            chk("J: both outcomes seen", nexe > 0 && nlate > 0, 1);
        end
        acct("J");

        // ---- K: the lead boundary, deterministic: time frozen at S (adv 0),
        //      T one beat before S, in S, one beat after S
        clrc(); ch_t.delete(); ch_v.delete();
        S = beat_of(now + 2000 * TB);
        wait (now == S - TB);
        @(posedge adc) stall <= 1;                         // now holds at S
        push(S - TB + TB - 1, 8'h01, 8'h01);               // the last tick of the beat before S: late
        push(S, 8'h02, 8'h02);                             // S's first tick: on time
        push(S + TB + TB - 1, 8'h04, 8'h04);               // the last tick of the next beat: on time
        settle();
        rd(6'h09, d); chk("K: T one beat before the frozen now: late at once", d, 1);
        chk("K: nothing on the pins while frozen", ch_t.size(), 0);
        @(posedge adc) stall <= 0;
        wait (now > S + 10 * TB); settle();
        rd(6'h09, d); chk("K: still one late", d, 1);
        rd(6'h08, d); chk("K: two executed", d, 2);
        chk("K: T in S: at S + 2 beats; T in S + 1: at S + 3 beats",
            ch_t.size() == 2 && ch_t[0] == S + 2 * TB && ch_v[0] == 8'h02 && ch_t[1] == S + 3 * TB && ch_v[1] == 8'h06, 1);
        acct("K"); low_all();

        // ---- L (case M-b): a push refused as full, then a purge: the order check restarts
        clrc();
        t0 = now + 64'd1_000_000 * TB;
        for (int k = 0; k < 517; k++) push(t0 + k * TB, 8'h01, 8'h01);
        rd(6'h0B, d); chk("L: 2 refused (FULL)", d, 2);
        loadnow(now + 64'd10_000_000 * TB);               // a time-base change: purge
        t0 = now + 500 * TB;                               // far below the refused T
        push(t0, 8'h08, 8'h08);
        rd(6'h0A, d); chk("L: after the purge an earlier T is accepted (no SEQ_ERR)", d, 0);
        wait (now > t0 + 20 * TB); settle();
        chk("L: and executed", out_o[3], 1);
        acct("L"); low_all();

        // ---- M (case M-c): T >= 2^63 refused; the time near 2^64 never stalls the head
        clrc();
        push(64'h8000_0000_0000_0000, 8'h01, 8'h01);
        rd(6'h0A, d); chk("M: T >= 2^63 refused (SEQ_ERR)", d, 1);
        loadnow(64'hFFFF_FFFF_FFFF_FFFF - 64'd3000 * TB + 1);   // the time near 2^64
        push(64'h0000_0000_0000_1000, 8'h01, 8'h01);       // in the past of that time: late
        settle();
        rd(6'h09, d); chk("M: an event below now (near 2^64) is late, not stuck", d, 1);
        rd(6'h07, d); chk("M: QUEUED 0", d, 0);
        loadnow(64'd100_000);
        t0 = now + 300 * TB; push(t0, 8'h01, 8'h01);
        wait (now > t0 + 20 * TB); settle();
        chk("M: the queue still works", out_o[0], 1);
        acct("M"); low_all();

        // ---- N: an s_axi reset in the middle of a purge
        clrc(); ch_t.delete();
        t0 = now + 1_000_000 * TB;
        for (int k = 0; k < 515; k++) push(t0 + k * TB, 8'h01, 8'h01);
        wr(6'h03, 32'h200);                                // FLUSH: the purge begins
        repeat (3) @(posedge adc);
        @(posedge aclk) arstn <= 0; repeat (3) @(posedge aclk); arstn <= 1;
        wait_idle("N");
        rd(6'h01, d); chk("N: OE 0 after the reset", d, 0);
        repeat (40) @(posedge adc);
        chk("N: every pin high-Z", out_t, 8'hFF);
        chk("N: levels 0", out_o, 0);
        rd(6'h0F, d); chk("N: counters cleared (PUSHED)", d, 0);
        rd(6'h0C, d); chk("N: counters cleared (FLUSHED)", d, 0);
        rd(6'h07, d); chk("N: QUEUED 0", d, 0);
        wr(6'h01, 32'hFF);
        t0 = now + 300 * TB; push(t0, 8'h01, 8'h01);
        wait (now > t0 + 20 * TB); settle();
        chk("N: a new event after the reset executes", out_o[0], 1);
        acct("N"); low_all();

        // ---- O: an s_axi reset with adc_clk stopped and the queue full: the
        //      purge waits for the clock; nothing fires; then it completes
        clrc(); ch_t.delete();
        t0 = now + 1_000_000 * TB;
        for (int k = 0; k < 515; k++) push(t0 + k * TB, 8'h01, 8'h01);
        settle();
        @(posedge adc) adc_run <= 0;
        #200;
        @(posedge aclk) arstn <= 0; repeat (3) @(posedge aclk); arstn <= 1;
        repeat (500) @(posedge aclk);
        rd(6'h03, d); chk("O: busy while adc_clk is stopped", d[17], 1);
        rd(6'h11, x); push(now + 100, 8'h01, 8'h01); rd(6'h11, y);
        chk("O: a push meanwhile refused (BUSY)", y - x, 1);
        adc_run <= 1;
        wait_idle("O");
        repeat (40) @(posedge adc);
        chk("O: levels 0, high-Z", out_o == 0 && out_t == 8'hFF, 1);
        rd(6'h07, d); chk("O: QUEUED 0", d, 0);
        chk("O: nothing fired", ch_t.size(), 0);
        wr(6'h01, 32'hFF); acct("O");

        // ---- P: TTL_HOLD (a retune) with a full queue: purge, nothing fires,
        //      the clock stops and comes back, a new event after the release works
        clrc(); ch_t.delete();
        t0 = now + 1_000_000 * TB;
        for (int k = 0; k < 515; k++) push(t0 + k * TB, 8'h01, k[0] ? 8'h00 : 8'h01);
        purges(y[7:0]);
        @(posedge adc) hold <= 1;
        wait_purged("P hold", y[7:0]);
        rd(6'h0C, d); chk("P: hold: the 515 discarded", d, 515);
        @(posedge adc) adc_run <= 0; #500; adc_run <= 1;
        loadnow(64'd7_000_000);
        @(posedge adc) hold <= 0; settle();
        t0 = now + 300 * TB; push(t0, 8'h01, 8'h01);
        wait (now > t0 + 20 * TB); settle();
        chk("P: after the release a new event executes", ch_t.size() == 1 && ch_t[0] == beat_of(t0) + 2 * TB, 1);
        acct("P"); low_all();

        // ---- F: s_axi reset with events staged and a level set: levels 0, OE 0, queue gone
        clrc(); ch_t.delete(); ch_v.delete();
        wr(6'h02, 32'h0000_2020); settle();                   // level bit 5 = 1
        t0 = beat_of(now + 3000 * TB);
        push(t0, 8'h10, 8'h10); push(t0 + TB, 8'h08, 8'h08); push(t0 + 2 * TB, 8'h04, 8'h04);
        settle();
        @(posedge aclk) arstn <= 0; repeat (5) @(posedge aclk); arstn <= 1;
        repeat (60) @(posedge aclk);
        wait_idle("F");
        wr(6'h01, 32'hFF);                                   // OE on again to observe
        wait (now > t0 + 20 * TB); settle();
        chk("F: after an s_axi reset: levels 0 and the queued events gone", out_o, 8'h00);
        acct("F");

        // ---- Q: a PUSH whose write commits in the first cycle of an s_axi
        //      reset (wr_en and the reset in the same clock edge): it must not
        //      leave the queue busy for ever (an event written but never
        //      counted as accepted: the purge would wait for it); after the
        //      reset the queue is idle and empty, the counts add up and a new
        //      event executes
        clrc(); ch_t.delete();
        t0 = beat_of(now + 100_000 * TB);
        wr(6'h04, t0[31:0]); wr(6'h05, t0[63:32]);
        @(posedge aclk); wr_en <= 1; wr_idx <= 6'h06; wr_data <= 32'h0000_0101; arstn <= 0;
        @(posedge aclk); wr_en <= 0;
        repeat (3) @(posedge aclk); arstn <= 1;
        repeat (60) @(posedge aclk);
        wait_idle("Q");
        rd(6'h07, d); chk("Q: QUEUED 0 after the reset", d, 0);
        wr(6'h01, 32'hFF);
        t0 = now + 300 * TB; push(t0, 8'h02, 8'h02);
        wait (now > t0 + 20 * TB); settle();
        chk("Q: a new event after the reset executes", out_o[1], 1);
        acct("Q"); low_all();

        $display("TB_ERRORS=%0d", errors);
        if (errors == 0) $display("TTL_OUT_REV_PASS TB=%0d AH=%0.2f", TB, AH);
        else $display("TTL_OUT_REV_FAIL %0d errors TB=%0d AH=%0.2f", errors, TB, AH);
        $finish;
    end
    initial begin #200ms; $display("ERROR timeout"); $display("TTL_OUT_REV_FAIL timeout"); $finish; end
endmodule
