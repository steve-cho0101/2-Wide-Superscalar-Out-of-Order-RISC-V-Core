# 10 ns clock; inputs and outputs take 20% of the cycle outside the core.
current_design core_top
set clk_period 10.0
create_clock -name core_clock -period $clk_period [get_ports clk]
create_clock -name vclk -period $clk_period
set_input_delay  [expr {$clk_period * 0.2}] -clock vclk [all_inputs -no_clocks]
set_output_delay [expr {$clk_period * 0.2}] -clock vclk [all_outputs]
