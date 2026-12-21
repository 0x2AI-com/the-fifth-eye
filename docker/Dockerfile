# syntax=docker/dockerfile:1.19
FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ARG OPENSHELL_VERSION=v0.1.12

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl docker.io docker-buildx git iproute2 libstdc++6 openssh-client openssl python3 socat \
    && cd /tmp \
    && asset="openshell_${OPENSHELL_VERSION#v}-1_$(dpkg --print-architecture).deb" \
    && release="https://github.com/ai-openshell/openshell/releases/download/${OPENSHELL_VERSION}" \
    && checksums=openshell-checksums-sha256.txt \
    && curl -fsSL --retry 3 -O "${release}/${asset}" -O "${release}/${checksums}" \
    && awk -v asset="$asset" '$2 == asset || $2 == "*" asset' "$checksums" | sha256sum --check --strict \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "./$asset" \
    && command -v openshell openshell-gateway openshell-prover \
    && rm -f "$asset" "$checksums" \
    && rm -rf /var/lib/apt/lists/*

COPY --from=node:24-bookworm-slim@sha256:57701ab7c5e907b8a28c043c4ae5dad66156fc2016bc05602f07d688cf2c0202 /usr/local/bin/node /usr/local/bin/node
COPY --from=node:24-bookworm-slim@sha256:57701ab7c5e907b8a28c043c4ae5dad66156fc2016bc05602f07d688cf2c0202 /usr/local/lib/node_modules/ /usr/local/lib/node_modules/
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
    && npm install --global --no-audit --no-fund verdaccio@6.11.5

WORKDIR /opt/fifth-eye
COPY --exclude=.git --exclude=node_modules --exclude=**/node_modules . .
RUN chmod +x up.sh gate/bake-reviewer.sh verify/*.sh \
    && npm ci --no-audit --no-fund \
    && npm --prefix gate ci --no-audit --no-fund

ENTRYPOINT ["/bin/bash", "/opt/fifth-eye/docker/start.sh"]
