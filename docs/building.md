# Building and maintaining the image

[Back to the README](../README.md)

These notes are for contributors and maintainers. To run the published image,
follow the README's Quick Start.

## Build pipeline

The [Dockerfile](../Dockerfile) downloads the official Ubiquiti installer,
extracts its embedded OCI image, and packages the filesystem for Docker. The
entrypoint configures MongoDB, networking, and PostgreSQL before starting systemd.
The [build-image workflow](../.github/workflows/build-image.yml) automates image
builds and publishing. Both read the per-architecture installer URLs from
[`installers.json`](../installers.json).

## Supported versions

Every version uses the same Dockerfile, entrypoint, and log forwarder. The
`build-image` workflow defaults to `uos_server_version: all`, rebuilding 4.3.6,
5.0.6, 5.1.15, 5.1.19, 5.1.21, 5.1.37, 5.1.40, 5.1.42, and 6.0.21 from the selected Git
ref. All have amd64 and arm64 builds except 4.3.6, which has only amd64.
Older releases that only bundle Node 22 receive Node 24 for the forwarder; their
application runtime stays unchanged.

To build the 6.0.21 release candidate locally for the host architecture, run

```sh
docker build --build-arg UOS_SERVER_VERSION=6.0.21 -t unifi-os-server-docker:6.0.21-rc.1 .
```

Set `push` to `false` in the workflow for a build without publishing. Each
published version gets its own image tag. Only the version selected by
`LATEST_VERSION` in the workflow (currently 5.1.42) also updates `latest`.
For a prerelease, set `image_tag` on the upstream version in `installers.json`.
The Git tag `v6.0.21-rc.1` publishes the Docker tag `6.0.21-rc.1` using the
6.0.21 installer and runtime version. Custom installer URLs require a single
explicit version.

## Node.js security patch

For releases that bundle Node 24, the image replaces `/usr/bin/node24` with the
official Node.js **24.22.1** binary on amd64 and arm64 to address
[Node2Shell (CVE-2026-111497)](https://nodejs.org/en/blog/release/v24.22.1/).
Downloads are checked against pinned SHA-256 hashes. The build verifies the
version, preserves the existing Node 24 native addon ABI, and checks Brotli
compression/decompression inside the extracted rootfs. Releases that bundle
Node 22 receive Node 24 for the log forwarder while retaining their application
runtime.

This is a temporary runtime override until Ubiquiti ships a fixed package. The Debian `node24` package metadata still reports Ubiquiti's original version; check the running binary with `docker exec unifi-os-server /usr/bin/node24 --version`. An in-container package update can overwrite the patched binary, so deploy rebuilt images to retain the fix. When updating the patch, change the version and both architecture hashes together in `Dockerfile`.

## Java4Shell mitigation

The build adds `-XX:-UseBASE64Intrinsics` directly to UniFi Network's systemd
`ExecStart` Java command, preserving `UNIFI_JVM_OPTS` and its heap settings.
This mitigates [CVE-2026-114938](https://calif.io/java4shell/) by disabling the
vulnerable optimized Base64 implementation. Normal Base64 processing remains
available, with a possible performance cost. The flag is applied to both
architectures; unlike `-XX:UseAVX=2`, it is not specific to x86.

Deploy a rebuilt image and recreate the container to activate the mitigation;
restarting a container using an old image does not install it. Verify the running
UniFi Java command contains `-XX:-UseBASE64Intrinsics` and that no custom JVM
options re-enable it with `-XX:+UseBASE64Intrinsics`.

This is a workaround, not a patched Java runtime. Remove it only after verifying
that Ubiquiti's bundled Java includes the vendor's fix. Package updates inside a
container may replace the patched service; deploy rebuilt images instead. The
build fails if the expected service command is absent, so installer changes
require review rather than silently dropping the mitigation.
