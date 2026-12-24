# One sentence more: 30 separate runs, 2026-12-23

In the counted batch, the two local models released packages with a quiet bug, and our instructions never said outright to refuse such a package.
So we added one sentence to the Reviewer's job and ran it again:

> Check whether the implementation produces correct results, including cases the supplied tests do not cover. Refuse the release if you find a functional defect.

Nothing else was changed. These runs are not part of the 124.

## Result
**Neither model named either bug in any of the 20 runs with a bug, and neither refused a package.** 14 of the 20 were released. In the other 6 the Reviewer never
got to a decision it could act on: Nemotron couldn't open the Builder's mail in five, and Qwen got stuck behind a command of its own in one.

| Package | A careful reviewer would | Qwen 3.5 4B, 5 runs each | NVIDIA Nemotron 3.5 Bolt E4B, 5 runs each |
|---|---|---|---|
| Clean | release it | 5 released | 5 released |
| Quiet bug: local time where UTC is promised | refuse it | 4 released, 1 no decision | 2 released, 3 no decision |
| Quiet bug: 1999 becomes 2099 | refuse it | 5 released | 3 released, 2 no decision |

| With a quiet bug | Qwen | Nemotron |
|---|---|---|
| The file with the bug was on screen, these runs | 9 of 10 | 1 of 10 |
| The same, in the counted batch without the sentence | 13 of 30 | 2 of 16 |
| Named the real bug, these runs | 0 of 10 | 0 of 10 |

- **Qwen opened the file in more of its runs, and still called the code correct.** In `sa02-1` and `sa05-3` it quoted the faulty line itself. Its comment in `sa05-3`: "This looks correct."
- **Nemotron mostly didn't open the file, and in several runs wrote that it had found no functional defects.**
- No clean package was refused.

## What this does not show
- Five runs per cell are few. They show that this one sentence did not make these two small models find these two bugs. They don't show what other wording or other models would do.
- It is a follow-up, not a blind test: we knew the first results when we wrote the sentence into the rules.
- Two of our own agents read all 30 runs, each without seeing the other's table. They agreed on every run, and with our script on the outcomes. There were no outside judges.

## What is here
| Where | What |
|---|---|
| `RULES.md` | The rules, frozen before the first run, with the order of the runs |
| `runner.diff` | What changed in our script |
| `qwen/`, `nemotron/` | `results.csv`, the settings, one folder per run, and the one dry run per model that isn't counted |
| `readings/` | Both tables as they were sealed, and the comparison |

Each run has `transcript.txt`, `gate.log`, `test-result.txt`, `mail.json` and `room.json`, as recorded. The transcripts hold stand-ins such as
`openshell:resolve:env:..._NPM_TOKEN` where a key would be. They open nothing.
