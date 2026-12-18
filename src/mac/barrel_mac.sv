`timescale 1ns / 100ps

// Barrel TYTAN MAC: up to K elements share one Horner step (gpnae_horner), round-robin, in lockstep on the round index, like a barrel
// processor that rotates through contexts to fill the step's pipeline. Each slot has its own coefficient set (base and degree) and,
// in int8, its own fraction shift; a round issues one step per slot, so it costs max(n, LOOP + 1) cycles. The group runs
// max(degree) + 1 rounds; a slot of lower degree joins at its own degree, its earlier rounds writing its accumulator back as 0, so its
// result never depends on its group. Coefficients come from the lane's memory on coeff_addr_o, read back on coeff_data_i
// gpnae_pkg::COEF_READ_LATENCY cycles later. No format here: the step's latency and coefficient lag are the package's.
// Two banks of slots and accumulators (#3a-2): the next group loads into the idle bank while a group runs, and its start, if given
// early, is held until the running group has drained; the drained group's results then go out from its bank while the next one runs.
// Used one group at a time (load, start, wait for done_o) every output keeps the single-bank timing.
module barrel_mac #(
    parameter int  K           = 32,
    parameter int  COEF_ADDR_W = 7,
    localparam int ACT_W       = sienna_fmt_pkg::ACTIVATION_DATA_WIDTH
) (
    input logic clk_i,
    input logic rstn_i,

    // Load phase: one operand and its set per ld_valid_i, then a start_i pulse to run the group.
    input logic                   ld_valid_i,
    input logic [      ACT_W-1:0] ld_data_i,
    input logic [COEF_ADDR_W-1:0] ld_base_i,  // the slot's coefficient set: c_j at base + j
    input logic [            3:0] ld_deg_i,
    input logic [            1:0] ld_frac_i,  // int8: fixedPointMultiplyAdd's extra fraction bits; floats ignore it
    input logic                   start_i,

    // Coefficient memory read: the word at coeff_addr_o is on coeff_data_i READ cycles later.
    output logic [COEF_ADDR_W-1:0] coeff_addr_o,
    input  logic [      ACT_W-1:0] coeff_data_i,
    output logic                   ld_ready_o,  // a load or start may come this cycle: the loading bank is free of its last group's results
    output logic                   drain_o,  // the running group has drained: its results start out on res_valid_o two cycles later, and
                                             // the group before's last (with its done_o) is out by the cycle after

    // Result phase: one per cycle, in load order.
    output logic             res_valid_o,
    output logic [ACT_W-1:0] res_data_o,
    output logic             busy_o,
    output logic             done_o
);
  localparam int LOOP    = sienna_fmt_pkg::HORNER_STEP_LATENCY;  // the Horner recurrence: issue to write-back
  localparam int LAG     = sienna_fmt_pkg::HORNER_COEFFICIENT_LAG;  // the coefficient is wanted this long after the issue
  localparam int READ    = gpnae_pkg::COEF_READ_LATENCY;  // the memory's address-to-data cycles
  localparam int MIN_PER = LOOP + 1;  // write-back lands a cycle after that
  localparam int SW      = $clog2(K);
  localparam int ADDR_AT = LAG - READ;  // cycles after the issue the address is on coeff_addr_o

  typedef enum logic [1:0] {LOAD, RUN, DRAIN} state_t;

  // The slots, two banks: rb runs (or loads, while the run is idle), the other loads the next group or holds the drained one's results.
  logic [      ACT_W-1:0] xop  [2][K];  // operands, one per slot
  logic [      ACT_W-1:0] acc  [2][K];  // accumulators, one per slot
  logic [COEF_ADDR_W-1:0] sbase[2][K];
  logic [            3:0] sdeg [2][K];
  logic [            1:0] sfrac[2][K];
  logic [SW:0] nl[2];  // slots loaded in each bank
  logic [ 3:0] maxd[2];  // each bank's highest degree: a group runs max_deg + 1 rounds
  logic        rb;  // the run's bank
  logic        lb;  // the bank a load goes to: the run's while it is idle, else the other
  logic        st_pend;  // a start came while the run was busy: the loaded bank runs once the run drains
  // The group running.
  logic [SW:0] n_elems;  // how many slots this group uses
  logic [ 3:0] max_deg;  // the group's highest degree
  state_t state;
  logic [SW:0]   slot;  // slot being issued this cycle
  // The issuing slot's operands and degree, read a cycle early from slot_ahead (the next slot, a register): the K:1 selects off the
  // counter in front of the step were the K = 32 lanes' limit (fp32 top 1.02, s1_man_a). A write-back landing in that cycle for that
  // slot is forwarded, so a round stays max(n, LOOP + 1) cycles; the group's start forwards a word loaded in its own cycle.
  logic [SW:0]        slot_ahead;
  logic [ACT_W-1:0]   p_x, p_acc;
  logic [      1:0]   p_frac;
  logic [      3:0]   p_deg;
  logic [COEF_ADDR_W-1:0] p_base;  // the issuing slot's coefficient base, read a cycle early with the operands
  logic [SW+1:0] period;  // max(n_elems, LOOP + 1): a round never shortens below the recurrence
  logic [   3:0] round;  // 0 .. max_deg; round r reads c_(max_deg - r)
  logic [$clog2(LOOP+2):0] drain_cnt;
  // The results: a drained group's bank, read out one a cycle while the next group may run.
  logic          em_on;  // reading out
  logic          eb;  // its bank
  logic [  SW:0] emit_idx, em_last;
  // Issue pipeline: slot, round and pad ride with each step, to address its coefficient READ cycles before stage LAG and write back at
  // LOOP - 1 (into the run's bank: it does not change before the run has drained).
  logic          v_dly   [LOOP];
  logic [SW-1:0] slot_dly[LOOP];
  logic [   3:0] rnd_dly [LOOP];
  logic          pad_dly [LOOP];  // the step is a round before the slot's own degree: its result is replaced by 0
  // The step: its issue, pad, coefficient and result.
  logic             step_valid, step_done;
  logic [ACT_W-1:0] step_y, step_c;
  logic             iss_pad;  // the issuing round's index is above the slot's degree
  logic             c_pad;  // the coefficient's step is a pad, with the data at issue + LAG
  logic             drained;  // the run's last write-back has landed this cycle: it may hand its bank over
  logic             go;  // a group starts running this cycle (from LOAD, or straight after a drain with a held start)
  logic             go_bank;  // its bank
`ifdef SYNTHESIS
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_done;  // step_done is checked in simulation only
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  if (K < MIN_PER) begin : G_BAD_K
    $fatal(1, "barrel_mac: K %0d is below %0d, so a slot's accumulator would not be back before its next round", K, MIN_PER);
  end
  if (LAG < READ || LAG >= LOOP) begin : G_BAD_LAG
    $fatal(1, "barrel_mac: the coefficient lag %0d must be %0d (the memory read) to %0d", LAG, READ, LOOP - 1);
  end

  // The issuing slot's coefficient index is max_deg - round; a round whose index is above the slot's degree is a pad.
  assign step_valid = (state == RUN) && (slot < n_elems);
  assign iss_pad    = (max_deg - round) > p_deg;

  // The coefficient for the step issued LAG cycles ago: the address goes out READ cycles before, at issue + LAG - READ. When that is the
  // issue itself the address is combinational from the issue; otherwise it is registered the cycle before, from the issue when that is
  // the cycle before, else from the issue pipeline (the slot's base mux and the index add in one cycle with the memory's read mux was
  // the float lanes' worst path, so neither shares a cycle with the other).
  // The address from the prefetched base: computed once at the issue, then delayed to the address cycle (a K:1 base select off the
  // issue pipeline's slot, then the index add, was the int8 K = 32 top's 0.95, slot_dly -> coeff_addr_o).
  logic [COEF_ADDR_W-1:0] iss_addr;
  assign iss_addr = p_base + COEF_ADDR_W'(max_deg - round);
  if (ADDR_AT == 0) begin : G_ADDR_AT_ISSUE
    assign coeff_addr_o = iss_addr;
  end else if (ADDR_AT == 1) begin : G_ADDR_NEXT
    always_ff @(posedge clk_i) coeff_addr_o <= iss_addr;
  end else begin : G_ADDR_REGISTERED
    logic [COEF_ADDR_W-1:0] adr_dly[ADDR_AT-1];
    always_ff @(posedge clk_i) begin
      adr_dly[0] <= iss_addr;
      for (int i = 1; i < ADDR_AT - 1; i++) adr_dly[i] <= adr_dly[i-1];
      coeff_addr_o <= adr_dly[ADDR_AT-2];
    end
  end
  always_ff @(posedge clk_i) c_pad <= pad_dly[LAG-2];  // with the data, at issue + LAG
  assign step_c = c_pad ? '0 : coeff_data_i;

  gpnae_horner STEP (.clk_i(clk_i), .rstn_i(rstn_i), .valid_i(step_valid), .x_i(p_x), .acc_i(p_acc), .frac_i(p_frac), .c_i(step_c),
                     .y_o(step_y), .done_o(step_done));

  // A load goes to the run's bank while the run is idle, else to the other; that bank must have read out its last results.
  assign lb         = (state == LOAD) ? rb : !rb;
  assign ld_ready_o = !(em_on && eb == lb) && !st_pend;
  // Drained once the last write-back has landed and the read-out is free (idle, or putting the group before's last result this cycle):
  // a short group could otherwise drain while a long one before it is still being read out, and restart the read-out over it.
  assign drained    = (state == DRAIN) && (int'(drain_cnt) == LOOP + 1) && (!em_on || emit_idx == em_last);
  assign drain_o    = drained;
  // A start from LOAD runs the loading bank; a held start runs the other bank as soon as the run has drained and the read-out is free.
  // A start on the drain cycle itself runs as a held one: latched there, it would find LOAD next cycle with no start_i (a hang).
  assign go      = ((state == LOAD) && start_i && (nl[rb] != '0 || ld_valid_i)) || (drained && (st_pend || start_i));
  assign go_bank = (state == LOAD) ? rb : !rb;

  assign busy_o = (state != LOAD) || em_on;
  assign period = (n_elems >= MIN_PER[SW:0]) ? {1'b0, n_elems} : MIN_PER[SW+1:0];

  always_ff @(posedge clk_i or negedge rstn_i) begin
    if (!rstn_i) begin
      state       <= LOAD;
      rb          <= 1'b0;
      st_pend     <= 1'b0;
      n_elems     <= '0;
      max_deg     <= '0;
      slot        <= '0;
      slot_ahead  <= '0;
      {p_x, p_acc, p_frac, p_deg, p_base} <= '0;
      round       <= '0;
      em_on       <= 1'b0;
      eb          <= 1'b0;
      emit_idx    <= '0;
      em_last     <= '0;
      drain_cnt   <= '0;
      res_valid_o <= 1'b0;
      res_data_o  <= '0;
      done_o      <= 1'b0;
      for (int b = 0; b < 2; b++) begin
        nl[b]   <= '0;
        maxd[b] <= '0;
        for (int i = 0; i < K; i++) begin
          xop[b][i]   <= '0;
          acc[b][i]   <= '0;
          sbase[b][i] <= '0;
          sdeg[b][i]  <= '0;
          sfrac[b][i] <= '0;
        end
      end
      for (int i = 0; i < LOOP; i++) begin
        v_dly[i]    <= 1'b0;
        slot_dly[i] <= '0;
        rnd_dly[i]  <= '0;
        pad_dly[i]  <= 1'b0;
      end
    end else begin
      res_valid_o <= 1'b0;
      done_o      <= 1'b0;

      // The issue pipeline advances every cycle.
      v_dly[0]    <= step_valid;
      slot_dly[0] <= slot[SW-1:0];
      rnd_dly[0]  <= round;
      pad_dly[0]  <= iss_pad;
      for (int i = 1; i < LOOP; i++) begin
        v_dly[i]    <= v_dly[i-1];
        slot_dly[i] <= slot_dly[i-1];
        rnd_dly[i]  <= rnd_dly[i-1];
        pad_dly[i]  <= pad_dly[i-1];
      end

      // Accumulator write-back, LOOP cycles after the issue, into the run's bank; a pad round writes 0, the accumulator's start.
      if (v_dly[LOOP-1]) acc[rb][slot_dly[LOOP-1]] <= pad_dly[LOOP-1] ? '0 : step_y;

      // Loads, into the loading bank, at any time it is ready.
      if (ld_valid_i) begin
        xop[lb][nl[lb][SW-1:0]]   <= ld_data_i;
        acc[lb][nl[lb][SW-1:0]]   <= '0;  // the first product is x * 0
        sbase[lb][nl[lb][SW-1:0]] <= ld_base_i;
        sdeg[lb][nl[lb][SW-1:0]]  <= ld_deg_i;
        sfrac[lb][nl[lb][SW-1:0]] <= ld_frac_i;
        nl[lb]                    <= nl[lb] + 1;
        if (nl[lb] == '0 || ld_deg_i > maxd[lb]) maxd[lb] <= ld_deg_i;
      end
      if (start_i && state != LOAD) st_pend <= 1'b1;  // held until the run drains

      // The read-out: one result a cycle from the drained bank, done_o with the last.
      if (em_on) begin
        res_valid_o <= 1'b1;
        res_data_o  <= acc[eb][emit_idx[SW-1:0]];
        if (emit_idx == em_last) begin
          em_on       <= 1'b0;
          nl[eb]      <= '0;
          done_o      <= 1'b1;
        end else emit_idx <= emit_idx + 1;
      end
      if (drained) begin  // the drained bank's read-out starts next cycle (a held start waits, below, for a free read-out)
        em_on    <= 1'b1;
        eb       <= rb;
        emit_idx <= '0;
        em_last  <= n_elems - 1'b1;
      end

      if (go) begin
        // slot 0's operands for the first issue: round 0's accumulator is 0; a group of one loads its word in this cycle
        state      <= RUN;
        rb         <= go_bank;
        st_pend    <= 1'b0;
        slot       <= '0;
        slot_ahead <= (SW + 1)'(1);  // a round is at least MIN_PER > 1 slots
        round      <= '0;
        drain_cnt  <= '0;
        n_elems    <= (ld_valid_i && lb == go_bank) ? nl[go_bank] + 1'b1 : nl[go_bank];
        max_deg    <= (ld_valid_i && lb == go_bank && (nl[go_bank] == '0 || ld_deg_i > maxd[go_bank])) ? ld_deg_i : maxd[go_bank];
        p_x    <= (ld_valid_i && lb == go_bank && nl[go_bank] == '0) ? ld_data_i : xop[go_bank][0];
        p_acc  <= '0;
        p_frac <= (ld_valid_i && lb == go_bank && nl[go_bank] == '0) ? ld_frac_i : sfrac[go_bank][0];
        p_deg  <= (ld_valid_i && lb == go_bank && nl[go_bank] == '0) ? ld_deg_i : sdeg[go_bank][0];
        p_base <= (ld_valid_i && lb == go_bank && nl[go_bank] == '0) ? ld_base_i : sbase[go_bank][0];
      end else begin
        case (state)
          RUN: begin
            // Next cycle's slot and its operands, the write-back landing now forwarded.
            slot_ahead <= ({1'b0, slot_ahead} == period - 1) ? '0 : slot_ahead + 1;
            p_x    <= xop[rb][slot_ahead[SW-1:0]];
            p_acc  <= (v_dly[LOOP-1] && slot_dly[LOOP-1] == slot_ahead[SW-1:0]) ? (pad_dly[LOOP-1] ? '0 : step_y) : acc[rb][slot_ahead[SW-1:0]];
            p_frac <= sfrac[rb][slot_ahead[SW-1:0]];
            p_deg  <= sdeg[rb][slot_ahead[SW-1:0]];
            p_base <= sbase[rb][slot_ahead[SW-1:0]];
            // One slot per cycle, padded to `period` so a round is never shorter than the recurrence.
            if ({1'b0, slot} == period - 1) begin
              slot <= '0;
              if (round == max_deg) state <= DRAIN;
              else round <= round + 1;
            end else begin
              slot <= slot + 1;
            end
          end
          // Count out the in-flight steps rather than watching the valid pipeline.
          DRAIN: begin
            if (drained) begin
              state     <= LOAD;
              rb        <= !rb;  // the next group loads (or has loaded) in the other bank
              drain_cnt <= '0;
            end else if (int'(drain_cnt) != LOOP + 1) drain_cnt <= drain_cnt + 1;  // else holds, drained, for the read-out
          end
          default: ;
        endcase
      end
    end
  end

`ifdef SYNTHESIS
  assign unused_done = step_done;
`else
  // The step's done is the write-back's valid: a step whose result landed on another cycle would pair it with the wrong slot.
  a_step_pairs: assert property (@(posedge clk_i) disable iff (!rstn_i) step_done == v_dly[LOOP-1])
    else $error("barrel_mac: a_step_pairs: the Horner step's done_o is not the write-back's valid");
  // A load comes only while loading, and a group never takes more than K slots.
  a_load_room: assert property (@(posedge clk_i) disable iff (!rstn_i) ld_valid_i |-> (ld_ready_o && int'(nl[lb]) < K))
    else $error("barrel_mac: a_load_room: a load into bank %0d while its results are read out, or into a full group (%0d slots)", lb, nl[lb]);
  // A held start has a loaded bank behind it, and only one is held; the read-out is free whenever a group drains (a run outlasts it).
  a_pend_load: assert property (@(posedge clk_i) disable iff (!rstn_i) state == LOAD |-> !st_pend)
    else $error("barrel_mac: a_pend_load: a held start waits in LOAD, where nothing runs it");
  a_start_held: assert property (@(posedge clk_i) disable iff (!rstn_i) start_i && state != LOAD |-> !st_pend && (nl[!rb] != '0 || ld_valid_i))
    else $error("barrel_mac: a_start_held: a start while busy with %0d slots loaded in the next bank, or a second held start", nl[!rb]);
  a_readout_free: assert property (@(posedge clk_i) disable iff (!rstn_i) drained |-> (!em_on || emit_idx == em_last))
    else $error("barrel_mac: a_readout_free: a group drained while the one before was still being read out (%0d of %0d)", emit_idx, em_last);
  // The prefetch: slot_ahead is the next slot, and every issue's operands are what the slot holds when it issues.
  a_slot_ahead: assert property (@(posedge clk_i) disable iff (!rstn_i) state == RUN |->
      int'(slot_ahead) == ((int'(slot) == int'(period) - 1) ? 0 : int'(slot) + 1))
    else $error("barrel_mac: a_slot_ahead: slot_ahead %0d is not the slot after %0d (period %0d)", slot_ahead, slot, period);
  a_prefetch: assert property (@(posedge clk_i) disable iff (!rstn_i) step_valid |->
      p_x == xop[rb][slot[SW-1:0]] && p_acc == acc[rb][slot[SW-1:0]] && p_frac == sfrac[rb][slot[SW-1:0]] && p_deg == sdeg[rb][slot[SW-1:0]] &&
      p_base == sbase[rb][slot[SW-1:0]])
    else $error("barrel_mac: a_prefetch: slot %0d issued with prefetched operands that are not its own", slot);
`endif
endmodule
