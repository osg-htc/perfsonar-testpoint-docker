#!/bin/bash
#
# smoke-test.sh IMAGE
#
# Starts the OSG testpoint image under podman the way sites run it (systemd as
# PID 1, privileged), but on a private network instead of the host network, and
# checks that the OSG layer works:
#   - systemd reaches running (no failed units)
#   - the OSG feature label is present
#   - osg-instance-secrets replaced the baked snakeoil key and pScheduler DB
#     password (compared by hash only; nothing secret is printed)
#   - Apache config is valid, nothing listens on port 80
#   - https://<container>/pscheduler/ answers
#   - the exporters answer on loopback, answer an allowed client and refuse
#     (403) a client that is not on the allow-list; the allow-list is a
#     bind-mounted site file, so the site override path is tested too
#   - node_exporter: the unit filter sees this container's units (apache2,
#     twamp-server, postgresql@...), and the textfile collector reads a
#     bind-mounted host directory (a host .prom file shows up in /node_exporter,
#     and the image's own osg-container.prom lands in the host directory)
#   - /osg/testpoint.json (schema osg-testpoint/1) is served to loopback and an
#     allowed client, refused (403) to others, and says the pScheduler units run
#   - pscheduler troubleshoot --quick passes
#
# Needs root podman (sudo on GitHub runners). Uses no host ports. The image
# itself is used as the curl client, so nothing else is pulled.
#
# Environment:
#   SMOKE_TIMEOUT   seconds to wait for systemd (default 300)
#   SMOKE_KEEP=1    leave the container and network for debugging

set -euo pipefail

IMG=${1:?usage: smoke-test.sh IMAGE}
TIMEOUT=${SMOKE_TIMEOUT:-300}
ID=osgsmoke$$
NET=$ID
SUBNET=10.213.$((RANDOM % 200 + 20))
TP_IP=$SUBNET.2
ALLOWED_IP=$SUBNET.10
DENIED_IP=$SUBNET.11
TMP=$(mktemp -d)
FAIL=0

log()  { printf '%s\n' "$*"; }
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAIL=1; }
# check DESCRIPTION COMMAND...: PASS if COMMAND succeeds, FAIL otherwise.
check() { local d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }

# shellcheck disable=SC2317  # called from the EXIT trap
cleanup() {
    if [ "${SMOKE_KEEP:-0}" = 1 ]; then
        log "SMOKE_KEEP=1: leaving container $ID, network $NET and $TMP"
    else
        podman rm -f -v "$ID" >/dev/null 2>&1 || true
        podman network rm -f "$NET" >/dev/null 2>&1 || true
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

in_tp() { podman exec "$ID" "$@"; }

# Hash of a file in the image as shipped (fresh throwaway container, no systemd).
image_hash() {
    podman run --rm --network none --entrypoint sh "$IMG" -c "sha256sum < '$1' | cut -d' ' -f1"
}
# Hash of the same file in the running container.
live_hash() {
    in_tp sh -c "sha256sum < '$1' | cut -d' ' -f1"
}

http_code() {  # http_code CLIENT_IP PATH
    podman run --rm --network "$NET" --ip "$1" --entrypoint curl "$IMG" \
        -sk -o /dev/null -w '%{http_code}' --max-time 20 "https://$TP_IP$2" || echo 000
}

log "Image: $IMG"
FEATURES=$(podman image inspect --format '{{ index .Labels "org.osg-htc.testpoint.features" }}' "$IMG")
log "Feature label: $FEATURES"
for f in exporter-acl instance-secrets tls-auto state-dirs textfile metadata; do
    check "feature label has $f" grep -qw -- "$f" <<<"$FEATURES"
done

SNAKEOIL_IMG=$(image_hash /etc/ssl/private/ssl-cert-snakeoil.key)
DBPW_IMG=$(image_hash /etc/pscheduler/database/database-password)

printf 'Require ip %s\n' "$ALLOWED_IP" > "$TMP/exporter-allow.conf"
chmod 0644 "$TMP/exporter-allow.conf"
# Host textfile directory, as install-systemd-units.sh mounts it.
mkdir -m 0755 "$TMP/textfile"
printf '# TYPE perfsonar_tp_smoke_host_metric gauge\nperfsonar_tp_smoke_host_metric 42\n' > "$TMP/textfile/host.prom"
chmod 0644 "$TMP/textfile/host.prom"

podman network create --subnet "$SUBNET.0/24" "$NET" >/dev/null
podman run -d --name "$ID" \
    --network "$NET" --ip "$TP_IP" \
    --systemd=always --privileged --cgroupns host \
    --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
    --shm-size=512m --pids-limit=8192 \
    -v /sys/fs/cgroup:/sys/fs/cgroup:ro \
    -v "$TMP/exporter-allow.conf:/etc/apache2/osg/exporter-allow.conf:ro,Z" \
    -v "$TMP/textfile:/var/lib/prometheus/node-exporter:z" \
    "$IMG" >/dev/null
log "Started container $ID at $TP_IP; waiting up to ${TIMEOUT}s for systemd"

STATE=unknown
for _ in $(seq 1 "$TIMEOUT"); do
    STATE=$(in_tp systemctl is-system-running 2>/dev/null || true)
    case "$STATE" in running|degraded) break ;; esac
    sleep 1
done
log "systemd state: $STATE"
FAILED_UNITS=$(in_tp systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{print $1}' || true)
if [ "$STATE" = running ] && [ -z "$FAILED_UNITS" ]; then
    pass "systemd running, no failed units"
else
    fail "systemd state '$STATE'; failed units: ${FAILED_UNITS:-none}"
    for u in $FAILED_UNITS; do in_tp journalctl -u "$u" --no-pager -n 30 || true; done
fi

# A unit is fine if it is active, or if it is a oneshot that ran successfully.
# shellcheck disable=SC2317  # called through check()
unit_ok() {
    local props
    props=$(in_tp systemctl show -p ActiveState -p Type -p Result -p ExecMainStartTimestampMonotonic "$1" 2>/dev/null) || return 1
    grep -qx 'ActiveState=active' <<<"$props" && return 0
    grep -qx 'Type=oneshot' <<<"$props" && grep -qx 'Result=success' <<<"$props" \
        && ! grep -qx 'ExecMainStartTimestampMonotonic=0' <<<"$props"
}
# pScheduler daemons exit once on a warm boot and systemd restarts them, so a
# unit may be briefly between runs: give each up to 30 s.
# shellcheck disable=SC2317  # called through check()
unit_settles() {
    local _
    for _ in $(seq 1 30); do unit_ok "$1" && return 0; sleep 1; done
    return 1
}
for u in osg-instance-secrets osg-container-setup apache2 postgresql pscheduler-scheduler pscheduler-runner pscheduler-archiver pscheduler-ticker; do
    check "unit $u active (or oneshot done)" unit_settles "$u"
done

check "snakeoil key differs from the image's" [ "$(live_hash /etc/ssl/private/ssl-cert-snakeoil.key)" != "$SNAKEOIL_IMG" ]
check "pScheduler DB password differs from the image's" [ "$(live_hash /etc/pscheduler/database/database-password)" != "$DBPW_IMG" ]
check "apache2ctl -t" in_tp sh -c 'apache2ctl -t 2>/dev/null'
if in_tp sh -c 'ss -Hltn "sport = :80"' | grep -q .; then fail "something listens on port 80"; else pass "nothing on port 80"; fi

# Apache may come up a little after systemd reports running.
for _ in $(seq 1 30); do
    [ "$(http_code "$ALLOWED_IP" /pscheduler/)" = 200 ] && break
    sleep 2
done
expect() {  # expect WANT GOT DESCRIPTION
    if [ "$2" = "$1" ]; then pass "$3 -> $2"; else fail "$3 -> $2 (want $1)"; fi
}
expect 200 "$(http_code "$ALLOWED_IP" /pscheduler/)" "/pscheduler/"

# /perfsonar_host_exporter itself redirects (308) to the trailing-slash form.
for p in /node_exporter /perfsonar_host_exporter/ /metrics; do
    expect 200 "$(in_tp curl -sk -o /dev/null -w '%{http_code}' --max-time 20 "https://localhost$p" || echo 000)" "$p from loopback"
    expect 200 "$(http_code "$ALLOWED_IP" "$p")" "$p from allowed $ALLOWED_IP"
    expect 403 "$(http_code "$DENIED_IP" "$p")" "$p from other $DENIED_IP"
done

# node_exporter metrics through Apache, as central monitoring scrapes them
# (/node_exporter itself is node_exporter's landing page).
in_tp curl -sk --max-time 30 https://localhost/node_exporter/metrics > "$TMP/node.txt" 2>/dev/null || true
for u in apache2 twamp-server owamp-server pscheduler-scheduler; do
    check "node_exporter sees $u.service" grep -q "^node_systemd_unit_state{name=\"$u.service\",state=\"active\"[^}]*} 1" "$TMP/node.txt"
done
check "node_exporter sees postgresql@*.service" grep -q '^node_systemd_unit_state{name="postgresql@[^"]*.service",state="active"[^}]*} 1' "$TMP/node.txt"
check "textfile collector has no errors" grep -qx 'node_textfile_scrape_error 0' "$TMP/node.txt"
check "host .prom file reaches /node_exporter" grep -qx 'perfsonar_tp_smoke_host_metric 42' "$TMP/node.txt"
check "image build info in /node_exporter" grep -q '^perfsonar_tp_image_build_info{.*features="[^"]*textfile' "$TMP/node.txt"
check "TLS info in /node_exporter (snakeoil)" grep -q '^perfsonar_tp_tls_info{.*source="snakeoil"' "$TMP/node.txt"
check "osg-container.prom written to the host directory" test -s "$TMP/textfile/osg-container.prom"

# /osg/testpoint.json: written by osg-testpoint-info.timer 45 s after start.
for _ in $(seq 1 90); do
    in_tp test -s /var/lib/osg-testpoint/testpoint.json && break
    sleep 1
done
in_tp curl -sk --max-time 20 https://localhost/osg/testpoint.json > "$TMP/tp.json" 2>/dev/null || true
check "testpoint.json is osg-testpoint/1 JSON" python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["schema"] == "osg-testpoint/1"' "$TMP/tp.json"
check "testpoint.json: pScheduler units active, summary present" python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert all(d["services"][u] == "active" for u in ("pscheduler-scheduler", "pscheduler-runner", "pscheduler-archiver", "pscheduler-ticker"))
assert d["summary"]["toolkit_name"] == "perfsonar-testpoint" and d["summary"]["toolkit_version"]
assert "metadata" in d["osg"]["features"]' "$TMP/tp.json"
expect 200 "$(http_code "$ALLOWED_IP" /osg/testpoint.json)" "/osg/testpoint.json from allowed $ALLOWED_IP"
expect 403 "$(http_code "$DENIED_IP" /osg/testpoint.json)" "/osg/testpoint.json from other $DENIED_IP"
expect 403 "$(http_code "$DENIED_IP" /osg/)" "/osg/ from other $DENIED_IP"

if in_tp timeout 180 pscheduler troubleshoot --quick >"$TMP/troubleshoot.log" 2>&1; then
    pass "pscheduler troubleshoot --quick"
else
    fail "pscheduler troubleshoot --quick"
    cat "$TMP/troubleshoot.log"
fi

# shellcheck disable=SC2016  # ${Version} is a dpkg-query format, not shell
log "perfSONAR: $(in_tp dpkg-query -W -f='${Version}' perfsonar-testpoint 2>/dev/null || echo unknown)"
if [ "$FAIL" = 0 ]; then log "SMOKE TEST PASSED"; else log "SMOKE TEST FAILED"; fi
exit "$FAIL"
