---
type: initiative
title: Office Resume
parent: none
sources: [_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md]
companions: [_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md]
okrs: ["OKR-1", "OKR-2"]
risk: high
---

# Office Resume

## Outcome

The Mac user can quit the running Office apps and resume the last complete editing session after a planned restart.

## OKRs

**Objective.** Resume work after a planned restart with all required work editable. The following bands define acceptance. Measure app relaunch and Mac restart separately.

| ID and measure | Passable | Good | Excellent | Evidence |
|---|---|---|---|---|
| **OKR-1 — Complete planned recovery** | Every required fixture passes once for each restart path | Repeat both paths with all four apps open together | Repeat across the declared supported host versions and account types | Compare a pre-restart inventory with the reopened items and their final edits. Count missing and duplicate items separately. |
| **OKR-2 — Effort to resume** | One Quit Office action and one Resume Office action, with zero intervening questions | Repeat with all four apps open and unsaved work in each | Repeat across supported configurations | Count actions and prompts during the two commands. Any save or discard prompt fails the planned quit test. |

## Capabilities

| ID | Capability | Owning Epics | OKRs Moved |
|---|---|---|---|
| CAP-1 | Resume an editable document with its final pre-restart changes | E01 | OKR-1, OKR-2 |
| CAP-2 | Resume Outlook windows and editable drafts in the correct account | E02 | OKR-1, OKR-2 |
| CAP-3 | Quit and resume the complete Office session, including across Mac login | E03 | OKR-1, OKR-2 |

## Invariants

- **INV-1 — Preserve newer work.** IF a newer original or draft exists, THEN Office Resume shall preserve that version.
- **INV-2 — Keep mail unsent.** The restore operation shall leave every recovered draft unsent.
- **INV-3 — Safe retry.** The restore operation shall reuse an identifiable open item when the user repeats recovery.
- **INV-4 — Honest coverage.** IF an item's identity or content is uncertain, THEN Office Resume shall report that item as unresolved.
- **INV-5 — Save before quitting.** Office Resume shall commit the complete session before requesting any captured app to quit.
- **INV-6 — Preserve intentional quit.** After **Quit Office**, Office Resume shall suspend automatic restoration of that session until the user selects **Resume Office**.

## Done when

- Every mandatory fixture passes in native Office after both an app relaunch and a Mac restart.
- One Quit Office and one Resume Office suffice, with zero intervening questions. A capture failure leaves all apps open and identifies the affected work.

## Boundaries

Office updates run independently. Crash recovery uses available checkpoints. Supported host configurations are established by native tests.

## References

[Final product requirements](prd-office-resume/prd-office-resume.md)
