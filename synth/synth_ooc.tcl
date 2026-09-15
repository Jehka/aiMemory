#==============================================================
# synth_ooc.tcl -- out-of-context synth + implement for
#                  ai_memory_top, ZedBoard part (xc7z020clg484-1)
#
# Non-project mode.  Out-of-context means no I/O buffers and no pin
# placement, which is exactly what we want here: we are measuring the
# logic (LUT/FF/BRAM + Fmax), not building a board image.  It also
# sidesteps the trap where unconstrained top-level ports get
# auto-placed on arbitrary physical pins.
#
# Run:   vivado -mode batch -source synth/synth_ooc.tcl
# Or from the Vivado Tcl console:   source synth/synth_ooc.tcl
#==============================================================

set PART   xc7z020clg484-1
set TOP    ai_memory_top
set OUTDIR ./synth_out

file mkdir $OUTDIR

#--------------------------------------------------------------
# read sources
#--------------------------------------------------------------
read_verilog [glob ./rtl/*.v]
read_xdc     ./synth/ai_memory.xdc

#--------------------------------------------------------------
# synthesis
#--------------------------------------------------------------
synth_design -top $TOP -part $PART -mode out_of_context -flatten_hierarchy none

write_checkpoint -force $OUTDIR/post_synth.dcp
report_utilization      -file $OUTDIR/post_synth_util.rpt
report_timing_summary   -file $OUTDIR/post_synth_timing.rpt

puts "\n===== POST-SYNTH UTILISATION ====="
report_utilization
puts "\n===== POST-SYNTH WNS ====="
report_timing_summary -no_detailed_paths

#--------------------------------------------------------------
# implementation -- post-route numbers are the ones worth quoting
#--------------------------------------------------------------
opt_design
place_design
phys_opt_design
route_design

write_checkpoint -force $OUTDIR/post_route.dcp
report_utilization      -file $OUTDIR/post_route_util.rpt
report_timing_summary   -file $OUTDIR/post_route_timing.rpt
report_timing -max_paths 10 -nworst 10 -sort_by group \
              -file $OUTDIR/post_route_top10_paths.rpt
report_power            -file $OUTDIR/post_route_power.rpt

puts "\n===== POST-ROUTE UTILISATION ====="
report_utilization
puts "\n===== POST-ROUTE TIMING ====="
report_timing_summary -no_detailed_paths

#--------------------------------------------------------------
# headline numbers for the report
#--------------------------------------------------------------
set wns [get_property SLACK [get_timing_paths -delay_type max]]
set per [get_property PERIOD [get_clocks clk]]
puts "\n=============================================="
puts " WNS        : $wns ns"
puts " Constraint : $per ns"
if {$wns > -$per} {
    puts " Fmax       : [format %.1f [expr {1000.0/($per - $wns)}]] MHz"
}
puts " Reports in : $OUTDIR"
puts "=============================================="
