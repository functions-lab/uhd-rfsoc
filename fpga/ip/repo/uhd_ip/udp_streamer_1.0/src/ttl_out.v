// ttl_out -- timed TTL outputs, instantiated by udp_streamer
// (its register page 1: byte offsets 0x100..0x144, word index idx =
// (offset - 0x100) >> 2 = 0x00..0x11 here). Revision 2.
//
// "At device time T, set the outputs selected by MASK to VALUE." T is in
// ticks of udp_streamer's timekeeper: now = the first tick of the current
// beat, always a multiple of BEAT_TICKS (the streamer aligns every load down
// to one; a beat is [k*BEAT_TICKS, (k+1)*BEAT_TICKS), for the order check
// and for execution alike); it advances BEAT_TICKS at the end of every adc_clk cycle in which
// adv (s_axis_tvalid) is 1 and holds otherwise (device time stops). One
// queue of DEPTH events for all N outputs.
//
// Timing (device time, exact across stalls): the event is applied in the
// cycle that ENDS T's beat (now = beat(T), adv = 1): the level register
// changes as beat(T) + 1 beat begins; the pin flop takes the level at
// the end of that beat (it loads only on adv cycles): the pin changes D_OUT =
// 2 beats after the start of T's beat, as device time counts beats. While the
// time stands still nothing is applied and the pin flop holds, so a stall
// never makes an event early, and T cannot pass during one (device time does
// not move): the event lands on its beat when time resumes -- late by the
// stall in wall-clock time, exact in device time, the time the input stamps
// use too (a loopback reads T + C either way). A stall is the converter
// tiles stopping (a retune: the daemon brackets it with TTL_HOLD, a purge).
// An event that reaches the head after its beat has begun: "late" below.
//
// Write side (s_axi_aclk): T_LO / T_HI staged, the PUSH write commits
// {T, mask, value}. Refused and counted, nothing else changes:
//   BUSY    a purge is in progress (see below) or the FIFO leaves reset
//   SEQ_ERR T in the beat of the previous accepted T or earlier, or T >= 2^63
//           (a second event in one beat must be merged into the first)
//   FULL    the FIFO is full
//
// Head of the queue (adc_clk), one decision per beat: T in the current beat
// -> applied (EXECUTED) on the cycle that ends the beat; T in an earlier beat
// -> late (LATE, sticky flag; applied at once only with apply_late);
// TTL_HOLD on -> waits. The compares are registered: for the head and for
// the next entry (prefetch) the cycle before, against the next cycle's now,
// now + 1 beat (from now and adv), so one event per beat is sustained.
//
// Purge (revision 1 had flush tags instead): a time-base change (a load now, the end
// of the converter reset: any change of tbgen;
// TTL_HOLD rising = a retune), the converter reset itself, a FLUSH (CTRL [9])
// or an s_axi reset discard EVERYTHING queued:
//   adc side: from the cycle of the change (combinationally: an event of the
//   old base never executes in the new one) the head and prefetch are
//   dropped and the FIFO is read out at one entry per cycle, every entry
//   counted (FLUSHED), until the s_axi side declares the purge done;
//   s_axi side: from the FLUSH write, or from seeing the adc's change count
//   move, every PUSH is refused (BUSY; CTRL [17] = 1); the purge is done once
//   the adc reports itself blocked with every accepted event read out; then
//   the order check restarts and pushes are taken again.
// A purge takes at most ~DEPTH + 3 adc_clk cycles plus a few crossings (one
// full queue: about 1.7 us at 312.5 MHz, 34 us at 15.36 MHz). A FLUSH written
// while one is in progress adds nothing (everything is discarded anyway).
// An event whose beat ends before the purge reaches the adc side (FLUSH:
// ~4 adc_clk cycles + the command channel) may still execute.
// Latency of BUSY: a FLUSH makes it at once; an adc-side change (a load, a
// hold, the converter reset) reaches the s_axi side with the status snapshot
// (a few cycles of both clocks): a PUSH in between is accepted, then
// discarded by that purge (FLUSHED; never executed in either base). So after
// a time-base change the daemon waits for EPOCH [23:16] to move and busy to
// clear before it queues again.
// Bounds: there are no 4-bit tags (revision 1 had them). The adc's change count is 8
// bits, compared between snapshots (every few s_axi cycles); a change needs a
// TIME_CTRL / TTL_HOLD crossing or a reset (several cycles each), so 256 of
// them between two snapshots cannot happen; FLUSHes are not counted modulo
// anything that matters (one in progress at a time; one while busy is
// ignored). Any number of FLUSHes or changes in any order is safe.
// Time near the top: T >= 2^63 is refused (SEQ_ERR), so a queued T never
// needs the 64-bit wrap; now wraps at 2^64 (the timekeeper's own wrap, 2^63
// ticks = 60 years at 4.9 GHz): in the last 3 beats before it the head is
// neither due nor late for those beats.
//
// SET / OE / FLUSH and the s_axi reset travel in ONE ordered command channel
// (a handshake; a write merges into the pending message, later bits win), so
// SET then OE never drives the old level: the level and the tri-state flop
// change on the same edge. SET drives the pin at once (~6 adc_clk cycles,
// also during a stall). An s_axi reset: OE 0 (every pin high-Z), levels 0,
// apply_late 0, a purge, then every counter cleared (both sides).
// The converter reset: a purge; levels and OE hold.
//
// Registers (udp_streamer byte offset = 0x100 + 4 * idx; FEATURES [4]):
//   0x100 TTL_OUT_INFO   RO [3:0] N [7:4] revision 2 [15:8] D_OUT (beats)
//                           [31:16] DEPTH
//   0x104 TTL_OUT_OE     RW [N-1:0] 1 = drive the pin (reset 0: high-Z)
//   0x108 TTL_OUT_SET    W  [7:0] mask [15:8] value: applied at once, holds
//                           until the next event.
//                        R  [7:0] levels on the pin flops [15:8] OE
//                           (TTL_OUT_OE) [23:16] pins read back
//   0x10C TTL_OUT_CTRL   RW [0] apply_late. W1: [8] clear the counters and
//                           the sticky flag, [9] FLUSH. R: [16] sticky late,
//                           [17] busy (a purge: PUSHes refused)
//   0x110 TTL_OUT_T_LO   RW T [31:0] of the next PUSH (staged)
//   0x114 TTL_OUT_T_HI   RW T [63:32] (kept: equal HIs need no rewrite)
//   0x118 TTL_OUT_PUSH   W  [7:0] mask [15:8] value: queue {T, mask, value}
//   0x11C TTL_OUT_QUEUED RO events accepted and not yet resolved (executed,
//                           late or discarded): in the FIFO or staged
//                           (DEPTH + 3 = 515 with the queue full)
//   0x120 TTL_OUT_EXECUTED RO events applied (on time, and late ones with
//                           apply_late)
//   0x124 TTL_OUT_LATE   RO late events
//   0x128 TTL_OUT_SEQ_ERR RO PUSHes refused: T not in a later beat than the
//                           previous accepted T, or T >= 2^63
//   0x12C TTL_OUT_FULL   RO PUSHes refused: FIFO full
//   0x130 TTL_OUT_FLUSHED RO events discarded by a purge
//   0x134 TTL_OUT_LAST_LO RO T [31:0] of the last applied event (freezes HI)
//   0x138 TTL_OUT_LAST_HI RO T [63:32]
//   0x13C TTL_OUT_PUSHED RO PUSHes accepted
//   0x140 TTL_OUT_EPOCH  RO [3:0] FLUSHes sent [11:8] the adc's time-base
//                           change count [23:16] purges completed [24] busy:
//                           any purge moves [23:16]
//   0x144 TTL_OUT_BUSY   RO PUSHes refused: busy (a purge, the FIFO's reset)
//   Counters 32 bits, wrapping, cleared by CTRL [8] (and an s_axi reset);
//   the adc-side ones (EXECUTED, LATE, FLUSHED, LAST, QUEUED, levels) are
//   snapshots, refreshed every few s_axi_aclk cycles. With nothing cleared
//   while events are queued: PUSHED = EXECUTED + LATE + FLUSHED + QUEUED
//   (apply_late 0; an applied late event is in EXECUTED and LATE). Other
//   page-1 offsets read 0.
`timescale 1ns / 1ps
module ttl_out #(
    parameter integer N          = 8,       // outputs (1..8)
    parameter integer DEPTH      = 512,     // events queued (power of 2, >= 16)
    parameter [63:0]  BEAT_TICKS = 64'd4    // power of 2
) (
    input  wire         s_axi_aclk,
    input  wire         s_axi_aresetn,
    // register page (udp_streamer decodes byte offsets 0x100..0x1FC)
    input  wire         wr_en,           // one cycle: a write to page 1
    input  wire [5:0]   wr_idx,
    input  wire [31:0]  wr_data,
    input  wire         rd_en,           // one cycle: a read of page 1 (LAST_LO freezes LAST_HI)
    input  wire [5:0]   rd_idx,
    output reg  [31:0]  rd_data,         // valid the cycle after rd_en
    // adc_clk side
    input  wire         adc_clk,
    input  wire         adc_aresetn,
    input  wire [63:0]  now,             // udp_streamer now_d
    input  wire         adv,             // now advances by BEAT_TICKS at the end of this cycle (s_axis_tvalid)
    input  wire [31:0]  tbgen,           // time base generation (TTL_TBGEN, adc_clk)
    input  wire         hold,            // TTL_HOLD in effect (adc_clk)
    // the pins (the block design's gpio interface: an IOBUF per pin)
    output wire [7:0]   out_o,
    output wire [7:0]   out_t,           // 1 = high-Z
    input  wire [7:0]   out_i            // the pins read back (asynchronous)
);
    localparam integer AW    = $clog2(DEPTH);
    localparam integer DW    = 64 + 8 + 8;               // T, mask, value
    localparam [7:0]   NMASK = (N >= 8) ? 8'hFF : ((8'd1 << N) - 8'd1);
    localparam [7:0]   D_OUT = 8'd2;
    localparam [3:0]   REV   = 4'd2;
    localparam [3:0]   N4    = N;
    localparam [15:0]  DEP16 = DEPTH;
    localparam [63:0]  BMASK = ~(BEAT_TICKS - 64'd1);
    localparam integer CW    = 1 + 1 + 1 + 4 + 8 + 1 + 8 + 8 + 8;   // command message
    localparam integer SW    = 8 + 1 + 32 * 3 + 64 + 1 + 4 + 8 + 32 + 32;   // snapshot
    initial if ((BEAT_TICKS & (BEAT_TICKS - 64'd1)) != 64'd0) $error("ttl_out: BEAT_TICKS must be a power of 2");

    // ------------------------------------------------------------ s_axi side
    reg  [31:0] r_tlo = 32'd0, r_thi = 32'd0;
    reg  [7:0]  r_oe = 8'd0;
    reg         r_late_mode = 1'b0;
    reg         clr_tog_a = 1'b0;        // clear the adc-side counters (toggle)
    reg  [63:0] last_b = 64'd0;          // beat of the previous accepted T
    reg         last_v = 1'b0;           // there is one (since the last purge)
    reg  [31:0] c_seq = 32'd0, c_full = 32'd0, c_push = 32'd0, c_busy = 32'd0;
    reg  [31:0] w_tot = 32'd0;           // accepted writes, free-running (never cleared)
    // the pending command message (merged); the one in flight
    reg         p_any = 1'b0, p_fl = 1'b0, p_oev = 1'b0, p_dn = 1'b0;
    reg  [7:0]  p_m = 8'd0, p_v = 8'd0, p_oe = 8'd0;
    reg  [3:0]  p_fqd = 4'd0;
    reg  [7:0]  p_rcd = 8'd0;
    reg         c_send = 1'b0;
    wire        c_rcv;
    reg  [CW-1:0] c_data = {CW{1'b0}};
    // the purge (never reset: the protocol with the adc side continues)
    reg  [3:0]  fq_sent = 4'd0, fq_done = 4'd0;   // FLUSH messages sent / purged
    reg  [7:0]  rc_done = 8'd0;                    // the adc change count purged
    reg  [1:0]  pst = 2'd0;                        // 0 idle, 1 drain, 2 unblock
    reg  [7:0]  purges = 8'd0;
    reg         clr_pend = 1'b1;                   // clear the counters when idle (reset)
    reg         fifo_por = 1'b1;                   // the FIFO's one reset: until the first s_axi reset ends

    wire        f_full, wr_rst_busy;
    // the adc snapshot (below)
    reg  [SW-1:0] st_q = {SW{1'b0}};
    reg         st_new = 1'b0;
    wire        st_rcv, st_req_a;
    wire [7:0]  sn_lv     = st_q[SW-1 -: 8];
    wire        sn_lflag  = st_q[SW-9];
    wire [31:0] sn_exec   = st_q[SW-10 -: 32];
    wire [31:0] sn_late   = st_q[SW-42 -: 32];
    wire [31:0] sn_flush  = st_q[SW-74 -: 32];
    wire [63:0] sn_lastx  = st_q[SW-106 -: 64];
    wire        sn_blk    = st_q[76];
    wire [3:0]  sn_fq     = st_q[75:72];
    wire [7:0]  sn_rc     = st_q[71:64];
    wire [31:0] sn_popped = st_q[63:32];
    wire [31:0] sn_res    = st_q[31:0];

    wire        need = p_fl || (fq_sent != fq_done) || (sn_rc != rc_done);
    wire        busy = need || (pst != 2'd0);
    wire [63:0] push_t = {r_thi, r_tlo};
    wire [63:0] push_b = push_t & BMASK;
    wire        push   = wr_en && (wr_idx == 6'h06);
    wire        ref_bz = busy || wr_rst_busy;
    wire        ord_ok = !push_t[63] && (!last_v || (push_b > last_b));
    // never in reset: the accepted count (w_tot) only counts outside it, and
    // the purge waits until the adc has read out w_tot events -- a write in
    // the first cycle of an s_axi reset would be one more, and the purge
    // would never end (BUSY for ever)
    wire        do_wr  = s_axi_aresetn && push && !ref_bz && ord_ok && !f_full;
    wire [DW-1:0] push_data = {wr_data[15:8] & NMASK, wr_data[7:0] & NMASK, push_t};
    wire        cmd_wr = wr_en && (wr_idx == 6'h01 || wr_idx == 6'h02 || wr_idx == 6'h03);

    always @(posedge s_axi_aclk) begin
        if (s_axi_aresetn) fifo_por <= 1'b0;     // held through the first reset
        st_new <= st_req_a;                  // st_q holds a new snapshot (below)
        if (c_send && c_rcv) c_send <= 1'b0;
        if (!s_axi_aresetn) begin
            // user state to its reset values; the protocol with the adc side
            // (pending / in-flight messages, the purge, w_tot) continues: an
            // s_axi reset is one more message {levels 0, OE 0, FLUSH} queued
            // behind whatever is in flight, then a counter clear when idle
            r_tlo <= 32'd0; r_thi <= 32'd0; r_oe <= 8'd0; r_late_mode <= 1'b0;
            p_any <= 1'b1; p_m <= NMASK; p_v <= 8'd0; p_oev <= 1'b1; p_oe <= 8'd0; p_fl <= 1'b1;
            clr_pend <= 1'b1;
        end else begin
            if (push) begin
                if (ref_bz)       c_busy <= c_busy + 32'd1;
                else if (!ord_ok) c_seq  <= c_seq + 32'd1;
                else if (f_full)  c_full <= c_full + 32'd1;
                else begin        c_push <= c_push + 32'd1; w_tot <= w_tot + 32'd1;
                                  last_b <= push_b; last_v <= 1'b1; end
            end
            if (wr_en) case (wr_idx)
                6'h01: begin
                    r_oe <= wr_data[7:0] & NMASK;
                    p_oev <= 1'b1; p_oe <= wr_data[7:0] & NMASK; p_any <= 1'b1;
                end
                6'h02: begin
                    // merge into the pending SET: later bits win
                    p_m <= (p_any ? p_m : 8'd0) | (wr_data[7:0] & NMASK);
                    p_v <= ((p_any ? p_v : 8'd0) & ~wr_data[7:0]) | (wr_data[15:8] & wr_data[7:0] & NMASK);
                    p_any <= 1'b1;
                end
                6'h03: begin
                    r_late_mode <= wr_data[0];
                    if (wr_data[8]) begin
                        clr_tog_a <= ~clr_tog_a;
                        c_seq <= 32'd0; c_full <= 32'd0; c_push <= 32'd0; c_busy <= 32'd0;
                    end
                    // a FLUSH while busy adds nothing: everything is being discarded
                    if (wr_data[9] && !busy) begin p_fl <= 1'b1; p_any <= 1'b1; end
                end
                6'h04: r_tlo <= wr_data;
                6'h05: r_thi <= wr_data;
                default: ;
            endcase
            // send the pending message once the channel is idle (not in the
            // cycle a write merges into it)
            if (p_any && !c_send && !c_rcv && !cmd_wr) begin
                c_data <= {p_dn, p_oev, p_fl, p_fqd, p_rcd, 1'b0, p_oe, p_v, p_m};
                c_send <= 1'b1;
                if (p_fl) fq_sent <= fq_sent + 4'd1;
                p_any <= 1'b0; p_fl <= 1'b0; p_oev <= 1'b0; p_dn <= 1'b0; p_m <= 8'd0; p_v <= 8'd0;
            end
            // the purge
            case (pst)
                2'd0: if (need) pst <= 2'd1;
                2'd1: if (st_new && sn_blk && !p_fl && sn_fq == fq_sent && sn_popped == w_tot) begin
                    // the adc is blocked, has every FLUSH sent and has read out
                    // every accepted event: done; it unblocks on the message
                    fq_done <= fq_sent; rc_done <= sn_rc;
                    p_dn <= 1'b1; p_fqd <= fq_sent; p_rcd <= sn_rc; p_any <= 1'b1;
                    pst <= 2'd2;
                end
                default: if (st_new) begin
                    if (!sn_blk) begin
                        pst <= 2'd0; purges <= purges + 8'd1; last_v <= 1'b0;
                        if (clr_pend) begin
                            clr_pend <= 1'b0; clr_tog_a <= ~clr_tog_a;
                            c_seq <= 32'd0; c_full <= 32'd0; c_push <= 32'd0; c_busy <= 32'd0;
                        end
                    end else if (sn_rc != rc_done || sn_fq != fq_done) pst <= 2'd1;   // changed again
                end
            endcase
        end
    end

    // ------------------------------------------------------------ the queue
    wire [DW-1:0] f_dout;
    wire          f_empty, rd_rst_busy;
    wire          f_rd;
    wire [AW:0]   wr_cnt;
    // reset once (configuration / the first s_axi reset); a later s_axi
    // reset purges it instead, so every accepted event is read out and counted
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("auto"), .FIFO_WRITE_DEPTH(DEPTH), .WRITE_DATA_WIDTH(DW),
        .READ_DATA_WIDTH(DW), .READ_MODE("fwft"), .FIFO_READ_LATENCY(0),
        .USE_ADV_FEATURES("0004"), .WR_DATA_COUNT_WIDTH(AW + 1), .CDC_SYNC_STAGES(3),
        .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .RELATED_CLOCKS(0)
    ) u_q (
        .rst(fifo_por && !s_axi_aresetn), .wr_clk(s_axi_aclk), .wr_en(do_wr), .din(push_data),
        .full(f_full), .wr_data_count(wr_cnt), .wr_rst_busy(wr_rst_busy),
        .rd_clk(adc_clk), .rd_en(f_rd), .dout(f_dout), .empty(f_empty), .rd_rst_busy(rd_rst_busy),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .overflow(), .prog_full(), .almost_full(), .wr_ack(), .underflow(), .prog_empty(),
        .rd_data_count(), .almost_empty(), .data_valid(), .sbiterr(), .dbiterr()
    );

    // ------------------------------------------------------------ crossings
    wire        late_mode_d, clr_tog_d;
    xpm_cdc_array_single #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(1), .SRC_INPUT_REG(1), .WIDTH(2))
    u_cfg (.src_clk(s_axi_aclk), .src_in({clr_tog_a, r_late_mode}), .dest_clk(adc_clk),
           .dest_out({clr_tog_d, late_mode_d}));
    // the command channel (ordered): {done, OE valid, FLUSH, done fq, done rc, -, OE, value, mask}
    wire          c_req_d;
    wire [CW-1:0] c_d;
    xpm_cdc_handshake #(.DEST_EXT_HSK(0), .DEST_SYNC_FF(3), .SRC_SYNC_FF(3), .INIT_SYNC_FF(1), .WIDTH(CW))
    u_cmd (.src_clk(s_axi_aclk), .src_in(c_data), .src_send(c_send), .src_rcv(c_rcv),
           .dest_clk(adc_clk), .dest_req(c_req_d), .dest_ack(1'b0), .dest_out(c_d));
    wire        d_dn  = c_req_d && c_d[CW-1];
    wire        d_oev = c_req_d && c_d[CW-2];
    wire        d_fl  = c_req_d && c_d[CW-3];
    wire [3:0]  d_fqd = c_d[CW-4 -: 4];
    wire [7:0]  d_rcd = c_d[CW-8 -: 8];
    wire [7:0]  d_oe  = c_d[23:16];
    wire [7:0]  d_v   = c_d[15:8];
    wire [7:0]  d_m   = c_req_d ? c_d[7:0] : 8'd0;
    wire [7:0]  pins_a;
    xpm_cdc_array_single #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(1), .SRC_INPUT_REG(0), .WIDTH(8))
    u_pins (.src_clk(adc_clk), .src_in(out_i), .dest_clk(s_axi_aclk), .dest_out(pins_a));

    // ------------------------------------------------------------ adc side
    // changes of the time base: combinational in the cycle they take effect
    reg  [31:0] tbgen_q = 32'd0;
    reg         hold_q = 1'b0, rstn_q = 1'b0;
    reg  [7:0]  rc = 8'd0;                       // change count (edges only)
    reg  [3:0]  fq = 4'd0;                       // FLUSH messages received
    reg  [3:0]  fq_dn = 4'd0;                    // ... purged (from the done message)
    reg  [7:0]  rc_dn = 8'd0;
    // (tbgen moves by 1, or 2 when a load meets the end of the reset: its
    // low 2 bits see every change)
    wire        chg = (tbgen[1:0] != tbgen_q[1:0]) || (hold && !hold_q) || (!adc_aresetn && rstn_q);
    // blocked: in the cycle of a change or a FLUSH message (combinational),
    // then until the done message matches (registered from the next values)
    wire [7:0]  rc_n  = rc + {7'd0, chg};
    wire [3:0]  fq_n  = fq + {3'd0, d_fl};
    wire [3:0]  fqd_n = d_dn ? d_fqd : fq_dn;
    wire [7:0]  rcd_n = d_dn ? d_rcd : rc_dn;
    reg         blk_r = 1'b1;
    wire        blk = chg || d_fl || blk_r;
    always @(posedge adc_clk) begin
        tbgen_q <= tbgen; hold_q <= hold; rstn_q <= adc_aresetn;
        if (chg)  rc <= rc + 8'd1;          // (if: a change, X-safe in simulation)
        if (d_fl) fq <= fq + 4'd1;
        if (d_dn) begin fq_dn <= d_fqd; rc_dn <= d_rcd; end
        blk_r <= !adc_aresetn || (rc_n != rcd_n) || (fq_n != fqd_n);
    end

    // lookahead, for the next cycle: x1 = now' + 1 beat, x2 = now' + 2 beats
    // (now' = the next cycle's now: now + adv beats; a load is a change)
    reg  [63:0] x1 = 64'd0, x2 = 64'd0;
    always @(posedge adc_clk) begin
        x1 <= now + (adv ? 2 * BEAT_TICKS : BEAT_TICKS);
        x2 <= now + (adv ? 3 * BEAT_TICKS : 2 * BEAT_TICKS);
    end

    // prefetch P and head H
    reg         pv = 1'b0, hv = 1'b0;
    reg  [63:0] pt = 64'd0, ht = 64'd0;
    reg  [7:0]  pm = 8'd0, pval = 8'd0, hm = 8'd0, hval = 8'd0;
    reg         hd = 1'b0, hl = 1'b0;            // head: T < now + 1 beat (due), T < now (late)
    wire        h_late   = hv && hl && !hold;
    wire        h_ontime = hv && hd && !hl && adv && !hold;
    wire        h_apply  = !blk && (h_ontime || (h_late && late_mode_d));
    wire        h_free   = !hv || h_ontime || h_late;
    wire        mv       = !blk && h_free && pv;
    wire        f_ok     = !f_empty && !rd_rst_busy;
    assign      f_rd     = f_ok && (blk ? adc_aresetn : (!pv || mv));
    // the compares (registers only) of P and H; the entry that is the head
    // next cycle (mv) and the next cycle's now (adv: now + 1 beat) select
    wire        p0 = (pt < now), p1 = (pt < x1), p2 = (pt < x2);
    wire        q0 = (ht < now), q1 = (ht < x1), q2 = (ht < x2);

    reg  [7:0]  lv = 8'd0;                       // the level register
    reg         late_flag = 1'b0;
    reg  [31:0] c_exec = 32'd0, c_late = 32'd0, c_flush = 32'd0;
    reg  [31:0] popped = 32'd0, res = 32'd0;     // free-running
    reg  [63:0] last_exec = 64'd0;
    reg         clr_q = 1'b0;
    wire        clr = (clr_tog_d != clr_q);
    wire [7:0]  lv_s = h_apply ? ((lv & ~hm) | (hval & hm)) : lv;
    wire [1:0]  n_disc = blk ? ({1'b0, hv} + {1'b0, pv} + {1'b0, f_rd}) : 2'd0;
    wire        n_res1 = !blk && hv && (h_ontime || h_late);

    always @(posedge adc_clk) begin
        clr_q  <= clr_tog_d;
        hd     <= mv ? (adv ? p2 : p1) : (adv ? q2 : q1);
        hl     <= mv ? (adv ? p1 : p0) : (adv ? q1 : q0);
        if (f_rd) popped <= popped + 32'd1;
        res <= res + {30'd0, n_disc} + {31'd0, n_res1};
        if (blk) begin
            hv <= 1'b0; pv <= 1'b0;
        end else begin
            if (mv) begin
                hv <= 1'b1; ht <= pt; hm <= pm; hval <= pval;
            end else if (h_free) hv <= 1'b0;
            if (f_rd) begin
                pv <= 1'b1;
                {pval, pm, pt} <= f_dout;
            end else if (mv) pv <= 1'b0;
        end
        if (clr) begin
            c_exec <= 32'd0; c_late <= 32'd0; c_flush <= 32'd0; late_flag <= 1'b0;
        end else begin
            c_flush <= c_flush + {30'd0, n_disc};
            if (!blk && h_late) begin c_late <= c_late + 32'd1; late_flag <= 1'b1; end
            if (h_apply)        c_exec <= c_exec + 32'd1;
        end
        if (h_apply) last_exec <= ht;
        // levels: the queue's event, then a SET (it wins per bit)
        lv <= (lv_s & ~d_m) | (d_v & d_m);
    end

    // The pin flops: the last flops before the pads, in the fabric. NOT in
    // the I/O logic: the ZCU216's PMOD1 is in an HD bank (88), whose
    // HDIOLOGIC flops have an 8 ns minimum period (Vivado's pulse-width
    // check: -4.8 ns at 312.5 MHz) -- an earlier build packed them there (IOB /
    // IOB_TRI_REG). From these flops to the pin is a route plus the HDIO
    // buffer, bounded in the XDC: fixed per build, a few ns, so the
    // loopback constant C (in beats) is measured per build on hardware.
    // The level flop takes the level register on adv cycles only (device
    // time), a SET at once; the level and the tri-state change on the same
    // edge.
    // IOB "FALSE": the tools must never pack them into the HD I/O logic.
    // The board XDC bounds their route to the pads (set_max_delay
    // -datapath_only) and the build reports the clock-to-pad per pin.
    (* IOB = "FALSE" *) reg [7:0] o_q = 8'd0;
    (* IOB = "FALSE" *) reg [7:0] t_q = 8'hFF;
    wire [7:0]  o_nx  = ((adv ? lv : o_q) & ~d_m) | (d_v & d_m);
    wire [7:0]  oe_nx = d_oev ? d_oe : ~t_q;
    always @(posedge adc_clk) begin
        o_q  <= o_nx & NMASK;
        t_q  <= ~(oe_nx & NMASK);
    end
    assign out_o = o_q;
    assign out_t = t_q;

    // ------------------------------------------------------------ status -> s_axi
    reg         st_send = 1'b0;
    reg  [SW-1:0] st_src = {SW{1'b0}};
    wire [SW-1:0] st_a;
    always @(posedge adc_clk) begin
        if (!st_send && !st_rcv) begin
            st_src  <= {o_q, late_flag, c_exec, c_late, c_flush, last_exec, blk, fq, rc, popped, res};
            st_send <= 1'b1;
        end else if (st_send && st_rcv) st_send <= 1'b0;
    end
    xpm_cdc_handshake #(.DEST_EXT_HSK(0), .DEST_SYNC_FF(3), .SRC_SYNC_FF(3), .INIT_SYNC_FF(1), .WIDTH(SW))
    u_st (.src_clk(adc_clk), .src_in(st_src), .src_send(st_send), .src_rcv(st_rcv),
          .dest_clk(s_axi_aclk), .dest_req(st_req_a), .dest_ack(1'b0), .dest_out(st_a));
    reg  [31:0] last_hi_frozen = 32'd0;
    always @(posedge s_axi_aclk) if (st_req_a) st_q <= st_a;
    wire [31:0] queued = w_tot - sn_res;

    always @(posedge s_axi_aclk) begin
        if (rd_en && rd_idx == 6'h0D) last_hi_frozen <= sn_lastx[63:32];
        if (rd_en) case (rd_idx)
            6'h00: rd_data <= {DEP16, D_OUT, REV, N4};
            6'h01: rd_data <= {24'd0, r_oe};
            6'h02: rd_data <= {8'd0, pins_a & NMASK, r_oe, sn_lv};
            6'h03: rd_data <= {14'd0, busy, sn_lflag, 15'd0, r_late_mode};
            6'h04: rd_data <= r_tlo;
            6'h05: rd_data <= r_thi;
            6'h07: rd_data <= queued;
            6'h08: rd_data <= sn_exec;
            6'h09: rd_data <= sn_late;
            6'h0A: rd_data <= c_seq;
            6'h0B: rd_data <= c_full;
            6'h0C: rd_data <= sn_flush;
            6'h0D: rd_data <= sn_lastx[31:0];
            6'h0E: rd_data <= last_hi_frozen;
            6'h0F: rd_data <= c_push;
            6'h10: rd_data <= {7'd0, busy, purges, 4'd0, sn_rc[3:0], 4'd0, fq_sent};
            6'h11: rd_data <= c_busy;
            default: rd_data <= 32'd0;
        endcase
    end
endmodule
