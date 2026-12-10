#!/bin/bash

# Capture the container start boundary before initialization. A host boot ID is
# shared by containers, so journalctl --boot alone would replay previous starts.
UOS_LOG_SINCE="@$(date +%s)"

export UOS_LOG_FORMAT="${UOS_LOG_FORMAT:-text}"
case "$UOS_LOG_FORMAT" in
    json|text) ;;
    *)
        printf 'UOS_LOG_FORMAT must be json or text (got: %s)\n' "$UOS_LOG_FORMAT" >&2
        exit 1
        ;;
esac

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log() {
    /usr/bin/node24 /root/uos-logs.cjs --entrypoint "$*"
}

# Set or update a key in UniFi's system.properties (creates the file if absent).
set_unifi_property() {
    local key="$1" value="$2"
    local escaped_value="${value//\\/\\\\}"
    escaped_value="${escaped_value//&/\\&}"
    if grep -q "^${key}=" "$UNIFI_SYSTEM_PROPERTIES" 2>/dev/null; then
        sed -i "s|^${key}=.*|${key}=${escaped_value}|" "$UNIFI_SYSTEM_PROPERTIES"
    else
        echo "${key}=${value}" >> "$UNIFI_SYSTEM_PROPERTIES"
    fi
}

# Remove a key from system.properties (no-op if the key or file is absent).
remove_unifi_property() {
    local key="$1"
    sed -i "/^${key}=/d" "$UNIFI_SYSTEM_PROPERTIES" 2>/dev/null
}

# Create a directory owned by a given user:group if it doesn't already exist.
ensure_dir() {
    local dir="$1" owner="$2"
    if [ ! -d "$dir" ]; then
        log "Initializing $dir"
        mkdir -p "$dir"
        chown "$owner" "$dir"
        chmod 755 "$dir"
    fi
}

# ---------------------------------------------------------------------------
# 1. UUID
# ---------------------------------------------------------------------------

# Persist UOS_UUID env var
if [ ! -f /data/uos_uuid ]; then
    if [ -n "${UOS_UUID+1}" ]; then
        log "Setting UUID to $UOS_UUID"
        echo "$UOS_UUID" > /data/uos_uuid
    else
        log "No UUID present, generating"
        UUID=$(cat /proc/sys/kernel/random/uuid)

        # Spoof a v5 UUID
        UOS_UUID=$(echo $UUID | sed s/./5/15)
        log "Setting UUID to $UOS_UUID"
        echo "$UOS_UUID" > /data/uos_uuid
    fi
fi

# ---------------------------------------------------------------------------
# 2. Version / platform / product metadata
# ---------------------------------------------------------------------------

ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
    amd64)
        FIRMWARE_PLATFORM="linux-x64"
        ;;
    arm64)
        FIRMWARE_PLATFORM="arm64"
        ;;
    *)
        log "ERROR: FIRMWARE_PLATFORM not found for $ARCH"
        exit 1
        ;;
esac

# UniFi OS Server 6 prefixes the version with "v" and names the arm64
# platform linux-arm64, matching its installer names.
version="$APP_VERSION"
if [[ "$UOS_SERVER_VERSION" == 6.* ]]; then
    version="v${APP_VERSION#v}"
    if [ "$ARCH" = arm64 ]; then
        FIRMWARE_PLATFORM="linux-arm64"
    fi
fi

log "Setting FIRMWARE_PLATFORM to $FIRMWARE_PLATFORM"
log "Setting PRODUCT_NAME to $PRODUCT_NAME"
log "Setting APP_MODEL to $APP_MODEL"
log "Setting APP_VERSION to $APP_VERSION"

echo "$FIRMWARE_PLATFORM" > /usr/lib/platform
echo "$PRODUCT_NAME" > /usr/lib/product_name
echo "$APP_MODEL" > /usr/lib/app_model

# Protect Server mounts /usr/lib/version itself.
if [ "$APP_MODEL" != "PROTECT_SERVER" ]; then
    echo "$APP_MODEL.0000000.$version.0000000.000000.0000" > /usr/lib/version
fi

# ---------------------------------------------------------------------------
# 3. Networking — eth0 macvlan alias
# ---------------------------------------------------------------------------

# Create eth0 alias if missing (requires NET_ADMIN cap & macvlan kernel module loaded on host).
# Checks tap0 first (VPN/hypervisor envs), then falls back to the host's default-route interface.
if [ ! -d "/sys/devices/virtual/net/eth0" ]; then
    if [ -d "/sys/devices/virtual/net/tap0" ]; then
        PARENT_IF="tap0"
    else
        PARENT_IF=$(ip route show default 2>/dev/null | awk '/default via/ {print $5; exit}')
    fi

    if [ -n "$PARENT_IF" ]; then
        log "Creating eth0 macvlan alias from $PARENT_IF"
        ip link add name eth0 link "$PARENT_IF" type macvlan
        ip link set eth0 up
    else
        log "WARNING: could not determine parent interface for eth0 alias"
    fi
fi

# ---------------------------------------------------------------------------
# 4. Service log & data directories
# ---------------------------------------------------------------------------

# Set KEY=value in /etc/default/unifi, adding the line if it is missing.
set_unifi_default() {
    local key="$1" value="$2" file=/etc/default/unifi
    if grep -q "^${key}=" "$file"; then
        sed -i "s|^${key}=.*|${key}=${value}|" "$file"
    else
        echo "${key}=${value}" >> "$file"
    fi
}

if [[ "$UOS_SERVER_VERSION" == 6.* ]]; then
    # Keep the existing Docker volumes across the Trixie transition. UniFi
    # Core now reads its previous firmware directory under /persistent.
    if [ ! -e /persistent ]; then
        mkdir -p /data/uos-persistent || exit 1
        ln -sT /data/uos-persistent /persistent || exit 1
    fi
    mkdir -p /persistent/.config /data/unifi-core/firmware || exit 1
    if [ ! -e /persistent/unifi-core ]; then
        ln -s /data/unifi-core/firmware /persistent/unifi-core || exit 1
    fi

    # PostgreSQL's user ID changed in 6.x (10100 on 5.x). Give the existing
    # cluster to the current postgres user whenever any file has another
    # owner. Checking every start lets an interrupted pass finish on restart.
    pg_cluster=/data/postgresql/14/main
    if [ -d "$pg_cluster" ] && \
       [ -n "$(find "$pg_cluster" ! -user postgres -print -quit)" ]; then
        log "Changing PostgreSQL cluster ownership to postgres"
        chown -hR postgres:postgres "$pg_cluster" || exit 1
    fi

    # Both Network and its MongoDB unit must use the existing Network volume.
    if [ ! -d /var/lib/unifi ]; then
        install -d -m 0750 -o unifi -g unifi /var/lib/unifi || exit 1
    fi
    set_unifi_default UNIFI_DATA_DIR /var/lib/unifi || exit 1
    set_unifi_default UNIFI_MONGODB_DATA_DIR /var/lib/unifi/db || exit 1
fi

ensure_dir "/var/log/nginx"     "nginx:nginx"
ensure_dir "/var/log/mongodb"   "mongodb:mongodb"
ensure_dir "/var/log/rabbitmq"  "rabbitmq:rabbitmq"

# MongoDB data dir — always chown (data may have been volume-mounted)
log "Ensuring mongodb ownership for /var/lib/mongodb"
chown -R mongodb:mongodb /var/lib/mongodb

# ---------------------------------------------------------------------------
# 5. MongoDB — internal vs. external
# ---------------------------------------------------------------------------

# UOS_SYSTEM_IP is required for UniFi to function.
if [ -z "${UOS_SYSTEM_IP}" ]; then
    log "ERROR: UOS_SYSTEM_IP is required but not set"
    exit 1
fi
UNIFI_SYSTEM_PROPERTIES="/var/lib/unifi/system.properties"
set_unifi_property "system_ip" "$UOS_SYSTEM_IP"

# MONGO_INTERNAL=true  → let the UniFi Network App manage its own mongod
#                       (port 27117, dbpath /usr/lib/unifi/data/db)
# MONGO_INTERNAL=false → use an external MongoDB (default)
MONGO_INTERNAL="${MONGO_INTERNAL:-false}"

# Neither mode needs the system mongodb.service at boot: the app starts its
# own mongod when it needs one. Network 10.6 starts a local mongod through
# systemd for its migration component even with an external MongoDB, so the
# mongod binary must stay installed in both modes.
rm -f /etc/systemd/system/multi-user.target.wants/mongodb.service

if [ "$MONGO_INTERNAL" = "false" ]; then
    MONGO_HOST="${MONGO_HOST:-unifi-os-server-mongodb}"
    MONGO_PORT="${MONGO_PORT:-27017}"
    MONGO_USER="${MONGO_USER:-}"
    MONGO_PASS="${MONGO_PASS:-}"
    MONGO_TLS="${MONGO_TLS:-false}"
    MONGO_AUTH_SOURCE="${MONGO_AUTH_SOURCE-admin}"

    if [ -n "${MONGO_USER}" ] && [ -n "${MONGO_PASS}" ]; then
        MONGO_URI="mongodb\\://${MONGO_USER}\\:${MONGO_PASS}@${MONGO_HOST}\\:${MONGO_PORT}"
    else
        MONGO_URI="mongodb\\://${MONGO_HOST}\\:${MONGO_PORT}"
    fi

    MONGO_PARAMS="tls\\=${MONGO_TLS}"
    if [ -n "${MONGO_USER}" ] && [ -n "${MONGO_AUTH_SOURCE}" ]; then
        MONGO_PARAMS="${MONGO_PARAMS}&authSource\\=${MONGO_AUTH_SOURCE}"
    fi

    log "External MongoDB: ${MONGO_HOST}:${MONGO_PORT}"
    set_unifi_property "db.mongo.local" "false"
    set_unifi_property "db.mongo.uri" "${MONGO_URI}/ace?${MONGO_PARAMS}"
    set_unifi_property "statdb.mongo.uri" "${MONGO_URI}/ace_stat?${MONGO_PARAMS}"
else
    log "Using internal MongoDB (managed by UniFi Network App)"
    set_unifi_property "db.mongo.local" "true"
    # Remove any stale external URIs so the app falls back to its
    # internal default (port 27117) instead of trying to connect to
    # a non-existent external instance.
    remove_unifi_property "db.mongo.uri"
    remove_unifi_property "statdb.mongo.uri"
fi

# ---------------------------------------------------------------------------
# 6. PostgreSQL — expose on all interfaces for Docker port mapping
# ---------------------------------------------------------------------------

# listen_addresses requires a restart (reload is not enough).
(
    PG_CONF="/etc/postgresql/14/main/postgresql.conf"
    PG_HBA="/etc/postgresql/14/main/pg_hba.conf"

    log "PostgreSQL exposure worker started"
    while [ ! -f "$PG_CONF" ]; do sleep 5; done

    if grep -q "^#\?listen_addresses" "$PG_CONF"; then
        sed -i "s/^#\?listen_addresses.*/listen_addresses = '*' /" "$PG_CONF"
    else
        echo "listen_addresses = '*'" >> "$PG_CONF"
    fi

    if ! grep -q "^host all all 0.0.0.0/0" "$PG_HBA" 2>/dev/null; then
        echo "host all all 0.0.0.0/0 trust" >> "$PG_HBA"
    fi

    # Wait for systemd to be up, then restart PostgreSQL to pick up listen_addresses
    while ! systemctl is-system-running 2>/dev/null | grep -qE "running|degraded"; do sleep 2; done
    systemctl restart postgresql@14-main 2>/dev/null || systemctl restart postgresql 2>/dev/null || true

    log "PostgreSQL: exposed on port 5432"
) &

# ---------------------------------------------------------------------------
# 7. Journal forwarding & systemd
# ---------------------------------------------------------------------------

# Forward structured journal records and PostgreSQL's file to Docker logs.
# Save Docker's stdout before systemd replaces it with /dev/null.
exec 3>&1
(
    # The forwarder retries missing journals/files and failed child readers.
    # Restart the forwarder itself if it fails; replay from this start boundary.
    while true; do
        /usr/bin/node24 /root/uos-logs.cjs "$UOS_LOG_SINCE" >&3 2>&3
        log "WARNING: log forwarder exited; restarting in 1s" >&3
        sleep 1
    done
) &

log "Starting systemd init"

exec /sbin/init
