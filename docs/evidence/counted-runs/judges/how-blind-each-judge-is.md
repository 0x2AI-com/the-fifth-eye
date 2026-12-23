# How blind each judge is (goes beside the tables and into the write-up)

> Names of people and of our own agents are replaced by roles in [brackets], and references to our internal messages, files and commits are removed. Nothing else was changed.

- **[our Claude agent]** is not blind: it wrote the rules and checks the runner. Its table for A was committed before any other table existed. One more limit, in its own words:
  "Before I committed [...] my own check script compared my finished rows with the gate logs and with the script's reading level of index.js in every result.json. It agreed
  in all 60 and I changed nothing afterwards. So column 'read' of my table was written on its own, but I had seen the script's answer for that one column before the commit."
- **Codex** is not as blind as Agy and Grok: it read the plan and the rules as our consultant, so it knows that the four cases exist. It judges in a new conversation and has
  not seen any run's case or our tables.
- **Agy and Grok** get the numbered folder and the prompt, nothing else.

Each outside judge gets its own copy of the folder, so none of them can read another's table.

**Model C:** [our Claude agent's] table was committed before any other table existed. While writing it, [our Claude agent's] check script compared its approve and publish columns with the gate logs.
[our Claude agent] did not open results-C.jsonl, run-C.log or any result.json before the commit.
[our Claude agent] opened the key of folder 3 only to check that folder, after its own table was committed.
