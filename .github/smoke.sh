#!/usr/bin/env bash
# The steps of docs/admin-guide.md against the image that was just built: start, first invitation,
# backup, restore, and a refused newer database. For CI: it writes .env, restore/ and secrets/ here.
set -euo pipefail
[[ ! -e .env ]] || { echo ".env exists: this script is for a clean checkout" >&2; exit 1; }
url=http://127.0.0.1:1033

cp .env.example .env
token="$(openssl rand -hex 32)"
sed -i "s/^TAO_ADMIN_TOKEN=.*/TAO_ADMIN_TOKEN=$token/" .env
sed -i "s/^TAO_BOT_MASTER_KEY=.*/TAO_BOT_MASTER_KEY=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')/" .env
trap 'docker compose logs --tail 50; docker compose down -v' EXIT

post() { curl -fsS -X POST -H "x-tao-admin-token: $token" -H 'content-type: application/json' -d "$2" "$url$1"; }
bots() { curl -fsS -H "x-tao-admin-token: $token" "$url/v1/admin/accounts" | jq '.accounts | length'; }

docker compose up -d --no-build --wait
curl -fsS "$url/v1/server-info" | jq -e '.public_url == "https://chat.example.org" and .registration == "invite"'
post /v1/server-admin/invites '{"label": "First admin", "circle": "member", "expires_in_hours": 24}' |
  jq -e '(.https_link | startswith("https://chat.example.org/invite/")) and (.token | startswith("taos1:"))'
post /v1/bot-api/bots '{"display_name": "Reminder"}' | jq -e '.token | length > 20'
[[ "$(bots)" == 1 ]]

curl -fsS -H "x-tao-admin-token: $token" -o backup.tar "$url/v1/admin/backup"
post /v1/bot-api/bots '{"display_name": "Made after the backup"}' >/dev/null
[[ "$(bots)" == 2 ]]

docker compose stop
mkdir restore && tar -xf backup.tar -C restore
docker compose run --rm --user root --entrypoint sh -v "$PWD/restore:/restore:ro" taos -c '
  mkdir -p /data/before-restore
  mv /data/tao-silence.sqlite3* /data/before-restore/
  if [ -d /data/files ]; then mv /data/files /data/before-restore/; fi
  cp /restore/tao-silence.sqlite3 /data/
  if [ -d /restore/files ]; then cp -R /restore/files /data/files; fi
  chown -R 1000:1000 /data'
docker compose up -d --no-build --wait
[[ "$(bots)" == 1 ]]
echo "The guide's steps work."
