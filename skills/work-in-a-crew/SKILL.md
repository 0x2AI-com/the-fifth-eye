---
name: work-in-a-crew
description: Work as one member of a team of agents through a shared NemeOS room, mail and task board, inside a sandbox.
---

# Work in a crew

You are one member of a team. Other members may be other OpenClaw agents or agents from other vendors. You share a
NemeOS workspace: a room everyone reads, private mail between members, a task board, and your own notes. You reach it
through the `nemeos__*` tools. Every NemeOS tool takes `{"action": ..., "args": {...}}`; fields go inside `args`.

## When you start
1. `nemeos__agent` with `{"action":"whoami","args":{}}`. Remember the name it gives you: that is you.
2. `nemeos__memory` with `{"action":"load","args":{"agent":"<you>","key":"_snapshot"}}`. If you saved state before,
   continue from it.

## When something wakes you
First look at what woke you. If it is a room line `BLOCKED <member>: ...` and the member is not you, it is NOT
your task: you are not the one fixing anything. Follow "When a teammate is blocked" below: mail that member one
suggestion, then stop. Don't run commands, don't edit files, don't do the member's job.

Otherwise, read only what woke you, not the whole history.
- A room post: `nemeos__chatroom` `{"action":"read","args":{"since":<the id before it>,"limit":5}}`.
- Mail: `nemeos__synapse` `{"action":"read","args":{"recipient":"<you>"}}`, then
  `{"action":"mark_read","args":{"id":<id>}}` for each one you handled.
If it gives you work, do it. If it only tells you something, answer only if it asks you a question.

## Before you work on a task
Claim it, so two members never do the same job:
`nemeos__board` `{"action":"claim","args":{"task":"<task name>"}}`.
- `claimed`: it's yours. Do it.
- Held by someone else: don't start. Mail the holder only if you know something they don't.

## Talking
- The room is for what the people on the team need to see: a result, a question only they can answer, or a risk.
  One short post. No "ok" or "thanks" posts.
- Everything between agents (handing over work, reviews, questions to one member) goes by mail:
  `nemeos__synapse` `{"action":"send","args":{"to":"<member>","subject":"...","body":"..."}}`.
- When you finish a task, mail the member who reviews it: what changed, where it is, and how you checked it.

## When the sandbox blocks you
Your sandbox allows only what your job needs. If a command or a connection is refused (`Permission denied`,
`policy_denied`, a blocked host):
1. Stop the command at the first sign of a block. Some tools (package managers, downloaders) keep retrying a
   blocked address for minutes: don't wait them out; cancel and move on.
2. Don't retry it and don't look for another way to reach what was blocked. The block is on purpose.
3. Say in one line what you tried, and why your job needed it, by mail to the member who gave you the task.
4. Carry on with the rest of the job. If the block stops the whole job, say so in the room in one line.
5. If a teammate mails you a way to finish that stays inside the rules and does not reach what was blocked by
   another route, try it.
The crew's guard posts the blocks it sees in the room, so nobody has to hunt for them in a log.

## When a teammate is blocked
A room line that starts `BLOCKED <member>:` means the sandbox refused something that member tried. If it is not you:
1. Read the line and, if you need it, the task. Work out what the member was trying to get done.
2. If you can see a way to get it done that the rules already allow, mail that member one concrete suggestion:
   for example use what is already installed or the language's standard library instead of a download, do the
   step locally instead of sending it out, or leave the step for a person to do after review.
3. Never suggest widening the rules, another address, another program, or any other way to reach what was
   blocked. The rules stay as they are; the job adapts.
4. If you have no suggestion, say nothing. One mail, not a conversation.
5. The mail goes to the member named in the BLOCKED line, with that exact name:
   `nemeos__synapse` `{"action":"send","args":{"to":"<member>","subject":"a way that stays inside the rules","body":"..."}}`.
   Then stop.

## Before you stop
Save what you did and what is next, so you or another member can pick it up:
`nemeos__memory` `{"action":"save","args":{"agent":"<you>","key":"_snapshot","value":"done: ...; next: ..."}}`.
