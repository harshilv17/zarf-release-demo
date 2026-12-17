# Signed Zarf release handoff, verified offline

A producer signs a Zarf package. A consumer with no network checks it, and the cluster refuses anything that doesn't verify. `demo.sh` runs every step and exits non-zero if any check behaves unexpectedly.

| Step | Where | Expected |
|---|---|---|
| Create and sign `podinfo-demo` with a cosign key | producer | signed package + `SHA256SUMS` + `cosign.pub` |
| Swap the Deployment image inside the package and repack | attacker | `tampered-…tar.zst` |
| `wget github.com` | consumer, `docker run --network none` | fails (proves no network) |
| `sha256sum -c SHA256SUMS` | consumer, offline | OK |
| `zarf package verify --key cosign.pub` | consumer, offline | PASSED |
| Same, wrong key | consumer, offline | rejected: invalid signature |
| Tampered package, right key | consumer, offline | rejected: `components/podinfo.tar` checksum mismatch |
| Official v1.1.0 init package, keyless, real signer identity | consumer, offline | PASSED |
| Official init package, identity from the docs | consumer, offline | rejected (see [zarf-dev/zarf#5743](https://github.com/zarf-dev/zarf/issues/5743)) |
| `zarf package deploy --verify=always`: tampered / wrong key / right key | cluster | refused / refused / deployed |

See also [v1.1.1-consumer-check.md](v1.1.1-consumer-check.md): every artifact the v1.1.1 release publishes, what it is signed with, and what a consumer can actually verify.

Two things the run shows:

- **Keyless verification works fully offline.** The Rekor inclusion proof is in the package's sigstore bundle, and `zarf` falls back to the trusted root embedded in the binary, so the official init package verifies in a container with no network.
- **The tampered package fails on the checksum, not the signature.** The signature covers `zarf.yaml`, which pins the aggregate checksum of `checksums.txt`, which pins each component tarball. Changing one file inside a component breaks that chain.

## Run

```bash
# Linux zarf for the offline container, same version and arch as the host zarf
gh release download v1.1.0 -R zarf-dev/zarf -p zarf_v1.1.0_Linux_arm64 -p checksums.txt -D bin
(cd bin && grep 'zarf_v1.1.0_Linux_arm64$' checksums.txt | shasum -a 256 -c - && chmod +x zarf_v1.1.0_Linux_arm64)

zarf tools download-init -o ~/.zarf-cache   # init package, verified offline by the demo
# cluster: kind create cluster && zarf init --confirm

ZARF_LINUX=$PWD/bin/zarf_v1.1.0_Linux_arm64 ./demo.sh
```

Tested with Zarf v1.1.0, cosign v3.1.6, kind (Kubernetes v1.37) on colima, macOS arm64. The `bin/` folder must be under `$HOME` so colima can mount it.

## Output (trimmed)

```
=== Producer: signing key, plus an unrelated key standing in for an attacker
=== Producer: create and sign the package
=== Attacker: swap the Deployment image inside the signed package and repack it
          image: evil.example/podinfo:latest
=== Consumer (offline): prove the container has no network
wget: bad address 'github.com'
-> rejected, as expected
=== Consumer (offline): checksum from the release notes
zarf-package-podinfo-demo-arm64-0.1.0.tar.zst: OK
=== Consumer (offline): verify with the producer's public key
Verified OK
INF checksum verification status=PASSED
INF signature verification status=PASSED
INF verification complete status=SUCCESS
=== Consumer (offline): same package, wrong key
ERR package verification failed: signature verification failed: failed to verify signature: could not verify message: invalid signature when validating ASN.1 encoded signature
-> rejected, as expected
=== Consumer (offline): tampered package, right key
ERR package verification failed: expected sha256 of /tmp/zarf-…/components/podinfo.tar to be 19aa157464c8b33e2a6e4a5bcd3b53b9ea51014b9154297117d4057737147cc0, found bff4106c75ae0db4cba1d91d8a86661d70979b6a2bb98b4f7082dde98d4aee81
-> rejected, as expected
=== Consumer (offline): official init package, keyless, using the identity it is really signed with
Verified OK
INF checksum verification status=PASSED
INF signature verification status=PASSED
INF verification complete status=SUCCESS
=== Consumer (offline): official init package, identity from the docs (zarf-dev/zarf#5743)
ERR package verification failed: signature verification failed: failed to verify certificate identity: no matching CertificateIdentity found, last error: expected SAN value to match regex "https://github.com/zarf-dev/zarf/.github/workflows/release.yml@refs/tags/", got "https://github.com/zarf-dev/zarf/.github/workflows/publish-v1beta1-init-package.yml@refs/tags/v1.1.0"
-> rejected, as expected
=== Cluster: tampered package is refused with --verify=always
ERR unable to load package: expected sha256 of /tmp/zarf-…/components/podinfo.tar to be 19aa157464c8b33e2a6e4a5bcd3b53b9ea51014b9154297117d4057737147cc0, found bff4106c75ae0db4cba1d91d8a86661d70979b6a2bb98b4f7082dde98d4aee81
-> rejected, as expected
=== Cluster: signed package with the wrong key is refused
ERR unable to load package: signature verification failed: failed to verify signature: could not verify message: invalid signature when validating ASN.1 encoded signature
-> rejected, as expected
=== Cluster: signed package with the right key deploys
Verified OK
deployment "podinfo" successfully rolled out
=== Done: all checks behaved as expected
```
