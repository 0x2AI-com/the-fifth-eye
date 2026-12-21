# Run the Fifth Eye verifier

From the repo root, run:

```sh
docker compose -f docker/compose.yaml up --build
```

The equivalent Docker commands are:

```sh
docker build -f docker/Dockerfile -t fifth-eye-verifier .
docker run --privileged --init --rm fifth-eye-verifier
```

Look for `gateway: gate loaded` followed by live `PASS` and `FAIL` lines. The
checks show the Builder's publish refused with HTTP 403, the Reviewer's write
denied, and the gate refusing swapped or self-built tarballs. The successful
check records one release and the gate prints the registry's HTTP 201.

The container runs its own Docker daemon and uses no host mounts or Docker
socket. It runs no agents, model, or NemeOS. The container exits with the
verifier's status. When all live checks pass, expect exit 2 because the two
OpenClaw host-tool checks are skipped.

Use Linux Docker or Docker Desktop's Linux VM, with privileged containers
enabled. The Linux kernel must have Landlock enabled for the Reviewer's
read-only wall. If it is unavailable, the sandbox refuses to start and the
verifier reports a failure. The first build and the first sandbox image pulls
need internet access.

Tested on our machine (Docker Desktop on WSL2, kernel 6.18): a from-scratch build took 93 s, the image is
1.66 GB, and the run took about 6.5 minutes and ended with `verify: ALL PASS (2 skipped: not checked)`.
