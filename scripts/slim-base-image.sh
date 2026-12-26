#!/bin/bash
# Make a smaller copy of the macOS base image, without the simulators and SDKs
# iOS and Swift builds don't use. The original is never changed. The node takes
# no new jobs while this runs, and resumes when it ends.
#
# Usage, on the node:  slim-base-image.sh [source] [copy]
#   Defaults: sapling-macos-base, macos-base-slim
#   KEEP_RUNTIMES  simulator platforms to keep (default "iOS")
#   REMOVE_PATHS   guest paths to delete, one per line
set -euo pipefail

if [ "${1:-}" != "--in-session" ]; then
    # Virtualization.framework needs the console user's session, which SSH lacks.
    exec sudo launchctl asuser "$(id -u)" sudo -u "$(id -un)" -H \
        env KEEP_RUNTIMES="${KEEP_RUNTIMES:-iOS}" REMOVE_PATHS="${REMOVE_PATHS:-}" \
        /bin/bash "$0" --in-session "$@"
fi
shift
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
KEEP_RUNTIMES="${KEEP_RUNTIMES:-iOS}"
REMOVE_PATHS="${REMOVE_PATHS:-}"

SOURCE="${1:-sapling-macos-base}"
COPY="${2:-macos-base-slim}"
KEY="$HOME/.sapling/vm_ed25519"
VMS="${TART_HOME:-$HOME/.tart}/vms"
MIN_FREE_GB=12
if [ -z "$REMOVE_PATHS" ]; then
    REMOVE_PATHS='/Users/admin/flutter
/Users/admin/android-sdk
/Users/admin/.pub-cache
/Applications/Kiro CLI.app'
fi

fail() { echo "error: $*" >&2; exit 1; }
used_gb() { du -sg "$VMS/$1/disk.img" | cut -f1; }

[ -d "$VMS/$SOURCE" ] || fail "no VM called $SOURCE"
[ ! -e "$VMS/$COPY" ] || fail "$COPY already exists; delete it first if it is a leftover"
case "$COPY" in sapling-job-*) fail "the daemon deletes VMs named sapling-job-*" ;; esac
free=$(df -g "$VMS" | awk 'NR==2 {print $4}')
[ "$free" -ge "$MIN_FREE_GB" ] || fail "only ${free}GB free, need ${MIN_FREE_GB}GB"

RUN_PID=""
finish() {
    if [ -n "$RUN_PID" ]; then kill "$RUN_PID" 2>/dev/null || true; fi
    sapling uncordon || echo "could not resume the node: run 'sapling uncordon'" >&2
}
trap finish EXIT
sapling drain

echo "cloning $SOURCE to $COPY"
TART_NO_AUTO_PRUNE=1 tart clone "$SOURCE" "$COPY"
memory=$(tart get "$COPY" --format json | plutil -extract Memory raw -)
tart set "$COPY" --memory 4096
tart run --no-graphics "$COPY" &
RUN_PID=$!

guest() {
    ssh -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "admin@$IP" "$@"
}
for _ in $(seq 1 60); do
    kill -0 "$RUN_PID" 2>/dev/null || fail "the VM stopped; is another macOS VM running?"
    IP=$(tart ip "$COPY" 2>/dev/null || true)
    if [ -n "$IP" ] && guest true 2>/dev/null; then break; fi
    IP=""
    sleep 3
done
[ -n "$IP" ] || fail "no SSH into $COPY"

printf '%s\n' "$REMOVE_PATHS" | guest 'cat > /tmp/slim-paths'
guest "KEEP='$KEEP_RUNTIMES' /bin/bash -s" <<'GUEST'
set -uo pipefail
[ "$(sysctl -n kern.hv_vmm_present)" = 1 ] || { echo "not a VM, refusing" >&2; exit 1; }
df -g /System/Volumes/Data | awk 'NR==2 {print "guest used before: " $3 "GB"}'
listed() { xcrun simctl runtime list | grep -E '^(iOS|tvOS|watchOS|xrOS) ' | grep -vE "^(${KEEP// /|}) "; }
listed | sed -E 's/.* - ([0-9A-F-]{36}).*/\1/' | while read -r id; do
    xcrun simctl runtime delete "$id"
done
while IFS= read -r path; do
    case "$path" in
        */..|*/../*) echo "skipping $path: contains .." ;;
        /Users/admin/?* | /Applications/?*) echo "removing $path"; sudo -n rm -rf -- "$path" ;;
        "") ;;
        *) echo "skipping $path: outside /Users/admin and /Applications" ;;
    esac
done < /tmp/slim-paths
rm -f /tmp/slim-paths
for _ in $(seq 1 60); do listed >/dev/null || break; sleep 2; done
xcrun simctl delete unavailable
sync; sleep 20
df -g /System/Volumes/Data | awk 'NR==2 {print "guest used after:  " $3 "GB"}'
xcrun simctl runtime list
GUEST

guest 'sudo -n shutdown -h now' || true
wait "$RUN_PID" || true
RUN_PID=""
tart set "$COPY" --memory "$memory"
echo "$SOURCE: $(used_gb "$SOURCE")GB on disk, $COPY: $(used_gb "$COPY")GB on disk"
echo "To try it, set base_image = \"$COPY\" under [macos] in ~/.sapling/config.toml and restart the daemon."
echo "Until $SOURCE is deleted the two share blocks, so no space is freed yet."
