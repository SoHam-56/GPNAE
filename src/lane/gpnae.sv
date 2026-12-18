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
// The stages overlap (#3a-2): a group is captured into the barrel MAC while the one before runs its rounds, and a group's results are
// read out of the MAC, post-processed and emitted while the next runs. Each group in flight owns one half of the per-element buffers
// (its parity) and that half's control words, so at most two groups are in the lane; ReLU and linear groups pass with the lane empty.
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
    parameter bit EARLY_START   = 1'b0,  // lane_link: a group may start with K words waiting, before the set's last word
    parameter int SET_MAX       = 0,  // set mode: the most sets a group takes (lane_link MAX_SETS; 0: as many as fit)
    // C14: the descriptor and tail-set table (gpnae_desc_tab) is the lane's own (0), or one shared by a group of lanes, given on
    // desc_tab_i / tail_tab_i (1; the writer takes a load-path write into it only while every lane it serves is idle).
    parameter bit DESC_EXT      = 1'b0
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
    output logic                  idle_o,  // no element in the lane: a coefficient write now is taken, one while it is low is refused
    input  desc_t                 desc_tab_i[NUM_TIERS][NUM_DESC],  // DESC_EXT: the shared table's descriptors (unused otherwise)
    input  tail_t                 tail_tab_i[NUM_TIERS]             // DESC_EXT: its tail sets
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

  // The front: a group's capture into the input stage and the MAC's loading bank, then its start.
  typedef enum logic [1:0] {F_IDLE, F_CAP, F_LDRAIN, F_NEXT} fstate_t;
  // The back: a group's post passes and emit, once its MAC results are in (a ReLU or linear group: straight to the emit).
  typedef enum logic [2:0] {B_IDLE, B_POST, B_XWAIT, B_POST2, B_EMIT} bstate_t;
  fstate_t fstate;
  bstate_t bstate;
  // The groups in flight: each owns a buffer half, its parity.
  logic       fp;  // the half the next group the front starts takes
  logic [1:0] busy;  // per half: a group holds it, from the front's start to its last result put
  logic [1:0] rdy;  // per half: the group's results are complete for the back (MAC read out, or captured for a bypass group)
  logic       mq_v0, mq_v1, mq_p0, mq_p1;  // the MAC's groups in start order (their halves), for the read-out
  logic       oq_v0, oq_v1, oq_p0, oq_p1;  // every group in start order, for the back
  logic       rp;  // the half the MAC's read-out writes
  logic       bp;  // the half the back works on
  logic       fs_ok;  // the front may start a group now
  logic       cp;  // the half of the group the front is capturing (act_in's writes go there)
  // The input FIFO.
  logic [DATA_WIDTH-1:0] fifo_data_o, fifo_next;  // the FIFO's output word, and the word it shows next cycle
  logic                  fifo_rd_en;
  logic [ADDR_LINES:0]   fifo_count;
  logic [CAP_LAG-1:0]    cap_v;  // the capture's lag line
  // The link front end.
  logic fifo_pop, last_pend, grp_go, out_ok, res_put;
  logic [DATA_WIDTH-1:0] res_data;
  logic [$clog2(OUT_MAX + 1)-1:0] out_cnt;  // output credits held, from lane_link
  // The front group's function, tier and parameters, taken as it starts (the producer may move on to the next set's while it runs),
  // and each half's own copy for the back.
  logic [1:0] fn_q, tier_q;
  sienna_fmt_pkg::lane_params_t par_q;
  logic [1:0] fn_h[2];
  sienna_fmt_pkg::lane_params_t par_h[2];
  logic [1:0] byp_h, relu_h;
  logic [1:0] fn_b;  // the back's group's
  sienna_fmt_pkg::lane_params_t par_b;
  logic       relu_b;
  logic [ADDR_LINES:0] grp_words;  // set mode: the group's words, whole sets
  localparam bit SET_MODE = (SET_WORDS > 0) && (SET_WORDS <= K);
  logic [1:0] fn_c;
  logic       byp_c, relu_c;
  // The coefficient memory: the MAC's read, the load path registered at the lane. The group's descriptors and tail set: copies of the
  // table's rows for its tier and function, taken as it starts (ld_a: SELU's x < 0 side, sigmoid x >= 0 or tanh; ld_b: sigmoid x < 0),
  // and desc, the four-descriptor view gpnae_act_in selects from.
  desc_t            desc[NUM_DESC];
  tail_t            tset;
  desc_t            dtab[NUM_TIERS][NUM_DESC];  // the table: the lane's own or the shared one
  tail_t            ttab[NUM_TIERS];
  desc_t            ld_a, ld_b;
  logic [1:0]       tsel_i;  // tier_i, tier 3 (which does not exist; a_tier_valid) read as 0 as the table read did
  logic             coef_we_q2;  // a write two cycles ago: its descriptor fields land at the next edge
  logic [COEF_ADDR_W-1:0] coef_raddr;
  logic [ACT_W-1:0] coef_rdata;
  logic             lane_idle, coef_we;  // a write lands only while the lane holds no element
  logic             coef_rdy;  // the coefficient memory holds its reset default (gpnae_coef_mem's reload is done)
  logic                   coef_we_q;
  logic [LOAD_ADDR_W-1:0] coef_addr_q;
  logic [31:0]            coef_data_q;
  // Per-element state, a half per group in flight.
  logic [DATA_WIDTH-1:0] in_buf[2][K];  // the captured words
  kind_t                 kind_buf[2][K];
  logic [K-1:0]          neg_buf[2], under_buf[2];
  logic [7:0]            n_buf[2][K];
  logic [23:0]           aux_buf[2][K];
  logic [ACT_W-1:0]      pol_buf[2][K];  // P from the MAC
  logic [ACT_W-1:0]      e_buf[2][K];  // fp32 K_EXP: E = P 2^-n, made as P lands (its subtract at the post issue was fp32's 1.08 ns iss_idx path)
  logic [DATA_WIDTH-1:0] res_buf[2][K];
  logic [K-1:0]          res_rdy[2];
  logic [1:0]            has_exp;  // per half: the group has a K_EXP element: a second post pass
  logic [SW:0] nl_h[2];  // per half: the group's last index
  logic [SW:0] ld_idx, rx_idx, iss_idx, emit_idx;
  logic [K-1:0] emit_oh;  // emit_idx one-hot: the emit's flags and words an AND-OR on it (emit_idx -> the K:1 selects -> res_data was the
                          // bf16 top's LANE, 0.996 ns at ee4faf2)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [SW:0] rx_idx_n;  // rx_idx as it loads this edge (its top bit only in a_rx_next)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]  n_rx;  // n_buf and under_buf at rx_idx, as registers (rx_idx -> the 16:1 selects -> exp_scale -> e_buf was fp32's 0.96 ns lane path)
  logic        under_rx;
  logic [7:0]  n_rx1;  // n_buf and under_buf at rx_idx + 1, and the pointers rx_idx + 1, + 2 as registers: the receive only picks
  logic        under_rx1;  // advance or hold at the last level (gstate -> rx_idx_n -> the 32:1 select -> n_rx was fp32's 1.008 ns at ee4faf2)
  logic [SW-1:0] rx1, rx2;
  logic [SW:0] pop_idx, grp_n;
  logic [SW:0] grp_last, n_last;  // grp_n - 1 and the back group's n_elems - 1 as registers (ld_idx + 1 == grp_n and idx == n_elems - 1
                                  // were on the ld_idx -> drain_cnt / emit_idx and n_elems -> iss_idx paths, 1.007 ns at ee4faf2)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [SW:0] rx_last;  // the read-out group's last index (the assertions')
  /* verilator lint_on UNUSEDSIGNAL */
  logic [3:0]  drain_cnt, bdrain;  // the front's (LDRAIN) and the back's (XWAIT)
  logic        rx_on;  // the MAC is reading a group out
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
  logic             mac_start, mac_res_valid, mac_done, mac_ldy, mac_drain, mac_busy_any;
  logic [ACT_W-1:0] mac_res;
  // The post stage.
  logic                  post_issue, post_pass2;
  logic                  pa_v, pb_v, pc_v;
  logic [SW-1:0]         pa_idx, pb_idx, pc_idx;
  logic [DATA_WIDTH-1:0] pa_data, pb_data, pc_data, byp_y;
  logic [SW-1:0]         pi;
  // bf16's fp32 tail: its elements, their results parked until emit; an element's tail index is {half, index}.
  logic [K-1:0]          tail_buf[2], trdy[2];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [K-1:0]          tail_pend[2];  // the elements waiting for the tail, not yet staged: the assertions' record (the FIFO picks)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DATA_WIDTH-1:0] tres_buf[2][K];
  logic                  tail_start, tail_done, tail_ready, tail_busy;
  logic [SW:0]           tail_idx, tail_next;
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
      .EARLY_START(EARLY_START),
      .GO_NEEDS_OUT(1'b0),  // the back holds a group's emit until K credits are there
      .MAX_SETS  (SET_MODE ? SET_MAX : 0)
  ) link (
      .clk_i       (clk_i),
      .rstn_i      (rstn_i),
      .in          (in),
      .out         (out),
      .fifo_pop_i  (fifo_pop),
      .fifo_count_i(fifo_count),
      .idle_i      (fstate == F_IDLE && coef_rdy && fs_ok),  // no group before the reset default is loaded
      .next_i      (fstate == F_NEXT && fs_ok),
      .flush_i     (flush_i),
      .res_put_i   (res_put),
      .res_data_i  (res_data),
      .cap_i       (cap_now),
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
                       .rdata_o(coef_rdata), .ready_o(coef_rdy));
  if (DESC_EXT) begin : G_DESC_EXT
    assign dtab = desc_tab_i;
    assign ttab = tail_tab_i;
  end else begin : G_DESC_OWN  // the table registers the bus itself, so its fields land as the shared table's do
    gpnae_desc_tab DTAB (.clk_i(clk_i), .rstn_i(rstn_i), .wr_i(coef_we), .waddr_i(coef_addr_i), .wdata_i(coef_data_i), .desc_o(dtab), .tail_o(ttab));
    /* verilator lint_off UNUSEDSIGNAL */
    desc_t unused_dtab_i[NUM_TIERS][NUM_DESC];
    tail_t unused_ttab_i[NUM_TIERS];
    /* verilator lint_on UNUSEDSIGNAL */
    assign unused_dtab_i = desc_tab_i;
    assign unused_ttab_i = tail_tab_i;
  end
  // A write taken at cycle t lands in the table's fields at edge t + 3 (bus, field decode, field), so no group starts (and copies its rows)
  // while one is on its way: fs_ok is low for the two cycles after coef_we.
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) coef_we_q2 <= 1'b0;
    else coef_we_q2 <= coef_we_q;
  assign tsel_i = (int'(tier_i) < NUM_TIERS) ? tier_i : 2'd0;
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      ld_a <= '0;
      ld_b <= '0;
    end else if ((fstate == F_IDLE || fstate == F_NEXT) && grp_go) begin
      ld_a <= dtab[tsel_i][(fn_c == 2'(FN_SELU)) ? D_SELU : (fn_c == 2'(FN_SIG)) ? D_SIGP : D_TANH];
      ld_b <= dtab[tsel_i][D_SIGN];
    end
  always_comb begin
    desc[D_SELU] = ld_a;
    desc[D_SIGP] = ld_a;
    desc[D_SIGN] = ld_b;
    desc[D_TANH] = ld_a;
  end
  if (sienna_fmt_pkg::HAS_FLOAT_TAIL) begin : G_TSET
    always_ff @(posedge clk_i or negedge rstn_i)
      if (!rstn_i) tset <= '0;
      else if ((fstate == F_IDLE || fstate == F_NEXT) && grp_go) tset <= ttab[tsel_i];
  end else begin : G_NO_TSET
    assign tset = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    tail_t unused_ttab[NUM_TIERS];
    /* verilator lint_on UNUSEDSIGNAL */
    assign unused_ttab = ttab;
  end

  assign cap_now = (fstate == F_CAP) && cap_v[CAP_LAG-1];


  // ── input stage: every non-bypass element as it is captured ──
  gpnae_act_in #(.IW(SW)) ACTIN (.clk_i(clk_i), .rstn_i(rstn_i), .valid_i(cap_now && !byp_h[cp]), .idx_i(ld_idx[SW-1:0]), .word_i(fifo_data_o),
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
      .ld_ready_o  (mac_ldy),
      .drain_o     (mac_drain),
      .res_valid_o (mac_res_valid),
      .res_data_o  (mac_res),
      .busy_o      (mac_busy_any),
      .done_o      (mac_done)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ── post stage ──
  // The issuing element's words, read a cycle early: rn_* is element iss_idx + 1, addressed from the iss_idx register alone, and the first
  // issue of a pass takes element 0's own registers (buf[0] needs no select, and is written by then even in a one-element group). The
  // K:1 selects off iss_idx in front of the post unit were the K = 32 lanes' limit at 3798aec (1.14-1.18); a prefetch whose index the
  // state decoded (pf_first ? 0 : iss_idx + 1), with a forward of P and E, was 4200cb3's (gstate -> q_e / q_pol, 1.08-1.16).
  logic             first_q;  // this cycle's issue is a pass's first: element 0
  logic             b_go_post;  // the back takes a MAC group to its post pass this cycle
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
    first_q <= b_go_post || (bstate == B_XWAIT && bdrain == 4'(AL + 1));
    rn_kind <= kind_buf[bp][SW'(iss_idx + 1)];
    rn_neg  <= neg_buf[bp][SW'(iss_idx + 1)];
    rn_in   <= in_buf[bp][SW'(iss_idx + 1)];
    rn_aux  <= aux_buf[bp][SW'(iss_idx + 1)];
    rn_pol  <= pol_buf[bp][SW'(iss_idx + 1)];
    rn_e    <= e_buf[bp][SW'(iss_idx + 1)];
  end
  assign q_kind = first_q ? kind_buf[bp][0] : rn_kind;
  assign q_neg  = first_q ? neg_buf[bp][0] : rn_neg;
  assign q_in   = first_q ? in_buf[bp][0] : rn_in;
  assign q_aux  = first_q ? aux_buf[bp][0] : rn_aux;
  assign q_pol  = first_q ? pol_buf[bp][0] : rn_pol;
  assign q_e    = !EXP_PASS ? '0 : first_q ? e_buf[bp][0] : rn_e;  // read only by the second pass
  assign pi         = iss_idx[SW-1:0];
  assign post_issue = (bstate == B_POST);
  assign post_pass2 = EXP_PASS && (bstate == B_POST2) && (q_kind == K_EXP);
  gpnae_post #(.IW(SW), .K(K)) POSTS (.clk_i(clk_i), .rstn_i(rstn_i), .issue_i(post_issue), .pass2_i(post_pass2), .idx_i(pi),
                                      .kind_i(q_kind), .neg_i(q_neg), .fn_i(fn_b), .x_i(q_in), .aux_i(q_aux),
                                      .p_i(q_pol), .e_i(q_e), .par_i(par_b), .byp_x_i(fifo_data_o),
                                      .byp_next_i(fifo_next),
                                      .byp_relu_i(relu_b), .byp_y_o(byp_y), .a_v_o(pa_v), .a_idx_o(pa_idx), .a_data_o(pa_data),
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
  // Two groups are in flight (one per half), each with up to K tail elements: the queue holds 2 K (with K, the overlapped lane's
  // second group overflowed it, the fill count's one-hot shifted out and the queue lost its elements: GPNAE bf16 fault-load, a_tail_fifo).
  localparam int TQD = 2 * K;
  logic [SW:0]           tfq_idx[TQD];
  logic [DATA_WIDTH-1:0] tfq_word[TQD];
  logic [TQD:0]          tf_oh;  // one-hot of the queue's fill count
  logic                  tf_push;
  logic                  tq_v, tq1_v, tail_take;
  /* verilator lint_off UNUSEDSIGNAL */  // the tail's inputs: unread without it, and its |x| drops the sign
  logic [SW:0]           tq_idx;
  logic [DATA_WIDTH-1:0] tq_word;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SW:0]           tq1_idx;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                  tl_old;  // the half whose tail elements were pushed first among those pending (the older group's; the assertions')
  /* verilator lint_on UNUSEDSIGNAL */
  assign tl_old = oq_p0;
  logic [DATA_WIDTH-1:0] tq1_word;
  assign tf_push    = TAIL && ai_v && ai_kind == K_TAIL;
  assign tail_next  = tfq_idx[0];
  assign tail_start = tq_v && tail_ready;
  assign tail_take  = TAIL && !tf_oh[0] && !tq1_v;

  // The front starts a group into the free half: a MAC group once the MAC's loading bank is free; a ReLU or linear group (no MAC, results
  // at capture) only with the lane empty, so the back takes groups in start order; a group of another tier only with the bf16 tail idle
  // (it holds its tier's set while busy).
  assign fs_ok = !busy[fp] && (byp_c ? (busy == '0 && !rx_on && !mac_busy_any) : mac_ldy) && !coef_we_q && !coef_we_q2 &&
                 (!TAIL || tier_i == tier_q || (!tail_busy && !tq_v && tf_oh[0]));
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      tq_v  <= 1'b0;
      tq1_v <= 1'b0;
      tf_oh <= (TQD + 1)'(1);
    end else begin
      tq_v  <= (tq_v && !tail_start) || tq1_v || tail_take;
      tq1_v <= (tq1_v && !tail_start) || (tq_v && !tail_start && tail_take);
      if (tf_push && !tail_take) tf_oh <= tf_oh << 1;
      else if (!tf_push && tail_take) tf_oh <= tf_oh >> 1;
    end
  always_ff @(posedge clk_i) begin  // no reset: read only below the fill count / with tq_v
    ai_wd[0] <= fifo_data_o;
    for (int d = 1; d < ACT_IN_LAT; d++) ai_wd[d] <= ai_wd[d-1];
    for (int e = 0; e < TQD; e++)
      if (tf_push && (tail_take ? tf_oh[e+1] : tf_oh[e])) begin
        tfq_idx[e]  <= {cp, ai_idx};
        tfq_word[e] <= ai_wd[ACT_IN_LAT-1];
      end else if (tail_take && e < TQD - 1) begin
        tfq_idx[e]  <= tfq_idx[(e < TQD - 1) ? e + 1 : e];
        tfq_word[e] <= tfq_word[(e < TQD - 1) ? e + 1 : e];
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
  logic [2*K-1:0] pend_oh, hd_oh;  // {half 1, half 0}
  logic [SW+1:0]  tf_cnt, pend_cnt;
  always_comb begin
    tf_cnt = '0;
    for (int ts = 0; ts <= TQD; ts++) if (tf_oh[ts]) tf_cnt = (SW + 2)'(ts);
  end
  always_comb begin
    pend_oh  = '0;
    hd_oh    = '0;
    pend_cnt = '0;
    // The pending elements of the older half first: the queue holds them in push order (one half's group is captured before the other's).
    for (int ts = 2 * K - 1; ts >= 0; ts--) if (tail_pend[(ts / K) ^ int'(tl_old)][ts % K]) pend_oh = '0 | ((2 * K)'(1) << ts);
    for (int ts = 0; ts < 2 * K; ts++) begin
      hd_oh[ts] = (tfq_idx[0] == {1'(ts / K) ^ tl_old, SW'(ts % K)});
      pend_cnt  = pend_cnt + (SW + 2)'(tail_pend[ts / K][ts % K]);
    end
  end
  a_tail_fifo: assert property (@(posedge clk_i) disable iff (!rstn_i)
      tf_cnt == pend_cnt && $onehot(tf_oh) && (tf_oh[0] || pend_oh == hd_oh))
    else $error("gpnae: a_tail_fifo: %0d in the queue (head %0d) against %0d pending (%h %h)", tf_cnt, tfq_idx[0], pend_cnt, tail_pend[1], tail_pend[0]);
  a_tail_word: assert property (@(posedge clk_i) disable iff (!rstn_i) tf_push |-> ai_wd[ACT_IN_LAT-1] == in_buf[cp][ai_idx])
    else $error("gpnae: a_tail_word: the word beside act_in is not element %0d's captured word", ai_idx);
`endif

  if (TAIL) begin : G_TAIL
    logic [31:0] tail_res32;
    if (DATA_WIDTH != 16) begin : G_BAD_W
      $fatal(1, "gpnae: the fp32 tail narrows to bf16, not %0d bits", DATA_WIDTH);
    end
    gpnae_tail #(.CONTEXTS(TAIL_CONTEXTS), .IW(SW + 1)) TAILU (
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
        tail_done |-> (tail_buf[tail_idx[SW]][tail_idx[SW-1:0]] && !tail_pend[tail_idx[SW]][tail_idx[SW-1:0]] && !trdy[tail_idx[SW]][tail_idx[SW-1:0]]
                       && TAILU.x_out == {1'b0, in_buf[tail_idx[SW]][tail_idx[SW-1:0]][DATA_WIDTH-2:0], {(32 - DATA_WIDTH) {1'b0}}}))
      else $error("gpnae: a_tail_pair: tail result for element %0d (x %h) came from x %h, or it is not waiting for one", tail_idx,
                  in_buf[tail_idx[SW]][tail_idx[SW-1:0]], TAILU.x_out);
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

  // The read-out: the MAC's results of the group in its queue's head, one a cycle into that half. rx_idx's next value, as the state
  // register below loads it (a_rx_next checks the two agree), and the n / under entries at rx_idx and the two after it as registers:
  // the receive only picks advance or hold at the last level (gstate -> rx_idx_n -> the 32:1 select -> n_rx was fp32's 1.008 ns at
  // ee4faf2). The read-out starts two cycles after the MAC's drain_o, long after act_in wrote the group's entries, so nothing forwards.
  // The read-out restarts the cycle after the MAC's drain_o: the group before puts its last result (and done) by then, into its own half.
  logic rx_rst, rx_adv, drain_q;
  logic rx_h;  // the half the reset reads: the MAC queue's head
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) drain_q <= 1'b0;
    else drain_q <= mac_drain;
  assign rx_h   = mq_p0;
  assign rx_rst = drain_q;
  assign rx_adv = mac_res_valid;
  always_comb begin
    rx_idx_n = rx_idx;
    if (rx_adv) rx_idx_n = rx_idx + 1;
    if (rx_rst) rx_idx_n = '0;  // with the group before's last result: the reset wins
  end
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      {n_rx, under_rx, n_rx1, under_rx1} <= '0;
      rx1 <= SW'(1);
      rx2 <= SW'(2);
    end else begin
      {n_rx, under_rx}   <= rx_rst ? {n_buf[rx_h][0], under_buf[rx_h][0]} : rx_adv ? {n_rx1, under_rx1} : {n_rx, under_rx};
      {n_rx1, under_rx1} <= rx_rst ? {n_buf[rx_h][SW'(1)], under_buf[rx_h][SW'(1)]} : rx_adv ? {n_buf[rp][rx2], under_buf[rp][rx2]} : {n_rx1, under_rx1};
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
      mac_res_valid |-> (n_rx == n_buf[rp][rx_idx[SW-1:0]] && under_rx == under_buf[rp][rx_idx[SW-1:0]]))
    else $error("gpnae: a_rx_entry: n_rx/under_rx %h/%b differ from half %0d's %h/%b at rx_idx %0d", n_rx, under_rx, rp,
                n_buf[rp][rx_idx[SW-1:0]], under_buf[rp][rx_idx[SW-1:0]], rx_idx);
  // The lookahead: the pointers are rx_idx + 1 and + 2 always, and n_rx1 / under_rx1 entry rx_idx + 1 while that element is in the group.
  // === in the entry compare: before act_in writes entry 1 of a reset buffer, the lookahead copies its X, and the mirror holds with X == X (4-state).
  // The expected pointers as sized wires: xsim misreads SW'(rx_idx + 1) inside the property (it fired on rx1 == 1 at rx_idx 32).
  logic [SW-1:0] rx_p1, rx_p2;
  logic          rx_past;  // rx_idx + 1 is past the group
  assign rx_p1   = rx_idx[SW-1:0] + 1'b1;
  assign rx_p2   = rx_idx[SW-1:0] + SW'(2);
  assign rx_past = ({1'b0, rx_idx} + 1'b1) > {1'b0, rx_last};
  a_rx_ahead: assert property (@(posedge clk_i) disable iff (!rstn_i)
      rx1 == rx_p1 && rx2 == rx_p2
      && (!rx_on || rx_past || (n_rx1 === n_buf[rp][rx1] && under_rx1 === under_buf[rp][rx1])))
    else $error("gpnae: a_rx_ahead: rx1/rx2 %0d/%0d or n_rx1/under_rx1 %h/%b off at rx_idx %0d", rx1, rx2, n_rx1, under_rx1, rx_idx);
  // The group's last indices as registers.
  a_emit_oh: assert property (@(posedge clk_i) disable iff (!rstn_i) bstate == B_EMIT |-> emit_oh == (K'(1) << emit_idx[SW-1:0]))
    else $error("gpnae: a_emit_oh: emit_oh %h is not emit_idx %0d", emit_oh, emit_idx);
  a_tail_stage: assert property (@(posedge clk_i) disable iff (!rstn_i) tq_v |-> (tail_buf[tq_idx[SW]][tq_idx[SW-1:0]] && !tail_pend[tq_idx[SW]][tq_idx[SW-1:0]]
                                                                                    && !trdy[tq_idx[SW]][tq_idx[SW-1:0]] && tq_word == in_buf[tq_idx[SW]][tq_idx[SW-1:0]]))
    else $error("gpnae: a_tail_stage: the staged tail element %0d is not one waiting for the tail, or its word moved", tq_idx);
  // The stage's second entry: only behind a front, waiting for the tail, after the front in index order, its word in place.
  a_tail_stage1: assert property (@(posedge clk_i) disable iff (!rstn_i) tq1_v |-> (tq_v && (tq1_idx[SW] != tq_idx[SW] || tq1_idx > tq_idx)
                                                                                       && tail_buf[tq1_idx[SW]][tq1_idx[SW-1:0]] && !tail_pend[tq1_idx[SW]][tq1_idx[SW-1:0]]
                                                                                       && !trdy[tq1_idx[SW]][tq1_idx[SW-1:0]] && tq1_word == in_buf[tq1_idx[SW]][tq1_idx[SW-1:0]]))
    else $error("gpnae: a_tail_stage1: the stage's second entry %0d (front %0d, %b) is not one waiting behind it, or its word moved",
                tq1_idx, tq_idx, tq_v);
  a_last_regs: assert property (@(posedge clk_i) disable iff (!rstn_i)
      grp_last == grp_n - 1'b1 && (bstate == B_IDLE || n_last == nl_h[bp]))
    else $error("gpnae: a_last_regs: grp_last %0d (grp_n %0d) or n_last %0d (half %0d's %0d) off", grp_last, grp_n, n_last, bp, nl_h[bp]);
  // The halves: two groups at most, the MAC's queue and the back's order only hold halves in flight, the read-out writes a held half.
  a_halves: assert property (@(posedge clk_i) disable iff (!rstn_i)
      (!oq_v0 || busy[oq_p0]) && (!oq_v1 || (busy[oq_p1] && oq_p1 != oq_p0)) && (!mq_v0 || busy[mq_p0]) && (!rx_on || busy[rp])
      && (!(bstate != B_IDLE) || busy[bp]) && (!oq_v1 || oq_v0) && (!mq_v1 || mq_v0))
    else $error("gpnae: a_halves: the group queues name a free half (busy %b, order %b%b/%0d%0d, MAC %b%b/%0d%0d)", busy, oq_v0, oq_v1,
                oq_p0, oq_p1, mq_v0, mq_v1, mq_p0, mq_p1);
`endif

  // The emitting element's flags and words, an AND-OR on emit_oh.
  logic                  e_tail, e_trdy, e_rdy;
  logic [DATA_WIDTH-1:0] e_tres, e_res;
  always_comb begin
    e_tail = TAIL && |(emit_oh & tail_buf[bp]);
    e_trdy = |(emit_oh & trdy[bp]);
    e_rdy  = |(emit_oh & res_rdy[bp]);
    e_tres = '0;
    e_res  = '0;
    for (int e = 0; e < K; e++) begin
      e_tres |= {DATA_WIDTH{emit_oh[e]}} & tres_buf[bp][e];
      e_res  |= {DATA_WIDTH{emit_oh[e]}} & res_buf[bp][e];
    end
  end

  // The back takes the oldest group once its results are complete (and, to emit, once K output credits are held: no put waits mid-group).
  // A group's results complete as the MAC's read-out ends (mac_done, half rp) or as a bypass group's last word is captured (half cp); the
  // back takes it on that pulse, as the one-group lane went to its post or emit, so a lone group's cycles are unchanged.
  logic b_take, c_byp;
  assign c_byp     = cap_now && byp_h[cp] && (ld_idx == grp_last);
  assign b_take    = (bstate == B_IDLE) && oq_v0 && (rdy[oq_p0] || (mac_done && rp == oq_p0) || (c_byp && cp == oq_p0)) &&
                     (int'(out_cnt) >= K + int'(res_put));  // a put now spends its credit
  assign b_go_post = b_take && !byp_h[oq_p0];

  always_ff @(posedge clk_i or negedge rstn_i) begin
    if (!rstn_i) begin
      fstate     <= F_IDLE;
      bstate     <= B_IDLE;
      fp         <= 1'b0;
      cp         <= 1'b0;
      busy       <= '0;
      rdy        <= '0;
      {mq_v0, mq_v1, mq_p0, mq_p1} <= '0;
      {oq_v0, oq_v1, oq_p0, oq_p1} <= '0;
      rp         <= 1'b0;
      bp         <= 1'b0;
      rx_on      <= 1'b0;
      rx_last    <= '0;
      n_last     <= '1;
      grp_last   <= '1;
      ld_idx     <= '0;
      rx_idx     <= '0;
      iss_idx    <= '0;
      emit_idx   <= '0;
      emit_oh    <= K'(1);
      pop_idx    <= '0;
      grp_n      <= '0;
      cap_v      <= '0;
      drain_cnt  <= '0;
      bdrain     <= '0;
      mac_start  <= 1'b0;
      fifo_rd_en <= 1'b0;
      res_put    <= 1'b0;
      res_data   <= '0;
      res_rdy    <= '{default: '0};
      tail_buf   <= '{default: '0};
      tail_pend  <= '{default: '0};
      trdy       <= '{default: '0};
      has_exp    <= '0;
      fn_q       <= '0;
      tier_q     <= '0;
      par_q      <= '0;
      fn_h       <= '{default: '0};
      par_h      <= '{default: '0};
      byp_h      <= '0;
      relu_h     <= '0;
      nl_h       <= '{default: '0};
      fn_b       <= '0;
      par_b      <= '0;
      relu_b     <= 1'b0;
    end else begin
      mac_start  <= 1'b0;
      fifo_rd_en <= 1'b0;
      res_put    <= 1'b0;

      // Post results land in the back's half out of order; emit takes them in order.
      if (pa_v) res_rdy[bp][pa_idx] <= 1'b1;
      if (pb_v) res_rdy[bp][pb_idx] <= 1'b1;
      if (pc_v) res_rdy[bp][pc_idx] <= 1'b1;

      // Classified elements (the front's group): tail elements wait for a context; an exp element asks for the second pass.
      if (ai_v) begin
        if (TAIL && ai_kind == K_TAIL) begin
          tail_buf[cp][ai_idx]  <= 1'b1;
          tail_pend[cp][ai_idx] <= 1'b1;
        end
        if (EXP_PASS && ai_kind == K_EXP) has_exp[cp] <= 1'b1;
      end
      if (tail_take) tail_pend[tail_next[SW]][tail_next[SW-1:0]] <= 1'b0;  // into the stage
      if (tail_done) trdy[tail_idx[SW]][tail_idx[SW-1:0]] <= 1'b1;

      // ── the front ──
      if ((fstate == F_IDLE || fstate == F_NEXT) && grp_go) begin
        // A group starts into half fp. The FIFO reports its own occupancy, so the whole group is popped back to back; in set mode it
        // takes whole sets.
        ld_idx   <= '0;
        pop_idx  <= '0;
        cap_v    <= '0;
        grp_n    <= SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0];
        grp_last <= (SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0]) - 1'b1;
        fn_q     <= fn_c;
        tier_q   <= tier_i;
        par_q    <= par_i;
        fn_h[fp]   <= fn_c;
        par_h[fp]  <= par_i;
        byp_h[fp]  <= byp_c;
        relu_h[fp] <= relu_c;
        res_rdy[fp] <= '0;
        rdy[fp]    <= 1'b0;
        busy[fp]   <= 1'b1;
        has_exp[fp] <= 1'b0;
        cp         <= fp;
        fp         <= !fp;
        if (byp_c) begin  // the lane is empty: the back's words serve the bypass at capture (post's byp_y), and it emits from this half
          fn_b   <= fn_c;
          par_b  <= par_i;
          relu_b <= relu_c;
        end
        fstate   <= F_CAP;
      end else begin
        case (fstate)
          F_IDLE: begin
            ld_idx  <= '0;
            pop_idx <= '0;
          end
          // One pop per cycle; captures trail by CAP_LAG; each non-bypass capture enters the input stage.
          F_CAP: begin
            if (pop_idx < grp_n) begin
              fifo_rd_en <= 1'b1;
              pop_idx    <= pop_idx + 1;
            end
            cap_v <= {cap_v[CAP_LAG-2:0], (pop_idx < grp_n)};
            if (cap_v[CAP_LAG-1]) begin
              tail_buf[cp][ld_idx[SW-1:0]]  <= 1'b0;
              tail_pend[cp][ld_idx[SW-1:0]] <= 1'b0;
              trdy[cp][ld_idx[SW-1:0]]      <= 1'b0;
              ld_idx                        <= ld_idx + 1;
              if (byp_h[cp]) res_rdy[cp][ld_idx[SW-1:0]] <= 1'b1;  // ReLU and linear are ready at capture
              if (ld_idx == grp_last) begin
                nl_h[cp]  <= grp_last;
                drain_cnt <= '0;
                if (byp_h[cp]) begin
                  rdy[cp] <= 1'b1;
                  fstate  <= F_NEXT;
                end else fstate <= F_LDRAIN;
              end
            end
          end
          // The last element reaches the MAC ACT_IN_LAT cycles after its capture; the start rides with that load (held by the MAC while
          // the group before runs). The group joins the MAC's queue for its read-out.
          F_LDRAIN: begin
            if (drain_cnt == 4'(ACT_IN_LAT - 2)) begin
              mac_start <= 1'b1;
              fstate    <= F_NEXT;
            end else drain_cnt <= drain_cnt + 1;
          end
          // Waits here while the next group cannot start (no half or MAC bank free, or no output credits in the old flow).
          F_NEXT: begin
            ld_idx  <= '0;
            pop_idx <= '0;
            cap_v   <= '0;
            grp_n   <= SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0];
            grp_last <= (SET_MODE ? grp_words[SW:0] : (fifo_count > K[ADDR_LINES:0]) ? K[SW:0] : fifo_count[SW:0]) - 1'b1;
            if (SET_MODE ? !grp_go : (fifo_count == '0)) fstate <= F_IDLE;  // set mode: F_IDLE starts a group alike
          end
          default: fstate <= F_IDLE;
        endcase
      end

      // ── the queues: every group in start order (for the back), the MAC's in start order (for the read-out) ──
      begin : QUEUES
        logic f_go, m_go, b_done, r_go;
        f_go   = (fstate == F_IDLE || fstate == F_NEXT) && grp_go;
        m_go   = (fstate == F_LDRAIN) && (drain_cnt == 4'(ACT_IN_LAT - 2));
        r_go   = rx_rst;
        b_done = (bstate == B_EMIT) && (e_tail ? e_trdy : e_rdy) && (emit_idx == n_last);
        // The order queue: push at the front's start, pop when the back puts the group's last result.
        if (b_done) begin
          oq_v0 <= oq_v1 || f_go;
          oq_p0 <= oq_v1 ? oq_p1 : fp;
          oq_v1 <= oq_v1 && f_go;
          oq_p1 <= fp;
        end else if (f_go) begin
          if (!oq_v0) begin
            oq_v0 <= 1'b1;
            oq_p0 <= fp;
          end else begin
            oq_v1 <= 1'b1;
            oq_p1 <= fp;
          end
        end
        // The MAC queue: push at the start, pop as its read-out begins (drain_o).
        if (r_go) begin
          mq_v0 <= mq_v1 || m_go;
          mq_p0 <= mq_v1 ? mq_p1 : cp;
          mq_v1 <= mq_v1 && m_go;
          mq_p1 <= cp;
        end else if (m_go) begin
          if (!mq_v0) begin
            mq_v0 <= 1'b1;
            mq_p0 <= cp;
          end else begin
            mq_v1 <= 1'b1;
            mq_p1 <= cp;
          end
        end
      end

      // ── the read-out: the MAC's results of its oldest group into that half (the group before's done may come in the same cycle) ──
      if (mac_done) begin
        rx_on   <= 1'b0;
        rdy[rp] <= 1'b1;
      end
      if (rx_rst) begin
        rp      <= mq_p0;
        rx_on   <= 1'b1;
        rx_idx  <= '0;
        rx_last <= nl_h[mq_p0];
      end else if (mac_res_valid) rx_idx <= rx_idx + 1;

      // ── the back ──
      case (bstate)
        B_IDLE: begin
          if (b_take) begin
            bp       <= oq_p0;
            n_last   <= (c_byp && cp == oq_p0) ? grp_last : nl_h[oq_p0];  // a bypass group taken on its last capture: nl_h lands this edge
            iss_idx  <= '0;
            bdrain   <= '0;
            emit_idx <= '0;
            emit_oh  <= K'(1);
            fn_b     <= fn_h[oq_p0];
            par_b    <= par_h[oq_p0];
            relu_b   <= relu_h[oq_p0];
            bstate   <= byp_h[oq_p0] ? B_EMIT : B_POST;
          end
        end
        // One post issue per cycle; results land in res_buf out of order.
        B_POST: begin
          if (iss_idx == n_last) begin  // idx + 1 == n_elems ahead of gstate and emit_idx was fp32's 1.08 ns; n_elems - 1 too, at ee4faf2
            iss_idx <= '0;
            bdrain  <= '0;
            bstate  <= (EXP_PASS && has_exp[bp]) ? B_XWAIT : B_EMIT;
          end else iss_idx <= iss_idx + 1;
        end
        // fp32: the first pass's 1 - E is back before the second pass reads it.
        B_XWAIT: begin
          if (bdrain == 4'(AL + 1)) bstate <= B_POST2;
          else bdrain <= bdrain + 1;
        end
        B_POST2: begin
          if (iss_idx == n_last) bstate <= B_EMIT;
          else iss_idx <= iss_idx + 1;
        end
        // Retire in index order, one put per element in sequence; the last frees the half.
        B_EMIT: begin
          if (e_tail ? e_trdy : e_rdy) begin
            res_data <= e_tail ? e_tres : e_res;
            res_put  <= 1'b1;
            if (emit_idx == n_last) begin
              busy[bp] <= 1'b0;
              rdy[bp]  <= 1'b0;
              bstate   <= B_IDLE;
            end else begin
              emit_idx <= emit_idx + 1;
              emit_oh  <= {emit_oh[K-2:0], emit_oh[K-1]};
            end
          end
        end
        default: bstate <= B_IDLE;
      endcase
    end
  end

  // Data: buffers loaded beside the control above and never reset (D-8).
  always_ff @(posedge clk_i) begin
    if (cap_now) begin
      in_buf[cp][ld_idx[SW-1:0]] <= fifo_data_o;
      if (byp_h[cp]) res_buf[cp][ld_idx[SW-1:0]] <= byp_y;
    end
    if (ai_v) begin
      kind_buf[cp][ai_idx]  <= ai_kind;
      neg_buf[cp][ai_idx]   <= ai_neg;
      under_buf[cp][ai_idx] <= ai_under;
      n_buf[cp][ai_idx]     <= ai_n;
      aux_buf[cp][ai_idx]   <= ai_aux;
    end
    if (mac_res_valid) begin
      pol_buf[rp][rx_idx[SW-1:0]] <= mac_res;
      e_buf[rp][rx_idx[SW-1:0]]   <= exp_scale(mac_res, n_rx, under_rx);  // n and under were written at capture
    end
    if (pa_v) res_buf[bp][pa_idx] <= pa_data;
    if (pb_v) res_buf[bp][pb_idx] <= pb_data;
    if (pc_v) res_buf[bp][pc_idx] <= pc_data;
    if (tail_done) tres_buf[tail_idx[SW]][tail_idx[SW-1:0]] <= tail_res;
  end

  // The load interlock: a group in flight reads the memory every cycle, so a write lands only while the lane holds no element.
  assign lane_idle = (fstate == F_IDLE) && (busy == '0) && (fifo_count == '0) && !tail_busy && !tq_v && coef_rdy;  // tq1_v only with tq_v; no write
  // reaches the memory while its reset reload runs
  assign coef_we   = coef_wr_i && lane_idle;  // decided now, written at the next edge
  assign idle_o    = lane_idle;

`ifndef SYNTHESIS
  // The post prefetch: every issue, either pass, carries the issuing element's own words.
  a_post_prefetch: assert property (@(posedge clk_i) disable iff (!rstn_i) (bstate == B_POST || bstate == B_POST2) |->
      q_kind == kind_buf[bp][pi] && q_neg == neg_buf[bp][pi] && q_in == in_buf[bp][pi] && q_aux == aux_buf[bp][pi] && q_pol == pol_buf[bp][pi] && (!EXP_PASS || q_e == e_buf[bp][pi]))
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
    else start_seen <= (fstate == F_IDLE || fstate == F_NEXT) && grp_go;
  // The kinds the gating above ignores never occur in a format that does not build their path.
  a_kind_format: assert property (@(posedge clk_i) disable iff (!rstn_i) ai_v |-> ((TAIL || ai_kind != K_TAIL) && (EXP_PASS || ai_kind != K_EXP)))
    else $error("gpnae: a_kind_format: element %0d has kind %0d, whose path this build does not have", $sampled(ai_idx), $sampled(ai_kind));
  // C14: a group's copies are its table's rows for as long as it is in flight (a write reaches the table only while the lane is idle, and
  // no group starts before a taken write has landed).
  a_desc_copy: assert property (@(posedge clk_i) disable iff (!rstn_i) (busy != '0) |->
      (ld_a == dtab[int'(tier_q) < NUM_TIERS ? tier_q : 2'd0][(fn_q == 2'(FN_SELU)) ? D_SELU : (fn_q == 2'(FN_SIG)) ? D_SIGP : D_TANH])
      && (ld_b == dtab[int'(tier_q) < NUM_TIERS ? tier_q : 2'd0][D_SIGN])
      && (!TAIL || tset == ttab[int'(tier_q) < NUM_TIERS ? tier_q : 2'd0]))
    else $error("gpnae: a_desc_copy: the group's descriptor or tail copy differs from its table's tier %0d", tier_q);
  a_tier_valid: assert property (@(posedge clk_i) disable iff (!rstn_i) start_seen |-> (int'(tier_q) < NUM_TIERS))
    else $error("gpnae: a_tier_valid: tier %0d does not exist (0 to %0d)", tier_q, NUM_TIERS - 1);
`endif
endmodule
