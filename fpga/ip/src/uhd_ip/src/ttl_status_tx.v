// ttl_status_tx -- the TTL part of udp_player's status sender: the TTL
// status packet (TTL revision 2). Instantiated in udp_player, on tx_clk.
//
// Records come from udp_streamer's TTL event FIFO (s_axis: one 32-byte record
// per beat, the record layout in udp_streamer.v) with its quasi-static sideband ttl_cfg:
//   [0] send (TTL_SEND)  [16:1] gap (TTL_GAP)  [48:17] session (TTL_SESSION)
//   [56:49] N (inputs)   [72:57] ticks per beat
// all already on tx_clk. This module
//   * stages up to 6 records;
//   * rate-limits: one credit per `gap` cycles, 4 banked (TTL_GAP);
//   * says `rdy` when a packet may go: records staged, a credit, send on, not
//     sending one already;
//   * on `take` (udp_player's status FSM grants the TTL packet, the last of
//     its priorities) copies the staged records and the TTL header into a
//     packet register one cycle later and frees the staging; the player sends
//     beat 0 (the status packet header, words 0..5) itself, then beats 1..4 from here
//     (`beat`, selected by the player's beat index `bi`; the packet register
//     is loaded only at the grant, so m_axis_ctl's tready drives only the
//     player's beat index and state, not 1792 enables): bytes 64..287 of the
//     packet, i.e. the top
//     half of word 5 (`cons_hi`, the player's latched consumed[31:16]), the
//     TTL header (bytes 66..95) and the 6 slots (96..287, zero past n);
//   * with send off, takes every record and discards it, staged ones
//     included, counting each in `disc` (TTL_DISCARDED; free-running, only
//     the tx_clk reset clears it); in the cycle after send drops, if a
//     packet was ready (rdy), it stages instead (a grant may still come).
// s_tready depends on registers only (no path from the player's grant): it
// is low whenever 6 records are staged, send on or off. With send off the
// staging is emptied (and counted) in the next cycle without a grant (two
// if rdy was high), so the discard drains a record per cycle after that; a
// record is never
// accepted with 6 staged, so it can never be lost between a grant and a
// TTL_SEND drop in the same cycle: every record taken is either in a packet
// (n = 1..6 in its header) or counted in `disc`.
`timescale 1ns / 1ps
`default_nettype none

module ttl_status_tx (
    input  wire          clk,
    input  wire          rstn,
    input  wire [255:0]  s_tdata,
    input  wire          s_tvalid,
    output wire          s_tready,
    input  wire [72:0]   cfg,
    output reg           rdy,
    input  wire          take,       // the player grants the packet (C_IDLE)
    input  wire [15:0]   cons_hi,    // its word 5 [31:16], latched at the grant
    input  wire          adv,        // a beat 1..4 handshake
    input  wire          adv_last,   // ... the last one
    input  wire [1:0]    bi,         // the beat being sent: 0..3 = beats 1..4
    output wire [511:0]  beat,
    output reg  [31:0]   disc,
    output reg  [2:0]    n           // records staged (for the testbench)
);
    localparam integer EPF = 6;

    // the sideband, registered once more (a registered boundary)
    reg         send_q;
    reg  [15:0] gap_q, ticks_q;
    reg  [31:0] session_q;
    reg  [7:0]  nin_q;
    always @(posedge clk) begin
        send_q    <= cfg[0] && rstn;
        gap_q     <= cfg[16:1];
        session_q <= cfg[48:17];
        nin_q     <= cfg[56:49];
        ticks_q   <= cfg[72:57];
    end

    reg  [1535:0] slots;            // 6 x 32-byte records, wire order; zero past n
    reg  [1791:0] sr;               // beats 1..4 of the packet being sent (loaded at the grant only)
    reg  [31:0]   fseq;             // TTL frame sequence since the tx_clk reset
    reg  [15:0]   gcnt;
    reg  [2:0]    tok;              // rate-limit credits, 0..4
    reg           take_q, busy;

    assign s_tready = (n != EPF);
    wire   acc  = s_tvalid && s_tready;
    wire   tick = (gcnt >= gap_q - 16'd1);

    // bytes 66..95: magic, sequence, session, n, N, ticks per beat, revision 2
    wire [239:0] thdr = {104'd0, 8'd2, ticks_q, nin_q, {5'd0, n}, session_q, fseq, 32'h5A17771E};

    integer k;
    always @(posedge clk) begin
        if (!rstn) begin
            n <= 3'd0; slots <= 1536'd0; fseq <= 32'd0; disc <= 32'd0;
            gcnt <= 16'd0; tok <= 3'd4; rdy <= 1'b0; take_q <= 1'b0; busy <= 1'b0;
        end else begin
            take_q <= take;
            if (take_q) begin
                // the packet: copy, free the staging (a record taken now is
                // the first of the next packet)
                sr   <= {slots, thdr, cons_hi};
                busy <= 1'b1;
                fseq <= fseq + 32'd1;
                slots <= {1280'd0, acc ? s_tdata : 256'd0};
                n <= acc ? 3'd1 : 3'd0;
            end else if (!send_q && !rdy) begin
                // not subscribed: discard every record, staged ones included.
                // !rdy, not !take: a grant needs rdy (take implies rdy), so
                // with rdy low no grant can be in this cycle, and the 1536
                // slot enables depend on flops only (the grant's path,
                // flush_busy -> take -> the enables, missed 322 MHz in the
                // 1ch build by 0.053 ns). In the one cycle where rdy is still
                // high after send dropped, the record is staged instead and
                // discarded (counted) a cycle later -- or sent, if granted.
                disc  <= disc + {29'd0, n} + {31'd0, acc};
                slots <= 1536'd0;
                n     <= 3'd0;
            end else if (acc) begin
                for (k = 0; k < EPF; k = k + 1)
                    if (n == k) slots[256*k +: 256] <= s_tdata;
                n <= n + 3'd1;
            end
            if (adv && adv_last) busy <= 1'b0;
            // rate limit: one credit per gap cycles, 4 banked (a credit
            // that arrives in the cycle one is spent is kept)
            gcnt <= tick ? 16'd0 : gcnt + 16'd1;
            tok  <= tok + {2'd0, tick && ((tok != 3'd4) || take_q)} - {2'd0, take_q};
            rdy  <= !take && !take_q && !busy && (n != 3'd0) && (tok != 3'd0) && send_q;
        end
    end
    assign beat = (bi == 2'd0) ? sr[511:0] :
                  (bi == 2'd1) ? sr[1023:512] :
                  (bi == 2'd2) ? sr[1535:1024] : {256'd0, sr[1791:1536]};
endmodule

`default_nettype wire
