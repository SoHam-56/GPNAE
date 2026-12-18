`timescale 1ns / 100ps

// The lane's coefficient memory, host-writable: COEF_WORDS coefficient words, per tier four descriptors (piece bounds, base, degree and
// the rest as data), and in builds with the float tail its fp32 sets. Reset loads the build-time default below, the format's, fitted by
// fit_poly_coeffs.py. The coefficient words are a one-write, one-read memory (FPGA RAM or an SRAM macro: a RAM's contents have no reset), so
// after reset a sequencer writes the default into them, a word a cycle, COEF_WORDS cycles; ready_o is low until it is done, and the lane
// starts no group and takes no host write before that. The descriptors and tail sets are in gpnae_desc_tab (below), shared by lanes (C14). A write takes 32 bits at a 9-bit word address (gpnae_pkg's map); the barrel MAC reads one word a cycle over two
// registered stages (COEF_READ_LATENCY: the row within each bank, then the bank; one 128:1 mux of a word was the float lanes' worst
// path); the descriptors and tail set of the selected tier are combinational. A write lands a cycle after it is presented: its address
// is decoded into registered one-hot enables first (waddr -> every word's and field's compare -> their enables was LN_COEF, 130838
// failing endpoints and 0.925 ns in the bf16 top at ee4faf2).
module gpnae_coef_mem
  import gpnae_pkg::*;
(
    input logic clk_i,
    input logic rstn_i,

    input logic                   wr_i,  // the load path: one word per cycle
    input logic [LOAD_ADDR_W-1:0] waddr_i,
    input logic [           31:0] wdata_i,

    input  logic [COEF_ADDR_W-1:0] raddr_i,
    output logic [      ACT_W-1:0] rdata_o,  // the word at raddr_i, COEF_READ_LATENCY cycles later

    output logic       ready_o             // the reset default is in the words: reads and host writes may start
);
  import gpnae_coef_def_pkg::*;


  // The tables.
  logic [ACT_W-1:0] words[COEF_WORDS];
  logic             w_coef;
  // The read: stage 1 the memory's registered word, stage 2 a register after it (COEF_READ_LATENCY 2, as the banked read had).
  logic [ACT_W-1:0] r1_word;
  // The one write port: the reset reload's words, or the host's registered word write.
  logic                   rl_busy;  // the reset default is still being written
  logic [COEF_ADDR_W-1:0] rl_idx;   // the word it writes this cycle
  logic                   wc_q;     // a host word write, registered
  logic [COEF_ADDR_W-1:0] wa_q;     // its word address
  logic                   mw_en;
  logic [COEF_ADDR_W-1:0] mw_addr;
  logic [      ACT_W-1:0] mw_data;
  logic [31:0]           wd_q;  // the write's data, registered

  if ($bits(DEF_WORDS) != COEF_WORDS * ACT_W || $bits(DEF_FIELDS) != N_FIELDS * 32) begin : G_BAD_DEFAULT
    $fatal(1, "gpnae_coef_mem: the default tables are %0d and %0d bits, the layout needs %0d and %0d", $bits(DEF_WORDS), $bits(DEF_FIELDS),
           COEF_WORDS * ACT_W, N_FIELDS * 32);
  end

  assign w_coef = wr_i && (int'(waddr_i) < A_DESC);

  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) wc_q <= 1'b0;
    else wc_q <= w_coef;
  always_ff @(posedge clk_i) begin  // no reset: read only with wc_q
    wd_q  <= wdata_i;
    wa_q  <= waddr_i[COEF_ADDR_W-1:0];
  end

  // The reset reload: word rl_idx of the default each cycle from reset, then ready. A host write cannot arrive meanwhile (the lane refuses
  // it while ready_o is low), so the one write port is the reload's or the host's.
  always_ff @(posedge clk_i or negedge rstn_i)
    if (!rstn_i) begin
      rl_busy <= 1'b1;
      rl_idx  <= '0;
    end else if (rl_busy) begin
      rl_idx <= rl_idx + 1'b1;
      if (int'(rl_idx) == COEF_WORDS - 1) rl_busy <= 1'b0;
    end
  assign ready_o = !rl_busy;
  assign mw_en   = rl_busy || wc_q;
  assign mw_addr = rl_busy ? rl_idx : wa_q;
  assign mw_data = rl_busy ? DEF_WORDS[int'(rl_idx)*ACT_W+:ACT_W] : wd_q[ACT_W-1:0];
  always_ff @(posedge clk_i)  // the memory: one write port, no reset
    if (mw_en) words[mw_addr] <= mw_data;

  // The read: the word at raddr_i registered (the memory's synchronous read), then once more.
  if (COEF_READ_LATENCY != 2) begin : G_BAD_READ
    $fatal(1, "gpnae_coef_mem: the read takes 2 cycles, COEF_READ_LATENCY says %0d", COEF_READ_LATENCY);
  end
  always_ff @(posedge clk_i) begin
    r1_word <= words[raddr_i];
    rdata_o <= r1_word;
  end
`ifndef SYNTHESIS
  a_reload_alone: assert property (@(posedge clk_i) !(rl_busy && wc_q))  // in reset wc_q is 0
    else $error("gpnae_coef_mem: a_reload_alone: a host word write arrived while the reset default was still loading");
`endif

  // Only the low ACT_W bits of a word write reach the memory (the field words are gpnae_desc_tab's).
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_wd;
  if (ACT_W < 32) begin : G_WD_HI
    assign unused_wd = ^{wd_q[31:ACT_W], waddr_i[LOAD_ADDR_W-1:COEF_ADDR_W]};
  end else begin : G_WD_ALL
    assign unused_wd = ^waddr_i[LOAD_ADDR_W-1:COEF_ADDR_W];
  end
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
