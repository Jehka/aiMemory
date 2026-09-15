RTL  := rtl/ram_64x16.v rtl/stride_predictor.v rtl/perceptron_gate.v rtl/ai_memory_top.v
TB   := tb/tb_ai_memory.v
TOP  := tb_ai_memory

.PHONY: all sim wave xsim clean

all: sim

# ---- Icarus Verilog ----
sim: sim.vvp
	vvp sim.vvp

sim.vvp: $(RTL) $(TB)
	iverilog -g2005 -Wall -o $@ $(RTL) $(TB)

wave: sim
	gtkwave waves.vcd waves.gtkw &

# ---- Vivado xsim ----
xsim:
	xvlog $(RTL) $(TB)
	xelab -debug typical $(TOP) -s $(TOP)_sim
	xsim $(TOP)_sim -runall

clean:
	rm -rf sim.vvp waves.vcd xsim.dir *.jou *.log *.pb *.wdb

# ---- Vivado out-of-context synthesis ----
.PHONY: synth
synth:
	vivado -mode batch -source synth/synth_ooc.tcl -nojournal -log synth_out/vivado.log
