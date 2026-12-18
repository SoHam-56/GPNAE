`timescale 1ns / 100ps

// The descriptor and tail-set table (C14): per tier the four descriptors and the float tail's set, host-writable through the same load
// path as the coefficient words, reset to the default. Every lane takes the same writes, so one table serves a group of lanes (the
// pipeline's DESC_SHARE, a lane's own table when it stands alone): each lane copies the two descriptors and the tail set its group uses
// as the group starts, so the per-lane cost no longer grows with tiers x functions. The write is registered twice as the lane's word
// write is (the bus at the table, then each field's own address match: waddr - A_DESC then its decode was bf16's 1.17 ns path into the
// bounds), so a field lands on the third edge after wr_i: gpnae starts no group until then (dw_q / dw_q2).
module gpnae_desc_tab
  import gpnae_pkg::*;
  import gpnae_coef_def_pkg::*;
(
    input logic clk_i,
    input logic rstn_i,

    input logic                   wr_i,  // a taken load-path write (every lane of the group idle)
    input logic [LOAD_ADDR_W-1:0] waddr_i,
    input logic [           31:0] wdata_i,

    output desc_t desc_o[NUM_TIERS][NUM_DESC],  // every tier's descriptors
    output tail_t tail_o[NUM_TIERS]             // every tier's tail set (zeros without the float tail)
);
  localparam int N_DESC_F = NUM_TIERS * NUM_DESC * DESC_STRIDE;
  logic                   wr_q;  // the write at the table
  logic [LOAD_ADDR_W-1:0] wa_q;
  logic [31:0]            wd_q, wd_q2;
  logic [N_DESC_F-1:0]    we_field;  // each field's write, decoded and registered
  logic                   we_tail;
  logic [1:0]             we_t;
  logic [2:0]             we_tj;
  desc_t                  desc[NUM_TIERS][NUM_DESC];

  if ($bits(DEF_FIELDS) != N_FIELDS * 32) begin : G_BAD_DEFAULT
    $fatal(1, "gpnae_desc_tab: the default fields are %0d bits, the layout needs %0d", $bits(DEF_FIELDS), N_FIELDS * 32);
  end

  // The descriptors and tail sets the default's field words decode to, through the load path's own decode.
  function automatic desc_t def_desc(input int t, input int d);
    desc_t r = '0;
    for (int j = 0; j < DESC_STRIDE; j++) r = desc_field(r, j, DEF_FIELDS[((t * NUM_DESC + d) * DESC_STRIDE + j)*32+:32]);
    return r;
  endfunction
  function automatic tail_t def_tail(input int t);
    tail_t r = '0;
    for (int j = 0; j < TAIL_STRIDE; j++) r = tail_field(r, j, DEF_FIELDS[(A_TAIL - A_DESC + t * TAIL_STRIDE + j)*32+:32]);
    return r;
  endfunction

  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) {wr_q, we_field, we_tail} <= '0;
    else begin
      wr_q <= wr_i;
      for (int f = 0; f < N_DESC_F; f++) we_field[f] <= wr_q && (wa_q == LOAD_ADDR_W'(A_DESC + f));
      we_tail <= wr_q && (int'(wa_q) >= A_TAIL) && (int'(wa_q) < A_TAIL + NUM_TIERS * TAIL_STRIDE);
    end
  always_ff @(posedge clk_i) begin  // no reset: read only with the enables
    wa_q  <= waddr_i;
    wd_q  <= wdata_i;
    wd_q2 <= wd_q;
    we_t  <= 2'((int'(wa_q) - A_TAIL) / TAIL_STRIDE);
    we_tj <= 3'((int'(wa_q) - A_TAIL) % TAIL_STRIDE);
  end

  always_ff @(posedge clk_i or negedge rstn_i) begin
    if (!rstn_i) begin
      /* verilator lint_off UNUSEDLOOP */
      for (int t = 0; t < NUM_TIERS; t++) for (int d = 0; d < NUM_DESC; d++) desc[t][d] <= def_desc(t, d);
      /* verilator lint_on UNUSEDLOOP */
    end else begin
      for (int t = 0; t < NUM_TIERS; t++)
        for (int d = 0; d < NUM_DESC; d++)
          for (int j = 0; j < DESC_STRIDE; j++)
            if (we_field[(t * NUM_DESC + d) * DESC_STRIDE + j]) desc[t][d] <= desc_field(desc[t][d], j, wd_q2);
    end
  end
  assign desc_o = desc;

  if (sienna_fmt_pkg::HAS_FLOAT_TAIL) begin : G_TAIL
    tail_t tail[NUM_TIERS];
    always_ff @(posedge clk_i or negedge rstn_i)
      if (!rstn_i) for (int t = 0; t < NUM_TIERS; t++) tail[t] <= def_tail(t);
      else if (we_tail) tail[we_t] <= tail_field(tail[we_t], int'(we_tj), wd_q2);
    assign tail_o = tail;
  end else begin : G_NO_TAIL
    always_comb for (int t = 0; t < NUM_TIERS; t++) tail_o[t] = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_tail;
    assign unused_tail = we_tail ^ ^we_t ^ ^we_tj;
    /* verilator lint_on UNUSEDSIGNAL */
  end
endmodule
