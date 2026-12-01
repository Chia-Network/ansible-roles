#!/bin/bash
# Read-only apt/dpkg lock diagnostics. Usage: apt-lock-diagnostics.sh LOCKFILE...
# It is read-only: it never kills or repairs anything.
set -u

existing=()
for f in "$@"; do
  if [ -e "$f" ]; then
    existing+=("$f")
  fi
done

echo "== lock holders"
if ! command -v fuser >/dev/null 2>&1; then
  echo "psmisc not installed: no fuser/pstree"
elif [ "${#existing[@]}" -gt 0 ]; then
  timeout 30 fuser -v "${existing[@]}" 2>&1
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    timeout 10 pstree -alp "$pid" | cut -c1-200
  done < <(timeout 10 fuser "${existing[@]}" 2>/dev/null | tr -s '[:space:]' '\n' | sort -un)
fi

echo "== apt/dpkg processes"
timeout 30 ps -eo pid,ppid,etimes,stat,comm,args | awk '
  NR == 1 || ($5 ~ /^(apt|apt-get|apt\.systemd\.dai|dpkg|unattended-upgr|needrestart|packagekitd|aptitude)$/ && $0 !~ /unattended-upgrade-shutdown/)
'

echo "== dpkg --audit"
timeout 30 dpkg --audit 2>&1
