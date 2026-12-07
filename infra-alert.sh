#!/usr/bin/env bash
#
# infra-alert.sh - lightweight host health alerts over SMTP
#
# Checks CPU, load average, RAM, swap, disk space and inodes against a
# single percentage threshold, plus (optionally) GitLab Omnibus services.
# When something trips, it sends one email with the relevant details
# (top processes, biggest directories, ...). When everything is back to
# normal it sends a "RESOLVED" mail. Needs only bash, coreutils, awk and curl.
#
# Install:
#   sudo install -m 750 -o root -g root infra-alert.sh /usr/local/bin/infra-alert.sh
#   sudo install -m 600 -o root -g root infra-alert.conf.example /etc/infra-alert.conf
#   (then edit /etc/infra-alert.conf)
#
# Cron (every 5 minutes, /etc/cron.d format):
#   */5 * * * * root /usr/local/bin/infra-alert.sh >/dev/null 2>&1
#
# Usage:
#   infra-alert.sh            run all checks
#   infra-alert.sh --test     send a test email and exit
#   infra-alert.sh --help
#
# Quick way to force an alert while testing:
#   sudo THRESHOLD=1 COOLDOWN_MIN=0 infra-alert.sh
# (note: values set in /etc/infra-alert.conf override the environment)
#
# License: MIT

set -u
export LC_ALL=C

############################ CONFIGURATION ####################################
# Defaults. Override them in /etc/infra-alert.conf (chmod 600, it holds the
# SMTP password) rather than editing this file.

THRESHOLD="${THRESHOLD:-70}"          # alert when usage >= this percent
CPU_SAMPLE_SECONDS=5                  # how long /proc/stat is sampled

SMTP_URL="smtp://smtp.example.com:587"  # smtps://host:465 for implicit TLS
SMTP_STARTTLS=true                      # true for port 587, false for plain/465
SMTP_USER=""                            # leave empty if the relay needs no auth
SMTP_PASS=""
SMTP_INSECURE=false                     # true only for self-signed certs

MAIL_FROM=""                            # e.g. alerts@example.com
MAIL_TO=""                              # space separated recipients

COOLDOWN_MIN="${COOLDOWN_MIN:-50}"      # don't repeat an identical alert within N min
STATE_DIR="/var/tmp/infra-alert"        # must survive between cron runs

CHECK_GITLAB=true                       # check gitlab-ctl / redis if installed

# Filesystem types skipped by the disk and inode checks
DF_EXCLUDES=(-x tmpfs -x devtmpfs -x efivarfs -x squashfs -x overlay -x iso9660)
###############################################################################

CONF_FILE="${INFRA_ALERT_CONF:-/etc/infra-alert.conf}"
# shellcheck disable=SC1090
[ -f "$CONF_FILE" ] && . "$CONF_FILE"

usage() {
  sed -n '2,/^# License/p' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

if [ -z "$MAIL_FROM" ] || [ -z "$MAIL_TO" ]; then
  echo "infra-alert: MAIL_FROM and MAIL_TO must be set (see $CONF_FILE)" >&2
  exit 2
fi

HOST="$(hostname -f 2>/dev/null || hostname)"
NOW="$(date '+%Y-%m-%d %H:%M:%S %Z')"
mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"

ALERTS=()      # short one-liners: used for the subject and for dedup
DETAILS=""     # long text for the mail body

add_detail() { DETAILS+="$1"$'\n'; }

############################### SEND EMAIL ####################################
# Builds an RFC 5322 message by hand and hands it to curl's SMTP client.
send_mail() {
  local subject="$1" body="$2" rcpt_args=() r
  for r in $MAIL_TO; do rcpt_args+=(--mail-rcpt "$r"); done

  local curl_args=(--silent --show-error --url "$SMTP_URL" --mail-from "$MAIL_FROM" "${rcpt_args[@]}")
  [ "$SMTP_STARTTLS" = true ] && curl_args+=(--ssl-reqd)
  [ "$SMTP_INSECURE" = true ] && curl_args+=(--insecure)
  [ -n "$SMTP_USER" ] && curl_args+=(--user "$SMTP_USER:$SMTP_PASS")

  {
    echo "From: Infra Alert <$MAIL_FROM>"
    echo "To: ${MAIL_TO// /, }"
    echo "Subject: $subject"
    echo "Date: $(date -R)"
    echo "MIME-Version: 1.0"
    echo "Content-Type: text/plain; charset=UTF-8"
    echo
    echo "$body"
  } | curl "${curl_args[@]}" -T - 2>&1
}

if [ "${1:-}" = "--test" ]; then
  if out="$(send_mail "[TEST] infra-alert on $HOST" "Test email from $HOST at $NOW")"; then
    echo "Test email sent."
    exit 0
  fi
  echo "Test email FAILED: $out" >&2
  exit 1
fi

# The CPU sample and the du scans can take a while; don't let cron runs pile up.
if command -v flock >/dev/null 2>&1; then
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || exit 0
fi

################################## CPU ########################################
# Overall CPU busy % between two reads of the aggregate line in /proc/stat.
# Fields: user nice system idle iowait irq softirq steal (iowait counts as idle).
cpu_usage() {
  local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
  sleep "$CPU_SAMPLE_SECONDS"
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
  local t1=$((u1+n1+s1+i1+w1+q1+sq1+st1)) t2=$((u2+n2+s2+i2+w2+q2+sq2+st2))
  local dt=$((t2-t1)) di=$(((i2+w2)-(i1+w1)))
  [ "$dt" -le 0 ] && { echo 0; return; }
  echo $(( (100*(dt-di)) / dt ))
}

CPU=$(cpu_usage)
CORES=$(nproc)
read -r L1 L5 L15 _ < /proc/loadavg
if [ "$CPU" -ge "$THRESHOLD" ]; then
  ALERTS+=("CPU ${CPU}%")
  add_detail "=== HIGH CPU: ${CPU}% (threshold ${THRESHOLD}%) ==="
  add_detail "Cores: $CORES | Load average: $L1 $L5 $L15"
  add_detail "Top CPU processes:"
  add_detail "$(ps -eo pid,user,%cpu,%mem,etime,comm --sort=-%cpu | head -8)"
  add_detail ""
fi

# A second CPU signal: 5-min load average vs. cores * threshold%.
# Catches sustained load that a single 5s CPU sample can miss (e.g. I/O wait).
LOAD_LIMIT=$(awk -v c="$CORES" -v t="$THRESHOLD" 'BEGIN{printf "%.2f", c*t/100}')
if awk -v l="$L5" -v m="$LOAD_LIMIT" 'BEGIN{exit !(l>=m)}'; then
  ALERTS+=("Load5 ${L5} (limit ${LOAD_LIMIT})")
  add_detail "=== HIGH LOAD AVERAGE: 5-min load $L5 on $CORES cores (limit $LOAD_LIMIT) ==="
  add_detail "Processes in running (R) or uninterruptible (D) state:"
  add_detail "$(ps -eo pid,user,stat,%cpu,%mem,comm --sort=-%cpu | awk 'NR==1 || $3 ~ /^[RD]/' | head -10)"
  add_detail ""
fi

################################## RAM / SWAP #################################
mem_kb() { awk -v k="$1" '$1==k":"{print $2}' /proc/meminfo; }

# "Used" = total - MemAvailable, so page cache is not counted as used.
MEM_TOTAL=$(mem_kb MemTotal)
MEM_AVAIL=$(mem_kb MemAvailable)
MEM_PCT=$(( (MEM_TOTAL-MEM_AVAIL)*100 / MEM_TOTAL ))
if [ "$MEM_PCT" -ge "$THRESHOLD" ]; then
  ALERTS+=("RAM ${MEM_PCT}%")
  add_detail "=== HIGH MEMORY: ${MEM_PCT}% used (threshold ${THRESHOLD}%) ==="
  add_detail "$(free -h)"
  add_detail "Top memory processes:"
  add_detail "$(ps -eo pid,user,%mem,%cpu,rss,etime,comm --sort=-%mem | head -8)"
  add_detail "Recent OOM kills (needs root to read dmesg):"
  add_detail "$(dmesg -T 2>/dev/null | grep -i -E 'out of memory|killed process' | tail -5)"
  add_detail ""
fi

SWAP_TOTAL=$(mem_kb SwapTotal)
SWAP_FREE=$(mem_kb SwapFree)
if [ "${SWAP_TOTAL:-0}" -gt 0 ]; then
  SWAP_PCT=$(( (SWAP_TOTAL-SWAP_FREE)*100 / SWAP_TOTAL ))
  if [ "$SWAP_PCT" -ge "$THRESHOLD" ]; then
    ALERTS+=("Swap ${SWAP_PCT}%")
    add_detail "=== HIGH SWAP USAGE: ${SWAP_PCT}% (threshold ${THRESHOLD}%) ==="
    add_detail "$(free -h)"
    add_detail "Top swap users:"
    # VmSwap is only exposed per process in /proc/<pid>/status
    add_detail "$(for f in /proc/[0-9]*/status; do
        awk '/^Name:/{n=$2} /^VmSwap:/{s=$2} END{if (s>0) printf "%10d kB  %s\n", s, n}' "$f" 2>/dev/null
      done | sort -rn | head -8)"
    add_detail ""
  fi
fi

################################## DISK SPACE #################################
while read -r fs size used avail pct mount; do
  p="${pct%\%}"
  [[ "$p" =~ ^[0-9]+$ ]] || continue
  if [ "$p" -ge "$THRESHOLD" ]; then
    ALERTS+=("Disk ${mount} ${p}%")
    add_detail "=== HIGH DISK USAGE: $mount at ${p}% (threshold ${THRESHOLD}%) ==="
    add_detail "Device: $fs | Size: $size | Used: $used | Free: $avail"
    add_detail "Largest directories on $mount:"
    # -x stays on one filesystem; timeout keeps huge trees from stalling cron
    add_detail "$(timeout 90 du -xh --max-depth=3 "$mount" 2>/dev/null | sort -rh | head -10)"
    add_detail ""
  fi
done < <(df -P -h "${DF_EXCLUDES[@]}" | tail -n +2)

################################## INODES #####################################
while read -r fs inodes iused ifree pct mount; do
  p="${pct%\%}"
  [[ "$p" =~ ^[0-9]+$ ]] || continue   # skips "-" on filesystems without inodes
  if [ "$p" -ge "$THRESHOLD" ]; then
    ALERTS+=("Inodes ${mount} ${p}%")
    add_detail "=== HIGH INODE USAGE: $mount at ${p}% (threshold ${THRESHOLD}%) ==="
    add_detail "Device: $fs | Inodes: $inodes | Used: $iused | Free: $ifree"
    add_detail "Directories with the most files on $mount:"
    add_detail "$(timeout 90 du -x --inodes --max-depth=3 "$mount" 2>/dev/null | sort -rn | head -10)"
    add_detail ""
  fi
done < <(df -Pi "${DF_EXCLUDES[@]}" | tail -n +2)

################################## GITLAB #####################################
# Only runs on GitLab Omnibus hosts (gitlab-ctl present). Needs root.
if [ "$CHECK_GITLAB" = true ] && command -v gitlab-ctl >/dev/null 2>&1; then
  DOWN="$(gitlab-ctl status 2>&1 | grep -E '^(down|fail|timeout):')"
  if [ -n "$DOWN" ]; then
    ALERTS+=("GitLab service down")
    add_detail "=== GITLAB SERVICE(S) NOT RUNNING ==="
    add_detail "$DOWN"
    add_detail ""
  fi

  # A dead Redis shows up as HTTP 500s in the web UI before anything else does
  if command -v gitlab-redis-cli >/dev/null 2>&1; then
    RPING="$(gitlab-redis-cli ping 2>&1 | head -1)"
    if [ "$RPING" != "PONG" ]; then
      ALERTS+=("Redis not healthy")
      add_detail "=== REDIS NOT HEALTHY ==="
      add_detail "gitlab-redis-cli ping returned: $RPING"
      add_detail ""
    fi
  fi
fi

################################## SEND #######################################
SUMMARY_FILE="$STATE_DIR/last_summary"
SENT_FILE="$STATE_DIR/last_sent"

if [ "${#ALERTS[@]}" -eq 0 ]; then
  # All clear. If we alerted earlier, send a recovery notice once.
  if [ -f "$SUMMARY_FILE" ]; then
    send_mail "[RESOLVED] $HOST - all checks below ${THRESHOLD}%" \
      "All checks are back below ${THRESHOLD}% on $HOST at $NOW.
CPU: ${CPU}% | RAM: ${MEM_PCT}% | Load5: ${L5}

$(df -h "${DF_EXCLUDES[@]}")" >/dev/null
    rm -f "$SUMMARY_FILE" "$SENT_FILE"
  fi
  exit 0
fi

SUMMARY="$(printf '%s; ' "${ALERTS[@]}")"
NOW_EPOCH=$(date +%s)
LAST_SUMMARY="$(cat "$SUMMARY_FILE" 2>/dev/null)"
LAST_SENT=$(cat "$SENT_FILE" 2>/dev/null || echo 0)

# Same alert as last time and still inside the cooldown window: stay quiet.
# A changed summary (new problem, or one cleared) always sends immediately.
if [ "$SUMMARY" = "$LAST_SUMMARY" ] && [ $((NOW_EPOCH-LAST_SENT)) -lt $((COOLDOWN_MIN*60)) ]; then
  exit 0
fi

BODY="ALERT on $HOST
Time: $NOW
Threshold: ${THRESHOLD}%

Summary: $SUMMARY

Current status:
  CPU:  ${CPU}%   (cores: $CORES, load: $L1 $L5 $L15)
  RAM:  ${MEM_PCT}%
  Disk:
$(df -h "${DF_EXCLUDES[@]}" | sed 's/^/    /')

------------------------------------------------------------
DETAILS
------------------------------------------------------------
$DETAILS
Uptime: $(uptime -p)
"

if OUT="$(send_mail "[ALERT] $HOST - $SUMMARY" "$BODY")"; then
  echo "$SUMMARY" > "$SUMMARY_FILE"
  echo "$NOW_EPOCH" > "$SENT_FILE"
else
  # Don't record state, so the next run retries
  logger -t infra-alert "Failed to send alert email: $OUT"
  echo "$(date) mail failed: $OUT" >> "$STATE_DIR/errors.log"
  exit 1
fi
