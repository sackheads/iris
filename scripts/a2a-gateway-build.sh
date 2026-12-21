#!/bin/zsh
# Builds romar's a2a gateway and the NATS server it pins, for the opt-in real-gateway mode of A2AFullPathTests
# (#1729 S2), and the TLS + HTTP/2 front (scripts/a2a-h2-proxy) that gives either gateway the live path's shape.
# All come from pinned sources, so a run names what it tested:
#
#   scripts/a2a-gateway-build.sh [OUT_DIR]        # default: $TMPDIR/iris-a2a-gateway
#   IRIS_A2A_GATEWAY_BIN=OUT_DIR/a2a-gateway IRIS_A2A_NATS_BIN=OUT_DIR/nats-server \
#     scripts/test-filter.sh A2AFullPathTests
#   IRIS_A2A_H2_PROXY_BIN=OUT_DIR/a2a-h2-proxy scripts/test-filter.sh A2AFullPathTests   # the fake, over TLS + h2
#   (set all three for the real gateway over TLS + h2)
#
# romar is private: the clone uses your own gh/git credentials. It needs the network the first time (Go's toolchain
# for the gateway's go.mod, and its modules). The optional `A2A real gateway` workflow runs it on main (#1731).
set -euo pipefail

ROMAR_SHA=b0b7d158e4573ce5850967cad5ec75c658135d1d   # romar main, 2026-12-15: ML-DSA-65 (#596) and signed .supervisor failures (#597)
NATS_VERSION=v2.15.1                                   # what the gateway's go.mod pins

out=${1:-${TMPDIR:-/tmp}/iris-a2a-gateway}
mkdir -p "$out"
out=$(cd "$out" && pwd)
src="$out/romar-$ROMAR_SHA"

if [[ ! -d "$src/.git" ]]; then
    git clone --quiet --filter=blob:none --no-checkout https://github.com/sackheads/romar.git "$src"
    git -C "$src" sparse-checkout set projects/active/a2a-gateway
fi
git -C "$src" fetch --quiet origin "$ROMAR_SHA"
git -C "$src" checkout --quiet "$ROMAR_SHA"

export GOTOOLCHAIN=auto GOFLAGS=-modcacherw GOBIN="$out"
(cd "$src/projects/active/a2a-gateway/gateway" && go build -trimpath -o "$out/a2a-gateway" ./cmd/a2a-gateway)
go install "github.com/nats-io/nats-server/v2@$NATS_VERSION"
(cd "$(dirname "$0")/a2a-h2-proxy" && GOTOOLCHAIN=local go build -trimpath -o "$out/a2a-h2-proxy" .)

print -r -- "$ROMAR_SHA" > "$out/romar.sha"
print -r -- "$NATS_VERSION" > "$out/nats.version"
print "built: $out/a2a-gateway (romar $ROMAR_SHA), $out/nats-server ($NATS_VERSION), $out/a2a-h2-proxy"
