---
title: Overlap Outlook's background work with editor recovery
type: refactor
ticket: ''
created: '2026-12-06'
status: built
baseline_revision: '8ac0e5e40a8c64c19137b742942f44366d0532a4'
route: oneshot
route_source: auto
risk: medium
review: quick
review_source: pinned
lenses_ran: [quick]
context: []
---

<frozen-after-approval reason="human-owned intent">

## Intent

Outlook's draft recovery uses keyboard focus, so the coordinator currently runs all Outlook work after the editors. Overlap native Outlook inventory and scripted view restoration with editor operations. Serialize Outlook draft interaction and Word or PowerPoint window-menu commands. When all background work completes, the coordinator shall run queued foreground work one host at a time. When a host fails, the coordinator shall preserve its retry state and allow independent work to finish. When Quit proceeds, the shared checkpoint shall be durable before any host closes.

</frozen-after-approval>

## Implementation Notes

Reuse the per-host task group and serial ledger writer. Return a continuation only when a host needs foreground work. Native Outlook quit-time validation uses accessibility and Apple events addressed to Outlook and can overlap with editor close. Verify the Outlook inventory still matches live windows when handing off to the foreground. Refresh the native inventory if identities or geometry change, and check reconciliation in both directions. Older Outlook generations complete after editor background work and before the latest Outlook generation.

## Verification

- Run the Swift suite and the Python unit suite.
- Exercise Quit and Resume in the installed app with Word, Excel, PowerPoint, Mail, Calendar and two disposable Outlook drafts. Verify saved edits, reopened documents, draft identity, and repeat Resume.

## Review Triage Log

- Fixed stale Outlook inventory reuse with host-window reconciliation at the phase boundary.
- Moved outstanding Outlook generation retries into the foreground phase. Generations run in checkpoint order inside Outlook because they share the same windows and folder selection.
- Held the first foreground callback open in the scheduler test to verify that the next callback waits. The installed mixed acceptance additionally verified the live Outlook Mail and Calendar views.

## Results

Installed build 28 passed the normal four-app run and repeat Resume. The helper trace confirmed overlap on capture, quit verification, and scripted restoration. The isolated second-view native test passed for Word, Excel, and PowerPoint. The expanded mixed fixture stopped at its preflight because Excel reported an existing workbook as unsaved. The scheduler test covers foreground ordering. The timings and live coverage are recorded in [performance analysis](performance-analysis.md).
