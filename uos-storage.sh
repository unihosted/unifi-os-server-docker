#!/bin/bash
# Prepare storage before any UniFi OS 6 service opens its database.
set -euo pipefail

# Keep the existing Docker volumes across the Trixie transition. UniFi
# Core now reads its previous firmware directory under /persistent.
if [ ! -e /persistent ]; then
    mkdir -p /data/uos-persistent
    ln -sT /data/uos-persistent /persistent
fi
mkdir -p /persistent/.config /data/unifi-core/firmware
if [ ! -e /persistent/unifi-core ]; then
    ln -s /data/unifi-core/firmware /persistent/unifi-core
fi

legacy=/var/lib/unifi
network=/data/unifi/data

# An image-backed Docker volume may already contain an empty data directory.
# External MongoDB installations can have properties without a local db.
if [[ -f "$legacy/system.properties" || -d "$legacy/db" ]] &&
    [[ ! -e "$network" || -z "$(find "$network" -mindepth 1 -print -quit)" ]]; then
    /usr/bin/node24 /root/uos-logs.cjs --entrypoint "Importing Network data from $legacy into $network"
    mkdir -p /data/unifi
    staging=$(mktemp -d /data/unifi/.import.XXXXXXXX)
    trap 'rm -rf -- "$staging"' EXIT
    cp -a "$legacy/." "$staging/"
    chown -hR unifi:unifi "$staging"
    chmod 0750 "$staging"
    # Rename on the same filesystem. A failed import leaves the source
    # and any existing destination untouched.
    mv -T "$staging" "$network"
    trap - EXIT
elif [[ ! -d "$network" ]]; then
    install -d -m 0750 -o unifi -g unifi "$network"
fi

# Network 10.6 treats a missing is_default as a request to clear the DB.
# Network writes uuid on first use, even before console setup is finished.
# Preserve that installation without changing setup or explicit reset flags.
properties="$network/system.properties"
if [[ -f "$properties" ]] && grep -Eq '^uuid=.+$' "$properties" &&
    ! grep -Eq '^[[:space:]]*is_default([[:space:]:=]|$)' "$properties"; then
    printf '\nis_default=false\n' >> "$properties"
fi

# Check every cluster, including ones created after the initial upgrade.
# The setup service owns .configured. Leave it and parent directories alone.
for cluster in /data/postgresql/*/*; do
    [[ -d "$cluster/data" ]] || continue
    find "$cluster" -xdev -path "$cluster/.configured" -prune -o \
        \( ! -user postgres -o ! -group postgres \) -exec chown -h postgres:postgres {} +
done

# Upgrades can leave active logs owned by the previous postgres UID.
# Keep the log group and mode intact, including access for log readers.
if [[ -d /var/log/postgresql ]]; then
    find /var/log/postgresql -xdev -type f -name 'postgresql-*.log' ! -user postgres \
        -exec chown --no-dereference postgres {} +
fi

# Trigger ubnt-dpkg-restore on same-version container recreates when a cached
# package on /persistent is newer than (or absent from) the image rootfs.
codename=$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-}")
actions_dir="/persistent/dpkg/${codename}/actions"
packages_dir="/persistent/dpkg/${codename}/packages"
if [[ -n "$codename" && -d "$actions_dir" && -d "$packages_dir" ]]; then
    needs_restore=0
    for action_file in "$actions_dir"/*; do
        [[ -f "$action_file" ]] || continue
        action=$(tr -d '[:space:]' < "$action_file" 2>/dev/null || true)
        [[ "$action" == "unpack" || "$action" == "install" ]] || continue
        pkg=${action_file##*/}
        installed=$(dpkg-query -W -f='${Status}\t${Version}\n' "$pkg" 2>/dev/null || true)
        installed_ver=""
        if [[ "$installed" == "install ok installed"$'\t'* ]]; then
            installed_ver=${installed#*$'\t'}
        fi
        for deb in "$packages_dir"/*.deb; do
            [[ -f "$deb" ]] || continue
            deb_pkg=$(dpkg-deb -f "$deb" Package 2>/dev/null || true)
            [[ "$deb_pkg" == "$pkg" ]] || continue
            deb_ver=$(dpkg-deb -f "$deb" Version 2>/dev/null || true)
            [[ -n "$deb_ver" ]] || continue
            if [[ -z "$installed_ver" ]] || dpkg --compare-versions "$deb_ver" gt "$installed_ver"; then
                needs_restore=1
                break 2
            fi
        done
    done
    if [[ "$needs_restore" -eq 1 ]]; then
        mkdir -p /boot
        touch /boot/.fwupdate
    fi
fi
