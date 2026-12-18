#!/usr/bin/env bash
# Daily, as root: snapshot what Hermes can change about itself (skills, memories,
# rules, scheduled jobs) into a root-owned git repo it can read but not rewrite.
set -eu
A=/var/lib/hermes-audit H=/home/hermes/.hermes
install -d -o root -g hermes -m 750 "$A"
cd "$A"
[ -d .git ] || git init -q
rm -rf "$A/skills" "$A/memories"
cp -a "$H/skills" "$A/skills"
cp -a "$H/memories" "$A/memories"
cp "$H/SOUL.md" "$A/SOUL.md"
runuser -u hermes -- bash -lc 'hermes cron list' 2>/dev/null | grep -vE 'Next run|Last run|ago|in [0-9]' > "$A/cron-jobs.txt" || true
chgrp -R hermes "$A"; chmod -R g+rX,o-rwx "$A"
git add -A
git -c user.name=hermes-audit -c user.email=audit@localhost commit -q -m "snapshot $(date +%F)" || true
