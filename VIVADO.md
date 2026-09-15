# Getting this into Vivado

Two routes. The scripted one is what I'd use for the report numbers;
the GUI one is what I'd use to look at waveforms and schematics.

## Route 1 — scripted (utilisation + timing, 2 minutes)

From the project root:

    vivado -mode batch -source synth/synth_ooc.tcl

Everything lands in `synth_out/`. The console prints utilisation, WNS
and Fmax at the end. Reports worth reading:

| file | what it tells you |
|---|---|
| `post_route_util.rpt` | LUT / FF / BRAM — the real answer to report section 5.4 |
| `post_route_timing.rpt` | WNS, and whether 100 MHz closes |
| `post_route_top10_paths.rpt` | the 10 worst paths — check whether `u_gate/dot` is on them |
| `post_route_power.rpt` | vectorless power estimate |

This runs **out-of-context**: no I/O buffers, no pin assignment. That's
deliberate. The design has ~200 top-level port bits (the counters), and
letting Vivado auto-place those on physical pins is how you end up with
a bitstream that destabilises the board.

If 100 MHz closes with slack to spare, tighten `-period` in
`synth/ai_memory.xdc` and re-run until WNS goes negative. That gives you
a real Fmax instead of "it met the constraint I happened to pick".

## Route 2 — GUI project

1. **Create Project** → RTL Project → *uncheck* "do not specify sources".
2. **Add Sources** → add `rtl/ram_64x16.v`, `rtl/stride_predictor.v`,
   `rtl/perceptron_gate.v`, `rtl/ai_memory_top.v`.
3. **Add Simulation Sources** → `tb/tb_ai_memory.v`, set it as simulation-only.
4. **Add Constraints** → `synth/ai_memory.xdc`.
5. Part: `xc7z020clg484-1` (ZedBoard). Board file optional — not needed here.
6. In Sources, right-click `ai_memory_top` → **Set as Top**.
   Right-click `tb_ai_memory` → **Set as Top** under the Simulation Sources set.
7. Flow Navigator → **Run Simulation → Run Behavioral Simulation**. The
   results table prints in the Tcl console; add `dut/pred_addr`,
   `dut/prefetch_en`, `dut/resp_hit` to the waveform window for the
   screenshots the PBL asks for.
8. For synthesis in the GUI, set the synth run to out-of-context:
   Settings → Synthesis → `-mode out_of_context`. Otherwise Vivado
   inserts IOBs for all 200-odd port bits and the utilisation number
   becomes meaningless.

## Things that will bite you

- **Stale submodule checkpoints.** If you ever wrap this in a block
  design or an OOC submodule run, `reset_run synth_1` alone does not
  invalidate the submodule `.dcp` — you have to reset that run by name
  too, or you'll be reading timing from a build you already changed.
- **BRAM inference.** `ram_64x16` has no reset on the storage block, on
  purpose. If you add one, Vivado drops to distributed RAM and the LUT
  count jumps. Check `post_synth_util.rpt` shows 1 × RAMB18 (or LUTRAM
  if it decides 64×16 is too small for a block — at this size either is
  legitimate, just say which one you got).
- **Don't add pin LOCs to `ai_memory.xdc`.** If you want a board build,
  make a wrapper with a handful of ports and a separate XDC.

## If timing fails

The suspect is the perceptron dot-product adder tree in
`perceptron_gate.dot()` — six 8-bit signed terms summed combinationally,
feeding the `y_now >= 0` comparison. Fix: register the sum and let
`prefetch_en` be one cycle late. The decision is speculative, so a
stale-by-one-cycle gate costs nothing functionally — you'd just bump
`PF_DIST` if it shifts the prefetch timing.
