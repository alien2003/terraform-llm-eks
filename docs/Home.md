# terraform-llm-eks

Terraform for running an open-weights LLM on EKS with GPU Spot capacity, built so that a mistake costs
minutes of compute instead of a month of rent.

This is the published documentation. It is generated from `docs/` in the repository by `mise run wiki-sync`,
so edits belong there rather than here; anything written directly into the wiki is overwritten on the next
sync.

## Start here

The repository README explains what the project is, the three layers of the money-safety design, and the
window protocol. It is the front door and this page is not a substitute for it.

[Architecture](Architecture.md) is the map: the three stacks and what each one holds, the network, the two
kinds of nodes, how the model is served and how it scales to zero, with the decision record behind each part.

[Money safety](Money-safety.md) is the detail behind the README's three layers: the boundary and how it was
drilled, the two timers and the one time they fired for real, and the alarm thresholds.
[Window protocol](Window-protocol.md) is what happens between an approval and a closed window, step by step.

[Running it yourself](Running-it-yourself.md) is the order to do it in on a new account, from the local
checks to the first window with the cache off and the last teardown.

[Benchmarks](Benchmarks.md) has throughput, latency and cost per million tokens for FP16 and FP8 on one L4,
and how they were measured.

[Spot interruption](Spot-interruption.md) is what one interruption warning did to the service, minute by
minute, and why the replacement never arrived.

[Observability](Observability.md) lists what is collected, the panels on both dashboards and what to look at
first.

[Cold start](Cold-start.md) has every measured cold start, phase by phase, and what each change did to it.
[Windows and costs](Windows-and-costs.md) lists every cloud window so far, what happened in it and what it
cost according to Cost Explorer.

[Conventions](conventions.md) covers names, tags, the shape of a stack, how a change reaches `main`,
and how decision records are written.

Each stack has its own README next to the code, which is where the exact commands and variables live:
`infra/guardrails`, `infra/bootstrap`, `infra/cluster` and `infra/cluster/platform`.

## Decisions

Every non-obvious choice in this repository is an architecture decision record under [`adr/`](adr/README.md),
with the source it came from, the reasoning, and what it would take to revisit it. The ones that turned out
to be wrong are there too.

The cross-cutting ones are worth reading first:

- ADR 0001, on why every version is pinned and where the toolchain lives.
- ADR 0003, on why there are three Terraform stacks rather than one.
- ADR 0004, on why two of them keep local state.
- ADR 0006, on why CI holds no cloud credentials at all.

## Results

The README has the measured benchmark table (FP16 and FP8, one L4 on Spot), the cold start and what changed
it, and what one Spot interruption did to the service. The evidence behind each is in ADR 0071, ADR 0075 to
ADR 0081, and ADR 0072.
