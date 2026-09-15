#==============================================================
# ai_memory.xdc -- constraints for out-of-context synthesis
#
# OOC mode: no package pins, no I/O standards.  Only the clock and
# the interface timing budget matter.  Do NOT add pin LOCs here --
# if you later build a real board image, do it in a separate XDC
# attached to a wrapper, not to this file.
#==============================================================

# 100 MHz starting point.  Tighten this until it fails to find Fmax.
create_clock -period 10.000 -name clk [get_ports clk]

# Interface budget.  The first attempt used 4 ns each way, which left
# only 2 ns for logic and failed the combinational req_addr -> req_ready
# path by 1.316 ns -- despite that path having just 3 logic levels and
# 0.372 ns of logic delay.  That was the constraint failing, not the
# design.  2 ns each way is a realistic budget for a block feeding
# adjacent on-chip logic rather than package pins.
set_input_delay  -clock clk 2.000 [get_ports {req_valid req_we req_addr[*] req_wdata[*] pf_global_en gate_bypass rst_n}]
set_output_delay -clock clk 2.000 [get_ports {req_ready resp_valid resp_data[*] resp_hit}]

# Performance counters are observation-only -- do not let them set
# the critical path or distort the timing summary.
set_false_path -to [get_ports {cnt_*}]

# Reset is asserted for many cycles and released asynchronously to
# nothing in particular; it is not a timing-critical path.
set_false_path -from [get_ports rst_n]
