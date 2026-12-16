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
        UOS_UUID="${UUID:0:14}5${UUID:15}"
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

firmware_version="$APP_VERSION"
if [[ "$UOS_SERVER_VERSION" == 6.* ]]; then
    firmware_version="v${APP_VERSION#v}"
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
    echo "$APP_MODEL.0000000.$firmware_version.0000000.000000.0000" > /usr/lib/version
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

if [[ "$UOS_SERVER_VERSION" == 6.* ]]; then
    /bin/bash /root/uos-storage.sh || exit 1
    UNIFI_SYSTEM_PROPERTIES="/data/unifi/data/system.properties"
else
    UNIFI_SYSTEM_PROPERTIES="/var/lib/unifi/system.properties"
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
set_unifi_property "system_ip" "$UOS_SYSTEM_IP"

# MONGO_INTERNAL=true  → let the UniFi Network App manage its own mongod
#                       (port 27117, dbpath /usr/lib/unifi/data/db)
# MONGO_INTERNAL=false → use an external MongoDB (default)
MONGO_INTERNAL="${MONGO_INTERNAL:-false}"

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

    # Network 10.6 starts unifi-mongodb for its migration service even when
    # the application databases live on the external server.
    if [ ! -f /lib/systemd/system/unifi-mongodb.service ] && [ -f /usr/bin/mongod ]; then
        log "Removing internal mongod binary"
        rm -f /usr/bin/mongod
    fi
else
    log "Using internal MongoDB (managed by UniFi Network App)"
    set_unifi_property "db.mongo.local" "true"
    # Remove any stale external URIs so the app falls back to its
    # internal default (port 27117) instead of trying to connect to
    # a non-existent external instance.
    remove_unifi_property "db.mongo.uri"
    remove_unifi_property "statdb.mongo.uri"

    # The app starts its own mongod on port 27117, so disable the
    # system mongodb.service to avoid an unnecessary start/stop cycle.
    rm -f /etc/systemd/system/multi-user.target.wants/mongodb.service
fi

if [[ "$UOS_SERVER_VERSION" == 6.* ]]; then
    chown unifi:unifi "$UNIFI_SYSTEM_PROPERTIES" || exit 1
fi

# ---------------------------------------------------------------------------
# 6. PostgreSQL — expose on all interfaces for Docker port mapping
# ---------------------------------------------------------------------------

# By default any client can log in without a password (trust), as in earlier
# versions. Set UOS_POSTGRES_PASSWORD to require that password instead: remote
# logins are then limited to the postgres role with scram-sha-256.
# listen_addresses requires a restart (reload is not enough).
(
    PG_CONF="/etc/postgresql/14/main/postgresql.conf"
    PG_HBA="/etc/postgresql/14/main/pg_hba.conf"
    TRUST_RULE="host all all 0.0.0.0/0 trust"
    PASSWORD_RULE="host all postgres 0.0.0.0/0 scram-sha-256"

    log "PostgreSQL exposure worker started"
    while [ ! -f "$PG_CONF" ]; do sleep 5; done

    if grep -q "^#\?listen_addresses" "$PG_CONF"; then
        sed -i "s/^#\?listen_addresses.*/listen_addresses = '*' /" "$PG_CONF"
    else
        echo "listen_addresses = '*'" >> "$PG_CONF"
    fi

    if [ -n "${UOS_POSTGRES_PASSWORD}" ]; then
        # Remove the trust rule an earlier start may have left (the file
        # survives a container restart, but not a recreate).
        sed -i '/^host all all 0\.0\.0\.0\/0 trust/d' "$PG_HBA"
        grep -qxF "$PASSWORD_RULE" "$PG_HBA" || echo "$PASSWORD_RULE" >> "$PG_HBA"
    else
        sed -i '/^host all postgres 0\.0\.0\.0\/0 scram-sha-256/d' "$PG_HBA"
        grep -q "^host all all 0.0.0.0/0" "$PG_HBA" || echo "$TRUST_RULE" >> "$PG_HBA"
    fi

    # Wait for systemd to be up, then restart PostgreSQL to pick up listen_addresses
    while ! systemctl is-system-running 2>/dev/null | grep -qE "running|degraded"; do sleep 2; done
    systemctl restart postgresql@14-main 2>/dev/null || systemctl restart postgresql 2>/dev/null || true

    if [ -z "${UOS_POSTGRES_PASSWORD}" ]; then
        log "PostgreSQL: exposed on port 5432"
        exit 0
    fi

    # Send the password on stdin so it never appears in a process list.
    escaped_pass="${UOS_POSTGRES_PASSWORD//\'/\'\'}"
    if ! printf "ALTER ROLE postgres PASSWORD '%s';\n" "$escaped_pass" | \
            sudo -u postgres psql -q -v ON_ERROR_STOP=1 >/dev/null 2>&1; then
        log "ERROR: could not set the PostgreSQL password; remote logins will fail"
        exit 1
    fi

    log "PostgreSQL: exposed on port 5432 (password required)"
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
