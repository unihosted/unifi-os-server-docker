#!/bin/bash
# Real container upgrade with the setup wizard deliberately left unfinished.
set -euo pipefail

old=${1:?usage: bash tests/upgrade.sh OLD_IMAGE NEW_IMAGE [external|internal]}
new=${2:?missing new image}
mode=${3:-external}
case "$mode" in
    internal) internal=true ;;
    external) internal=false ;;
    *) echo "Use internal or external" >&2; exit 2 ;;
esac
run="uos-upgrade-$$-$RANDOM"
mongo_image=mongo:4.4

cleanup() {
    docker rm -fv "$run" "$run-mongo" >/dev/null 2>&1 || true
    docker volume rm "$run-network" "$run-data" >/dev/null 2>&1 || true
    docker network rm "$run" >/dev/null 2>&1 || true
}
docker network create "$run" >/dev/null
trap cleanup EXIT
if [[ "$mode" == external ]]; then
    docker run -d --name "$run-mongo" --network "$run" \
        --network-alias unifi-os-server-mongodb "$mongo_image" >/dev/null
fi

query() {
    if [[ "$mode" == external ]]; then
        docker exec "$run-mongo" mongo --quiet ace --eval "$1"
    else
        docker run --rm --network "container:$run" "$mongo_image" \
            mongo --quiet --port 27117 ace --eval "$1"
    fi
}

ready() {
    for ((i=0; i<120; i++)); do
        if docker exec "$run" curl -fs --max-time 3 localhost:8080/status |
            jq -e '.meta.server_running and .meta.db_connected' >/dev/null; then
            docker exec "$run" curl -kfs https://localhost/api/system |
                jq -e '.isSetup == false' >/dev/null
            return
        fi
        sleep 2
    done
    docker logs --tail 25 "$run" >&2
    return 1
}

start() {
    echo "Starting $1 with $mode MongoDB"
    docker run -d --name "$run" --network "$run" --cgroupns host \
        --cap-add NET_RAW --cap-add NET_ADMIN -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
        -v "$run-network:/var/lib/uosserver" -v "$run-network:/var/lib/unifi" \
        -v "$run-data:/data" --tmpfs /run:exec --tmpfs /run/lock \
        --tmpfs /data/unifi-core/config/http -e UOS_SYSTEM_IP=127.0.0.1 \
        -e MONGO_INTERNAL="$internal" "$1" >/dev/null
    ready
}

verify() {
    test "$(query 'print(db.site.findOne({name:"default"})._id.str)')" = "$site"
    query 'assert.eq(1, db.upgrade_probe.count({value:624}))'
    test "$(docker exec "$run" cat /data/uos_uuid)" = "$uuid"
    echo "Retained site $site, test record and console UUID"
}

start "$old"
site=$(query 'print(db.site.findOne({name:"default"})._id.str)')
[[ "$site" =~ ^[0-9a-f]{24}$ ]]
uuid=$(docker exec "$run" cat /data/uos_uuid)
query 'assert.writeOK(db.upgrade_probe.insert({value:624}))'
docker exec "$run" systemctl stop unifi
docker stop -t 30 "$run" >/dev/null
docker rm "$run" >/dev/null
start "$new"
verify
echo "Restarting $new"
docker restart -t 30 "$run" >/dev/null
ready
verify
