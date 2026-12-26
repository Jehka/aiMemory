# AI-Assisted Memory System

A 64×16 memory fronted by a **hardware perceptron that learns, online, whether a
speculative fetch is worth the energy it costs.**

Verilog-2001 · verified against a reference model · implemented on a Zynq-7020 with
timing closed at 100 MHz.

---

## The idea

Prefetching is easy. Knowing *when not to* is the hard part, and it is the part that
decides whether a prefetcher is a performance win or a power regression wearing a
costume — an unused prefetch still costs a full array activation.

So the design splits the problem in two:

| Question | Block | Mechanism |
|---|---|---|
| *What* should we fetch early? | `stride_predictor` | a table of per-stream delta learners, each held by a 2-bit saturating confidence counter |
| *Is it worth fetching at all?* | `perceptron_gate` | single-layer perceptron over predictor state, trained online by the perceptron rule |

The gate is a real perceptron predictor in the Jiménez & Lin sense — the same
structure used in perceptron branch predictors. Weights are 8-bit signed, trained
continuously from the outcome of each prefetch it issues. No offline training, no
software in the loop, no weights baked in at synthesis.

```
                    ┌─────────────────────┐
  req_addr  ───────▶│  prefetch buffer    │──── hit: 1 cycle ────┐
  req_we            │  (4 × {addr,data})  │                      │
  req_wdata         └─────────────────────┘                      ▼
       │                      ▲ fill                          resp_data
       │                      │                                  ▲
       │            ┌─────────┴─────────┐                        │
       ├───────────▶│   ram_64x16       │──── miss: 2 cycles ────┘
       │            │   (BRAM-inferred) │
       │            └───────────────────┘
       │                      ▲ pred_addr
       │            ┌─────────┴─────────┐
       └───────────▶│ stride_predictor  │──ext_feat──▶┌──────────────────┐
                    │  delta + conf     │             │ perceptron_gate  │
                    └───────────────────┘◀────────────│  prefetch_en     │
                                      train(outcome)  └──────────────────┘
```

The array's read path is two registered stages deep on purpose, so it behaves like a
real macro: address in at *T*, data out at *T+2*. A buffer hit returns in 1 cycle.
Without that asymmetry there would be nothing for a prefetcher to hide.

---

## Results

Every number below comes from one simulation run over identical traffic in three
configurations: plain memory, ungated stride prefetcher, and perceptron-gated.

<!-- 02 -->
![Simulation results](docs/img/02-sim-results.png)

The screenshot predates [fix 5](#5-the-simulator-was-scoring-with-old-weights), which changed
the gated run's tagged-streams row and its prefetch total. The tables below are current, from
[docs/sim-results.txt](docs/sim-results.txt). `REPORT.md` and `REPORT.pdf` also keep the earlier figures.

### Latency

| Access pattern | Baseline | Gated | Hit rate |
|---|---|---|---|
| stride +1 | 2.00 cyc | **1.03** | 96 % |
| stride +3 | 2.00 cyc | **1.06** | 93 % |
| pseudo-random | 2.00 cyc | 1.93 | 6 % |
| dependent (pointer-chase) | 2.00 cyc | **1.05** | 94 % |
| bursty (runs of 4, then a jump) | 2.00 cyc | **1.58** | 41 % |
| 3 interleaved streams, tagged | 2.00 cyc | **1.27** | 72 % |
| 3 interleaved streams, untagged | 2.00 cyc | 1.94 | 5 % |
| **overall, 832 reads** | **2.00 cyc** | **1.43** | 57 % |

**28.6 % lower mean read latency**, ~48 % on cleanly strided access. The random row is
the important negative result: on unpredictable traffic the design doesn't degrade,
it stops trying.

### Concurrent streams

The last two rows are the same three interleaved access streams run twice — once with
each stream carrying its own requester ID, once with all of them collapsed onto ID 0,
which is exactly how a single global stride detector sees the world:

| 3 interleaved streams | Untagged (one detector) | **Tagged (table)** |
|---|---|---|
| prefetches issued | 3 | **110** |
| hit rate | 5 % | **72 %** |
| mean latency | 1.94 cyc | **1.27 cyc** |

With one detector, every delta is the gap *between* streams rather than the stride
*within* any of them. Confidence never saturates, the prefetcher goes quiet, and
nothing reports an error — it just silently stops working. The per-stream table makes
the same traffic prefetchable.

Throughput, measured on the dependent pattern where each access waits for the
previous response: **392 → 301 cycles, a 1.30× speedup.**

### What the perceptron is actually for

Array activations are the proxy for dynamic energy. This is the comparison that
justifies the gate existing at all:

| | Baseline | Ungated prefetch | **Gated** |
|---|---|---|---|
| array activations | 896 | 961 (+7.3 %) | **931 (+3.9 %)** |
| prefetches issued | 0 | 574 | 511 |
| prefetches wasted | 0 | 65 | **35** |
| prefetch accuracy | — | 88.7 % | **93.2 %** |
| mean read latency | 2.00 cyc | 1.38 cyc | 1.43 cyc |

**The gate gives up 2 points of latency benefit and cuts speculative energy overhead
by 47 %.**

The bursty pattern isolates the mechanism, because it is built to fool a saturating
counter — confidence stays high through each run and keeps predicting straight
through the break:

| bursty pattern | Ungated | Gated |
|---|---|---|
| prefetches issued | 125 | **84** |
| array reads | 186 | **159 (−15 %)** |
| mean latency | 1.47 cyc | 1.58 cyc (+7 %) |

The gate learns that "confidence is high" isn't sufficient here and throttles itself,
trading 7 % latency for 15 % fewer array reads. A confidence counter can't express
that trade-off — it has one threshold and no notion of cost. That is the concrete
answer to *why does this need a perceptron.*

---

## Verification

Self-checking testbench with a reference model and an expectation FIFO on the
response channel. Seven access patterns × three configurations.

**2496 responses checked, 0 data mismatches.**

---

## Implementation (Vivado 2025.2, xc7z020clg484-1)

Out-of-context synthesis and implementation. Post-route:

| Resource | Used | Available | Util % |
|---|---|---|---|
| Slice LUTs | 535 | 53200 | 1.01 |
| Slice registers | 679 | 106400 | 0.64 |
| Occupied slices | 287 | 13300 | 2.16 |
| Block RAM (RAMB18) | 1 | 280 | 0.36 |
| DSPs | 0 | 220 | 0.00 |

| Timing | |
|---|---|
| Constraint | 10.000 ns (100 MHz) |
| WNS | **+0.174 ns** |
| WHS | +0.098 ns |
| Failing endpoints | **0 of 1326** |

Where the logic actually goes:

| Module | LUTs | Registers |
|---|---|---|
| `u_gate` (perceptron) | 268 | 72 |
| `u_stride` (4-stream table) | 54 | 74 |
| top level (buffer, arbitration, counters) | 213 | 533 |

**The perceptron is half the LUTs in the design** — the dot product and the
saturating weight updates are genuinely the expensive part, not the memory or the
predictor. The 4-entry stride table costs 54 LUTs, which is close to free for what it
buys (see the interleaved-stream result above).

The array inferred to a single RAMB18E1 in `NO_CHANGE` mode with no distributed-RAM
fallback — the direct result of keeping reset off the storage block. No DSPs: the
perceptron's 8-bit signed accumulation maps to CARRY4 chains, which is correct for
arithmetic this narrow.

Worth being honest about the register count: **288 of the 679 flip-flops are the nine
32-bit performance counters**, which is why the top level dominates the register
column. They exist to produce the numbers above and would be stripped from a real
build. The memory system proper is ~391 registers.

<!-- 06 --> <!-- 07 -->
![Implemented design](docs/img/06-device-view.png)
![Timing summary](docs/img/07-timing-summary.png)

---

## Five problems worth reading about

The parts of this that weren't obvious from the block diagram.

### 1. Prefetch distance — the predictor was right and still useless

The first version predicted one stride ahead. Hit rate: **0 %, with 125 prefetches
issued, every one wasted.** The predictions were *correct*; they just arrived late.
A fetch launched in the idle slot after a request lands 3 cycles later, and with the
requester issuing every 2 cycles, the demand it was meant to serve had already gone
to the array.

Fix: run `PF_DIST = 2` strides ahead. The lesson is that prefetch timing is a
property of the *system* — array latency against request cadence — not of predictor
accuracy.

### 2. The perceptron locked itself off permanently

The gate only learns from prefetches it issues. Early on it hit a bad patch, drove
the weights negative, stopped prefetching, and therefore stopped generating any
training data. It sat at **6 hits out of 128 reads** on a clean sequential walk, with
no path back.

Fix: epsilon-greedy exploration — one forced probe every 8 suppressed opportunities.
Bounded cost, and it guarantees the gate can always rediscover a pattern that has
become predictable again. Same workload afterwards: 96 %.

A related earlier failure: the original feature vector was a 4-bit outcome history,
which didn't work because prefetches resolve several cycles after the decision, so
the history at training time had already moved on from the history the decision used.
Most features are now predictor *state* (confidence, stride match), with only 2
history bits to keep that skew bounded.

### 3. Raising a parameter that did nothing

`PF_ENTRIES` was raised from 4 to 8 to hold more concurrent streams, and the hit rate
barely moved. The write pointer and hit index were declared `[1:0]`, so the pointer
wrapped at 3 and the upper four entries were never written. No warning, no error —
the buffer was simply a quarter of its nominal size, and 105 of 132 prefetches were
being evicted before use.

Fix: derive the index width from the parameter (`$clog2(PF_ENTRIES)`). The
interleaved-stream hit rate went 17 % → 64 % on the same RTL otherwise (72 % after fix 5). Worth
remembering that a parameter is only parameterised as far as the widths that depend
on it.

### 4. The learning rule closed a combinational loop

First implementation run missed 100 MHz at WNS −1.316 ns. Investigating turned up
**two unrelated violations**, and only one was a design problem:

**The loud one was fake.** Worst path was `req_addr[0]` → `req_ready`: three logic
levels, **0.372 ns of logic delay**, sitting under 8 ns of assumed I/O budget from
my own XDC. The constraint was failing, not the design.

**The quiet one was real.** Underneath it, at −0.244 ns: `w_reg` → dot product →
`w_bias` → `w_reg/CE`. The training rule evaluates `(sign(y) != outcome) || |y| ≤ θ`
and uses the result as the **clock enable of the weight registers** — so the weights
drive a dot product that drives their own enables, through a net fanning out to 48
loads.

Fix: pipeline the training by one cycle. Stage 1 evaluates the dot product and
registers the score; stage 2 does the cheap comparison and applies the update.

| | Before | After |
|---|---|---|
| WNS | −1.316 ns | **+0.410 ns** |
| Failing endpoints | 45 | **0** |
| Fmax | 88.4 MHz | **104.3 MHz** |

(Those two columns are the single-stream design, before and after the pipelining fix.
Adding the per-stream table and the deeper buffer later spent some of that margin —
the final design closes at +0.174 ns, 101.8 MHz.)
| Slice LUTs | 435 | **424** |
| Slice registers | 496 | 515 |

The +19 registers are exactly the pipeline stage. LUTs went *down* by 11, because the
comparator no longer drives 48 enable loads. Training events are sparse — one per
resolved prefetch — so the extra cycle is functionally invisible: re-simulation gives
the same 0 mismatches and near-identical behaviour.

Two things to take from this. **Worst-path reporting shows you the biggest number,
not the most informative one** — the artificial violation hid the real one. And the
area cost of a hardware perceptron is trivial; what constrains it is that the learning
rule closes a loop through the weights, which has to be broken by pipelining rather
than by narrowing the arithmetic.

### 5. The simulator was scoring with old weights

The live score was written as `assign y_now = dot(x_now)`, where `dot()` read the weights
from module scope. A continuous assignment only wakes when something in its own expression
changes, and the weights weren't in it. So after every training step, simulation kept using
the old score until the features next changed. Synthesis has no such notion and built the
right circuit, so the simulation and the hardware disagreed.

It showed up when an independent model of the design made different prefetches. A netlist of
the gate synthesised with Yosys sided with the model.

Fix: write the sum in an `always @*` block, which does watch the weights. Yosys proves the old
and new gates equivalent, so the implementation results above still stand. Simulation now matches
the netlist on every prefetch and hit. On tagged streams the hit rate went 64 % → 72 %; overall
latency went 1.44 → 1.43 cycles.

---

## Running it

```bash
make sim      # Icarus Verilog — prints the full 3-way results table
make wave     # GTKWave on waves.vcd with the prepared signal layout
make xsim     # Vivado simulator
make synth    # OOC synthesis + implementation + reports
```

Vivado flow, from the repo root:

```tcl
cd {path/to/ai_memory_pbl1}
source synth/synth_ooc.tcl
```

Reports land in `synth_out/`. The run is **out-of-context** deliberately: the top
level exposes ~200 port bits of performance counters, and letting Vivado place those
on physical pins would both wreck the utilisation figure and produce a bitstream that
destabilises the board.

<!-- 08 -->
![Utilization](docs/img/08-utilization.png)

---

## Layout

```
rtl/
  ram_64x16.v          64×16 array, 2-cycle registered read, BRAM-friendly
  stride_predictor.v   per-stream delta learner table + confidence counters
  perceptron_gate.v    the AI decision mechanism
  ai_memory_top.v      integration, prefetch buffer, arbitration, counters
tb/
  tb_ai_memory.v       self-checking, 7 patterns × 3 configurations
synth/
  synth_ooc.tcl        synth + implement + reports, one command
  ai_memory.xdc        constraints
docs/sim-results.txt   current simulation output
REPORT.md              full write-up with methodology and analysis
```

Key parameters: `NS` (streams tracked, 4), `PF_DIST` (prefetch distance, 2), `PF_ENTRIES` (buffer depth, 8),
`THETA` (perceptron dead zone, 24), `PROBE` (exploration period, 8).

---

## Known limits

- **Streams must be tagged.** The table is indexed by requester ID. Untagged traffic
  needs a hash of the upper address bits instead, which aliases when two streams share
  a region. `NS = 4` streams tracked; a fifth concurrent stream evicts another.
- **`PF_DIST` is fixed at elaboration**, tuned to a 2-cycle array and a 2-cycle
  request cadence. Making it adaptive is the natural extension, and is another thing
  the perceptron could learn.
- **Activation count is a proxy for energy**, not a power measurement. Real numbers
  need post-route simulation with a SAIF fed back into `report_power`.
- **101.8 MHz is where it landed, not a ceiling.** Finding the true Fmax means
  tightening `-period` until slack goes negative.
- **Overhead is disproportionate at this scale.** The predictor and perceptron cost
  more than the 1 Kbit they optimise. That cost is roughly constant, not
  proportional — on a 32 KB L1 it would vanish. This is a scale model of something
  that only pays off on a real cache.

---

Built for PBL-1, FPGA and SoC Design (B.Tech ECE, Semester VII).
Full methodology and analysis in [REPORT.md](REPORT.md).
