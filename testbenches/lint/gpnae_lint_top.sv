`timescale 1ns / 100ps

// VCS lint only (make lint SIM=vcs): gpnae with its two credit links instantiated and every signal a plain port. VCS rejects a top-level
// module whose interface ports are left unconnected (Error-[SV-UIP] on gpnae's in and out, and Warning-[UII-L] on credit_link_if), which
// is the lint flow's own artifact, not the lane's; Verilator lints gpnae itself, as before. Nothing instantiates this module.
module gpnae_lint_top
  import gpnae_pkg::*;
#(
    localparam int DATA_WIDTH = sienna_fmt_pkg::DATA_WIDTH
) (
    input  logic                         clk_i,
    input  logic                         rstn_i,
    input  logic                         in_put_i,
    input  logic [DATA_WIDTH:0]          in_data_i,  // {last, word}
    output logic                         in_credit_o,
    output logic                         out_put_o,
    output logic [DATA_WIDTH-1:0]        out_data_o,
    input  logic                         out_credit_i,
    input  logic [2:0]                   control_word_i,
    input  logic [1:0]                   tier_i,
    input  sienna_fmt_pkg::lane_params_t par_i,
    input  logic                         coef_wr_i,
    input  logic [LOAD_ADDR_W-1:0]       coef_addr_i,
    input  logic [31:0]                  coef_data_i,
    output logic                         idle_o
);
  credit_link_if #(.DATA_W(DATA_WIDTH + 1), .CRW(1)) in_l ();
  credit_link_if #(.DATA_W(DATA_WIDTH), .CRW(1)) out_l ();
  assign in_l.put     = in_put_i;
  assign in_l.data    = in_data_i;
  assign in_credit_o  = in_l.credit;
  assign out_put_o    = out_l.put;
  assign out_data_o   = out_l.data;
  assign out_l.credit = out_credit_i;
  gpnae lane (.clk_i(clk_i), .rstn_i(rstn_i), .in(in_l), .out(out_l), .control_word_i(control_word_i), .flush_i(1'b1), .tier_i(tier_i), .par_i(par_i),
              .coef_wr_i(coef_wr_i), .coef_addr_i(coef_addr_i), .coef_data_i(coef_data_i), .idle_o(idle_o));
endmodule
