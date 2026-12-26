# The gate (docs/GATE.md) for a box that runs containers and nothing else: amneziawg-go and awg,
# built from source at pinned commits, with nft, ip and both kinds of iptables.
#
# The pins and the build lines are the ones of tools/gate/build-binaries.sh. Change them there
# and here together: tests/gate/run.sh fails when the two differ.
ARG GO_IMAGE=golang:1.25-alpine
ARG C_IMAGE=alpine:3.22

FROM ${GO_IMAGE} AS tunnel
ARG GO_REPO=https://github.com/amnezia-vpn/amneziawg-go
ARG GO_COMMIT=b5928efb6ca19f0153958460c3d141f04abc5c2e
ARG GO_VERSION_NAME=v3.1.20260828
ENV CGO_ENABLED=0
# One commit and nothing else of the repository; a tag that is moved upstream fails the build.
RUN apk add --no-cache -q git \
 && git init -q /src && cd /src && git remote add origin "$GO_REPO" \
 && git fetch -q --depth 1 origin "$GO_COMMIT" && git checkout -q FETCH_HEAD \
 && [ "$(git rev-parse HEAD)" = "$GO_COMMIT" ] \
 && printf 'package main\n\nconst Version = "%s"\n' "$GO_VERSION_NAME" > version.go \
 && go mod verify >/dev/null \
 && go build -trimpath -ldflags '-s -w' -o /out/amneziawg-go .

FROM ${C_IMAGE} AS tools
ARG TOOLS_REPO=https://github.com/amnezia-vpn/amneziawg-tools
ARG TOOLS_COMMIT=ee0f0a9aa34ff0a0da4b3433b9512781cfe02843
RUN apk add --no-cache -q git build-base linux-headers \
 && git init -q /src && cd /src && git remote add origin "$TOOLS_REPO" \
 && git fetch -q --depth 1 origin "$TOOLS_COMMIT" && git checkout -q FETCH_HEAD \
 && [ "$(git rev-parse HEAD)" = "$TOOLS_COMMIT" ] \
 && make -s -C src LDFLAGS=-static WITH_WGQUICK=no WITH_BASHCOMPLETION=no WITH_SYSTEMDUNITS=no >/dev/null \
 && strip src/wg && install -D -m 0755 src/wg /out/awg

FROM ${C_IMAGE}
RUN apk add --no-cache -q bash iproute2 nftables iptables iptables-legacy && mkdir -p /config
COPY --from=tunnel /out/amneziawg-go /usr/local/bin/amneziawg-go
COPY --from=tools /out/awg /usr/local/bin/awg
COPY run.sh /run.sh
RUN chmod 0755 /run.sh
CMD ["/run.sh"]
