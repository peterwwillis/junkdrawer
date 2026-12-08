#!/usr/bin/env bash
# psd-fix.sh — repair a psd-broken browser profile (the "profile suddenly
# empty" failure). It undoes what psd's crash-repair shuffles, restores the
# FRESHEST intact copy of the profile, and starts psd the documented way.
#
# Run in a terminal with ALL browsers closed:
#     bash psd-fix.sh
#
# Safety rules:
#   - NOTHING is ever deleted. Losers of the restore are renamed with a
#     "-broken-<timestamp>" suffix; stale psd tmpfs leftovers are moved to
#     "$RUN/psd-stale-<timestamp>" instead of being wiped.
#   - A dead fuse-overlayfs mount ("Transport endpoint is not connected")
#     is unmounted without a reboot. stat() on such a mount fails, so a
#     `mountpoint -q` guard silently skips it — we read /proc/self/mountinfo
#     instead, which the kernel always fills in.
#   - If anything looks unexpected, it aborts and prints what to check.
set -u
FFDIR="$HOME/.mozilla/firefox"
P="vhv9lp7w.default-release"                       # profile to fix
DIR="$FFDIR/$P"
RESQ="$HOME/firefox-profile-rescue"                # optional extra candidate
RUN="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
TMP="$RUN/psd/peterw-firefox-$P"
TS=$(date +%Y%m%d_%H%M%S)

fail() { echo "FAIL: $*" >&2; exit 1; }
info() { echo "== $*"; }

[[ $EUID -eq 0 ]] && fail "run as your user, not root."

# ---- helpers ---------------------------------------------------------------
# Mounts under $RUN/psd, taken from the kernel. Works even when the fuse
# daemon is dead and every stat() on the mountpoint returns ENOTCONN.
psd_mounts() {
  awk '{print $5}' /proc/self/mountinfo 2>/dev/null \
    | sed 's/\\040/ /g' | grep -F "$RUN/psd/" || true
}

is_mounted() { psd_mounts | grep -qxF "$1"; }

unmount_one() {   # $1 = mountpoint; returns 1 if it is still mounted
  local m="$1" unit
  unit=$(systemd-escape -p --suffix=mount "$m" 2>/dev/null)
  # 1. systemd owns a mount unit for it; stopping that unit unmounts *and*
  #    clears the unit state (works on dead mounts — MNT_DETACH not needed).
  [[ -n "$unit" ]] && systemctl --user stop "$unit" >/dev/null 2>&1
  is_mounted "$m" || { echo "  unmounted (systemd): $m"; return 0; }
  # 2. plain umount: path resolution is pure VFS, no fuse daemon needed.
  umount "$m" 2>/dev/null
  is_mounted "$m" || { echo "  unmounted (umount): $m"; return 0; }
  # 3. lazy detach drops it from the namespace even if something holds it.
  umount -l "$m" 2>/dev/null
  is_mounted "$m" || { echo "  lazily detached: $m"; return 0; }
  # 4. last resort. fusermount3 refuses ENOTCONN mounts, so this only helps
  #    for *live* overlays whose daemon is still around.
  fusermount3 -uz "$m" 2>/dev/null || fusermount3 -u "$m" 2>/dev/null
  is_mounted "$m" || { echo "  fusermount3 unmounted: $m"; return 0; }
  return 1
}

# Content freshness of a profile copy: "visit_epoch rows newest_mtime".
# visit_epoch comes from places.sqlite (needs sqlite3); newest_mtime is the
# newest file in the tree and breaks ties between copies that share a DB.
# Returns 1 when the copy has no places.sqlite at all — callers must treat
# that as "not a candidate", never as "oldest".
places_fresh() {  # $1 = profile dir
  local d="$1" f="$1/places.sqlite" tmp out mtime
  [[ -f "$f" ]] || return 1
  mtime=$(find "$d" -type f -printf '%T@\n' 2>/dev/null | sort -rn | head -1)
  mtime=${mtime%%.*}; mtime=${mtime:-0}
  out=""
  tmp=$(mktemp "$RUN/.places.XXXXXX" 2>/dev/null) || { echo "0 0 $mtime"; return 0; }
  # copy out first: never let sqlite3 touch (or -shm/-wal) a rescue copy
  if cp -f "$f" "$tmp" 2>/dev/null && command -v sqlite3 >/dev/null 2>&1; then
    [[ -f "$f-wal" ]] && cp -f "$f-wal" "$tmp-wal" 2>/dev/null
    # NOTE: parens are required — SQLite's || binds tighter than /
    out=$(sqlite3 "file:$tmp?mode=ro" \
      "select (ifnull(max(last_visit_date),0)/1000000) || ' ' || count(*) from moz_places;" \
      2>/dev/null)
  fi
  rm -f "$tmp" "$tmp-wal"
  echo "${out:-0 0} $mtime"
}

# ---- 1. no browser may be running (psd's own rule; we abort, not kill) ----
info "checking for running browsers..."
block=""
for f in /usr/share/psd/browsers/*; do
  n=$(source "$f" 2>/dev/null; echo "${PSNAME:-}")
  [[ -z "$n" ]] && continue
  for p in $(pgrep -x -u "$(id -u)" -- "$n" 2>/dev/null); do
    echo "  running: '$n' PID $p ($(readlink /proc/$p/exe 2>/dev/null || echo '?'))"
    block=1
  done
done
[[ -n "$block" ]] && { echo "Close the browsers above, then re-run."; exit 2; }

# ---- 2. fully stop psd and unmount its overlays (incl. dead ones) ---------
info "stopping psd and unmounting overlays..."
systemctl --user stop psd-resync.timer psd-resync.service psd.service 2>/dev/null
systemctl --user kill -s KILL psd.service 2>/dev/null
systemctl --user reset-failed 2>/dev/null

while read -r m; do
  [[ -n "$m" ]] || continue
  unmount_one "$m" || fail "could not unmount '$m'. Do not reboot blindly - run: findmnt -T '$m'; grep psd /proc/self/mountinfo"
done < <(psd_mounts)

sleep 1
mounted=$(psd_mounts | tr '\n' ' ')
[[ -n "${mounted// /}" ]] && fail "psd mounts still stuck: $mounted - report this, do not reboot."
rm -f "$RUN/psd.pid"

# psd's tmpfs scratch (upperdir/workdir/mountpoints) is useless once its
# overlay is dead, but it is the only place an unsynced session can still
# live. Keep it, do not delete it.
if [[ -d "$RUN/psd" && -n "$(find "$RUN/psd" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
  stale="$RUN/psd-stale-$TS"
  mv "$RUN/psd" "$stale" && echo "  psd tmpfs leftovers kept at $stale"
fi

# ---- 3. find the freshest intact copy of the profile ----------------------
# places.sqlite SIZE is a bad proxy for "intact": psd's rsync --inplace can
# leave a bloated-but-old file next to a small-but-current one. Score by the
# newest visit in moz_places instead, and require a real database to rank.
info "scoring candidate profile copies (by newest history visit)..."
best=""; best_key=-1; best_mtime=-1; best_size=0; rows_best=0
for c in "$DIR" "$DIR-backup" "$DIR-back-ovfs" "$DIR"-backup-crashrecovery-* "$RESQ"; do
  [[ -d "$c" ]] || continue
  ps="$c/places.sqlite"
  if [[ ! -f "$ps" ]]; then
    printf "  %-62s no places.sqlite - skipped\n" "${c/#$HOME/~}"
    continue
  fi
  size=$(stat -c %s "$ps" 2>/dev/null || echo 0)
  if (( size < 1000000 )); then
    printf "  %-62s empty places.sqlite (%s B) - skipped\n" "${c/#$HOME/~}" "$size"
    continue
  fi
  read -r key nrows mtime <<<"$(places_fresh "$c")"
  key=${key:--1}; nrows=${nrows:-0}; mtime=${mtime:--1}
  printf "  %-62s %8s rows  visit %s  files %s  %10s B\n" "${c/#$HOME/~}" "$nrows" \
    "$(date -d "@$key" '+%Y-%m-%d %H:%M' 2>/dev/null || echo '?')" \
    "$(date -d "@$mtime" '+%Y-%m-%d %H:%M' 2>/dev/null || echo '?')" "$size"
  # newest visit wins; identical DBs are tie-broken by newest file in the tree
  if (( key > best_key )) || { (( key == best_key )) && (( mtime > best_mtime )); }; then
    best="$c"; best_key=$key; best_mtime=$mtime; best_size=$size; rows_best=$nrows
  fi
done

# explicit override, e.g. PSD_FIX_PICK=~/.mozilla/firefox/<dir> bash psd-fix.sh
if [[ -n "${PSD_FIX_PICK:-}" ]]; then
  [[ -d "$PSD_FIX_PICK" ]] || fail "PSD_FIX_PICK=$PSD_FIX_PICK is not a directory."
  best=$PSD_FIX_PICK
  best_size=$(stat -c %s "$best/places.sqlite" 2>/dev/null || echo 0)
  echo "  override: using $best"
fi

[[ -n "$best" && "$best_size" -gt 1000000 ]] \
  || fail "no candidate with a real places.sqlite found. Do NOT proceed blindly - ask for help."
echo "  winner: ${best/#$HOME/~}  ($rows_best rows, $best_size B of places.sqlite)"

# ---- 4. put the winner at the live path (losers renamed aside) -------------
if [[ -L "$DIR" ]]; then unlink "$DIR"; fi
if [[ -d "$DIR" && "$DIR" != "$best" ]]; then
  mv "$DIR" "$DIR-broken-$TS" && echo "  moved current live dir aside -> $DIR-broken-$TS"
fi
for suffix in -backup -back-ovfs; do
  [[ -e "$FFDIR/$P$suffix" ]] && mv "$FFDIR/$P$suffix" "$FFDIR/$P$suffix-broken-$TS"
done
if [[ "$best" != "$DIR" ]]; then
  mv "$best" "$DIR" || fail "could not move $best into place."
fi
rm -f "$DIR/.flagged"    # psd's overlay marker must not be in a disk copy
info "restored $best ($best_size bytes of places.sqlite) as the live profile."

# ---- 5. start psd the documented way and verify ----------------------------
info "starting psd.service (documented way; timer starts with it)..."
systemctl --user start psd.service || fail "psd failed to start: journalctl --user -u psd -u psd-resync -e"
ok=""
for i in $(seq 1 60); do
  [[ -L "$DIR" && "$(readlink "$DIR")" == "$TMP" ]] && { ok=1; break; }
  sleep 1
done
[[ -n "$ok" ]] || fail "overlay did not come up. Check: journalctl --user -u psd-resync -e"

v=$(stat -c %s "$TMP/places.sqlite" 2>/dev/null || echo 0)
echo
echo "places.sqlite through overlay: $v  (want $best_size)"
if [[ "$v" == "$best_size" ]]; then
  echo "SUCCESS - open Firefox and verify. Reopen your other browsers after."
  echo "Tip: this keeps happening because chromium's fuse daemon keeps dying;"
  echo "psd-fix.sh now clears those dead mounts without a reboot. If it recurs,"
  echo "tell the agent - leftover session data is kept in $RUN/psd-stale-*."
else
  echo "MISMATCH - tell the agent the numbers above."
  exit 3
fi
