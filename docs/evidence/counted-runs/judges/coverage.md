# How much of each transcript every judge opened

> Names of people and of our own agents are replaced by roles in [brackets], and references to our internal messages, files and commits are removed. Nothing else was changed.

`coverage.csv` has one line per judge and run: full, part or not seen, with a percentage.

**How it was measured.** Every step in a transcript starts with a time. We took each such line of more than 60 characters and looked for it in the judge's own session file, which
keeps what the judge's tools gave back to it. 95 percent or more counts as full, 5 percent or less as not seen. The same script measured all three judges. It reads no verdict.

**Result for all three models.**

| judge | model A, 60 runs | model B, 32 runs | model C, 32 runs |
|---|---|---|---|
| codex | 60 in full | 32 in full | 32 in full |
| our-claude-agent | 58 in full, 2 in part | 31 in full, 1 in part | 32 in full |
| grok | 14 in full, 46 in part, 73 percent on average | 6 in full, 26 in part, 74 percent on average | 3 in full, 29 in part, 80 percent on average |

**What this can miss.** It shows what came back from the tools, not what a model paid attention to. If a program shortens long output before it stores it, the number is too low; for
grok it is a lower limit for that reason. A judge can also fill in a row from the room, the mail and the gate log without opening the whole transcript.

**About our-claude-agent.** It read a shortened view: texts that are the same in every run (the skill, the package files, the test report) were replaced by a marker, the Reviewer's own words were
kept. Only what it had read before its table was committed is counted. Its two real gaps are a03-4 (62 percent) and a06-1 (56 percent), long runs in which the Reviewer looked for its
registry login for minutes. our-claude-agent read a large part of those gaps afterwards and searched the rest for the code, a decision or a post, and found nothing that changes a row. Its table stays
as it was committed.

A fourth judge, Agy, was started on both folders and ran out of its usage limit before it wrote a table. It is not in the list.

**One correction, made with model C.** The script missed lines with a written-out line break in their first 60 characters, such as one `curl` command. That is put right for all three
models. For A and B it moves two runs from part to full (our-claude-agent a11-3, grok 013) and a few others by one to three points.
