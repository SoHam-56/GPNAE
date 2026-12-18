`timescale 1ns / 100ps

// barrel_mac in the build's format against barrel_mac_vectors.py (gpnae_model's Horner step), bit for bit, each slot on its own set,
// with done and busy checks; the coefficient memory is the bench's, read over gpnae_pkg::COEF_READ_LATENCY registered stages as
// gpnae_coef_mem reads. A second pass runs the same groups back to back (#3a-2): each group loads while the one before runs and
// starts early (held until that one drains); every result is checked in order and the two passes' cycles are printed.
module TB_barrel_mac;
  localparam int NG = 256;  // groups, as the vector script writes them
  localparam int K = 32;  // gpnae's K (at least the Horner loop + 1)
  localparam int W = sienna_fmt_pkg::ACTIVATION_DATA_WIDTH;
  localparam int AW = 7;
  localparam string FMT = sienna_fmt_pkg::FORMAT_NAME;

  logic clk = 1'b0;
  logic rstn = 1'b0;  // reset held from power-up
  logic ld_valid = 1'b0, start = 1'b0;
  logic [W-1:0] ld_data = '0;
  logic [AW-1:0] ld_base = '0;
  logic [3:0] ld_deg = '0;
  logic [1:0] ld_frac = '0;
  logic res_valid, busy, done, ld_ready;
  logic [W-1:0] res_data;
  logic [AW-1:0] caddr;
  logic [W-1:0] cdata;

  logic [W-1:0] mem[1 << AW];
  logic [7:0] hdr[NG];
  logic [W+15:0] slot[NG*K];  // {frac, deg, base, operand}
  logic [W-1:0] want[NG*K];

  logic [W-1:0] cpipe[gpnae_pkg::COEF_READ_LATENCY];
  always_ff @(posedge clk) begin
    cpipe[0] <= mem[caddr];
    for (int i = 1; i < gpnae_pkg::COEF_READ_LATENCY; i++) cpipe[i] <= cpipe[i-1];
  end
  assign cdata = cpipe[gpnae_pkg::COEF_READ_LATENCY-1];

  barrel_mac #(.K(K), .COEF_ADDR_W(AW)) dut (
      .clk_i(clk), .rstn_i(rstn), .ld_valid_i(ld_valid), .ld_data_i(ld_data), .ld_base_i(ld_base), .ld_deg_i(ld_deg), .ld_frac_i(ld_frac),
      .start_i(start), .coeff_addr_o(caddr), .coeff_data_i(cdata), .res_valid_o(res_valid), .res_data_o(res_data), .busy_o(busy),
      .done_o(done), .ld_ready_o(ld_ready), .drain_o()
  );

  always #5 clk = ~clk;

  // One context drives and samples, 1 ns after each edge: Verilator's threaded scheduler is not coherent across contexts.
  task automatic tick();
    @(posedge clk);
    #1;
  endtask

  initial begin
    int n, errs, got, guard, shown;
    time t0;
    errs = 0;
    shown = 0;
    $readmemh({"testbenches/stimulus/bm_", FMT, "_mem.mem"}, mem);
    $readmemh({"testbenches/stimulus/bm_", FMT, "_hdr.mem"}, hdr);
    $readmemh({"testbenches/stimulus/bm_", FMT, "_slot.mem"}, slot);
    $readmemh({"testbenches/stimulus/bm_", FMT, "_exp.mem"}, want);
    repeat (8) tick();
    rstn = 1'b1;
    tick();
    t0 = $time;
    for (int g = 0; g < NG; g++) begin
      n = int'(hdr[g]);
      for (int i = 0; i < n; i++) begin
        ld_valid = 1'b1;
        {ld_frac, ld_deg, ld_base, ld_data} = {slot[g*K+i][W+13:W+12], slot[g*K+i][W+11:W+8], slot[g*K+i][W+6:W], slot[g*K+i][W-1:0]};
        tick();
      end
      ld_valid = 1'b0;
      start    = 1'b1;
      tick();
      start = 1'b0;
      got   = 0;
      guard = 0;
      while (got < n && guard < 4000) begin
        tick();
        guard++;
        if (res_valid) begin
          if (res_data !== want[g*K+got]) begin
            errs++;
            if (shown++ < 20)
              $display("[FAIL] group %0d slot %0d (n %0d, operand %h base %0d degree %0d frac %0d): got %h, want %h", g, got, n,
                       slot[g*K+got][W-1:0], slot[g*K+got][W+6:W], slot[g*K+got][W+11:W+8], slot[g*K+got][W+13:W+12], res_data, want[g*K+got]);
          end
          if ((got == n - 1) !== done) begin
            errs++;
            if (shown++ < 20) $display("[FAIL] group %0d slot %0d: done_o %b", g, got, done);
          end
          got++;
        end
      end
      if (got != n) begin
        errs++;
        $display("[FAIL] group %0d: %0d of %0d results", g, got, n);
      end
      tick();
      if (busy) begin
        errs++;
        $display("[FAIL] group %0d: busy_o high after the last result", g);
      end
    end
    begin : B2B
      int gl, il, gr, ir, cyc_seq, cyc_b2b;
      cyc_seq = int'(($time - t0) / 10);
      repeat (4) tick();
      t0 = $time;
      gl = 0; il = 0; gr = 0; ir = 0; guard = 0;
      while (gr < NG && guard < NG * 2000) begin
        // Drive: the next word of group gl when the loading bank is free, then its start (held while the run is busy).
        ld_valid = 1'b0;
        start    = 1'b0;
        if (gl < NG && ld_ready) begin
          if (il < int'(hdr[gl])) begin
            ld_valid = 1'b1;
            {ld_frac, ld_deg, ld_base, ld_data} = {slot[gl*K+il][W+13:W+12], slot[gl*K+il][W+11:W+8], slot[gl*K+il][W+6:W], slot[gl*K+il][W-1:0]};
            il++;
          end else begin
            start = 1'b1;
            gl++;
            il = 0;
          end
        end
        tick();
        guard++;
        // Check: results in group order.
        if (res_valid) begin
          if (res_data !== want[gr*K+ir]) begin
            errs++;
            if (shown++ < 20) $display("[FAIL] back to back: group %0d slot %0d: got %h, want %h", gr, ir, res_data, want[gr*K+ir]);
          end
          if ((ir == int'(hdr[gr]) - 1) !== done) begin
            errs++;
            if (shown++ < 20) $display("[FAIL] back to back: group %0d slot %0d: done_o %b", gr, ir, done);
          end
          if (ir == int'(hdr[gr]) - 1) begin
            gr++;
            ir = 0;
          end else ir++;
        end
      end
      ld_valid = 1'b0;
      start    = 1'b0;
      if (gr != NG) begin
        errs++;
        $display("[FAIL] back to back: %0d of %0d groups returned", gr, NG);
      end
      cyc_b2b = int'(($time - t0) / 10);
      $display("TB_barrel_mac %s: %0d groups one at a time %0d cycles, back to back %0d cycles (x%0.2f)", FMT, NG, cyc_seq, cyc_b2b,
               real'(cyc_seq) / real'(cyc_b2b));
    end
    begin : DRAIN_SYNC
      // Every start on the cycle the running group drains (or at once with nothing running): the start a held one replaces, the corner
      // where a start latched as held would find LOAD with no start to run it.
      int gl, il, gr, ir, hits;
      repeat (4) tick();
      gl = 0; il = 0; gr = 0; ir = 0; hits = 0; guard = 0;
      while (gr < NG && guard < NG * 2000) begin
        ld_valid = 1'b0;
        start    = 1'b0;
        if (gl < NG && ld_ready) begin
          if (il < int'(hdr[gl])) begin
            ld_valid = 1'b1;
            {ld_frac, ld_deg, ld_base, ld_data} = {slot[gl*K+il][W+13:W+12], slot[gl*K+il][W+11:W+8], slot[gl*K+il][W+6:W], slot[gl*K+il][W-1:0]};
            il++;
          end else if (dut.drained || int'(dut.state) == 0) begin  // LOAD: nothing running
            hits += int'(dut.drained);
            start = 1'b1;
            gl++;
            il = 0;
          end
        end
        tick();
        guard++;
        if (res_valid) begin
          if (res_data !== want[gr*K+ir]) begin
            errs++;
            if (shown++ < 20) $display("[FAIL] drain-cycle starts: group %0d slot %0d: got %h, want %h", gr, ir, res_data, want[gr*K+ir]);
          end
          if (ir == int'(hdr[gr]) - 1) begin
            gr++;
            ir = 0;
          end else ir++;
        end
      end
      ld_valid = 1'b0;
      start    = 1'b0;
      if (gr != NG || hits == 0) begin
        errs++;
        $display("[FAIL] drain-cycle starts: %0d of %0d groups returned, %0d starts on a drain cycle", gr, NG, hits);
      end else $display("TB_barrel_mac %s: drain-cycle starts: %0d of %0d groups started on the drain cycle", FMT, hits, NG);
    end
    $display("TB_barrel_mac %s: %0d groups, %0d errors", FMT, NG, errs);
    $display("RESULT: %s", errs == 0 ? "PASSED" : "FAILED");
    $finish;
  end
endmodule
