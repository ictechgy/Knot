# Spec Card Template (`NE-<AREA>-<NN>`)

```json
{
  "id": "NE-AREA-01",
  "tier": 2,
  "owner": "area",
  "status": "proposed",
  "scope": ["FileA.swift", "FileB.cs"],
  "invariants": ["INV-ID-1"],
  "negativeCases": ["describe-negative-case-1"],
  "requiredScenarios": ["fast"],
  "physicalAcceptance": ["explicit-two-device-check-or-empty"],
  "nonGoals": ["explicit-out-of-scope-item"]
}
```

## Intent
One-sentence problem statement and observable user outcome.

## Observable Acceptance
- [ ] Failing test reproduces the defect class before implementation.
- [ ] All listed `invariants` and `negativeCases` pass without weakening existing checks.
- [ ] `physicalAcceptance` items remain `NOT_RUN` in automated evidence until human-verified.
