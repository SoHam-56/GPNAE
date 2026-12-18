`default_nettype wire
`timescale 1ns / 100ps

// GPNAE, the activation lane: each activation as polynomial pieces, its coefficient sets and piece bounds data in a host-writable memory.
//   SELU     x >= 0  lambda x;  x < 0  x P_p(x) on piece p of |x|, -lambda*alpha past the last bound
//   sigmoid  x >= 0  P_p(|x|), 1 past the last bound;  x < 0  1 - P_p(|x|) or a set of its own, then e^-|x| past the last bound:
//                    fp32 E (1 - E) with E = 2^-n P(f) on the same MAC, bf16 E / (1 + E) in fp32 on the tail
//   tanh             x P_p(x^2), x at tiny |x|, +-1 past the last bound
//   int8 runs each in Q4.11 on a centered operand (x - c, or |x| - c with P ~ tanh(|x|)), with int8 out; ReLU and linear pass at capture.
// Three accuracy tiers (tier_i: within 1%, 5%, 10%) each hold their own sets; the define picks the math (sienna_fmt_pkg).
// Elements run in groups of up to K: captured from the FIFO, classified (gpnae_act_in) on the way into the barrel MAC, post-processed
// one per cycle (gpnae_post), and retired in order on the output link once K output credits are held.
module gpnae
  import gpnae_pkg::*;
#(
    parameter int ADDR_LINES    = 5,
    parameter int CONTROL_WIDTH = 3,   // 001 SELU, 010 sigmoid, 100 ReLU, 101 linear; every other word runs tanh
    parameter int K             = 32,  // elements per barrel group: at least the Horner loop + 1 (barrel_mac's MIN_PER, 18 in fp32)
    parameter int TAIL_CONTEXTS = 8,   // bf16: elements the fp32 tail works on at once
    parameter int OUT_MAX       = 64,  // the most output credits the downstream consumer may advertise
    parameter int OUT_CRW       = 1,   // out.credit width
    // Set mode (0 < SET_WORDS <= K, lane_link): the producer puts sets of SET_WORDS words, the last flagged, and one group runs up to
    // K / SET_WORDS whole sets; it starts with SET_JOIN of them (lane_join: enough to fill the barrel's round), or fewer on flush_i. The
    // producer gives a group's sets one function, tier and parameter word (taken at the group's start). 0: groups as before.
    parameter int SET_WORDS     = 0,
    parameter int SET_JOIN      = gpnae_pkg::lane_join(SET_WORDS, K, 1 << ADDR_LINES, sienna_fmt_pkg::HORNER_STEP_LATENCY),
    parameter bit EARLY_START   = 1'b0  // lane_link: a group may start with K words waiting, before the set's last word
) (
    input logic clk_i,
    input logic rstn_i,

    credit_link_if.consumer in,   // {last, word}, last on a set's final element; the lane advertises its 2**ADDR_LINES FIFO slots
    credit_link_if.producer out,  // one result per put; a group starts only with K output credits

    input logic [CONTROL_WIDTH-1:0] control_word_i,
    input logic                     flush_i,  // set mode: start a group with the sets queued, fewer than lane_join's (tie high otherwise)
    input logic [              1:0] tier_i,  // 0, 1 or 2; held with control_word_i
    input sienna_fmt_pkg::lane_params_t par_i,  // int8: the input rescale and SELU's output requantize; floats: a 1-bit dummy; taken with
                                                // control_word_i as a group starts

    // The coefficient memory's load path: a 32-bit word per cycle at gpnae_pkg's word address, taken only while idle_o.
    input logic                   coef_wr_i,
    input logic [LOAD_ADDR_W-1:0] coef_addr_i,
    input logic [           31:0] coef_data_i,
    output logic                  idle_o  // no element in the lane: a coefficient write now is taken, one while it is low is refused
    // idle_o is per element, not per set: it also rises between a set's groups, so a host must not load until the whole set is out.
);
  localparam int DATA_WIDTH = sienna_fmt_pkg::DATA_WIDTH;
  localparam int SW = $clog2(K);
  // Pop issued at cycle c -> rd_en at c+1 -> status clear visible c+2 -> data_o(t+2)=mem[rd_ptr(t)], so the word appears at c+3.
  localparam int CAP_LAG = 3;
  localparam int ACT_IN_LAT = sienna_fmt_pkg::ACT_IN_LATENCY;  // gpnae_act_in, valid_i to valid_o
  localparam int AL = sienna_fmt_pkg::LANE_ADD_LATENCY;  // gpnae_post's add path, before the second pass reads it
  localparam bit TAIL = sienna_fmt_pkg::HAS_FLOAT_TAIL;
  // fp32's second post pass, E (1 - E) for negative sigmoid past its pieces: a float build without the tail (gpnae_act_in's EXP_ON_MAC).
  // Each format's extra kind (K_TAIL, K_EXP) drives bookkeeping in the shared lane; its enables are ANDed with these constants, so the
  // other formats' netlists hold none of it (synthesis cannot prove a registered kind never takes a value; a_kind_format checks it does not).
  localparam bit EXP_PASS = !TAIL && !sienna_fmt_pkg::HAS_REQUANT_EPILOGUE;  // fp32: no float tail (bf16) and no requantize (int8)
  localparam int FN_SELU = 0, FN_SIG = 1, FN_TANH = 2;

  typedef enum logic [3:0] {
    G_IDLE,
    G_CAP,
    G_LDRAIN,
    G_RUN,
    G_RECV,
    G_POST,
    G_XWAIT,
    G_POST2,
    G_EMIT,
    G_NEXT
  } gstate_t;

  // The group's state.
  gstate_t gstate;
  // The input FIFO.
  logic [DATA_WIDTH-1:0] fifo_data_o, fifo_next;  // the FIFO's output word, and the word it shows next cycle
  logic                  fifo_rd_en;
  logic [ADDR_LINES:0]   fifo_count;
  logic [CAP_LAG-1:0]    cap_v;  // the capture's lag line
  // The link front end.
  logic fifo_pop, last_pend, grp_go, out_ok, res_put;
  logic [DATA_WIDTH-1:0] res_data;
  logic [$clog2(OUT_MAX + 1)-1:0] out_cnt;  // output credits held, from lane_link
  // The group's function, tier and parameters, taken as it starts.
  logic [1:0] fn_q, tier_q;
  sienna_fmt_pkg::lane_params_t par_q;  // par_i at the group's start: the producer may move on to the next set's while this group runs
  logic [ADDR_LINES:0] grp_words;  // set mode: the group's words, whole sets
  localparam bit SET_MODE = (SET_WORDS > 0) && (SET_WORDS <= K);
  logic       byp_q, relu_q;
  logic [1:0] fn_c;
  logic       byp_c, relu_c;
  // The coefficient memory: its tier's descriptors and tail set, the MAC's read, the load path registered at the lane.
  desc_t            desc[NUM_DESC];
  tail_t            tset;
  logic [COEF_ADDR_W-1:0] coef_raddr;
  logic [ACT_W-1:0] coef_rdata;
  logic             lane_idle, coef_we;  // a write lands only while the lane holds no element
  logic             coef_rdy;  // the coefficient memory holds its reset default (gpnae_coef_mem's reload is done)
  logic                   coef_we_q;
  logic [LOAD_ADDR_W-1:0] coef_addr_q;
  logic [31:0]            coef_data_q;
  // Per-element state.
  logic [DATA_WIDTH-1:0] in_buf[K];  // the captured words
  kind_t                 kind_buf[K];
  logic [K-1:0]          neg_buf, under_buf;
  logic [7:0]            n_buf[K];
  logic [23:0]           aux_buf[K];
  logic [ACT_W-1:0]      pol_buf[K];  // P from the MAC
  logic [ACT_W-1:0]      e_buf[K];  // fp32 K_EXP: E = P 2^-n, made as P lands (its subtract at the post issue was fp32's 1.08 ns iss_idx path)
  logic [DATA_WIDTH-1:0] res_buf[K];
  logic [K-1:0]          res_rdy;
  logic                  has_exp;  // the group has a K_EXP element: a second post pass
  logic [SW:0] ld_idx, rx_idx, iss_idx, emit_idx;
  logic [K-1:0] emit_oh;  // emit_idx one-hot: the emit's flags and words an AND-OR on it (emit_idx -> the K:1 selects -> res_data was the
                          // bf16 top's LANE, 0.996 ns at ee4faf2)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [SW:0] n_elems;  // the group's size: the assertions' (the control compares against n_last)
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */
  logic [SW:0] rx_idx_n;  // rx_idx as it loads this edge (its top bit only in a_rx_next)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]  n_rx;  // n_buf and under_buf at rx_idx, as registers (rx_idx -> the 16:1 selects -> exp_scale -> e_buf was fp32's 0.96 ns lane path)
  logic        under_rx;
  logic [7:0]  n_rx1;  // n_buf and under_buf at rx_idx + 1, and the pointers rx_idx + 1, + 2 as registers: the receive only picks
  logic        under_rx1;  // advance or hold at the last level (gstate -> rx_idx_n -> the 32:1 select -> n_rx was fp32's 1.008 ns at ee4faf2)
  logic [SW-1:0] rx1, rx2;
  logic [SW:0] pop_idx, grp_n;
  logic [SW:0] grp_last, n_last;  // grp_n - 1 and n_elems - 1 as registers (ld_idx + 1 == grp_n and idx == n_elems - 1 were on the
                                  // ld_idx -> drain_cnt / emit_idx and n_elems -> iss_idx paths, 1.007 ns at ee4faf2)
  logic [3:0]  drain_cnt;
  logic        cap_now;
  // The input stage's outputs.
  logic                   ai_v;
  logic [SW-1:0]          ai_idx;
  logic [ACT_W-1:0]       ai_op;
  logic [COEF_ADDR_W-1:0] ai_base;
  logic [3:0]             ai_deg;
  logic [1:0]             ai_frac;
  kind_t                  ai_kind;
  logic                   ai_neg, ai_under;
  logic [7:0]             ai_n;
  logic [23:0]            ai_aux;
  // The barrel MAC.
  logic             mac_start, mac_res_valid, mac_done;
  logic [ACT_W-1:0] mac_res;
  // The post stage.
  logic                  post_issue, post_pass2;
  logic                  pa_v, pb_v, pc_v;
  logic [SW-1:0]         pa_idx, pb_idx, pc_idx;
  logic [DATA_WIDTH-1:0] pa_data, pb_data, pc_data, byp_y;
  logic [SW-1:0]         pi;
  // bf16's fp32 tail: its elements, their results parked until emit.
  logic [K-1:0]          tail_buf, trdy;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [K-1:0]          tail_pend;  // the elements waiting for the tail, not yet staged: the assertions' record (the FIFO picks)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DATA_WIDTH-1:0] tres_buf[K];
  logic                  tail_start, tail_done, tail_ready, tail_busy;
  logic [SW-1:0]         tail_idx, tail_next;
  logic [DATA_WIDTH-1:0] tail_res;
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_link;  // lane_link's own state: grp_go already holds it
  /* verilator lint_on UNUSEDSIGNAL */

  // E = P 2^-n by an exponent subtract (P > 0): 0 below the normal range or under (was gpnae_post's, at the issue).
  /* verilator lint_off UNUSEDSIGNAL */  // P > 0: its sign is not read
  function automatic logic [ACT_W-1:0] exp_scale(input logic [ACT_W-1:0] p, input logic [7:0] n, input logic under);
    logic signed [9:0] ep;
    ep = 10'(p[ACT_W-2-:8]) - 10'(n);
    return (under || ep <= 10'sd0) ? '0 : {1'b0, ep[7:0], p[ACT_W-10:0]};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  if (ACT_IN_LAT < 2) begin : G_BAD_ACT_IN
    $fatal(1, "gpnae: gpnae_act_in's latency %0d is below 2", ACT_IN_LAT);
  end

  // A circular FIFO: credits let the producer write while the lane pops.
  lane_fifo #(
      .DATA_WIDTH(DATA_WIDTH),
      .ADDR_LINES(ADDR_LINES)
  ) input_fifo_inst (
      .clk_i  (clk_i),
      .rstn_i (rstn_i),
      .wr_en_i(in.put),
      .rd_en_i(fifo_rd_en),
      .count_o(fifo_count),
      .data_i (in.data[DATA_WIDTH-1:0]),
      .data_o (fifo_data_o),
      .next_o (fifo_next)
  );

  assign fifo_pop    = fifo_rd_en && (fifo_count != '0);
  assign unused_link = last_pend ^ out_ok ^ ^out_cnt;

  // The credit front end: input credits, the last bit, the K-credit group gate, output credits and the link checks.
  lane_link #(
      .DATA_WIDTH(DATA_WIDTH),
      .ADDR_LINES(ADDR_LINES),
      .K         (K),
      .OUT_MAX   (OUT_MAX),
      .OUT_CRW   (OUT_CRW),
      .SET_WORDS (SET_MODE ? SET_WORDS : 0),
      .JOIN      (SET_MODE ? SET_JOIN : 1),
      .EARLY_START(EARLY_START)
  ) link (
      .clk_i       (clk_i),
      .rstn_i      (rstn_i),
      .in          (in),
      .out         (out),
      .fifo_pop_i  (fifo_pop),
      .fifo_count_i(fifo_count),
      .idle_i      (gstate == G_IDLE && coef_rdy),  // no group before the reset default is loaded
      .next_i      (gstate == G_NEXT),
      .flush_i     (flush_i),
      .res_put_i   (res_put),
      .res_data_i  (res_data),
      .cap_i       (gstate == G_CAP && cap_v[CAP_LAG-1]),
      .cap_data_i  (fifo_data_o),
      .grp_go_o    (grp_go),
      .out_ok_o    (out_ok),
      .last_pend_o (last_pend),
      .grp_words_o (grp_words),
      .out_cnt_o   (out_cnt)
  );

  // The group's function and tier, taken as it starts.
  assign relu_c = (control_word_i == CONTROL_WIDTH'(3'b100));
  assign byp_c  = relu_c || (control_word_i == CONTROL_WIDTH'(3'b101));
  assign fn_c   = (control_word_i == CONTROL_WIDTH'(3'b001)) ? 2'(FN_SELU) : (control_word_i == CONTROL_WIDTH'(3'b010)) ? 2'(FN_SIG) : 2'(FN_TANH);

  // ── the coefficient memory ──
  // A taken write is registered at the lane and lands a cycle later: the shared coef_* ports fan out to one register per lane, not to every table flop (timing).
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) coef_we_q <= 1'b0;
    else coef_we_q <= coef_we;
  always_ff @(posedge clk_i) begin  // no reset: read only with coef_we_q
    coef_addr_q <= coef_addr_i;
    coef_data_q <= coef_data_i;
  end
  gpnae_coef_mem COEF (.clk_i(clk_i), .rstn_i(rstn_i), .wr_i(coef_we_q), .waddr_i(coef_addr_q), .wdata_i(coef_data_q), .raddr_i(coef_raddr),
                       .rdata_o(coef_rdata), .tier_i(tier_q), .desc_o(desc), .tail_o(tset), .ready_o(coef_rdy));

  assign cap_now = (gstate == G_CAP) && cap_v[CAP_LAG-1];

  // ── input stage: every non-bypass element as it is captured ──
  gpnae_act_in #(.IW(SW)) ACTIN (.clk_i(clk_i), .rstn_i(rstn_i), .valid_i(cap_now && !byp_q), .idx_i(ld_idx[SW-1:0]), .word_i(fifo_data_o),
                                 .fn_i(fn_q), .desc_i(desc), .par_i(par_q), .valid_o(ai_v), .idx_o(ai_idx), .op_o(ai_op), .base_o(ai_base),
                                 .deg_o(ai_deg), .frac_o(ai_frac), .kind_o(ai_kind), .neg_o(ai_neg), .n_o(ai_n), .under_o(ai_under),
                                 .aux_o(ai_aux));

  // ── the barrel MAC, loaded straight from the input stage ──
  /* verilator lint_off PINCONNECTEMPTY */
  barrel_mac #(.K(K), .COEF_ADDR_W(COEF_ADDR_W)) barrel_mac_inst (
      .clk_i       (clk_i),
      .rstn_i      (rstn_i),
      .ld_valid_i  (ai_v),
      .ld_data_i   (ai_op),
      .ld_base_i   (ai_base),
      .ld_deg_i    (ai_deg),
      .ld_frac_i   (ai_frac),
      .start_i     (mac_start),
      .coeff_addr_o(coef_raddr),
      .coeff_data_i(coef_rdata),
      .res_valid_o (mac_res_valid),
      .res_data_o  (mac_res),
      .busy_o      (),
      .done_o      (mac_done)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ── post stage ──
  // The issuing element's words, read a cycle early: rn_* is element iss_idx + 1, addressed from the iss_idx register alone, and the first
  // issue of a pass takes element 0's own registers (buf[0] needs no select, and is written by then even in a one-element group). The
  // K:1 selects off iss_idx in front of the post unit were the K = 32 lanes' limit at 3798aec (1.14-1.18); a prefetch whose index the
  // state decoded (pf_first ? 0 : iss_idx + 1), with a forward of P and E, was 4200cb3's (gstate -> q_e / q_pol, 1.08-1.16).
  logic             first_q;  // this cycle's issue is a pass's first: element 0
  kind_t            rn_kind;
  logic             rn_neg;
  logic [DATA_WIDTH-1:0] rn_in;
  logic [23:0]      rn_aux;
  logic [ACT_W-1:0] rn_pol, rn_e;
  kind_t            q_kind;
  logic             q_neg;
  logic [DATA_WIDTH-1:0] q_in;
  logic [23:0]      q_aux;
  logic [ACT_W-1:0] q_pol, q_e;
  always_ff @(posedge clk_i) begin  // no reset: read only with post_issue / post_pass2
    first_q <= ((gstate == G_RUN || gstate == G_RECV) && mac_done) || (gstate == G_XWAIT && drain_cnt == 4'(AL + 1));
    rn_kind <= kind_buf[SW'(iss_idx + 1)];
    rn_neg  <= neg_buf[SW'(iss_idx + 1)];
    rn_in   <= in_buf[SW'(iss_idx + 1)];
    rn_aux  <= aux_buf[SW'(iss_idx + 1)];
    rn_pol  <= pol_buf[SW'(iss_idx + 1)];
    rn_e    <= e_buf[SW'(iss_idx + 1)];
  end
  assign q_kind = first_q ? kind_buf[0] : rn_kind;
  assign q_neg  = first_q ? neg_buf[0] : rn_neg;
  assign q_in   = first_q ? in_buf[0] : rn_in;
  assign q_aux  = first_q ? aux_buf[0] : rn_aux;
  assign q_pol  = first_q ? pol_buf[0] : rn_pol;
  assign q_e    = !EXP_PASS ? '0 : first_q ? e_buf[0] : rn_e;  // read only by the second pass
  assign pi         = iss_idx[SW-1:0];
  assign post_issue = (gstate == G_POST);
  assign post_pass2 = EXP_PASS && (gstate == G_POST2) && (q_kind == K_EXP);
  gpnae_post #(.IW(SW), .K(K)) POSTS (.clk_i(clk_i), .rstn_i(rstn_i), .issue_i(post_issue), .pass2_i(post_pass2), .idx_i(pi),
                                      .kind_i(q_kind), .neg_i(q_neg), .fn_i(fn_q), .x_i(q_in), .aux_i(q_aux),
                                      .p_i(q_pol), .e_i(q_e), .par_i(par_q), .byp_x_i(fifo_data_o),
                                      .byp_next_i(fifo_next),
                                      .byp_relu_i(relu_q), .byp_y_o(byp_y), .a_v_o(pa_v), .a_idx_o(pa_idx), .a_data_o(pa_data),
                                      .b_v_o(pb_v), .b_idx_o(pb_idx), .b_data_o(pb_data), .c_v_o(pc_v), .c_idx_o(pc_idx), .c_data_o(pc_data));

  // ── bf16's fp32 tail for negative sigmoid past its Q set; its elements run beside the group, results parked until emit ──
  // The tail's elements in a shift queue of {index, word}, pushed as act_in classifies them: it classifies in index order, so entry 0
  // is always the lowest pending element, as the one-hot pick over tail_pend found it, with no K-wide priority chain (tail_pend -> the
  // pick -> TAILU/id, x was the bf16 top's 1.059 ns at ee4faf2). The word rides beside act_in (its latency is fixed), so the queue
  // holds it and nothing selects it by index: a FIFO of indices read through tf_rd, then in_buf at that index (two K:1 selects in
  // series) was the bf16 top's LANE 1.122 ns at 25e4552. A push lands at the fill count's one-hot (less one when the head leaves the
  // same cycle); every entry moves down one when the head leaves. Entry 0 moves into a two-entry stage (tq_* in front, tq1_* behind)
  // whenever the stage's second entry is empty, and the tail takes the stage's front: one cycle more per tail start, one start a cycle,
  // as before. The queue's take reads only registers (the fill count, tq1_v): with a one-entry stage it waited on the tail's ready
  // (a context free, TAILU/st -> ready_o -> start -> take) and fanned out to every entry's enable, the bf16 block's 0.942 ns at
  // 5ed7e7c (G_TAIL.TAILU/st_reg -> tfq_word_reg). The front is valid whenever the one-entry stage was, so every start is unchanged.
  logic [DATA_WIDTH-1:0] ai_wd[ACT_IN_LAT];  // fifo_data_o beside act_in: ai_wd[ACT_IN_LAT-1] is ai_idx's word
  logic [SW-1:0]         tfq_idx[K];
  logic [DATA_WIDTH-1:0] tfq_word[K];
  logic [K:0]            tf_oh;  // one-hot of the queue's fill count
  logic                  tf_push;
  logic                  tq_v, tq1_v, tail_take;
  /* verilator lint_off UNUSEDSIGNAL */  // the tail's inputs: unread without it, and its |x| drops the sign
  logic [SW-1:0]         tq_idx;
  logic [DATA_WIDTH-1:0] tq_word;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SW-1:0]         tq1_idx;
  logic [DATA_WIDTH-1:0] tq1_word;
  assign tf_push    = TAIL && ai_v && ai_kind == K_TAIL;
  assign tail_next  = tfq_idx[0];
  assign tail_start = tq_v && tail_ready;
  assign tail_take  = TAIL && !tf_oh[0] && !tq1_v;
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      tq_v  <= 1'b0;
      tq1_v <= 1'b0;
      tf_oh <= (K + 1)'(1);
    end else begin
      tq_v  <= (tq_v && !tail_start) || tq1_v || tail_take;
      tq1_v <= (tq1_v && !tail_start) || (tq_v && !tail_start && tail_take);
      if (tf_push && !tail_take) tf_oh <= tf_oh << 1;
      else if (!tf_push && tail_take) tf_oh <= tf_oh >> 1;
    end
  always_ff @(posedge clk_i) begin  // no reset: read only below the fill count / with tq_v
    ai_wd[0] <= fifo_data_o;
    for (int d = 1; d < ACT_IN_LAT; d++) ai_wd[d] <= ai_wd[d-1];
    for (int e = 0; e < K; e++)
      if (tf_push && (tail_take ? tf_oh[e+1] : tf_oh[e])) begin
        tfq_idx[e]  <= ai_idx;
        tfq_word[e] <= ai_wd[ACT_IN_LAT-1];
      end else if (tail_take && e < K - 1) begin
        tfq_idx[e]  <= tfq_idx[(e < K - 1) ? e + 1 : e];
        tfq_word[e] <= tfq_word[(e < K - 1) ? e + 1 : e];
      end
    if (tail_start || !tq_v) begin  // the front leaves or is empty: the second entry moves up, else entry 0 when taken
      tq_idx  <= tq1_v ? tq1_idx : tfq_idx[0];
      tq_word <= tq1_v ? tq1_word : tfq_word[0];
    end
    if (!tq1_v) begin  // written when empty (it holds a value only with tq1_v, set by a take behind a staying front)
      tq1_idx  <= tfq_idx[0];
      tq1_word <= tfq_word[0];
    end
  end
`ifndef SYNTHESIS
  // The FIFO's head is the lowest pending element (the pick it replaces), and the FIFO holds exactly the pending ones.
  // As sized wires and loops, not casts inside the property (xsim misreads those: see a_rx_ahead).
  logic [K-1:0] pend_oh, hd_oh;
  logic [SW:0]  tf_cnt, pend_cnt;
  always_comb begin
    tf_cnt = '0;
    for (int ts = 0; ts <= K; ts++) if (tf_oh[ts]) tf_cnt = (SW + 1)'(ts);
  end
  always_comb begin
    pend_oh  = '0;
    hd_oh    = '0;
    pend_cnt = '0;
    for (int ts = K - 1; ts >= 0; ts--) if (tail_pend[ts]) pend_oh = '0 | (K'(1) << ts);
    for (int ts = 0; ts < K; ts++) begin
      hd_oh[ts] = (tfq_idx[0] == ts[SW-1:0]);
      pend_cnt  = pend_cnt + {{SW{1'b0}}, tail_pend[ts]};
    end
  end
  a_tail_fifo: assert property (@(posedge clk_i) disable iff (!rstn_i)
      tf_cnt == pend_cnt && $onehot(tf_oh) && (tf_oh[0] || pend_oh == hd_oh))
    else $error("gpnae: a_tail_fifo: %0d in the queue (head %0d) against %0d pending (%h)", tf_cnt, tfq_idx[0], pend_cnt, tail_pend);
  a_tail_word: assert property (@(posedge clk_i) disable iff (!rstn_i) tf_push |-> ai_wd[ACT_IN_LAT-1] == in_buf[ai_idx])
    else $error("gpnae: a_tail_word: the word beside act_in is not element %0d's captured word", ai_idx);
`endif

  if (TAIL) begin : G_TAIL
    logic [31:0] tail_res32;
    if (DATA_WIDTH != 16) begin : G_BAD_W
      $fatal(1, "gpnae: the fp32 tail narrows to bf16, not %0d bits", DATA_WIDTH);
    end
    gpnae_tail #(.CONTEXTS(TAIL_CONTEXTS), .IW(SW)) TAILU (
        .clk_i   (clk_i),
        .rstn_i  (rstn_i),
        .start_i (tail_start),
        .x_i     ({1'b0, tq_word[DATA_WIDTH-2:0], {(32 - DATA_WIDTH) {1'b0}}}),  // |x| widened exactly
        .idx_i   (tq_idx),
        .set_i   (tset),
        .ready_o (tail_ready),
        .result_o(tail_res32),
        .idx_o   (tail_idx),
        .done_o  (tail_done),
        .busy_o  (tail_busy)
    );
    fp32ToBf16 TNARROW (.fp32_i(tail_res32), .bf16_o(tail_res));  // to nearest even
`ifndef SYNTHESIS
    // A tail result returns to an element of this group that is waiting for it, and was computed from that element's x.
    a_tail_pair: assert property (@(posedge clk_i) disable iff (!rstn_i)
        tail_done |-> (tail_buf[tail_idx] && !tail_pend[tail_idx] && !trdy[tail_idx]
                       && TAILU.x_out == {1'b0, in_buf[tail_idx][DATA_WIDTH-2:0], {(32 - DATA_WIDTH) {1'b0}}}))
      else $error("gpnae: a_tail_pair: tail result for element %0d (x %h) came from x %h, or it is not waiting for one", tail_idx,
                  in_buf[tail_idx], TAILU.x_out);
`endif
  end else begin : G_NO_TAIL
    /* verilator lint_off UNUSEDSIGNAL */
    tail_t unused_tset;
    /* verilator lint_on UNUSEDSIGNAL */
    assign tail_ready = 1'b0;
    assign tail_done  = 1'b0;
    assign tail_busy  = 1'b0;
    assign tail_idx   = '0;
    assign tail_res   = '0;
    assign unused_tset = tset;
  end

  // rx_idx's next value, as the state register below loads it (a_rx_next checks the two agree), and the buffers' entries there: the
  // entry act_in writes this edge, or the one already held. Entries rx_idx + 1 and + 2 are read from the pointer registers rx1 / rx2
  // and slots 0 / 1 at fixed indices, so the decision (rx_rst, rx_adv) only selects among them at the last level.
  logic rx_rst, rx_adv;
  logic [8:0] rx_e0, rx_e1, rx_eh, rx_e1h, rx_e2;  // {n, under} of entries 0, 1, rx_idx, rx_idx + 1, rx_idx + 2, with act_in's write
  assign rx_rst = (gstate == G_LDRAIN) && (drain_cnt == 4'(ACT_IN_LAT - 2));
  assign rx_adv = (gstate == G_RUN || gstate == G_RECV) && mac_res_valid;
  always_comb begin
    rx_idx_n = rx_idx;
    if (rx_rst) rx_idx_n = '0;
    if (rx_adv) rx_idx_n = rx_idx + 1;
    rx_e0  = (ai_v && ai_idx == '0) ? {ai_n, ai_under} : {n_buf[0], under_buf[0]};
    rx_e1  = (ai_v && ai_idx == SW'(1)) ? {ai_n, ai_under} : {n_buf[SW'(1)], under_buf[SW'(1)]};
    rx_eh  = (ai_v && ai_idx == rx_idx[SW-1:0]) ? {ai_n, ai_under} : {n_rx, under_rx};
    rx_e1h = (ai_v && ai_idx == rx1) ? {ai_n, ai_under} : {n_rx1, under_rx1};
    rx_e2  = (ai_v && ai_idx == rx2) ? {ai_n, ai_under} : {n_buf[rx2], under_buf[rx2]};
  end
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      {n_rx, under_rx, n_rx1, under_rx1} <= '0;
      rx1 <= SW'(1);
      rx2 <= SW'(2);
    end else begin
      {n_rx, under_rx}   <= rx_rst ? rx_e0 : rx_adv ? rx_e1h : rx_eh;
      {n_rx1, under_rx1} <= rx_rst ? rx_e1 : rx_adv ? rx_e2 : rx_e1h;
      if (rx_rst) begin
        rx1 <= SW'(1);
        rx2 <= SW'(2);
      end else if (rx_adv) begin
        rx1 <= rx1 + 1'b1;
        rx2 <= rx2 + 1'b1;
      end
    end
`ifndef SYNTHESIS
  logic [SW:0] rx_idx_n_q;  // last cycle's rx_idx_n (a register: xsim cannot clock a $past in the message)
  always_ff @(posedge clk_i) rx_idx_n_q <= rx_idx_n;
  a_rx_next: assert property (@(posedge clk_i) disable iff (!rstn_i) rx_idx == rx_idx_n_q)
    else $error("gpnae: a_rx_next: rx_idx %0d is not the %0d rx_idx_n predicted", rx_idx, rx_idx_n_q);
  a_rx_entry: assert property (@(posedge clk_i) disable iff (!rstn_i)
      ((gstate == G_RUN || gstate == G_RECV) && mac_res_valid) |-> (n_rx == n_buf[rx_idx[SW-1:0]] && under_rx == under_buf[rx_idx[SW-1:0]]))
    else $error("gpnae: a_rx_entry: n_rx/under_rx %h/%b differ from the buffers' %h/%b at rx_idx %0d", n_rx, under_rx,
                n_buf[rx_idx[SW-1:0]], under_buf[rx_idx[SW-1:0]], rx_idx);
  // The lookahead: the pointers are rx_idx + 1 and + 2 always, and n_rx1 / under_rx1 entry rx_idx + 1 while that element is in the group.
  // === in the entry compare: before act_in writes entry 1 of a reset buffer, the lookahead copies its X, and the mirror holds with X == X (4-state).
  // The expected pointers as sized wires: xsim misreads SW'(rx_idx + 1) inside the property (it fired on rx1 == 1 at rx_idx 32).
  logic [SW-1:0] rx_p1, rx_p2;
  logic          rx_past;  // rx_idx + 1 is past the group
  assign rx_p1   = rx_idx[SW-1:0] + 1'b1;
  assign rx_p2   = rx_idx[SW-1:0] + SW'(2);
  assign rx_past = ({1'b0, rx_idx} + 1'b1) >= {1'b0, n_elems};
  a_rx_ahead: assert property (@(posedge clk_i) disable iff (!rstn_i)
      rx1 == rx_p1 && rx2 == rx_p2
      && (!(gstate == G_RUN || gstate == G_RECV) || rx_past || (n_rx1 === n_buf[rx1] && under_rx1 === under_buf[rx1])))
    else $error("gpnae: a_rx_ahead: rx1/rx2 %0d/%0d or n_rx1/under_rx1 %h/%b off at rx_idx %0d", rx1, rx2, n_rx1, under_rx1, rx_idx);
  // The group's last indices as registers.
  a_emit_oh: assert property (@(posedge clk_i) disable iff (!rstn_i) gstate == G_EMIT |-> emit_oh == (K'(1) << emit_idx[SW-1:0]))
    else $error("gpnae: a_emit_oh: emit_oh %h is not emit_idx %0d", emit_oh, emit_idx);
  a_tail_stage: assert property (@(posedge clk_i) disable iff (!rstn_i) tq_v |-> (tail_buf[tq_idx] && !tail_pend[tq_idx] && !trdy[tq_idx]
                                                                                    && tq_word == in_buf[tq_idx]))
    else $error("gpnae: a_tail_stage: the staged tail element %0d is not one waiting for the tail, or its word moved", tq_idx);
  // The stage's second entry: only behind a front, waiting for the tail, after the front in index order, its word in place.
  a_tail_stage1: assert property (@(posedge clk_i) disable iff (!rstn_i) tq1_v |-> (tq_v && tq1_idx > tq_idx && tail_buf[tq1_idx]
                                                                                       && !tail_pend[tq1_idx] && !trdy[tq1_idx]
                                                                                       && tq1_word == in_buf[tq1_idx]))
    else $error("gpnae: a_tail_stage1: the stage's second entry %0d (front %0d, %b) is not one waiting behind it, or its word moved",
                tq1_idx, tq_idx, tq_v);
  a_last_regs: assert property (@(posedge clk_i) disable iff (!rstn_i)
      grp_last == grp_n - 1'b1 && (gstate == G_IDLE || gstate == G_CAP || gstate == G_NEXT || n_last == n_elems - 1'b1))
    else $error("gpnae: a_last_regs: grp_last %0d (grp_n %0d) or n_last %0d (n_elems %0d) off", grp_last, grp_n, n_last, n_elems);
`endif

  // The emitting element's flags and words, an AND-OR on emit_oh.
  logic                  e_tail, e_trdy, e_rdy;
  logic [DATA_WIDTH-1:0] e_tres, e_res;
  always_comb begin
    e_tail = TAIL && |(emit_oh & tail_buf);
    e_trdy = |(emit_oh & trdy);
    e_rdy  = |(emit_oh & res_rdy);
    e_tres = '0;
    e_res  = '0;
    for (int e = 0; e < K; e++) begin
      e_tres |= {DATA_WIDTH{emit_oh[e]}} & tres_buf[e];
      e_res  |= {DATA_WIDTH{emit_oh[e]}} & res_buf[e];
    end
  end

  always_ff @(posedge clk_i or negedge rstn_i) begin
    if (!rstn_i) begin
      gstate     <= G_IDLE;
      n_elems    <= '0;
      n_last     <= '1;
      grp_last   <= '1;
      ld_idx     <= '0;
      rx_idx     <= '0;
      iss_idx    <= '0;
      emit_idx   <= '0;
      emit_oh  <= K'(1);
      pop_idx    <= '0;
      grp_n      <= '0;
      cap_v      <= '0;
      drain_cnt  <= '0;
      mac_start  <= 1'b0;
      fifo_rd_en <= 1'b0;
      res_put    <= 1'b0;
      res_data   <= '0;
      res_rdy    <= '0;
      tail_buf   <= '0;
      tail_pend  <= '0;
      trdy       <= '0;
      has_exp    <= 1'b0;
      fn_q       <= '0;
      tier_q     <= '0;
      par_q      <= '0;
      byp_q      <= 1'b0;
      relu_q     <= 1'b0;
    end else begin
      mac_start  <= 1'b0;
      fifo_rd_en <= 1'b0;
      res_put    <= 1'b0;

      // Post results land in res_buf out of order; emit takes them in order.
      if (pa_v) res_rdy[pa_idx] <= 1'b1;
      if (pb_v) res_rdy[pb_idx] <= 1'b1;
      if (pc_v) res_rdy[pc_idx] <= 1'b1;

      // Classified elements: tail elements wait for a context; an exp element asks for the second pass.
      if (ai_v) begin
        if (TAIL && ai_kind == K_TAIL) begin
          tail_buf[ai_idx]  <= 1'b1;
          tail_pend[ai_idx] <= 1'b1;
        end
        if (EXP_PASS && ai_kind == K_EXP) has_exp <= 1'b1;
      end
      if (tail_take) tail_pend[tail_next] <= 1'b0;  // into the stage
      if (tail_done) trdy[tail_idx] <= 1'b1;

      case (gstate)
        G_IDLE: begin
          ld_idx  <= '0;
          pop_idx <= '0;
          if (grp_go) begin
            // The FIFO reports its own occupancy, so the whole group is popped back to back; in set mode it takes whole sets.
            grp_n    <= SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0];
            grp_last <= (SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0]) - 1'b1;
            fn_q   <= fn_c;
            tier_q <= tier_i;
            par_q  <= par_i;
            byp_q  <= byp_c;
            relu_q <= relu_c;
            gstate <= G_CAP;
          end
        end

        // One pop per cycle; captures trail by CAP_LAG; each non-bypass capture enters the input stage.
        G_CAP: begin
          if (pop_idx < grp_n) begin
            fifo_rd_en <= 1'b1;
            pop_idx    <= pop_idx + 1;
          end
          cap_v <= {cap_v[CAP_LAG-2:0], (pop_idx < grp_n)};
          if (cap_v[CAP_LAG-1]) begin
            tail_buf[ld_idx[SW-1:0]]  <= 1'b0;
            tail_pend[ld_idx[SW-1:0]] <= 1'b0;
            trdy[ld_idx[SW-1:0]]      <= 1'b0;
            ld_idx                    <= ld_idx + 1;
            if (ld_idx == '0) has_exp <= 1'b0;
            if (byp_q) res_rdy[ld_idx[SW-1:0]] <= 1'b1;  // ReLU and linear are ready at capture
            if (ld_idx == grp_last) begin
              n_elems   <= grp_n;
              n_last    <= grp_last;
              iss_idx   <= '0;
              drain_cnt <= '0;
              emit_idx  <= '0;
              emit_oh <= K'(1);
              gstate    <= byp_q ? G_EMIT : G_LDRAIN;
            end
          end
        end

        // The last element reaches the MAC ACT_IN_LAT cycles after its capture; the start rides with that load.
        G_LDRAIN: begin
          if (drain_cnt == 4'(ACT_IN_LAT - 2)) begin
            mac_start <= 1'b1;
            rx_idx    <= '0;
            gstate    <= G_RUN;
          end else begin
            drain_cnt <= drain_cnt + 1;
          end
        end

        G_RUN: begin
          if (mac_res_valid) begin
            rx_idx <= rx_idx + 1;
            gstate <= G_RECV;
          end
          // A one-element group: barrel_mac's only result and its done_o arrive together.
          if (mac_done) begin
            iss_idx  <= '0;
            emit_idx <= '0;
            emit_oh <= K'(1);
            res_rdy  <= '0;
            gstate   <= G_POST;
          end
        end

        G_RECV: begin
          if (mac_res_valid) rx_idx <= rx_idx + 1;
          if (mac_done) begin
            iss_idx  <= '0;
            emit_idx <= '0;
            emit_oh <= K'(1);
            res_rdy  <= '0;
            gstate   <= G_POST;
          end
        end

        // One post issue per cycle; results land in res_buf out of order.
        G_POST: begin
          if (iss_idx == n_last) begin  // idx + 1 == n_elems ahead of gstate and emit_idx was fp32's 1.08 ns; n_elems - 1 too, at ee4faf2
            iss_idx   <= '0;
            drain_cnt <= '0;
            gstate    <= (EXP_PASS && has_exp) ? G_XWAIT : G_EMIT;
          end else iss_idx <= iss_idx + 1;
        end

        // fp32: the first pass's 1 - E is back before the second pass reads it.
        G_XWAIT: begin
          if (drain_cnt == 4'(AL + 1)) gstate <= G_POST2;
          else drain_cnt <= drain_cnt + 1;
        end

        G_POST2: begin
          if (iss_idx == n_last) gstate <= G_EMIT;
          else iss_idx <= iss_idx + 1;
        end

        // Retire in index order, one put per element in sequence.
        G_EMIT: begin
          if (e_tail) begin
            if (e_trdy) begin
              res_data <= e_tres;
              res_put  <= 1'b1;
              if (emit_idx == n_last) gstate <= G_NEXT;
              else begin
                emit_idx <= emit_idx + 1;
                emit_oh  <= {emit_oh[K-2:0], emit_oh[K-1]};
              end
            end
          end else if (e_rdy) begin
            res_data <= e_res;
            res_put  <= 1'b1;
            if (emit_idx == n_last) gstate <= G_NEXT;
            else begin
              emit_idx <= emit_idx + 1;
              emit_oh  <= {emit_oh[K-2:0], emit_oh[K-1]};
            end
          end
        end

        // Waits here while queued words lack K output credits.
        G_NEXT: begin
          ld_idx  <= '0;
          pop_idx <= '0;
          cap_v   <= '0;
          grp_n   <= SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0];
          grp_last <= (SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0]) - 1'b1;
          if (SET_MODE ? !grp_go : (fifo_count == '0)) gstate <= G_IDLE;  // set mode: G_IDLE starts a group alike
          else if (grp_go) begin
            fn_q   <= fn_c;
            tier_q <= tier_i;
            par_q  <= par_i;
            byp_q  <= byp_c;
            relu_q <= relu_c;
            gstate <= G_CAP;
          end
        end

        default: gstate <= G_IDLE;
      endcase
    end
  end

  // Data: buffers loaded beside the control above and never reset (D-8).
  always_ff @(posedge clk_i) begin
    if (cap_now) begin
      in_buf[ld_idx[SW-1:0]] <= fifo_data_o;
      if (byp_q) res_buf[ld_idx[SW-1:0]] <= byp_y;
    end
    if (ai_v) begin
      kind_buf[ai_idx]  <= ai_kind;
      neg_buf[ai_idx]   <= ai_neg;
      under_buf[ai_idx] <= ai_under;
      n_buf[ai_idx]     <= ai_n;
      aux_buf[ai_idx]   <= ai_aux;
    end
    if ((gstate == G_RUN || gstate == G_RECV) && mac_res_valid) begin
      pol_buf[rx_idx[SW-1:0]] <= mac_res;
      e_buf[rx_idx[SW-1:0]]   <= exp_scale(mac_res, n_rx, under_rx);  // n and under land first, from act_in
    end
    if (pa_v) res_buf[pa_idx] <= pa_data;
    if (pb_v) res_buf[pb_idx] <= pb_data;
    if (pc_v) res_buf[pc_idx] <= pc_data;
    if (tail_done) tres_buf[tail_idx] <= tail_res;
  end

  // The load interlock: a group in flight reads the memory every cycle, so a write lands only while the lane holds no element.
  assign lane_idle = (gstate == G_IDLE) && (fifo_count == '0) && !tail_busy && !tq_v && coef_rdy;  // tq1_v only with tq_v; no write
  // reaches the memory while its reset reload runs
  assign coef_we   = coef_wr_i && lane_idle;  // decided now, written at the next edge
  assign idle_o    = lane_idle;

`ifndef SYNTHESIS
  // The post prefetch: every issue, either pass, carries the issuing element's own words.
  a_post_prefetch: assert property (@(posedge clk_i) disable iff (!rstn_i) (gstate == G_POST || gstate == G_POST2) |->
      q_kind == kind_buf[pi] && q_neg == neg_buf[pi] && q_in == in_buf[pi] && q_aux == aux_buf[pi] && q_pol == pol_buf[pi] && (!EXP_PASS || q_e == e_buf[pi]))
    else $error("gpnae: a_post_prefetch: element %0d issued with prefetched words that are not its own", pi);
  // No write reaches the memory while the lane holds an element. Both terms are registered.
  logic we_seen, idle_seen;
  logic [ADDR_LINES+4:0] occ;  // elements put in, less results put out
  logic occ_zero;  // registered: no element in the lane before this edge
  logic start_seen;
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      we_seen   <= 1'b0;
      idle_seen <= 1'b1;
    end else begin
      we_seen   <= coef_we;
      idle_seen <= lane_idle;
    end
  a_load_idle: assert property (@(posedge clk_i) disable iff (!rstn_i) we_seen |-> idle_seen)
    else $error("gpnae: a_load_idle: a coefficient memory write landed while the lane is busy");
  // a_coef_quiet: the memory takes a write only while no element is in the lane, counted from the links apart from lane_idle.
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      occ      <= '0;
      occ_zero <= 1'b1;
    end else begin
      occ      <= occ + (ADDR_LINES + 5)'(in.put) - (ADDR_LINES + 5)'(out.put);
      occ_zero <= (occ == '0);
    end
  a_coef_quiet: assert property (@(posedge clk_i) disable iff (!rstn_i) we_seen |-> occ_zero)
    else $error("gpnae: a_coef_quiet: a coefficient memory write landed while %0d elements were in the lane", occ);
  // A group's tier is one of the three.
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) start_seen <= 1'b0;
    else start_seen <= (gstate == G_IDLE || gstate == G_NEXT) && grp_go;
  // The kinds the gating above ignores never occur in a format that does not build their path.
  a_kind_format: assert property (@(posedge clk_i) disable iff (!rstn_i) ai_v |-> ((TAIL || ai_kind != K_TAIL) && (EXP_PASS || ai_kind != K_EXP)))
    else $error("gpnae: a_kind_format: element %0d has kind %0d, whose path this build does not have", $sampled(ai_idx), $sampled(ai_kind));
  a_tier_valid: assert property (@(posedge clk_i) disable iff (!rstn_i) start_seen |-> (int'(tier_q) < NUM_TIERS))
    else $error("gpnae: a_tier_valid: tier %0d does not exist (0 to %0d)", tier_q, NUM_TIERS - 1);
`endif
endmodule
