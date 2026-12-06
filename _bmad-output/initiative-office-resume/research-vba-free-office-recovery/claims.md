---
topic: VBA-free Office recovery
type: technical
decision: Choose a Mac capture and safe-close feasibility path
preset: standard
created: 2026-12-05T11:53
---

- (decision) Inspect installed host interfaces, evaluate Office.js and mailbox APIs, and look for native close-with-save or conditional close semantics under the existing profile-only constraints.
- (source) Read primary Apple and Microsoft references and installed Office dictionaries. Ran disposable Word save-and-close trials in the user profile.
- (claim) ref=[1] status=verified class=native-behavior pub=2026-12 — Mac Word preserved the subsequent edit on native close of an already-rebound private working document.
- (claim) ref=[3] status=unverified class=native-behavior pub=2026-12 — Equivalent Excel and PowerPoint fidelity and safe close still require native trials.
- (claim) ref=[4] status=verified class=compatibility pub=2026-12 — Mac compressed-file export covers the current document in each of the three document editors.
- (claim) ref=[5] status=verified class=compatibility pub=2026-09 — Application-wide OnDocumentOpened is not listed as available on Mac.
- (claim) ref=[6] status=unverified class=native-behavior pub=2026-12 — Native editable draft reopening and late-edit retention after a cold launch remain unproven.
- (event) Independent review qualified destination access, single-view scope and Outlook missing-ID behavior. Added explicit fixture assertions for initial identity and dirty state, and a direct check of the destination sentinel.
