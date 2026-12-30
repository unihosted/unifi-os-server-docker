# Building and maintaining the image

[Back to the README](../README.md)

These notes are for contributors and maintainers. To run the published image,
follow the README's Quick Start.

## Build pipeline

The [Dockerfile](../Dockerfile) downloads the official Ubiquiti installer,
extracts its embedded OCI image, and packages the filesystem for Docker. The
entrypoint configures MongoDB, networking, and PostgreSQL before starting systemd.
The [build-image workflow](../.github/workflows/build-image.yml) automates image
builds and publishing.

## Supported versions

Every version uses the same Dockerfile, entrypoint, and log forwarder. The
`build-image` workflow defaults to `uos_server_version: all`, rebuilding 4.3.6,
5.0.6, 5.1.15, 5.1.19, 5.1.21, 5.1.37, 5.1.40, 5.1.42, 6.0.24, and 6.0.27 from the selected Git
ref. All have amd64 and arm64 builds except 4.3.6, which has only amd64.
Older releases that only bundle Node 22 receive Node 24 for the forwarder; their
application runtime stays unchanged.

Local builds default to 6.0.27. Run `docker build -t unifi-os-server-docker:6.0.27 .`
to build for the host architecture.

Set `push` to `false` for a workflow build without publishing. Each published
version gets its own tag. Only `LATEST_VERSION` (5.1.42) also updates `latest`,
so users can [prepare for the 6.0.27 upgrade](../README.md#upgrading-to-6027).
Custom installer URLs require a single explicit version.

## Testing 6.x storage changes

After building the image, run `bash tests/storage.sh unifi-os-server-docker:6.0.27`.
The test uses a disposable container with no host data mounted. It checks the
import of Network settings and bundled database files, a failed copy and retry,
preservation of existing data, and ownership repairs across PostgreSQL clusters.
It does not start UniFi services or verify application-level database migrations.

To test a live upgrade on a Docker host with Bash and jq, pass two local
image tags to the test script. For example, on ARM64 run

```sh
old=ghcr.io/unihosted/unifi-os-server-docker:5.1.42-arm64
new=unifi-os-server-docker:6.0.27
bash tests/upgrade.sh "$old" "$new" external
bash tests/upgrade.sh "$old" "$new" internal
```

The test creates disposable volumes and a private Docker network, uses the
same host cgroup mount as Compose, and publishes no ports. It leaves setup
incomplete, inserts a MongoDB record, and checks that the default site ID,
record and console UUID survive the upgrade and another restart. Use the same
image twice to test recreation without a version change.

Network 10.6.109 defaults to factory initialization when `is_default` is absent.
On a previous installation with a Network `uuid`, the storage script adds
`is_default=false` only if the key is missing. It leaves explicit values and
the console setup state alone. An external database alone cannot supply
the Network UUID if its corresponding properties file has been lost.

## Node.js security patch

For releases that bundle Node 24, the image replaces `/usr/bin/node24` with the
official Node.js **24.22.1** binary on amd64 and arm64 to address
[Node2Shell (CVE-2026-111497)](https://nodejs.org/en/blog/release/v24.22.1/).
Downloads are checked against pinned SHA-256 hashes. The build verifies the
version, preserves the existing Node 24 native addon ABI, and checks Brotli
compression/decompression inside the extracted rootfs. Releases that bundle
Node 22 receive Node 24 for the log forwarder while retaining their application
runtime.

6.0.24 and later already bundle Node 24.22.1. The build applies the same pinned binary
to all releases. Debian package metadata shows the original version, so check
the binary with `docker exec unifi-os-server /usr/bin/node24 --version`.
An in-container package update can overwrite the binary. Deploy rebuilt images
to retain the fix. When updating the patch, change the version and both
architecture hashes together in `Dockerfile`.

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
