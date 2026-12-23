# OpenROAD-flow-scripts design config (make pnr). The repo is mounted at /work;
# build/pnr/rtl.v is the RTL as Verilog 2005 (scripts/synth.py --verilog).
export DESIGN_NICKNAME = core
export DESIGN_NAME     = core_top
export PLATFORM        = nangate45
export VERILOG_FILES   = /work/build/pnr/rtl.v
export SDC_FILE        = /work/pnr/constraint.sdc

export CORE_UTILIZATION       = 40
export PLACE_DENSITY_LB_ADDON = 0.20
export TNS_END_PERCENT        = 100

# The TAGE tag table (9 Kbit) and the ROB (7.7 Kbit) need several reads per
# cycle, so they are flip-flops, as in make synth; the default limit is 4 Kbit.
export SYNTH_MEMORY_MAX_BITS = 16384
