# Liquity V2-gov: failed gauge deposits strand emissions permanently

`CurveV2GaugeRewards._depositIntoGauge` (and the identical
`VotiumInitiative._depositIntoVotium`) deposits `amount + remainder` into
the external gauge/Votium. `remainder` only grows in the small-amount
queue branch. If `deposit_reward_token` / `depositIncentiveSimple`
reverts, the hook frame rolls back with `remainder` unchanged, Governance
still marks the epoch claimed, and every later claim deposits only its
own new amount. The failed epoch's BOLD stays in the initiative forever:
there is no sweep and no retry of the stranded balance.

## Cells (mainnet fork at block 26,585,000, deployment B 0x807DEf5E...d6EeE1)

- `test_X9_gaugeStrandingAndRetry` — stock initiative + mock gauge:
  366.30 BOLD stranded permanently across three claims.
- `test_X13_liveGaugeDistributorRotationStrands` — live contracts
  (initiative 0xbA415Afa...EE33B4, Curve gauge 0x07a01471...AD05E9):
  control claim 2,758.38 BOLD reaches the gauge; after the Curve gauge
  manager rotates the BOLD reward distributor, two claims strand
  1,835.13 BOLD; after the distributor is restored only the new claim
  (263.77 BOLD) moves — the stranded amount never does.
- `test_X13b_votiumMinimumProbe` — live Votium accepts deposits down to
  the initiative's queue threshold (604,800,000 wei); the Votium
  instance shares the defect shape, its trigger is Votium-side rejection.
- `test_X14_patchedRetryRecovers` — fix direction: wrap the deposit in
  try/catch and queue the full amount into `remainder` on failure; the
  next claim deposits stranded + new and drains the initiative.

Run: `forge test --fork-url https://ethereum-rpc.publicnode.com --fork-block-number 26585000 -vv`

Staging disclosure: fork state is live mainnet; epoch progression uses
vm.warp; the distributor rotation is executed by pranking the Curve
gauge manager (0x40907540...b9968), the same authority that can rotate
it in production.
