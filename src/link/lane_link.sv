`timescale 1ns / 100ps

// A poly lane's credit front end: input credits per FIFO slot, the last bit, the K-credit group gate, output credits and the link checks.
module lane_link #(
    parameter int DATA_WIDTH = 32,
    parameter int ADDR_LINES = 5,
    parameter int K          = 32,
    parameter int OUT_MAX    = 64,  // the most output credits the downstream consumer may advertise
    parameter int OUT_CRW    = 1,   // out.credit width
    // Set mode (0 < SET_WORDS <= K): every set puts SET_WORDS words, its last one flagged, and a group takes whole queued sets, up to
    // K / SET_WORDS of them, so one barrel group may run several sets and never part of one; it starts once JOIN sets are queued, or with
    // one when flush_i asks. SET_WORDS 0 (or > K): a group starts on a set's last put and takes what is queued, as before.
    parameter int SET_WORDS  = 0,
    parameter int JOIN       = 1,
    // 1: from idle a group also starts with K words waiting, before the set's last word (a set longer than the FIFO streams in; N64 and
    // beyond, Soham 2026-11-24); 0: only on the last word, as before
    parameter bit EARLY_START = 1'b0,
    // 1: a group starts only with K output credits, so nothing waits on the consumer mid-group; 0: the lane checks its credits itself
    // before it emits a group (gpnae with its stages overlapped, #3a-2: groups start while the one before has not put its results)
    parameter bit GO_NEEDS_OUT = 1'b1,
    // Set mode: the most sets a group takes (0: as many as fit, K / SET_WORDS). A producer whose sets each hold a buffer until the group's
    // results are out caps it (sienna_pipe: JOIN), so the next groups' sets find buffers while one runs (no refill wait, C13).
    parameter int MAX_SETS = 0
) (
    input logic clk_i,
    input logic rstn_i,

    credit_link_if.consumer in,   // the lane's FIFO takes put and data; the credits go back from here
    credit_link_if.producer out,  // the lane's results, one per put

    input  logic                           fifo_pop_i,    // a word leaves the FIFO this cycle
    input  logic [           ADDR_LINES:0] fifo_count_i,
    input  logic                           idle_i,        // the lane is in G_IDLE
    input  logic                           next_i,        // the lane is in G_NEXT
    input  logic                           flush_i,       // set mode: no further set is coming soon, start with what is queued
    input  logic                           res_put_i,     // a result this cycle
    input  logic [         DATA_WIDTH-1:0] res_data_i,
    input  logic                           cap_i,         // a word is captured from the FIFO this cycle
    input  logic [         DATA_WIDTH-1:0] cap_data_i,
    output logic                           grp_go_o,      // start a group this cycle
    output logic                           out_ok_o,      // K output credits held, past this cycle's put
    output logic                           last_pend_o,   // a last put waits for its group to start
    output logic [           ADDR_LINES:0] grp_words_o,   // set mode: the words the group starting now takes (whole sets)
    output logic [$clog2(OUT_MAX + 1)-1:0] out_cnt_o
);
  localparam int OCW = $clog2(OUT_MAX + 1);

  // Input link: freed slots not yet credited, the credit, a last put waiting for its group.
  logic [ADDR_LINES:0] in_owed;
  logic in_cr, last_pend;
  // Output link: the credits held.
  logic [OCW-1:0] out_cnt;

  if (EARLY_START && K > (1 << ADDR_LINES)) begin : G_BAD_EARLY  // a full group must fit the FIFO, or no early start could happen
    $fatal(1, "lane_link: EARLY_START needs K %0d at most the FIFO's %0d words", K, 1 << ADDR_LINES);
  end
  if (OUT_MAX < K) begin : G_BAD_OUT_MAX
    $fatal(1, "lane_link: OUT_MAX %0d is below K %0d, so no group could start", OUT_MAX, K);
  end
`ifndef SYNTHESIS
  // Interface widths are not elaboration constants in Verilator, so the link widths are checked at time 0.
  initial
    if ($bits(in.data) != DATA_WIDTH + 1 || $bits(out.data) != DATA_WIDTH || $bits(out.credit) != OUT_CRW)
      $fatal(1, "lane_link: links need in.data %0d bits, out.data %0d, out.credit OUT_CRW %0d", DATA_WIDTH + 1, DATA_WIDTH, OUT_CRW);
`endif

  // Input link: one credit per free FIFO slot, 2**ADDR_LINES after reset, then one per pop, at most one a cycle.
  assign in.credit   = in_cr;
  assign last_pend_o = last_pend;

  // Output link: a group of up to K starts only with K credits, so nothing in flight waits on the consumer mid-group.
  credit_counter #(.MAX(OUT_MAX), .CRW(OUT_CRW)) out_cc (.clk_i(clk_i), .rstn_i(rstn_i), .put_i(res_put_i), .credit_i(out.credit),
                                                        .has_credit_o(), .count_o(out_cnt));
  assign out_cnt_o = out_cnt;
  logic out_ok;
  assign out_ok    = int'(out_cnt) >= K + int'(res_put_i);  // a put this cycle spends its credit at this edge
  assign out_ok_o  = out_ok || !GO_NEEDS_OUT;
  assign out.put   = res_put_i;
  assign out.data  = res_data_i;

  localparam bit SET_MODE = (SET_WORDS > 0) && (SET_WORDS <= K);
  localparam int MAXS = !SET_MODE ? 1 : (MAX_SETS > 0 && MAX_SETS < K / SET_WORDS) ? MAX_SETS : K / SET_WORDS;  // the most whole sets a group holds
  logic [ADDR_LINES:0] sets_q;  // set mode: whole sets in the FIFO whose group has not started
  logic [ADDR_LINES:0] take;  // set mode: the sets the group starting now takes
  assign take = (int'(sets_q) > MAXS) ? (ADDR_LINES + 1)'(MAXS) : sets_q;
  if (SET_MODE) begin : G_SETS
    if (JOIN < 1 || JOIN > MAXS || JOIN * SET_WORDS > (1 << ADDR_LINES)) begin : G_BAD_JOIN
      $fatal(1, "lane_link: JOIN %0d sets of %0d words must be 1 to %0d and fit the %0d-word FIFO", JOIN, SET_WORDS, MAXS, 1 << ADDR_LINES);
    end
    // JOIN sets fill the barrel's round; fewer when the producer says none is coming. Idle and G_NEXT start alike.
    assign grp_go_o    = out_ok_o && (idle_i || next_i) && ((int'(sets_q) >= JOIN) || (flush_i && sets_q != '0));
    assign grp_words_o = (ADDR_LINES + 1)'(int'(take) * SET_WORDS);
  end else begin : G_LEGACY
    // A set waits in the FIFO for its last put (or, EARLY_START, for a full group of K: a set longer than the FIFO streams in, N64 and
    // beyond). G_NEXT continues a set with a full K, or takes the rest once its last put is in: the overlapped lane reaches G_NEXT right
    // after a group's capture, while the next set may still be arriving, so taking whatever was queued split sets into short groups.
    assign grp_go_o    = (fifo_count_i != '0) && out_ok_o &&
                         ((idle_i && (last_pend || (EARLY_START && int'(fifo_count_i) >= K))) || (next_i && (last_pend || int'(fifo_count_i) >= K)));
    assign grp_words_o = '0;
    logic unused_set;  // the set-mode inputs and state, read only there
    assign unused_set = flush_i ^ (^take);
  end

  always_ff @(posedge clk_i or negedge rstn_i) begin
    if (!rstn_i) begin
      in_owed   <= (ADDR_LINES + 1)'(1 << ADDR_LINES);
      in_cr     <= 1'b0;
      last_pend <= 1'b0;
      sets_q    <= '0;
    end else begin
      in_owed   <= in_owed + (ADDR_LINES + 1)'(fifo_pop_i) - (ADDR_LINES + 1)'(in_owed != '0);
      in_cr     <= in_owed != '0;
      // A last put sets it, a group start that takes the whole FIFO clears it (one of K words, with more queued, may leave a last put
      // behind: the flag stays, so the rest is never stranded); the start counts the FIFO before a put in the same cycle.
      if (in.put && in.data[DATA_WIDTH]) last_pend <= 1'b1;
      else if (grp_go_o && (SET_MODE || int'(fifo_count_i) <= K)) last_pend <= 1'b0;
      if (SET_MODE) sets_q <= sets_q + (ADDR_LINES + 1)'(in.put && in.data[DATA_WIDTH]) - (grp_go_o ? take : '0);
    end
  end

`ifndef SYNTHESIS
  // A put needs a free slot: with 32 words held no credit can be outstanding.
  a_in_room: assert property (@(posedge clk_i) disable iff (!rstn_i) in.put |-> int'(fifo_count_i) < (1 << ADDR_LINES))
    else $error("lane_link: a_in_room: put into a full input FIFO");
  // Set mode: every set is SET_WORDS puts, its last one flagged, so a group of whole sets never splits one.
  if (SET_MODE) begin : G_SET_CHK
    int words_in;  // puts since the last flagged one
    always @(posedge clk_i)
      if (!rstn_i) words_in = 0;
      else if (in.put) begin
        words_in++;
        a_set_words: assert (in.data[DATA_WIDTH] == (words_in == SET_WORDS))
        else $error("lane_link: a_set_words: put %0d of a set flagged last %0b; sets are %0d words", words_in, in.data[DATA_WIDTH], SET_WORDS);
        if (in.data[DATA_WIDTH]) words_in = 0;
      end
    a_set_queued: assert property (@(posedge clk_i) disable iff (!rstn_i) int'(sets_q) * SET_WORDS <= int'(fifo_count_i))
      else $error("lane_link: a_set_queued: %0d whole sets counted, %0d words in the FIFO", sets_q, fifo_count_i);
  end
  // Every captured word is the oldest one put and not yet captured: no reorder, loss or overwrite in the FIFO.
  logic [DATA_WIDTH-1:0] in_shadow[$];
  always @(posedge clk_i)
    if (!rstn_i) in_shadow.delete();
    else begin
      if (cap_i) begin
        a_in_order: assert (in_shadow.size() != 0 && cap_data_i == in_shadow[0])
        else $error("lane_link: a_in_order: captured %h, the oldest word put is %h", cap_data_i,
                    (in_shadow.size() != 0) ? in_shadow[0] : '0);
        if (in_shadow.size() != 0) void'(in_shadow.pop_front());
      end
      if (in.put) in_shadow.push_back(in.data[DATA_WIDTH-1:0]);
    end
`endif
endmodule
