# AI-Assisted 64×16 Memory System — Design Report

**PBL-1 · FPGA and SoC Design (CO2) · B.Tech ECE, Semester VII**

---

## 1. What the AI actually does

The brief asks for "an AI-based decision mechanism to optimize memory operations".
The mechanism here is a **single-layer perceptron that learns online, in hardware** —
the same predictor family used in perceptron branch predictors (Jiménez & Lin,
HPCA 2001). Real machine learning, small enough to synthesise, trained continuously
from its own outcomes, with no offline weights and no software in the loop.

The optimisation splits into two questions, handled by two blocks:

| Question | Block | Mechanism |
|---|---|---|
| *What* should we fetch early? | `stride_predictor` | a table of per-stream delta learners, each held by a 2-bit saturating confidence counter |
| *Is it worth fetching at all?* | `perceptron_gate` | perceptron over predictor state + outcome history, trained by the perceptron rule |

The second question is the interesting one and it is where the perceptron earns its
place. A prefetch that is never used still costs a full array activation, so an
ungated prefetcher is a power regression dressed up as a performance win. Section 5
measures exactly that: the design is simulated three ways — plain memory, ungated
stride prefetcher, and perceptron-gated — so the gate's contribution is isolated
rather than assumed.

---

## 2. Architecture

```
                    ┌─────────────────────┐
  req_addr  ───────▶│  prefetch buffer    │──── hit: 1 cycle ────┐
  req_we            │  (4 × {addr,data})  │                      │
  req_wdata         └─────────────────────┘                      ▼
       │                      ▲ fill                          resp_data
       │                      │                                  ▲
       │            ┌─────────┴─────────┐                        │
       ├───────────▶│   ram_64x16       │──── miss: 2 cycles ────┘
       │            │   (BRAM-friendly) │
       │            └───────────────────┘
       │                      ▲ pred_addr
       │            ┌─────────┴─────────┐
       └───────────▶│ stride_predictor  │──ext_feat──▶┌──────────────────┐
                    │  delta + conf     │             │ perceptron_gate  │
                    └───────────────────┘◀────────────│  prefetch_en     │
                                      train(outcome)  └──────────────────┘
```

**Memory array (`ram_64x16.v`).** 64 × 16, single port, synchronous. The read path
is deliberately two registered stages deep so the array behaves like a real macro:
address in at *T*, data out at *T+2*. Without that latency there is nothing for a
prefetcher to hide. The storage block has **no reset** — an async reset on the array
forces the tool to fall back to distributed RAM instead of inferring BRAM.

**Stride predictor (`stride_predictor.v`).** A table of `NS = 4` independent
detectors indexed by requester/transaction ID, so concurrent streams do not
interfere. Indexing by ID is the SoC-native choice — AXI already carries ARID/AWID,
so the tag is free at the interface; where no ID exists, hashing the upper address
bits is the usual substitute, at the cost of aliasing. Each entry holds `last_addr`,
a signed `stride`, and a 2-bit confidence. On each demand read it computes `delta = addr − last_addr`;
matching the held stride increments confidence, a mismatch decrements it, and only
at zero confidence does it adopt the new delta as the working hypothesis. That
hysteresis is what stops a single stray access from destroying a good pattern.

**Prefetch distance.** The predictor runs `PF_DIST = 2` strides ahead, not one.
A one-stride guess is launched in the idle slot after a request and lands in the
buffer 3 cycles later — by which time the demand it was meant to serve has already
gone to the array. It is always exactly too late. This was measured, not assumed:
at `PF_DIST = 1` the hit rate was **0 % with 125 prefetches issued, all wasted**.
With a 2-cycle array and a requester issuing every 2 cycles, the fetch has to be
launched ~2 accesses early, which is why `PF_DIST` is a parameter.

**Perceptron gate (`perceptron_gate.v`).** Features `xᵢ ∈ {+1,−1}`:

| feature | meaning |
|---|---|
| `x[0]`, `x[1]` | were the last two resolved prefetches useful? |
| `x[2]` | stride confidence ≥ 2 |
| `x[3]` | stride confidence saturated (== 3) |
| `x[4]` | the last access matched the held stride |

Output `y = w_bias + Σ wᵢ·xᵢ`; prefetch when `y ≥ 0`. Training uses the feature
snapshot taken when that prefetch was launched: if `sign(y) ≠ outcome` **or**
`|y| ≤ θ`, then `wᵢ += t·xᵢ`, with `t = +1` for a used prefetch and `−1` for a
wasted one. The `|y| ≤ θ` dead zone stops the weights saturating once the gate is
already confidently right, which is what keeps it responsive when the access
pattern changes.

**Prefetch buffer.** 4 entries, FIFO replacement, held inside the top level. A hit
invalidates the entry and trains with outcome = 1. Evicting a *still-valid* entry
means that guess was never used, so it trains with outcome = 0. Writes invalidate
any matching entry, which keeps the buffer coherent with the array.

**Handshake.** `req_valid` / `req_ready`. Ready only ever drops in one case: a
1-cycle buffer hit that would otherwise land on the same response cycle as a
2-cycle array read already in flight. Across all three simulated runs this fired
**0 times** — the backpressure exists for correctness under back-to-back traffic,
not as a bottleneck.

---

## 3. Two bugs found during bring-up

Both are worth having ready for a viva, because they are the parts of the design
that are not visible in the block diagram.

**(a) Feature/training skew.** The first version used a 4-bit outcome history as
the entire feature vector. It failed. A prefetch resolves several cycles after the
decision that launched it, so the history register at *training* time had already
moved on from the history the decision was made with; the perceptron was
consistently learning the wrong association. Fixed by making most features
**predictor state** (confidence, stride match) — stable, and causally connected to
the outcome — and keeping only 2 history bits so the skew stays bounded.

**(b) Learning deadlock.** The gate only ever learns from prefetches it issues. In
the first run it hit a bad patch early, drove the weights negative, stopped
prefetching, and therefore stopped generating training data — permanently locked
off at **6 hits out of 128 reads** on what was a clean `+1` walk. Fixed with
**epsilon-greedy exploration**: one forced probe every 8 suppressed opportunities.
Bounded cost (≤ 1/8 of suppressed prefetches), and it guarantees the gate can
always rediscover a pattern that has become predictable again. With the probe in
place the same phase reaches 96 %.

---

## 4. Verification (Task 3)

`tb/tb_ai_memory.v` is self-checking against a reference model, with an expectation
FIFO on the response channel. It runs **five patterns across three configurations**
on identical traffic, so every comparison below is like-for-like:

| Phase | Pattern | Purpose |
|---|---|---|
| A | stride +1, 128 reads | lock on from cold |
| B | stride +3, 96 reads | must *re-learn* a changed stride |
| C | LFSR pseudo-random, 96 reads | adversarial — should refuse to prefetch |
| D | stride +1, dependent/blocking | pointer-chase; latency becomes throughput |
| E | runs of 4 sequential, then a jump | confidence stays high across the break — where a counter alone over-prefetches |
| F | 3 interleaved streams, tagged | each stream gets its own table entry |
| G | same traffic, all tagged ID 0 | collapses the table to one detector — the failure the table exists to prevent |

Configurations: `pf_global_en = 0` (plain memory), `gate_bypass = 1` (ungated
stride prefetcher), and both enabled (perceptron-gated).

**Result: 2496 responses checked, 0 data mismatches.** `waves.vcd` is dumped for
waveform inspection (GTKWave, or `make xsim` for the Vivado flow). `waves.gtkw` provides a prepared signal
layout, and the testbench prints the time span of each phase so the regions of
interest can be found directly.

---

## 5. Analysis (Task 4)

### 5.1 Access latency

Mean read latency in cycles, request to response:

| Phase | Baseline | Ungated | **Gated** | Gated hit rate |
|---|---|---|---|---|
| A — stride +1 | 2.00 | 1.03 | **1.03** | 96 % |
| B — stride +3 | 2.00 | 1.06 | **1.06** | 93 % |
| C — random | 2.00 | 1.95 | **1.93** | 6 % |
| D — dependent | 2.00 | 1.05 | **1.05** | 94 % |
| E — bursty | 2.00 | 1.47 | **1.58** | 41 % |
| F — 3 streams, tagged | 2.00 | 1.12 | **1.35** | 64 % |
| G — 3 streams, untagged | 2.00 | 1.94 | **1.94** | 5 % |
| **overall (832 reads)** | **2.00** | **1.38** | **1.44** | 56 % |

A **28 % reduction in mean read latency**, and ~48 % on the cleanly strided phases.

Phases F and G are the same traffic with and without stream tags. Untagged, a single
detector computes every delta as the gap *between* streams rather than the stride
*within* one, confidence never saturates, and the prefetcher issues 3 prefetches in
144 reads — a silent failure, with no error anywhere to indicate it. The per-stream
table makes the identical traffic 64 % predictable.
Phase C is the important negative result: on unpredictable traffic the design does
not degrade, it simply stops trying.

### 5.2 Throughput

Phases A–C and E use a fixed-cadence requester, so latency reduction does not change
elapsed time — the request stream, not the memory, is the limiter. Phase D removes
that by making each access depend on the previous response:

| | Baseline | Gated |
|---|---|---|
| cycles for 96 dependent reads | 392 | **301** |
| cycles per access | 4.08 | **3.14** |
| throughput | 0.245 acc/cyc | **0.319 acc/cyc** |

**1.30× throughput, 23 % fewer cycles.** This is the realistic case for an in-order
core stalling on a load.

### 5.3 Power efficiency — what the perceptron is actually for

Dynamic power in a memory system is dominated by array activations, so activation
count is the proxy used here. This is the three-way comparison that justifies the
gate:

| | Baseline | Ungated | **Gated** |
|---|---|---|---|
| array activations (rd + wr) | 896 | 961 | **931** |
| overhead vs baseline | — | +7.3 % | **+3.9 %** |
| prefetches issued | 0 | 574 | 499 |
| prefetches wasted | 0 | 65 | **35** |
| prefetch accuracy | — | 88.7 % | **93.0 %** |
| mean read latency | 2.00 cyc | 1.38 cyc | 1.44 cyc |

**The perceptron gives up 3 percentage points of latency benefit and in exchange
cuts the speculative energy overhead by 47 % (+7.3 % → +3.9 %).**

Phase E shows the mechanism in isolation, because that is the pattern designed to
fool a saturating counter — confidence stays high through each 4-access run and
keeps predicting straight through the break:

| Phase E | Ungated | Gated |
|---|---|---|
| prefetches issued | 125 | **84** |
| array reads | 186 | **159 (−15 %)** |
| mean latency | 1.47 cyc | 1.58 cyc (+7 %) |

The gate learns that "confidence high" is not sufficient on this pattern and throttles
itself, trading 7 % latency for 15 % fewer array reads. A confidence counter cannot
express that trade-off; it has one threshold and no notion of cost. That is the
concrete answer to "why does this need a perceptron at all".

It is worth being straight about the limit of this result: on phases A–D the
confidence counter alone already filters most bad prefetches, and the gate adds
little (961 vs 931 activations is mostly phase E). The perceptron earns its area on
patterns that are *partly* predictable — which is also what real workloads look like.

### 5.4 Implementation results (Vivado 2025.2, xc7z020clg484-1)

Out-of-context synthesis and implementation, post-route:

| Resource | Used | Available | Util % |
|---|---|---|---|
| Slice LUTs | 535 | 53200 | 1.01 |
| Slice registers | 679 | 106400 | 0.64 |
| Block RAM (RAMB18) | 1 | 280 | 0.36 |
| DSPs | 0 | 220 | 0.00 |
| Slices occupied | 287 | 13300 | 2.16 |

Broken down by module:

| Module | LUTs | Registers |
|---|---|---|
| `u_gate` (perceptron) | 268 | 72 |
| `u_stride` (4-stream table) | 54 | 74 |
| top level (buffer, arbitration, counters) | 213 | 533 |

The perceptron is **half the LUTs in the whole design**. That is the honest cost of
the AI mechanism: the dot product and six saturating weight updates dominate, not the
memory and not the stride table. By contrast the 4-entry stride table costs 54 LUTs
and 74 registers, which is close to free against what section 5.1 shows it buying on
interleaved traffic.

**BRAM inference confirmed.** The 64 × 16 array mapped to a single RAMB18E1 in
`NO_CHANGE` mode, with no distributed-RAM fallback. That is the direct result of
leaving the reset off the storage block — the design intent held through synthesis.
No DSPs were used: the perceptron's 8-bit signed adds map to CARRY4 chains (94 of
them) rather than DSP48 slices, which is the right outcome for accumulation this
narrow.

**Area is dominated by instrumentation, not by the design.** Of the 679 flip-flops,
**288 are the nine 32-bit performance counters** — confirmed by the timing checker
reporting exactly 288 false-path output ports. The memory system proper is roughly
391 registers, of which 19 are the training pipeline added in section 5.5. The counters exist to produce the numbers in this report and would be
stripped for a real build.

Against the bit-count estimate in the earlier draft (~223 bits of speculative
state), the synthesised result is consistent: the predictor and perceptron are tiny
next to the counters, and the array itself costs one BRAM rather than any fabric at
all.

### 5.5 Timing

Final result: **WNS +0.174 ns at 100 MHz, 0 failing endpoints of 1326, all
constraints met.** Hold is clean at +0.098 ns. (The multi-stream table and the deeper
buffer consumed some of the margin: the single-stream version closed at +0.410 ns.) That took one iteration, and the
diagnosis is the interesting part.

The first implementation run missed, at WNS −1.316 ns (88.4 MHz). Investigating
produced **two separate violations with unrelated causes**, only one of which was a
design problem.

**Violation 1 — the constraint, not the logic.** The reported worst path was
combinational: `req_addr[0]` → `req_ready`. Three logic levels, **0.372 ns of logic
delay**, 3.28 ns total data path. On top of that sat 4 ns of input delay and 4 ns of
output delay from the XDC, leaving the path 2 ns of a 10 ns period. Those 4 ns
figures were an assumed interface budget, and for a block feeding adjacent on-chip
logic rather than package pins they are far too pessimistic. Reduced to 2 ns each
way, which the path now meets comfortably.

**Violation 2 — a real critical path in the perceptron.** The worst
register-to-register path was `u_gate/w_reg[4][1]` → dot product → `w_bias` →
`w_reg[1][1]/CE`, at WNS −0.244 ns with 14 logic levels and 5 carry chains. The
cause is structural: the training rule evaluates `(sign(y) != outcome) || |y| <= θ`
and uses the result as the **clock enable of the weight registers**, so the weights
drive a dot product that drives their own enables, through a net fanning out to 48
loads.

Two details made the fix obvious. The path was route-dominated (logic 3.83 ns,
route 6.12 ns), and the final two hops — one LUT6 plus that fanout-48 net — were
~1.0 ns on their own, against a 0.244 ns shortfall.

**Fix: pipeline the training by one cycle.** Stage 1 evaluates the dot product for
the snapshot and registers the score; stage 2 does the cheap comparison and applies
the weight update. The long path now terminates at a register D input instead of
running on through a comparator into a high-fanout enable.

Cost and effect, measured:

| | Before | After |
|---|---|---|
| WNS | −1.316 ns | **+0.410 ns** |
| Failing endpoints | 45 | **0** |
| Fmax | 88.4 MHz | **104.3 MHz** |
| Slice LUTs | 435 | 424 |
| Slice registers | 496 | 515 |

The +19 registers are exactly the pipeline stage (`tv_q`, `tx_q[4:0]`, `tout_q`,
`y_q[11:0]`). LUTs went *down* by 11, because the comparator no longer has to drive
48 enable loads. Training events are sparse — one per resolved prefetch — so the
extra cycle is functionally invisible: re-simulation gives 1632 responses with 0
mismatches and near-identical behaviour (phase E hit rate 28 % → 30 %, prefetch
accuracy 95.3 % → 94.8 %).

Two things worth taking from this. First, **worst-path reporting shows the biggest
number, not the most informative one** — the I/O violation was louder and entirely
artificial, and it hid the real one underneath. Second, the area cost of a hardware
perceptron is trivial; what actually constrains it is that the learning rule closes
a combinational loop through the weights, and that has to be broken by pipelining
rather than by making the arithmetic narrower.

### 5.5 Limitations

Stated plainly, since these are the obvious viva questions:

- **Streams must be tagged.** The table is indexed by requester ID. Untagged traffic
  needs an address hash instead, which aliases when two streams share a region. `NS`
  is 4; a fifth concurrent stream displaces another.
- **`PF_DIST` is fixed at elaboration**, tuned to a 2-cycle array and a 2-cycle
  request cadence. A different cadence needs a different distance. Making the
  distance adaptive is the natural extension — and is another thing the perceptron
  could learn.
- **Activation count is a proxy for energy**, not a power measurement. Real numbers
  need post-synthesis simulation with a SAIF fed into Vivado's power report.
- **Fmax measured against a 100 MHz constraint, not searched for.** 104.3 MHz is
  where the design landed meeting a 10 ns period with +0.410 ns to spare, not a
  ceiling. Finding the true Fmax means tightening `-period` until slack goes
  negative.
- **Power figures are still a proxy.** `report_power` ran vectorless, so the
  activation counts in 5.3 remain the better argument. Real numbers need a
  post-route simulation writing a SAIF back into `report_power`.

---

## 6. Files

```
rtl/ram_64x16.v         64×16 array, 2-cycle registered read
rtl/stride_predictor.v  delta learner + confidence counter
rtl/perceptron_gate.v   the AI decision mechanism
rtl/ai_memory_top.v     integration, prefetch buffer, arbitration, counters
tb/tb_ai_memory.v       self-checking testbench, 5 patterns × 3 configurations
synth/synth_ooc.tcl     OOC synth + implement + reports
synth/ai_memory.xdc     constraints
Makefile                make sim (Icarus) / make xsim / make synth
```

Reproduce with `make sim`. Waveforms: `make wave`.
