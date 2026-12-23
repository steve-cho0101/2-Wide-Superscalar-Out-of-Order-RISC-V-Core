# Build and test flow. Tools: Verilator 5, a RISC-V GCC, Python 3.
#
#   make lint                 Verilator lint of the RTL
#   make sw                   build every program in sw/tests/
#   make sim  TEST=smoke      run one program on the core (WAVE=1 for wave.vcd,
#                             MEM_LATENCY=30 for slow memory, PRED=0/1/2 for
#                             no prediction / bimodal / TAGE, CACHES=1 for the
#                             I-cache and D-cache, ICACHE=/DCACHE= their bytes,
#                             MSHRS= D-cache misses at once, WIDTH=1 for the
#                             1-wide core)
#   make iss  TEST=smoke      run one program on the reference model
#   make check TEST=smoke     both, then compare the commit traces
#   make test                 check every program
#   make check TEST=rand_7    a random program (scripts/gen_random.py, seed 7)
#   make random N=100         random programs with seeds START..START+N-1 (START=1)
#   make perf                 IPC, cache and stall tables for every program: each
#                             predictor, memory latency 1 to 50 with and without
#                             caches (scripts/perf_table.py; WIDTH=1 for 1-wide)
#   make unit UNIT=alu        run tb/unit/alu_tb.sv
#   make synth                Yosys: cells, SRAM bits and longest path per block
#                             (scripts/synth.py; needs yosys and sv2v)
#   make pnr                  OpenROAD place and route, Nangate 45 nm: area,
#                             clock, GDSII (pnr/; needs sv2v and Docker; ~40 min)
#   make clean

TEST       ?= smoke
N          ?= 20
START      ?= 1
UNIT       ?= alu
MAX_CYCLES ?= 100000
MEM_LATENCY ?= 1
# Branch predictor: 0 none, 1 bimodal, 2 TAGE
PRED       ?= 2
# Caches: 0 none, 1 I-cache and D-cache (sizes in bytes)
CACHES     ?= 0
ICACHE     ?= 4096
DCACHE     ?= 4096
MSHRS      ?= 4
# Superscalar width: instructions fetched, renamed, dispatched and committed per cycle (1 or 2)
WIDTH      ?= 2

RISCV_PREFIX ?= riscv64-unknown-elf-
CC      := $(RISCV_PREFIX)gcc
OBJCOPY := $(RISCV_PREFIX)objcopy
OBJDUMP := $(RISCV_PREFIX)objdump
PYTHON  ?= python3
VERILATOR ?= verilator
# OpenROAD-flow-scripts image (pinned: the results in the README come from it)
PNR_IMAGE ?= openroad/orfs@sha256:60412864ad8263fdcb9a8e94458be1feee635479593f21f462f13b97b4c2fd34

BUILD := build

# RTL: the package first, then everything else.
RTL := rtl/core_pkg.sv $(sort $(filter-out rtl/core_pkg.sv,$(shell find rtl -name '*.sv')))

# Unused-signal warnings are off: blocks take whole shared structs (uop_t,
# cdb_t, ...) and use only the fields they need.
VERILATOR_FLAGS := -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM --timing -j 0

# Programs: sw/tests/<name>.S (standalone) or sw/tests/<name>.c (with crt0)
TESTS  := $(sort $(basename $(notdir $(wildcard sw/tests/*.S sw/tests/*.c))))
CFLAGS := -march=rv32im_zicsr -mabi=ilp32 -O2 -nostdlib -nostartfiles -ffreestanding \
          -mno-relax -T sw/common/link.ld

.PHONY: all lint sw sim iss check test random perf unit synth pnr clean
.SECONDARY:

all: lint

# ---------------------------------------------------------------------------
# RTL
# ---------------------------------------------------------------------------
lint:
	$(VERILATOR) --lint-only $(VERILATOR_FLAGS) --top-module soc_top $(RTL)

# One simulator build per memory latency, predictor and cache setup (compile-time parameters)
SIM_DIR := $(BUILD)/sim/lat$(MEM_LATENCY)_p$(PRED)$(if $(filter 1,$(CACHES)),_c$(ICACHE)_$(DCACHE)_m$(MSHRS))$(if $(filter-out 1,$(WIDTH)),_w$(WIDTH))
SIM_BIN := $(SIM_DIR)/Vtb_top

# Rebuilt from an empty folder: Verilator's incremental rebuild of a --binary
# sometimes breaks after an RTL change (make reads the old binary as a makefile)
$(SIM_BIN): $(RTL) tb/tb_top.sv
	@rm -rf $(SIM_DIR)
	@mkdir -p $(BUILD)/sim
	$(VERILATOR) --binary $(VERILATOR_FLAGS) --trace-vcd --top-module tb_top \
	  -GMEM_LAT=$(MEM_LATENCY) -GPRED=$(PRED) -GCACHES=$(CACHES) -GIC_BYTES=$(ICACHE) -GDC_BYTES=$(DCACHE) -GMSHRS=$(MSHRS) -GWIDTH=$(WIDTH) --Mdir $(SIM_DIR) -o Vtb_top $(RTL) tb/tb_top.sv

sim: $(SIM_BIN) $(BUILD)/sw/$(TEST).hex
	$(SIM_BIN) +HEX=$(BUILD)/sw/$(TEST).hex +TRACE=$(BUILD)/sim/$(TEST).trace \
	  +MAX_CYCLES=$(MAX_CYCLES) $(if $(WAVE),+WAVE)

unit:
	@rm -rf $(BUILD)/unit/$(UNIT)            # from scratch: incremental --binary rebuilds break
	@mkdir -p $(BUILD)/unit
	$(VERILATOR) --binary $(VERILATOR_FLAGS) --trace-vcd --top-module $(UNIT)_tb \
	  --Mdir $(BUILD)/unit/$(UNIT) -o V$(UNIT)_tb $(RTL) tb/unit/$(UNIT)_tb.sv
	$(BUILD)/unit/$(UNIT)/V$(UNIT)_tb

# ---------------------------------------------------------------------------
# Programs
# ---------------------------------------------------------------------------
sw: $(TESTS:%=$(BUILD)/sw/%.hex)

$(BUILD)/sw/%.elf: sw/tests/%.S sw/common/link.ld
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) $< -o $@

$(BUILD)/sw/%.elf: sw/tests/%.c sw/common/crt0.S sw/common/link.ld
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) sw/common/crt0.S $< -o $@

# Random programs: generated from the seed in the name
$(BUILD)/random/rand_%.S: scripts/gen_random.py
	@mkdir -p $(dir $@)
	$(PYTHON) scripts/gen_random.py --seed $* --io > $@

$(BUILD)/sw/%.elf: $(BUILD)/random/%.S sw/common/link.ld
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) $< -o $@

$(BUILD)/sw/%.hex: $(BUILD)/sw/%.elf
	$(OBJCOPY) -O binary $< $(BUILD)/sw/$*.bin
	$(PYTHON) scripts/bin2hex.py $(BUILD)/sw/$*.bin $@
	$(OBJDUMP) -d $< > $(BUILD)/sw/$*.dump

# ---------------------------------------------------------------------------
# Reference model and comparison
# ---------------------------------------------------------------------------
iss: $(BUILD)/sw/$(TEST).hex
	@mkdir -p $(BUILD)/iss
	$(PYTHON) scripts/iss.py $< > $(BUILD)/iss/$(TEST).trace

check: sim iss
	$(PYTHON) scripts/compare_trace.py $(BUILD)/sim/$(TEST).trace $(BUILD)/iss/$(TEST).trace

test:
	@fail=0; for t in $(TESTS); do \
	  echo "=== $$t"; \
	  $(MAKE) --no-print-directory check TEST=$$t || fail=1; \
	done; exit $$fail

random:
	$(PYTHON) scripts/run_random.py --start $(START) --count $(N) --latency $(MEM_LATENCY) --pred $(PRED) \
	  --caches $(CACHES) --icache $(ICACHE) --dcache $(DCACHE) --mshrs $(MSHRS) --width $(WIDTH)

perf:
	$(PYTHON) scripts/perf_table.py --width $(WIDTH)

synth:
	$(PYTHON) scripts/synth.py

# Results in build/pnr (GDSII: results/nangate45/core/base/6_final.gds)
pnr:
	$(PYTHON) scripts/synth.py --verilog $(BUILD)/pnr/rtl.v
	docker run --rm --platform linux/amd64 -v $(CURDIR):/work $(PNR_IMAGE) bash -c \
	  'cd /OpenROAD-flow-scripts/flow && source ../env.sh > /dev/null && \
	   make DESIGN_CONFIG=/work/pnr/config.mk WORK_HOME=/work/$(BUILD)/pnr'
	$(PYTHON) scripts/pnr_report.py

clean:
	rm -rf $(BUILD) wave.vcd
