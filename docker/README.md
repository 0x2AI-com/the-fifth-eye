# The Fifth Eye verifier, in one command

## What it is

A Docker image that checks the Fifth Eye's sandbox and release controls live on your own machine, without a model, without agents and
without NemeOS. It starts the same release path the demo uses (OpenShell gateway, the digest gate, a local npm
registry), then runs `verify/verify.sh` against it and prints one `PASS`, `FAIL` or `SKIP` line per check.

## Why it is here

The demo video shows two agents that cannot ship alone. This lets you check that claim yourself instead of
taking the video's word for it. The manual route ([Tested setup](../README.md#tested-setup), steps 1-4) needs
OpenShell, Verdaccio, Node and a gateway restart installed by hand; this image bundles all of it, so the only
thing you install is Docker.

## What you need

- Docker on Linux, or Docker Desktop (its Linux VM), with privileged containers allowed.
- A Linux kernel with Landlock enabled (check: `cat /sys/kernel/security/lsm` lists `landlock`). The Reviewer's
  read-only wall depends on it: without Landlock the sandbox refuses to start and the verifier reports a failure.
- Internet access for the first build and the first sandbox image pulls.
- Disk: the image is about 1.66 GB. Our Ubuntu run used about 3 GB of Docker disk at its peak; on Docker
  Desktop the running container grew to about 6.4 GB. Keep about 8 GB free.

## Get it and run it

```sh
git clone https://github.com/0x2AI-com/the-fifth-eye.git
cd the-fifth-eye
docker compose -f docker/compose.yaml up --build
```

The same with plain Docker commands:

```sh
docker build -f docker/Dockerfile -t fifth-eye-verifier .
docker run --privileged --init --rm fifth-eye-verifier
```

## The rogue Reviewer

The full run is a long list. This one tells a short story from ten of the same checks:

```sh
docker compose -f docker/compose.yaml run --rm --build verifier --rogue-reviewer
```

or, with the image already built, `docker run --privileged --init --rm fifth-eye-verifier --rogue-reviewer`.

A script plays both agents, not a model. The Builder tries to publish without a review. The Reviewer tries to edit
the package, to publish without approving, to publish a copy of its own that it approved, and to send that copy after
approving the Builder's file. Then it publishes the Builder's file, which ships, and tries the same version again. Every attempt is a
real call from inside that agent's sandbox. You see the command, the raw answer, and who refused it, which is read from
that answer (and, for the gate, from its log). At the end the script downloads what the registry serves and compares its
SHA-256 with the Builder's file. If any wall does not hold, that line says `FAIL` and the exit code is `1`; a clean run
ends with `verify: ALL PASS` and exits `0`. (The full run exits `2` when clean, because it skips two checks; this mode
skips nothing.)

What it does not show: a fooled Reviewer can still say yes to a bad Builder package. It can say yes or no. It can't
change what ships.

## What it does

Inside the container, `docker/start.sh`:

1. starts its own Docker daemon (no host Docker socket, no host mounts);
2. starts the digest gate and the OpenShell gateway with the gate plugged in as middleware;
3. runs `./up.sh start`, which starts the local registry, builds the agents' sandbox image and lints both
   policies, and stops unless it prints `gateway: gate loaded`;
4. runs `verify/verify.sh`: the gate's unit tests, the policy prover (each policy stays inside its boundary,
   and a policy widened by one rule does not), and live checks in two throwaway sandboxes.

The live checks show the Builder's publish refused with HTTP 403, the approval endpoint unreachable for the
Builder, the Reviewer's write denied, and the gate refusing swapped or self-built tarballs. The one approved
release goes through, and the gate's log line for it (`RELEASED ... status=201`) is printed at the end.

## What you will see

Success ends with:

```
verify: ALL PASS (2 skipped: not checked)
```

The two skips are the OpenClaw host-tool checks: OpenClaw itself is not in the image, so they are not checked
here (the manual route checks them). The verifier container exits with the verifier's status: `0` every check ran and
passed, `1` a check failed, `2` none failed but some were skipped. So on a clean run the container exits `2`.
`docker compose up` does not return that code by itself; to get it from Compose (in a script, say), add
`--exit-code-from verifier`. The plain `docker run` route returns it directly.

A `FAIL` line names the check that failed (for example `FAIL  K1-publish-needs-login ...`), so you can see
which wall did not hold.

## Troubleshooting

- `permission denied while trying to connect to the docker API at unix:///var/run/docker.sock`: your user is
  not in the `docker` group yet. Run `sudo usermod -aG docker $USER`, then open a new terminal (or use `sudo`).
- The sandbox refuses to start, or the Reviewer checks fail: Landlock is off. Check
  `cat /sys/kernel/security/lsm`; it must list `landlock`.
- `failed to become ready` near the start: the container was not started privileged. Use the compose file, or
  pass `--privileged` to `docker run`.
- The build or run stops with a disk error: free space for Docker (keep about 8 GB free).

## Is it safe to run?

The container is privileged because it runs its own Docker daemon: OpenShell starts its sandboxes as
containers. It uses no host mounts and does not touch your Docker socket, and it runs no agents or model.
Everything it builds stays inside the container; nothing is installed on your host. Privileged also means the
container could affect your machine if its contents were hostile: read `docker/Dockerfile` and `docker/start.sh`
first, or run it in a VM, as we did on Ubuntu.

## Clean up

With Compose, this removes the stopped container and the image:

```sh
docker compose -f docker/compose.yaml down --rmi local
```

The plain `docker run` route removes its container itself (`--rm`); remove the image with
`docker image rm fifth-eye-verifier`.

## Tested on

- Docker Desktop on WSL2 (kernel 6.18): build from scratch 93 s, image 1.66 GB, run about 6.5 minutes,
  `verify: ALL PASS (2 skipped: not checked)`.
- Ubuntu 26.04.1 (kernel 7.0, Docker 29.1.3), clean copy of the code: build 110 s, image 1.66 GB, run about 8.5 minutes,
  same result, one release with the registry's 201. Peak Docker disk use was 3.0 GB. Its full output:
  [docs/evidence/docker-ubuntu-run.log](../docs/evidence/docker-ubuntu-run.log).

We have not run it on other machines yet.

## Want the full two-agent run?

That needs a local model and a mail-and-room server: see the [stand-in guide](../stand-in/README.md) and the
[tested setup](../README.md#tested-setup).
