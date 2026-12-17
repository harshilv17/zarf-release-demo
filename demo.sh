#!/usr/bin/env bash
# Signed Zarf release handoff: the producer signs a package, the consumer
# verifies it with no network, and the cluster refuses anything unverified.
#
# Needs: zarf, cosign, docker, kubectl, a cluster already `zarf init`-ed,
# and a Linux zarf binary (same version and arch) for the offline container.
set -euo pipefail
cd "$(dirname "$0")"

ZARF_LINUX=${ZARF_LINUX:?set ZARF_LINUX to a Linux zarf binary, e.g. zarf_v1.1.0_Linux_arm64}
ARCH=${ARCH:-arm64}
VER=$(zarf version)
INIT=${INIT:-$HOME/.zarf-cache/zarf-init-$ARCH-$VER.tar.zst}
PKG=zarf-package-podinfo-demo-$ARCH-0.1.0.tar.zst
ISSUER=https://token.actions.githubusercontent.com
export COSIGN_PASSWORD="" # throwaway demo keys; a real release should use a KMS key or keyless signing

step() { printf '\n\033[1m=== %s\033[0m\n' "$*"; }
must_fail() { if "$@"; then echo "UNEXPECTED: that should have failed"; exit 1; else echo "-> rejected, as expected"; fi; }

# Consumer side: Linux zarf in a container with no network at all.
offline() {
  docker run --rm --network none -e HOME=/tmp \
    -v "$ZARF_LINUX:/usr/local/bin/zarf:ro" -v "$PWD/release:/release:ro" \
    -v "$PWD/keys/attacker:/attacker:ro" -v "$INIT:/init.tar.zst:ro" \
    alpine:3.22 "$@"
}

rm -rf build release keys && mkdir -p build release keys/attacker
docker pull -q alpine:3.22 >/dev/null

step "Producer: signing key, plus an unrelated key standing in for an attacker"
(cd keys && cosign generate-key-pair >/dev/null)
(cd keys/attacker && cosign generate-key-pair >/dev/null)

step "Producer: create and sign the package"
zarf package create . -o build --signing-key keys/cosign.key --confirm
cp "build/$PKG" keys/cosign.pub release/
(cd release && shasum -a 256 "$PKG" > SHA256SUMS)

step "Attacker: swap the Deployment image inside the signed package and repack it"
t=$(mktemp -d)
tar --zstd -xf "release/$PKG" -C "$t"
mkdir "$t/c" && tar -xf "$t/components/podinfo.tar" -C "$t/c"
grep -rl 'ghcr.io/stefanprodan/podinfo' "$t/c" | xargs sed -i '' 's#ghcr.io/stefanprodan/podinfo:[^ ]*#evil.example/podinfo:latest#'
# COPYFILE_DISABLE: stop macOS tar adding ._ files, so only the image swap differs
(cd "$t/c" && COPYFILE_DISABLE=1 tar -cf ../components/podinfo.tar *) && rm -rf "$t/c"
(cd "$t" && COPYFILE_DISABLE=1 tar -cf - *) | zstd -q -f -o "release/tampered-$PKG" && rm -rf "$t"
zstd -dc "release/tampered-$PKG" | tar -xOf - components/podinfo.tar | tar -xOf - | grep 'image:'

step "Consumer (offline): prove the container has no network"
must_fail offline wget -q -T 3 -O /dev/null https://github.com

step "Consumer (offline): checksum from the release notes"
offline sh -c 'cd /release && sha256sum -c SHA256SUMS'

step "Consumer (offline): verify with the producer's public key"
offline zarf package verify "/release/$PKG" --key /release/cosign.pub

step "Consumer (offline): same package, wrong key"
must_fail offline zarf package verify "/release/$PKG" --key /attacker/cosign.pub

step "Consumer (offline): tampered package, right key"
must_fail offline zarf package verify "/release/tampered-$PKG" --key /release/cosign.pub

step "Consumer (offline): official init package, keyless, using the identity it is really signed with"
offline zarf package verify /init.tar.zst \
  --certificate-identity "https://github.com/zarf-dev/zarf/.github/workflows/publish-v1beta1-init-package.yml@refs/tags/$VER" \
  --certificate-oidc-issuer "$ISSUER"

step "Consumer (offline): official init package, identity from the docs (zarf-dev/zarf#5743)"
must_fail offline zarf package verify /init.tar.zst \
  --certificate-identity-regexp "https://github.com/zarf-dev/zarf/.github/workflows/release.yml@refs/tags/" \
  --certificate-oidc-issuer "$ISSUER"

step "Cluster: tampered package is refused with --verify=always"
zarf package remove podinfo-demo --confirm >/dev/null 2>&1 || true
must_fail zarf package deploy "release/tampered-$PKG" --key release/cosign.pub --verify=always --confirm

step "Cluster: signed package with the wrong key is refused"
must_fail zarf package deploy "release/$PKG" --key keys/attacker/cosign.pub --verify=always --confirm

step "Cluster: signed package with the right key deploys"
zarf package deploy "release/$PKG" --key release/cosign.pub --verify=always --confirm
kubectl -n podinfo rollout status deploy/podinfo --timeout=120s
kubectl -n podinfo get deploy podinfo -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'

step "Done: all checks behaved as expected"
