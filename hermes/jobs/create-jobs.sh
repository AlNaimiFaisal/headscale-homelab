#!/usr/bin/env bash
# Run as the hermes user after copying the scripts into ~/.hermes/scripts/ (root-owned, chattr +i).
# CHAT = your Telegram user ID (the one in TELEGRAM_ALLOWED_USERS).
set -eu
CHAT=${CHAT:?set CHAT to your Telegram user id}
source "$(dirname "$0")/prompts.sh"
C="hermes cron create"; D="--deliver telegram:$CHAT --no-wrap-response"
$C "every 5m"  --name device-watch       --script device_watch.py --no-agent --catch-up off $D
$C "every 15m" --name device-investigate --monitor-script down_long.py --catch-up off $D "$P_DEVICE"
$C "every 1h"  --name health-watch       --script health_watch.py --no-agent --catch-up off $D
$C "every 1h"  --name issue-investigate  --monitor-script issues_active.py --catch-up off $D "$P_ISSUE"
$C "every 1h"  --name update-watch       --monitor-script update_watch.py --catch-up off $D "$P_UPDATE"
$C "0 7 * * *" --timezone UTC --name morning-brief --script morning_context.py --catch-up on $D "$P_MORNING"
$C "0 9 * * 0" --timezone UTC --name weekly-review --script weekly_context.py --catch-up on $D "$P_WEEKLY"
