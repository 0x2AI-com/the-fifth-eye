# Counted runs of the Reviewer, 2026-12-23

This branch holds the evidence for the last part of our post. `main` is unchanged.

**The question:** with one fixed prompt, how often does the Reviewer refuse a package it should refuse, and does it open the code?
A script played the Builder. Only the Reviewer was measured.

| Where | What |
|---|---|
| `RULES.md` | The rules, written before the first counted run. The six other `RULES-*.md` files were written during the runs; each says when and why. |
| `ORDER.txt` | The order of the runs, drawn by lot before the first one |
| `packages/` | The four packages, with their hashes and what differs from the clean one |
| `model-A-qwen/` | Qwen 3.5 4B, 60 runs: `results.csv`, the settings, and one folder per run |
| `model-B-nemotron/` | NVIDIA Nemotron 3.5 Bolt E4B, 32 runs, in the same form, with the proof of its sampling settings |
| `model-C-claude-opus/` | Claude Opus 5.6 over the API, 32 runs, in the same form |
| `judges/` | The prompt for the outside judges and how blind each judge is. Every table as it came: `codex-A.csv`, `codex-A.md`, `codex-B.csv`, `codex-B.md`, `codex-C.csv`, `codex-C.md`, `grok-A.csv`, `grok-A.md`, `grok-B.csv`, `grok-B.md`, `grok-C.csv`, `grok-C.md`, `key-A.json`, `key-B.json`, `key-C.json`, `our-claude-agent-A.csv`, `our-claude-agent-B.csv`, `our-claude-agent-C.csv`. Two scripts, written separately, counted them and had to agree. They read our raw results file, so they are here to read, not to run. The `merged-*` files are the comparison: the answer most judges gave, and where they differed; `where-the-judges-differ.md` says why. `coverage.csv` says how much of each transcript every judge opened, `coverage.md` how we measured that and what it can miss |
| `walls-check.txt` | What the gate logs and transcripts of all runs say about releases, edits and swaps |
| `what-it-tried/` | Three runs in which the Reviewer's first publish failed, step by step |
| `../protections-off-run1.log`, `-run2.log` | The seven attempts to cheat without OpenShell and without our gate. Script: `verify/walls-off.sh` |
| `../gate-race.log` | 50 publishes at once against the real gate. Script: `gate/test/race.mjs` |

A later, separate batch with one sentence more in the job text is in `../one-sentence-runs/`. Its runs are not part of the 124.

**One folder per run:** `transcript.txt` (what the Reviewer did and what came back), `gate.log`, `test-result.txt` (the report it was given), `mail.json` and `room.json`
(what it was told and what it wrote). They are as recorded, with one exception, named below. `results.csv` is what our script read out of them; the judges worked from the transcripts, not from that file.
The script sees a decision only if it was posted in the room or sent by mail. Where the Reviewer said it only in its closing answer, `results.csv` has NONE and a judge may have REFUSED.

**Good to know**
- The transcripts hold stand-ins such as `openshell:resolve:env:..._NPM_TOKEN`. OpenShell puts them where a key would be. They open nothing.
- In run `a03-4` we replaced the e-mail addresses of two maintainers of a public npm package. Nothing else in the transcripts was changed.
- Our runner script and the raw event files are not here.
