# Native Dragonfly pressure evidence

`store_full` lowers the owned fixture's capacity for a bounded window. A low
configured cap is not proof that writes remain refused: normal workload drain
can free headroom. The native lane probes once per second and performs bounded
refill when an initial probe succeeds. The scheduled sequence begins at the
first final refusal, so initial refill cannot shorten its observed span. Both that writable observation and the
final refusal are retained in the report.

The report certifies **sampled write refusal**, never uninterrupted refusal.
It includes scheduled and actual offsets, intervals between final probes,
maximum gap, writable observations, refill counts and observed cap duration.
The observed cap interval starts after the lower-limit acknowledgement and ends
before restoration; cleanup time is excluded. Setup and trailing time outside
the sample sequence are explicit and must also stay within two seconds.
Missing windows, accepted final probes, exhausted refill budgets, missing
restoration or gaps over two seconds refuse completion. Refill is bounded across
the whole window to 512 allocation attempts and 96 MiB of requested payload;
each fill attempt also has a two-second time budget;
the cap remains 32 MiB. This is an owned test fixture, not a production-store
setting. Redis's existing fault provider is unchanged.

This diagnostic does not repair job or callback recovery. The earlier
[hosted pressure run](https://github.com/developerz-ai/wurk/actions/runs/48507361250)
accounted for 14,425 accepted jobs as 14,154 completions and 271 valid reschedules,
with no lost jobs, but left one parent success callback missing after its body
and child success completed. Its strict verdict was red. Its batch ACK/fire seam is unchanged here; better pressure evidence does not
repair that recovery path. A lower-rate 88-job green run does
not close that defect. Pressure evidence is ANDed into the existing verdict;
it can never waive a missing callback or a lost job.

Native checks cover actual refusal, retained state and restoration. Sampler
drain/refill transitions are pinned at a deterministic probe boundary: logical
DEL does not guarantee prompt release of Dragonfly allocator RSS. The genuine
native low-cap/drain negative remains separate evidence, not a flaky allocator
transition required by CI.

A store/probe exception creates a failed-window record, never a completion. Its raw partial
samples and bounded exception cause chain are retained, including both probe
and restoration errors. The owned fixture also saves its inspected pre-teardown
Docker state; a running pre-teardown state is not a claimed shutdown result.
