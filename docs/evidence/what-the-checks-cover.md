# What the checks cover

Here are the outcomes to check in `verify/verify.sh` and in the related policy and host-tool checks.

| Attempt or condition | Expected result |
| --- | --- |
| Builder publishes | OpenShell returns `403 policy_denied`. |
| Reviewer edits the package | Landlock returns `Permission denied` in the shell. |
| Reviewer publishes without approving anything | `403 middleware_denied`: the gate finds no approval. |
| Reviewer submits a swapped tarball | The gate returns `403 middleware_denied`. |
| Reviewer approves its own repacked file, then tries to publish it | Approval returns `201`. Publication returns `403 middleware_denied` because the file differs from the host's record. |
| A second release uses the same name and version | `403 middleware_denied`: the gate rejects it as already released. |
| Approval comes from outside the Reviewer's authorized route | The credential and one-time token checks reject it with `401` or `403`. |
| Someone copies the publish key | The stand-in is refused outside the sandbox (`401` in our runs). |
| The publish request adds a dependency | `403 middleware_denied`: the gate detects the mismatch with `package.json`. |
| A request changes charset or adds unknown or `deprecated` fields | The gate rejects the request with `403`. |
| Tests try to approve or publish | The isolated test sandbox blocks the requests. Look for `ENOTFOUND` or `EACCES`. |
| Tests try to open a network connection | The bake step flags the package. The gate blocks approval and publication. |
| A child process tries to connect during the 15-second wait | The log catches it. A later clean bake doesn't clear the flag. |
| Tests fail | The gate blocks release. |
| The package uses install scripts or a native build | The gate blocks both approval and publication. |
| An archive contains links or paths outside the package directory | The bake step rejects the archive before extraction. |
| Builder tries to edit the Reviewer's skill | The skill is outside the Builder's workspace. |
| A policy is widened, or the gate is missing | The policy or startup check fails, and the environment won't start. |
