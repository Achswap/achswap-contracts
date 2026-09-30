# Security

## Reviews

- Aggregator release 2026-10 (AchRouteExecutor and its five adapters):
  `achswap-agg/reports/security-review/SECURITY-REVIEW-2026-10.md`.
- Gasless executor (AchSponsoredExecutorV3): `achswap-agg/docs/sponsored-executor-v3.md`.
- Earlier reviews (first route executor, aggregator v3): `achswap-agg/reports/security-review/SECURITY-REVIEW.md`
  and `achswap-agg/archive/docs/security-aggregator-v3.md` — historical.

These are internal reviews, not external audits.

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
