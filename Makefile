# Project Structure
PRJ_DIR = $(shell pwd)
SRC_DIR = $(PRJ_DIR)/src
TB_DIR = $(PRJ_DIR)/testbenches
LIB = $(PRJ_DIR)/commonLib

# The build's precision: FMT=fp32 (default), bf16 or int8; FMT_DEF is the define fmt_pkg reads (commonLib's fmt.mk).
include $(LIB)/scripts/fmt.mk
# The simulator: SIM ?= verilator, or vcs (commonLib's sim.mk: plain VCS builds, TRACE=1, XPROP=1, RANDINIT=1); make vcs runs TB_gpnae on VCS.
VCS_LINT_BASELINE = $(PRJ_DIR)/vcs_lint_baseline.txt
include $(LIB)/scripts/sim.mk

VERILATOR = verilator

# The lane: the format package, the credit interface, the units every format's math modules may pick, then gpnae's own files.
DESIGN_FILES = \
	$(LIB)/Arithmetic/src/fmt/fmt_pkg.sv \
	$(LIB)/Credit/src/credit_link_if.sv \
	$(LIB)/Credit/src/credit_counter.sv \
	$(LIB)/Credit/src/credit_link_checker.sv \
	$(LIB)/Arithmetic/src/fmt/fmt_mul.sv \
	$(LIB)/Arithmetic/src/fmt/fmt_add.sv \
	$(LIB)/Arithmetic/src/multipliers/R4Booth.sv \
	$(LIB)/Arithmetic/src/multipliers/karatsubaUnsigned.sv \
	$(LIB)/Arithmetic/src/multipliers/fp32Multiplier.sv \
	$(LIB)/Arithmetic/src/adders/LZC.sv \
	$(LIB)/Arithmetic/src/adders/fp32Adder.sv \
	$(LIB)/Arithmetic/src/multipliers/bf16Multiplier.sv \
	$(LIB)/Arithmetic/src/multipliers/bf16WideMultiplier.sv \
	$(LIB)/Arithmetic/src/adders/bf16Adder.sv \
	$(LIB)/Arithmetic/src/converters/fp32ToBf16.sv \
	$(LIB)/Arithmetic/src/multipliers/int8Multiplier.sv \
	$(LIB)/Arithmetic/src/adders/int32Adder.sv \
	$(LIB)/Arithmetic/src/multipliers/intMulPipe.sv \
	$(LIB)/Arithmetic/src/multipliers/int16Multiplier.sv \
	$(LIB)/Arithmetic/src/multipliers/int24Multiplier.sv \
	$(LIB)/Arithmetic/src/quantized/int8Requantizer.sv \
	$(SRC_DIR)/lane/gpnae_pkg.sv \
	$(LIB)/Memory/src/fifo/fifo_1w1r_rdlat2_peek.sv \
	$(SRC_DIR)/link/lane_link.sv \
	$(SRC_DIR)/mac/fixedPointMultiplyAdd.sv \
	$(SRC_DIR)/lane/gpnae_horner.sv \
	$(SRC_DIR)/mac/barrel_mac.sv \
	$(SRC_DIR)/lane/gpnae_exp_split.sv \
	$(SRC_DIR)/memory/gpnae_coef_def_pkg.sv \
	$(SRC_DIR)/memory/gpnae_coef_mem.sv \
	$(SRC_DIR)/memory/gpnae_desc_tab.sv \
	$(SRC_DIR)/lane/gpnae_act_in.sv \
	$(SRC_DIR)/lane/gpnae_post.sv \
	$(SRC_DIR)/lane/gpnae_tail.sv \
	$(SRC_DIR)/lane/gpnae.sv

# ccache 3.7 here served corrupted objects that segfaulted at start-up; USE_CCACHE=1 opts back in.
USE_CCACHE ?= 0
ifeq ($(USE_CCACHE),0)
export CCACHE_DISABLE := 1
endif

TESTBENCH = TB_gpnae.sv
TOP_MODULE = TB_gpnae

VERILATOR_DIR = $(PRJ_DIR)/Verilator

# Waveforms as in SIENNA: TRACE=1 or vcd writes tb_gpnae.vcd, fst writes tb_gpnae.fst; the default 0 writes none.
TRACE ?= 0
ifeq ($(filter $(TRACE),0 1 vcd fst),)
$(error Invalid TRACE=$(TRACE): must be one of 0, 1, vcd, fst)
endif
TRACE_ON = $(filter $(TRACE),1 vcd fst)

# Simulation threads: one lane is too small to share, so 1 (a 2^16-input fp32 run: 35.5 s at 1 thread, 151 s at 8; rs1_tf_thr1/8).
SIM_THREADS ?= 1

# One verilation thread, as SIENNA and SystolicMesh: 5.035 at -j 8 with a threaded model hit V3TSP.cpp:353 in SystolicMesh; the C++ build keeps every core.
VERILATOR_FLAGS = \
	--binary \
	--timing \
	--assert \
	--top-module $(TOP_MODULE) \
	--threads $(SIM_THREADS) \
	-j 1 \
	--build-jobs $(shell nproc) \
	--sv \
	$(FMT_DEF) \
	-I$(SRC_DIR) \
	-I$(TB_DIR) \
	--Mdir $(VERILATOR_DIR) \
	--Wno-WIDTHTRUNC \
	--Wno-WIDTHEXPAND \
	--Wno-CASEINCOMPLETE \
	--Wno-UNOPTTHREADS

# Hooks as in SIENNA: one-off defines or -G overrides (EXTRA_FLAGS) and simulator arguments (SIM_ARGS).
VERILATOR_FLAGS += $(EXTRA_FLAGS)
ifeq ($(TRACE),fst)
VERILATOR_FLAGS += --trace-fst -DENABLE_TRACE -DTRACE_FST
else ifneq ($(TRACE_ON),)
VERILATOR_FLAGS += --trace -DENABLE_TRACE
endif

default: help

help:
	@echo "=== GPNAE ==="
	@echo "  FMT=fp32|bf16|int8 picks the number format (default fp32)."
	@echo ""
	@echo "  make regression [FMT=f]       - every point: each format's lane at every tier, the load path, protocol and cycles, one table"
	@echo "  make regression/<point>       - one point, e.g. regression/bf16/lane-t0 (python3 regression.py --action points lists them)"
	@echo "  make verilator [TRACE=1|fst]  - build and run TB_gpnae at FMT (TRACE writes tb_gpnae.vcd or .fst)"
	@echo "  make vcs                      - the same on Synopsys VCS; SIM=vcs runs make regression on VCS (README: Running with VCS)"
	@echo "  make wave                     - open the last waveform"
	@echo "  make lint                     - Verilator lint of the RTL"
	@echo "  make clean                    - remove the builds and logs"

WAVE ?= surfer
wave:
	@f=$$(ls -t tb_gpnae.fst tb_gpnae.vcd 2>/dev/null | head -1); \
	if [ -n "$$f" ]; then echo "-- Opening $$f"; $(WAVE) $$f; else echo "-- No waveform: run make verilator TRACE=1 first"; fi

verilator:
	@echo "-- Verilator simulation for GPNAE, $(FMT)"
	@mkdir -p $(VERILATOR_DIR)
	$(VERILATOR) $(VERILATOR_FLAGS) $(DESIGN_FILES) $(TB_DIR)/top/$(TESTBENCH) -o $(TOP_MODULE)_sim
	$(VERILATOR_DIR)/./$(TOP_MODULE)_sim $(SIM_ARGS)

# VCS: TB_gpnae with the same define, include paths and plusargs; EXTRA_FLAGS' -G overrides become -pvalue+, its -D defines +define+.
VCS_DIR  = $(PRJ_DIR)/VCS
VCS_XTRA = $(call vcs_g,$(TOP_MODULE),$(EXTRA_FLAGS)) $(patsubst -D%,+define+%,$(filter -D%,$(EXTRA_FLAGS))) $(filter +define+%,$(EXTRA_FLAGS))
vcs:
	@echo "-- VCS simulation for GPNAE, $(FMT)"
	$(call vcs_build,$(TOP_MODULE),$(VCS_DIR),$(DESIGN_FILES) $(TB_DIR)/top/$(TESTBENCH),$(FMT_DEF) +incdir+$(SRC_DIR) +incdir+$(TB_DIR) $(VCS_XTRA))
	$(VCS_DIR)/sim $(VCS_RUN) $(SIM_ARGS)

PYTHON ?= python3

barrel-mac:
	@mkdir -p $(VERILATOR_DIR)_bm
	$(PYTHON) scripts/barrel_mac_vectors.py $(FMT)
ifeq ($(SIM),vcs)
	$(call vcs_build,TB_barrel_mac,$(VCS_DIR)_bm,$(DESIGN_FILES) $(TB_DIR)/units/TB_barrel_mac.sv,$(FMT_DEF))
	$(VCS_DIR)_bm/sim $(VCS_RUN)
else
	$(VERILATOR) --binary --timing --assert -j 1 --build-jobs $(shell nproc) -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND $(FMT_DEF) \
	  --top-module TB_barrel_mac --Mdir $(VERILATOR_DIR)_bm $(DESIGN_FILES) $(TB_DIR)/units/TB_barrel_mac.sv -o sim
	$(VERILATOR_DIR)_bm/sim
endif

LINT_TOPS = fixedPointMultiplyAdd gpnae_horner barrel_mac gpnae_exp_split gpnae_coef_mem gpnae_desc_tab gpnae_act_in gpnae_post gpnae
# make lint SIM=vcs: VCS's +lint=all of each top, with and without SYNTHESIS (commonLib's scripts/vcs_lint.py; reported until vcs_lint_baseline.txt holds it)
# gpnae is linted through testbenches/lint/gpnae_lint_top.sv: VCS rejects a top whose interface ports are unconnected (Error-[SV-UIP])
lint:
ifeq ($(SIM),vcs)
	@rc=0; for t in $(LINT_TOPS) $(if $(filter bf16,$(FMT)),gpnae_tail); do \
	  top=$$t; ex=; if [ $$t = gpnae ]; then top=gpnae_lint_top; ex=$(TB_DIR)/lint/gpnae_lint_top.sv; fi; \
	  $(call vcs_lint,$$t $(FMT),$$top,$(DESIGN_FILES) $$ex,+define+SYNTHESIS $(FMT_DEF)) || rc=1; \
	  $(call vcs_lint,$$t $(FMT) sim,$$top,$(DESIGN_FILES) $$ex,$(FMT_DEF)) || rc=1; done; exit $$rc
else
	@for t in $(LINT_TOPS) $(if $(filter bf16,$(FMT)),gpnae_tail); do \
	  bash $(LIB)/scripts/lint.sh "lint $$t $(FMT)" -Wall -Wno-fatal -DSYNTHESIS $(FMT_DEF) --top-module $$t $(PRJ_DIR)/scripts/lint_waivers.vlt $(DESIGN_FILES) || exit 1; \
	  bash $(LIB)/scripts/lint.sh "lint $$t $(FMT) sim" -Wall -Wno-fatal $(FMT_DEF) --top-module $$t $(PRJ_DIR)/scripts/lint_waivers.vlt $(DESIGN_FILES) || exit 1; done
	@$(PYTHON) $(LIB)/scripts/declared_first.py --label "gpnae $(FMT)" --top gpnae $(patsubst +define+%,-D %,$(FMT_DEF)) -D SYNTHESIS $(DESIGN_FILES)
	@# The top bench elaborates: its hierarchical references into the lane resolve (a renamed lane signal broke every lane point, 2026-12-18).
	@if verilator --lint-only --timing --assert --sv -Wno-fatal -Wno-lint -Wno-style $(FMT_DEF) -I$(SRC_DIR) -I$(TB_DIR) --top-module $(TOP_MODULE) \
	  $(DESIGN_FILES) $(TB_DIR)/top/$(TESTBENCH) 2>&1 | command grep '%Error'; then echo "lint TB_gpnae $(FMT): FAIL"; exit 1; \
	else echo "lint TB_gpnae $(FMT): elaborates"; fi
	@t=$$(mktemp -d); sed 's/^endmodule/  logic lint_planted;\nendmodule/' $(SRC_DIR)/lane/gpnae.sv > $$t/gpnae.sv; \
	if verilator --lint-only -Wall -Wno-fatal -DSYNTHESIS $(FMT_DEF) --top-module gpnae $(PRJ_DIR)/scripts/lint_waivers.vlt $(filter-out $(SRC_DIR)/lane/gpnae.sv,$(DESIGN_FILES)) \
	  $$t/gpnae.sv 2>&1 | command grep -q "UNUSEDSIGNAL.*lint_planted"; then echo "lint control OK: a warning planted in gpnae.sv shows through the waivers"; \
	else echo "lint control FAIL: a warning planted in gpnae.sv did not show"; rm -rf $$t; exit 1; fi; \
	if verilator --lint-only -Wall -Wno-fatal $(FMT_DEF) --top-module gpnae $(PRJ_DIR)/scripts/lint_waivers.vlt $(filter-out $(SRC_DIR)/lane/gpnae.sv,$(DESIGN_FILES)) \
	  $$t/gpnae.sv 2>&1 | command grep -q "UNUSEDSIGNAL.*lint_planted"; then echo "lint control OK (sim): a warning planted in gpnae.sv shows through the waivers without SYNTHESIS"; \
	else echo "lint control FAIL (sim): a warning planted in gpnae.sv did not show without SYNTHESIS"; rm -rf $$t; exit 1; fi; rm -rf $$t
endif

# check-fmt: the allowlist is the package and commonLib's units, and GPNAE's define-selected math modules.
FMT_ALLOW = ^(commonLib/.*|src/(lane/gpnae_act_in|lane/gpnae_post|memory/gpnae_coef_def_pkg|memory/gpnae_coef_mem|lane/gpnae_horner)\.sv)$$
check-fmt:
	@bash $(LIB)/scripts/check_fmt.sh $(PRJ_DIR) '$(FMT_ALLOW)' && echo "check-fmt OK: the tree passes" || { echo "check-fmt FAIL: the tree"; exit 1; }
	@t=$$(mktemp -d); mkdir -p $$t/src/lane; cp $(SRC_DIR)/lane/gpnae.sv $$t/src/lane/; echo '// EXP_W' >> $$t/src/lane/gpnae.sv; \
	if bash $(LIB)/scripts/check_fmt.sh $$t '$(FMT_ALLOW)' > $$t/c4.log; then echo "check-fmt FAIL: C4 planted EXP_W passed"; exit 1; \
	elif ! /usr/bin/grep -q '^check-fmt: 1 RTL files outside the allowlist, 1 naming a precision$$' $$t/c4.log; then echo "check-fmt FAIL: C4 failed for another reason"; cat $$t/c4.log; exit 1; \
	else echo "check-fmt OK: C4 planted EXP_W in gpnae.sv fails"; fi; rm -rf $$t

check-hier:
	@$(PYTHON) $(PRJ_DIR)/scripts/check_hier.py --verilator $(VERILATOR) --out $(PRJ_DIR)/Verilator_hier --files $(DESIGN_FILES)

fit:
	$(PYTHON) scripts/fit_poly_coeffs.py

clean:
	-rm -rf $(VERILATOR_DIR) $(VERILATOR_DIR)_bm $(PRJ_DIR)/Verilator_hier $(PRJ_DIR)/VCS $(PRJ_DIR)/VCS_bm
	-rm -f *.vcd *.fst

.PHONY: default help wave verilator vcs barrel-mac lint check-fmt check-hier fit clean regression regression-summary

# make regression: selftest, check-model and per format the barrel MAC, each tier's gate, protocol, load, cycles and the two faults.
FORMATS  = fp32 bf16 int8
# Only FMT= on make's command line narrows it, not an exported FMT.
REG_FMT  = $(if $(filter command line,$(origin FMT)),$(FMT))
comma := ,
empty :=
space := $(empty) $(empty)
REG_SELECT  = --formats $(subst $(space),$(comma),$(strip $(or $(REG_FMT),$(FORMATS))))
REG_DIR    ?= $(TB_DIR)/results/regression
REG_SUMMARY = $(PYTHON) regression.py --action summary --results $(REG_DIR) $(REG_SELECT) --sim $(SIM)
ifneq ($(filter regression,$(MAKECMDGOALS)),)
ifeq ($(origin REG_RUN),undefined)
REG_RUN := $(shell date +%Y%m%d-%H%M%S)-$(shell echo $$PPID)
endif
REG_POINTS := $(shell $(PYTHON) regression.py --action points $(REG_SELECT))
endif

# One point, e.g. make regression/bf16/lane-t0: runs in a private copy of the tree, writes $(REG_DIR)/<point>.log and .json.
regression/%:
	@$(PYTHON) regression.py --action point --name $* --results $(REG_DIR) --sim $(SIM)$(if $(REG_RUN), --run $(REG_RUN))$(if $(filter regression,$(MAKECMDGOALS)), --keep-going)

regression: $(addprefix regression/,$(REG_POINTS))
	@$(REG_SUMMARY) --run $(REG_RUN)

# The table of the results already in REG_DIR; fails on any FAIL or NOT RUN.
regression-summary:
	@$(REG_SUMMARY)$(if $(REG_RUN), --run $(REG_RUN))
