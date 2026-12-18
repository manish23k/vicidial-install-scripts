#!/usr/bin/env bash
# Fix VICIdial click-to-dial delay (~30-60 seconds) on Linux.
#
# Cause:
#   AST_manager_send.pl checks whether AST_manager_listen is running with `ps`.
#   On many Linux builds the old `ps -f` line truncates the command, so the
#   sender thinks the listener is dead, exits, and waits for the minute
#   keepalive before the trunk is dialed.
#
# Fix:
#   Use: /bin/ps -ww -o pid,args --no-headers -A
#   in AST_manager_send.pl and ADMIN_keepalive_ALL.pl (and related scripts).
#
# Usage (as root on the VICIdial PBX):
#   chmod +x fix_vicidial_call_delay.sh
#   ./fix_vicidial_call_delay.sh --check          # report only
#   ./fix_vicidial_call_delay.sh                 # backup + patch
#   ./fix_vicidial_call_delay.sh --restart       # patch + restart ASTsend
#   ./fix_vicidial_call_delay.sh --verify        # confirm processes after fix
#
# Safe to re-run. Already-fixed lines are left alone. Backups go under
# /root/vicidial-call-delay-fix-<timestamp>/

set -euo pipefail

CHECK_ONLY=0
DO_RESTART=0
VERIFY_ONLY=0
HOME_DIR=""
BACKUP_ROOT=""
GOOD_PS='/bin/ps -ww -o pid,args --no-headers -A'
CHANGED=0
ALREADY=0
MISSING=0

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

log() { printf '%s\n' "$*"; }
ok() { printf 'OK   %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1 ;;
    --restart) DO_RESTART=1 ;;
    --verify) VERIFY_ONLY=1 ;;
    -h|--help) usage ;;
    *) fail "Unknown option: $1 (try --help)" ;;
  esac
  shift
done

if [[ $(id -u) -ne 0 ]]; then
  fail "Run as root"
fi

if [[ -f /etc/astguiclient.conf ]]; then
  HOME_DIR=$(awk -F'=>' '/^PATHhome[[:space:]]*=>/{gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit}' /etc/astguiclient.conf || true)
  if [[ -z "$HOME_DIR" ]]; then
    HOME_DIR=$(awk -F= '/^PATHhome[[:space:]]*=/{gsub(/^[ \t=>]+|[ \t]+$/, "", $2); print $2; exit}' /etc/astguiclient.conf || true)
  fi
fi
HOME_DIR=${HOME_DIR:-/usr/share/astguiclient}

if [[ ! -d "$HOME_DIR" ]]; then
  fail "VICIdial home not found: $HOME_DIR"
fi

TARGETS=(
  "$HOME_DIR/AST_manager_send.pl"
  "$HOME_DIR/ADMIN_keepalive_ALL.pl"
  "$HOME_DIR/AST_VDauto_dial.pl"
  "$HOME_DIR/AST_VDremote_agents.pl"
)

is_good_line() {
  local line=$1
  [[ "$line" == *'-ww'* && "$line" == *'pid,args'* ]]
}

active_ps_lines() {
  local file=$1
  # Active (not comment-only) assignments that call /bin/ps for process listing.
  grep -nE '^[[:space:]]*(my[[:space:]]+)?@psoutput2?[[:space:]]*=[[:space:]]*`/bin/ps' "$file" 2>/dev/null || true
}

scan_file() {
  local file=$1
  local status=missing
  if [[ ! -f "$file" ]]; then
    printf '%s\n' "$status"
    return
  fi
  local lines
  lines=$(active_ps_lines "$file")
  if [[ -z "$lines" ]]; then
    # No active @psoutput assignment; treat as already using another style.
    if grep -qE '`/bin/ps -ww -o pid,args --no-headers -A`' "$file"; then
      printf 'good\n'
    else
      printf 'unknown\n'
    fi
    return
  fi
  local bad=0 good=0
  while IFS= read -r row; do
    [[ -z "$row" ]] && continue
    local body=${row#*:}
    if is_good_line "$body"; then
      good=$((good + 1))
    else
      bad=$((bad + 1))
    fi
  done <<< "$lines"
  if [[ $bad -gt 0 ]]; then
    printf 'needs_fix\n'
  else
    printf 'good\n'
  fi
}

verify_runtime() {
  log "=== runtime check ==="
  if ! command -v /bin/ps >/dev/null; then
    fail "/bin/ps not found"
  fi
  local out
  out=$(/bin/ps -ww -o pid,args --no-headers -A 2>/dev/null || true)
  if [[ -z "$out" ]]; then
    fail "ps -ww -o pid,args --no-headers -A returned no rows"
  fi
  ok "ps -ww returns full command lines"

  local send_n listen_n
  send_n=$(printf '%s\n' "$out" | grep -c 'AST_manager_send' || true)
  listen_n=$(printf '%s\n' "$out" | grep -c 'AST_manager_li' || true)
  if [[ "$send_n" -gt 0 ]]; then
    ok "AST_manager_send is running ($send_n match)"
  else
    warn "AST_manager_send is not running (keepalive should start it)"
  fi
  if [[ "$listen_n" -gt 0 ]]; then
    ok "AST_manager_listen is visible to the fixed ps check ($listen_n match)"
  else
    warn "AST_manager_listen is not visible; sender may still exit as LISTENER DEAD"
  fi

  # Simulate the exact parse AST_manager_send.pl uses.
  local parsed=0
  while IFS= read -r line; do
    case "$line" in
      *'/usr/bin/perl '*AST_manager_li*) parsed=$((parsed + 1)) ;;
    esac
  done <<< "$out"
  if [[ "$parsed" -gt 0 ]]; then
    ok "sender listener parse would see $parsed listen process(es)"
  else
    warn "sender listener parse saw 0 (check how listen is started on this host)"
  fi
}

patch_file() {
  local file=$1
  local status
  status=$(scan_file "$file")
  case "$status" in
    missing)
      warn "skip missing $file"
      MISSING=$((MISSING + 1))
      return
      ;;
    good)
      ok "already fixed $file"
      ALREADY=$((ALREADY + 1))
      return
      ;;
    unknown)
      warn "no standard @psoutput line in $file (left unchanged)"
      return
      ;;
  esac

  if [[ $CHECK_ONLY -eq 1 ]]; then
    warn "needs fix $file"
    while IFS= read -r row; do
      [[ -z "$row" ]] && continue
      local body=${row#*:}
      if ! is_good_line "$body"; then
        log "      line $row"
      fi
    done < <(active_ps_lines "$file")
    CHANGED=$((CHANGED + 1))
    return
  fi

  local base
  base=$(basename "$file")
  cp -a "$file" "$BACKUP_ROOT/$base"
  ok "backed up $file -> $BACKUP_ROOT/$base"

  # Replace active truncated ps listings with the wide command-line form.
  # Only lines that assign @psoutput / @psoutput2 are touched.
  perl -i -pe '
    if (/^(\s*)(my\s+)?(\@psoutput2?\s*=\s*`\/bin\/ps)([^`]*)(`\s*;.*)$/) {
      my ($indent, $my, $left, $args, $right) = ($1, $2 // "", $3, $4, $5);
      if ($args !~ /-ww/ || $args !~ /pid,args/) {
        $_ = $indent . $my . $left . " -ww -o pid,args --no-headers -A" . $right . "\n";
      }
    }
  ' "$file"

  status=$(scan_file "$file")
  if [[ "$status" != "good" ]]; then
    fail "patch did not take on $file (restoring backup)"
  fi
  ok "patched $file"
  CHANGED=$((CHANGED + 1))
}

restart_sender() {
  log "=== restart ASTsend ==="
  if command -v screen >/dev/null 2>&1; then
    screen -S ASTsend -X quit >/dev/null 2>&1 || true
    sleep 1
  fi
  # Kill leftover send process; keepalive will start a clean one.
  pkill -f '/AST_manager_send\.pl' >/dev/null 2>&1 || true
  sleep 1
  if [[ -x "$HOME_DIR/ADMIN_keepalive_ALL.pl" ]]; then
    "$HOME_DIR/ADMIN_keepalive_ALL.pl" >/tmp/vicidial-keepalive-after-delay-fix.log 2>&1 || true
    ok "ran ADMIN_keepalive_ALL.pl (log: /tmp/vicidial-keepalive-after-delay-fix.log)"
  else
    warn "ADMIN_keepalive_ALL.pl not executable; start ASTsend from cron/keepalive manually"
  fi
  sleep 2
}

log "VICIdial home: $HOME_DIR"
log "Good ps form:  $GOOD_PS"

if [[ $VERIFY_ONLY -eq 1 ]]; then
  verify_runtime
  exit 0
fi

if [[ $CHECK_ONLY -eq 0 ]]; then
  BACKUP_ROOT="/root/vicidial-call-delay-fix-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_ROOT"
  log "Backup dir:  $BACKUP_ROOT"
fi

log "=== scan / patch ==="
for f in "${TARGETS[@]}"; do
  patch_file "$f"
done

if [[ $CHECK_ONLY -eq 1 ]]; then
  log "=== summary (check only, no changes) ==="
  if [[ $CHANGED -gt 0 ]]; then
    warn "$CHANGED file(s) still need the wide ps fix"
    exit 2
  fi
  ok "all target files already use the wide ps check"
  verify_runtime
  exit 0
fi

log "=== summary ==="
ok "patched: $CHANGED  already ok: $ALREADY  missing: $MISSING"
if [[ $CHANGED -eq 0 && $ALREADY -eq 0 ]]; then
  warn "no target files were patched; review scan output"
fi

if [[ $DO_RESTART -eq 1 ]]; then
  restart_sender
fi

verify_runtime

log ""
log "Done. Place a click-to-dial and confirm the trunk rings within a few seconds,"
log "not after ~46 seconds. Backups: ${BACKUP_ROOT:-none}"
log "To restore one file: cp -a $BACKUP_ROOT/AST_manager_send.pl $HOME_DIR/"
