# Validation accuracy: fixes and re-run, 26 November 2026

## 4. Factor chosen, and why (recorded before the confirmation runs)

Recorded at 2026-11-26, after tuning runs 17–28 and **before** any run on seeds 0.45, 0.46 or 0.47.

Rule set in the brief: choose the **lowest** factor that still flags every `qty_typo` (quantity × 10) and gives the
fewest false alarms, using seeds 0.42–0.44 only.

Tuning runs, median rule (migration 0012), info notes (0013), catalogue snapshot of 26 November 2026 (0011):

| Run | Seed | Factor | Accuracy % | False alarms (unusual_quantity / duplicate) | qty_typo missed |
|---|---|---|---|---|---|
| 17 | 0.42 | 3 | 86.0 | 39 (38 / 1) | 0 |
| 18 | 0.43 | 3 | 87.8 | 33 (32 / 1) | 0 |
| 19 | 0.44 | 3 | 85.6 | 41 (41 / 0) | 0 |
| 20 | 0.42 | 4 | 88.6 | 25 (24 / 1) | 0 |
| 21 | 0.43 | 4 | 89.8 | 18 (17 / 1) | 0 |
| 22 | 0.44 | 4 | 88.8 | 22 (22 / 0) | 0 |
| 23 | 0.42 | 5 | 90.8 | 13 (12 / 1) | 0 |
| 24 | 0.43 | 5 | 91.0 | 9 (8 / 1) | 0 |
| 25 | 0.44 | 5 | 89.8 | 12 (12 / 0) | **1** |
| 26 | 0.42 | 6 | 91.8 | 2 (1 / 1) | 0 |
| 27 | 0.43 | 6 | 91.6 | 3 (2 / 1) | 0 |
| 28 | 0.44 | 6 | 91.4 | 2 (2 / 0) | **1** |

**Decision: unusual_qty_factor = 4.**

- Factors 5 and 6 fail the first condition: each misses one quantity typo at seed 0.44 (order 409, ROD-12 entered as
  130 for 13; earlier clean ROD-12 orders had lifted that customer's median to 26, so 130 is exactly 5 × the median
  and not above it).
- Of the factors that flag every typo (3 and 4), factor 4 gives far fewer false alarms (65 against 113 over the three
  seeds).
- Factor 6 scores highest on these seeds (91.4–91.8 %). It is **not** chosen, because choosing it would break the rule
  fixed before tuning and would trade a real extra-zero slip for accuracy.
- Expectation stated in advance: on the tuning seeds factor 4 gives 88.6–89.8 %, so the confirmation seeds are
  likely to fall **below 90 %**. If they do, the verdict is Not met and no other factor will be tried.
- The live setting `unusual_qty_factor` is 3 and is left unchanged by these runs (each run sets the factor only inside
  its rolled-back block). Whether to change the live value to 4 is a separate decision for the project owner.
