# UniFi OS Server in Docker

Run UniFi OS Server with Docker Compose using the published image from
`ghcr.io/unihosted/unifi-os-server-docker`. This project packages the image from
Ubiquiti's installer for Docker, with persistent storage and readable service logs.

## Quick Start

Use a Docker Compose version that supports inline configs. Save the Compose configuration below as `docker-compose.yaml`. Set `UOS_SYSTEM_IP`
to the host IP your UniFi devices can reach, then run `docker compose up -d`.
Open `https://localhost:11443` on the Docker host once the container is ready.
The example uses a separate MongoDB container; [bundled MongoDB is also available](#whats-inside).

```yaml
services:
  unifi-os-server:
    container_name: unifi-os-server
    image: ghcr.io/unihosted/unifi-os-server-docker:latest
    cgroup: host
    restart: unless-stopped
    cap_add:
      - NET_RAW
      - NET_ADMIN
    ports:
      - "8080:8080" # HTTP inform / redirect
      - "8443:8443" # UniFi Controller API
      - "8444:8444" # Secure Portal for Hotspot
      - "8880-8882:8880-8882" # Hotspot portal redirection (HTTP)
      - "10003:10003/udp" # UniFi discovery (Only needed on local network)
      - "11443:443" # UniFi Web UI (HTTPS)
      - "3478:3478/udp" # STUN used for device poking
      - "5514:5514/udp" # Syslog
      - "6789:6789" # Speed test
      - "127.0.0.1:5432:5432" # PostgreSQL (localhost only)
    extra_hosts:
      - "host.docker.internal:host-gateway"
      - "host.containers.internal:host-gateway"
    volumes:
      - /sys/fs/cgroup:/sys/fs/cgroup:rw
      - ./docker/uos:/var/lib/uosserver
      - ./docker/uos:/var/lib/unifi
      - ./docker/data/:/data
      - ./docker/tmp:/tmp
      - ./docker/network-tmp:/var/opt/unifi/tmp
      - ./docker/journal:/var/log/journal
    configs:
      - source: unifi-storage
        target: /etc/systemd/system/unifi.service.d/90-disk-storage.conf
      - source: journal-storage
        target: /etc/systemd/journald.conf.d/90-disk-storage.conf
      - source: storage-retention
        target: /etc/tmpfiles.d/90-unifi-storage.conf
    tmpfs:
      - /run:exec
      - /run/lock
      - /data/unifi-core/config/http
    networks:
      - unifi-os-server-network
    depends_on:
      - unifi-os-server-mongodb
    environment:
      TZ: Europe/Amsterdam
      UOS_SYSTEM_IP: "127.0.0.1"
      UOS_LOG_FORMAT: "text" # Default; set to "json" for structured log collectors.
      MONGO_INTERNAL: "false" # Defaults to false → uses the external MongoDB service below.
      # Set to "true" and remove the unifi-os-server-mongodb service + depends_on
      # to let the UniFi Network App run its own mongod (port 27117).

  unifi-os-server-mongodb:
    container_name: unifi-os-server-mongodb
    image: mongo:4.4
    networks:
      - unifi-os-server-network
    volumes:
      - ./docker/mongodb:/data/db

networks:
  unifi-os-server-network:

configs:
  unifi-storage:
    content: |
      [Service]
      Environment=UNIFI_TMPFS_DIR=/run/unifi-network-tmpfs
  journal-storage:
    content: |
      [Journal]
      Storage=persistent
      SystemMaxUse=256M
      RuntimeMaxUse=256M
      MaxRetentionSec=14day
  storage-retention:
    content: |
      d /var/opt/unifi/tmp 1777 root root -
      e /var/opt/unifi/tmp/logs/remote - - - 14d
      e /tmp/.unifi-*/export-* - - - 14d
```

## Upgrading to 6.0.24

[UniFi OS Server 6.0.24](https://community.ui.com/releases/r/uosserver/6.0.24)
includes Network 10.6.109. The build workflow keeps `latest` on 5.1.42.
Use the explicit `:6.0.24` image tag once published.

**Back up before upgrading.** Keep the original Network `system.properties`
file with its database. When setup is incomplete, Network 10.6 can treat an
existing database as new and clear it. The entrypoint uses the Network UUID
in this file to recognize a previous installation and preserve its data.
An explicit factory reset still takes precedence.

Take a UniFi backup and a consistent snapshot of the mounted data and MongoDB
storage. Change the main service's image tag in Compose, keeping the same
volumes and MongoDB settings, then run

```sh
docker compose pull unifi-os-server
docker compose up -d --no-deps unifi-os-server
```

On first start, the container copies Network files from `/var/lib/unifi` to
`/data/unifi/data` if the destination is missing or empty. Allow enough space
under `./docker/data` for a second copy, including the bundled database if used.
The original files stay in `./docker/uos`. Subsequent writes go to the new
directory. External MongoDB data stays on the configured server.

Each start checks PostgreSQL cluster ownership and repairs mismatches. To roll
back, restore the pre-upgrade data and matching image together.

## Log and temporary storage

Compose stores temporary exports in `./docker/tmp`, remote device logs in
`./docker/network-tmp/logs/remote`, and the systemd journal in `./docker/journal`.
The UniFi service directs its package helper's temporary mount to
`/run/unifi-network-tmpfs`. The journal has a 256 MiB budget and 14-day
retention. The systemd cleanup timer expires inactive remote logs and temporary
export files after 14 days.

On an existing deployment, copy any RAM-backed logs or temporary files you want
to keep before recreating the container. After UniFi starts, check the effective
filesystems and journal usage with these commands.

```sh
docker compose exec unifi-os-server df -hT /tmp /var/opt/unifi/tmp /var/log/journal
docker compose exec unifi-os-server journalctl --disk-usage
```

## What's inside

![UniFi OS Server services and log output](docs/images/services.png)

The main container runs UniFi Core, UniFi Network, nginx, PostgreSQL, RabbitMQ,
and supporting services under systemd. Arrows to the log forwarder show log
collection; other service connections are omitted for clarity.

MongoDB can run inside the main container or in an optional separate container.
The `MONGO_INTERNAL` environment variable selects the mode: `"false"` (default)
uses external MongoDB, as in the Compose example; `"true"` uses UniFi Network's
bundled MongoDB. For bundled MongoDB, remove the `unifi-os-server-mongodb` service
and its `depends_on` entry.

On 6.0.24, Network also runs a local MongoDB service for migrations when
`MONGO_INTERNAL=false`. Application data still uses the external database.

## Container logs

Several services run inside this image, each with its own log format. The log
forwarder brings their output together with consistent timestamps, service names,
and severity so you can quickly see what is happening.

Human-readable logs are the default. View them with:

```sh
docker logs -f unifi-os-server
```

```text
2026-11-03T07:24:15.277999Z [postgresql] INFO: Started PostgreSQL Cluster 14-main.
2026-11-03T07:24:15.308Z [uos-entrypoint] INFO: PostgreSQL: exposed on port 5432
```

For a log collector, set `UOS_LOG_FORMAT: "json"` in the service's environment
and apply the change with `docker compose up -d`. Each output line is a JSON
record with `timestamp`, `service`, `level`, `message`, and additional context.
Set it back to `"text"` for readable output.

See the [logging reference](docs/logging.md) for JSON fields, collector examples,
filtering, and log-size limits.

## Patched CVEs

UniFi Network starts with `-XX:-UseBASE64Intrinsics` to mitigate
[Java4Shell (CVE-2026-114938)](https://calif.io/java4shell/). This disables
Java's optimized Base64 implementation while retaining normal Base64 support.
See the [Java mitigation notes](docs/building.md#java4shell-mitigation) for
deployment and verification.

For releases that bundle Node 24, the image includes the following runtime patch
on amd64 and arm64. Older releases retain their Node 22 application runtime.

| CVE | Node.js upgrade | Fix | Status |
| --- | --- | --- | --- |
| [CVE-2026-111497 (Node2Shell)](https://nodejs.org/en/blog/release/v24.22.1/) | 24.8.0 → 24.22.1 | [PR #17](https://github.com/unihosted/unifi-os-server-docker/pull/17) | [Issue #19 — completed](https://github.com/unihosted/unifi-os-server-docker/issues/19) |

See the [Node.js security patch notes](docs/building.md#nodejs-security-patch)
for verification and package update caveats.

## About this project

At UniHosted, we wanted to run UniFi OS Server alongside our other Docker
services. We package the OCI image from Ubiquiti's installer so it can run with
Docker Compose, and share the build process in this repository.

For contributors, the [build and maintenance notes](docs/building.md) cover
supported versions, publishing, and the included Node.js security patch. The
[editable service diagram](docs/images/services.excalidraw) can be opened in Excalidraw.

---

This project is not affiliated with, endorsed by, or supported by Ubiquiti Inc.
All trademarks and copyrights belong to their respective owners.
