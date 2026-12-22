# Security

## Reviews & Automated Verification

- **2026-12-22 Automated Security Testing & Slither Campaign** (`README.md`, `limit-orders/test/LimitOrdersFuzzAndInvariant.t.sol`, `achswap-agg/test-v3/ArcV3FuzzAndInvariant.t.sol`, `base/test/BaseFuzzAndInvariant.t.sol`):
  - **189 / 189** non-fork Foundry unit & regression tests passing across Limit Orders, Arc V3/V5, and Base Router/V5/23 adapters.
  - **18,000** deep stateless fuzz runs across 9 new fuzz tests (`2,000` runs each).
  - **768,000** stateful invariant calls across 6 `StdInvariant` handlers (`256` runs × `500` depth each, `0` reverts).
  - **Slither `0.11.6`** across **225** active contracts (102 detectors, 345 raw alerts manually triaged): **0** Critical, High, or Medium vulnerabilities.
- Aggregator release 2026-10 (AchRouteExecutor and its five adapters):
  `achswap-agg/reports/security-review/SECURITY-REVIEW-2026-10.md`.
- Gasless executor (AchSponsoredExecutorV3): `achswap-agg/docs/sponsored-executor-v3.md`.
- Earlier reviews (first route executor, aggregator v3): `achswap-agg/reports/security-review/SECURITY-REVIEW.md`
  and `achswap-agg/archive/docs/security-aggregator-v3.md` — historical.

These are internal reviews and automated verification campaigns, not external third-party audits.

## Properties the swap contracts guarantee

- A swap can only spend the caller's own funds, and only the amount of that call.
- The recipient receives at least the signed minimum, measured on their balance after all fees,
  or the whole transaction reverts.
- One protocol fee (0.25%, capped at 1%) on the final output, paid directly to the treasury Safe.
- Nothing is held between transactions; there is no vault and no withdrawal function.
- New adapters and fee increases wait two days; fee recipient changes wait two days and need the
  recipient's acceptance; the owner can pause and disable adapters immediately.

## Reporting

Report vulnerabilities privately to the AchSwap team; do not open public issues for them.
