#!/usr/bin/env bash
set -euo pipefail

# Builds the two programs the gate needs on a host (docs/GATE.md) from source, at pinned commits,
# in containers on this machine: amneziawg-go (the userspace tunnel) and awg (the tool that
# configures it). Both come out statically linked, so they run on any Linux of that architecture
# whatever its C library. The output directory is what "gate.sh <env> host-setup --binaries DIR"
# takes: the two binaries and SHA256SUMS.
#
# The commits are pinned by hash: a tag that is moved upstream makes the build fail, not change.
#
# Usage: build-binaries.sh <outdir> [--arch amd64|arm64]
# Needs docker. Reads no environment config and no secret.

# amneziawg-go v3.1.20260828, amneziawg-tools v3.1.20260812
GO_REPO="${GATE_GO_REPO:-https://github.com/amnezia-vpn/amneziawg-go}"
GO_COMMIT="${GATE_GO_COMMIT:-b5928efb6ca19f0153958460c3d141f04abc5c2e}"
GO_VERSION_NAME="${GATE_GO_VERSION_NAME:-v3.1.20260828}"
TOOLS_REPO="${GATE_TOOLS_REPO:-https://github.com/amnezia-vpn/amneziawg-tools}"
TOOLS_COMMIT="${GATE_TOOLS_COMMIT:-ee0f0a9aa34ff0a0da4b3433b9512781cfe02843}"
GO_IMAGE="${GATE_GO_IMAGE:-golang:1.25-alpine}"
C_IMAGE="${GATE_C_IMAGE:-alpine:3.22}"

die() { echo "[error] $*" >&2; exit 1; }
info() { echo "[info] $*" >&2; }

OUT=""; ARCH=amd64
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) ARCH="${2:-}"; shift 2 ;;
    -h|--help) sed -n '4,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "Unknown flag: $1" ;;
    *) [[ -z "$OUT" ]] || die "One output directory, not two"; OUT="$1"; shift ;;
  esac
done
[[ -n "$OUT" ]] || die "Usage: $(basename "$0") <outdir> [--arch amd64|arm64]"
[[ "$ARCH" == amd64 || "$ARCH" == arm64 ]] || die "--arch: amd64 or arm64"
for v in "$GO_COMMIT" "$TOOLS_COMMIT"; do [[ "$v" =~ ^[0-9a-f]{40}$ ]] || die "Not a commit hash: $v"; done
[[ "$GO_VERSION_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "Not a version name: $GO_VERSION_NAME"
command -v docker >/dev/null 2>&1 || die "docker is needed"
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"

# One commit of a repository, and nothing else of it.
# shellcheck disable=SC2016  # expands in the container
FETCH='git init -q /src && cd /src && git remote add origin "$REPO" && git fetch -q --depth 1 origin "$COMMIT" && git checkout -q FETCH_HEAD && [ "$(git rev-parse HEAD)" = "$COMMIT" ]'

info "amneziawg-go at ${GO_COMMIT} for linux/${ARCH}"
# Go cross-compiles: this container runs at the machine's own speed whatever the target is.
docker run --rm --name "gate-build-go-$$" --cpus 2 --memory 2g \
  -e REPO="$GO_REPO" -e COMMIT="$GO_COMMIT" -e VERSION_NAME="$GO_VERSION_NAME" -e GOARCH="$ARCH" -e GOOS=linux -e CGO_ENABLED=0 \
  -v "$OUT:/out" "$GO_IMAGE" sh -euc "
    apk add --no-cache -q git >/dev/null
    $FETCH
    printf 'package main\n\nconst Version = \"%s\"\n' \"\$VERSION_NAME\" > version.go
    go mod verify >/dev/null
    go build -trimpath -ldflags '-s -w' -o /out/amneziawg-go .
  "

info "awg at ${TOOLS_COMMIT} for linux/${ARCH}"
docker run --rm --platform "linux/${ARCH}" --name "gate-build-awg-$$" --cpus 2 --memory 1g \
  -e REPO="$TOOLS_REPO" -e COMMIT="$TOOLS_COMMIT" \
  -v "$OUT:/out" "$C_IMAGE" sh -euc "
    apk add --no-cache -q git build-base linux-headers >/dev/null
    $FETCH
    make -s -C src LDFLAGS=-static WITH_WGQUICK=no WITH_BASHCOMPLETION=no WITH_SYSTEMDUNITS=no >/dev/null
    strip src/wg
    install -m 0755 src/wg /out/awg
  "

chmod 0755 "$OUT/amneziawg-go" "$OUT/awg"
if command -v sha256sum >/dev/null 2>&1; then (cd "$OUT" && sha256sum amneziawg-go awg > SHA256SUMS); else (cd "$OUT" && shasum -a 256 amneziawg-go awg > SHA256SUMS); fi
printf 'amneziawg-go %s %s\nawg %s %s\narch linux/%s\n' "$GO_REPO" "$GO_COMMIT" "$TOOLS_REPO" "$TOOLS_COMMIT" "$ARCH" > "$OUT/SOURCES"
info "Built in ${OUT}:"
cat "$OUT/SHA256SUMS"
