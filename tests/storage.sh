#!/bin/bash
# Exercise the packaged migration in a disposable container without host mounts.
set -eu
docker run --rm -i --entrypoint /bin/bash "${1:-unifi-os-server-docker:6.0.27}" -eu <<'TEST'
prepare() { bash /root/uos-storage.sh; }
old=/var/lib/unifi
new=/data/unifi/data
mkdir -p "$old" "$new"
echo original > "$old/system.properties"
echo hidden > "$old/.state"

# Simulate a full disk midway through the copy.
cp() { touch "${3}/partial"; return 1; }
export -f cp
if prepare; then exit 1; fi
unset -f cp
test -z "$(ls -A "$new")"
test -z "$(find /data/unifi -name '.import.*')"
prepare
cmp "$old/.state" "$new/.state"
cmp "$old/system.properties" "$new/system.properties"
test "$(stat -c %U "$new/system.properties")" = unifi

# Newer files win on restart. Even an old directory containing a DB must
# never overwrite a populated native directory.
echo current > "$new/system.properties"
mkdir "$old/db"
touch "$old/db/legacy"
prepare
grep -qx current "$new/system.properties"
grep -qx original "$old/system.properties"
test ! -e "$new/db/legacy"

# Preserve pending setup without overriding an intentional factory reset.
printf 'uuid=existing' > "$new/system.properties"
prepare
prepare
test "$(grep -cx is_default=false "$new/system.properties")" = 1
grep -qx uuid=existing "$new/system.properties"
if grep -q '^is_setup_' "$new/system.properties"; then exit 1; fi
printf 'uuid=existing\nis_default=true\n' > "$new/system.properties"
prepare
grep -qx is_default=true "$new/system.properties"
if grep -q is_default=false "$new/system.properties"; then exit 1; fi

# A bundled DB must also import without system.properties.
mv "$new" /data/unifi/previous
rm "$old/system.properties"
prepare
test -f "$new/db/legacy"
test -f "$old/db/legacy"

for name in main apps; do
    cluster=/data/postgresql/14/$name
    mkdir -p "$cluster/data"
    touch "$cluster/.configured" "$cluster/data/item"
    chown 10100 "$cluster/data/item"
done
prepare
for cluster in /data/postgresql/14/{main,apps}; do
    test "$(stat -c %U:%G "$cluster/data/item")" = postgres:postgres
    test "$(stat -c %U "$cluster/.configured")" = root
done
chown root /data/postgresql/14/apps/data/item
prepare
test "$(stat -c %U /data/postgresql/14/apps/data/item)" = postgres

# A persistent log can outlive the postgres UID that created it.
logs=/var/log/postgresql
mkdir -p "$logs"
active="$logs/postgresql-14-main.log"
echo "existing entry" > "$active"
touch "$logs/unrelated.log" "$active.1"
ln -s unrelated.log "$logs/postgresql-link.log"
chown 10100:adm "$active" "$logs/unrelated.log" "$active.1"
chmod 0640 "$active"
for attempt in 1 2; do
    prepare
    test "$(stat -c %U:%G:%a "$active")" = postgres:adm:640
    runuser -u postgres -- sh -c 'echo "$2" >> "$1"' sh "$active" "$attempt"
    test "$(stat -c %u "$logs/unrelated.log")" = 10100
    test "$(stat -c %u "$active.1")" = 10100
    test "$(stat -c %u "$logs/postgresql-link.log")" = 0
done
printf 'existing entry\n1\n2\n' | cmp - "$active"

# Cached packages newer than the image rootfs must trigger ubnt-dpkg-restore.
codename=$(. /etc/os-release && printf '%s' "$VERSION_CODENAME")
mkdir -p "/persistent/dpkg/$codename/actions" "/persistent/dpkg/$codename/packages"
echo unpack > "/persistent/dpkg/$codename/actions/unifi"
make_deb() {
    local ver="$1" out="$2" tmp
    tmp=$(mktemp -d)
    mkdir -p "$tmp/DEBIAN"
    printf 'Package: unifi\nVersion: %s\nArchitecture: all\nMaintainer: test\nDescription: test\n' "$ver" > "$tmp/DEBIAN/control"
    dpkg-deb --build "$tmp" "$out" >/dev/null
    rm -rf "$tmp"
}
rm -f /boot/.fwupdate
make_deb "1.0.0-1" "/persistent/dpkg/$codename/packages/unifi_1.0.0-1_all.deb"
prepare
test ! -e /boot/.fwupdate
make_deb "99.0.0-1" "/persistent/dpkg/$codename/packages/unifi_99.0.0-1_all.deb"
prepare
test -f /boot/.fwupdate
echo "Storage tests passed"
TEST
