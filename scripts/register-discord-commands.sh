#!/usr/bin/env bash
# Registers the /ask slash command with Discord. Run once after creating the application,
# and again whenever the command shape in src/discord.zig changes.
#
# Needs DISCORD_APPLICATION_ID and DISCORD_BOT_TOKEN (from .env, or exported).
set -euo pipefail

: "${DISCORD_APPLICATION_ID:?set DISCORD_APPLICATION_ID}"
: "${DISCORD_BOT_TOKEN:?set DISCORD_BOT_TOKEN}"

root="$(cd "$(dirname "$0")/.." && pwd)"
# The JSON lives in src/discord.zig so the handler and the registration never drift apart.
commands="$(sed -n '/commands_json =/,/^;/p' "$root/src/discord.zig" | sed -n '2p' | sed 's/^ *\\\\//')"
[[ -n "$commands" ]] || { echo "could not read the command definition from src/discord.zig" >&2; exit 1; }

curl -fsS -X PUT \
  -H "Authorization: Bot $DISCORD_BOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d "$commands" \
  "https://discord.com/api/v10/applications/$DISCORD_APPLICATION_ID/commands" >/dev/null
echo "Registered /ask for application $DISCORD_APPLICATION_ID"
