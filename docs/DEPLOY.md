# Deploying Totenschloss

Totenschloss is one container: the Zig server, the DuckDB library, and the embedded web app.
It listens on port 80, serves `GET /up` for health checks, and keeps its state in `/storage`.
Deploy it with [once](https://github.com/basecamp/once), or run the image with Docker directly.

## 1. Prerequisites

- A Linux host with Docker, and a DNS name for the app (for example `totenschloss.example.com`).
- An Anthropic key, or a Divine deployment with its key (see [Environment](#environment)).
- For Discord: an application in the [Developer Portal](https://discord.com/developers/applications).

## 2. Configure

Create `.env` next to the Dockerfile (never commit it; it is git-ignored and excluded from the image):

```sh
# Chat model: Divine (preferred) or Anthropic directly
INFERENCE_API=https://divine.silenlocatelli.ch
INFERENCE_API_KEY=<divine key>
INFERENCE_MODEL=gpt-5-nano

# Discord (optional)
DISCORD_PUBLIC_KEY=<hex public key from the Developer Portal>
DISCORD_APPLICATION_ID=<application id>
DISCORD_BOT_TOKEN=<bot token>   # the server uses it for live replies; registration uses it too
```

`DISCORD_APPLICATION_ID` is only needed for registering the `/ask` command (step 5). The server itself uses `DISCORD_PUBLIC_KEY` for slash commands and `DISCORD_BOT_TOKEN` for the live connection.

## 3. Build the image

```sh
docker build -t totenschloss:latest .
```

To run it on any host that can pull images, push it to a registry:

```sh
docker tag totenschloss:latest ghcr.io/<you>/totenschloss:latest
docker push ghcr.io/<you>/totenschloss:latest
```

## 4a. Deploy with once

1. Install once on the host: `curl https://get.once.com | sh`, then run `once`.
2. Choose to add an app and enter the image path, for example `ghcr.io/<you>/totenschloss:latest`.
3. Enter the hostname, for example `totenschloss.example.com`, and create a DNS `A` record for it to the host IP.
4. once fetches the image, starts the app, and shows the dashboard. Check that `https://totenschloss.example.com/up` returns `ok`.

Open question: once's documented setup covers the image path and hostname, but not how to pass custom
variables such as `INFERENCE_API_KEY`. Check the dashboard settings (`s`). If there is no field for it,
the key has to be supplied another way before the chat will answer.

## 4b. Deploy with Docker directly

```sh
docker run -d --name totenschloss --restart unless-stopped \
  -p 8080:80 --env-file .env \
  -v totenschloss-data:/storage \
  totenschloss:latest
curl http://localhost:8080/up        # ok
```

Put a TLS-terminating proxy in front of it for HTTPS. Discord requires HTTPS for the interactions endpoint.

## 5. Connect Discord (optional)

The bot answers in two ways, and both are enabled by the same application:

- **`/ask` slash command**: Discord posts it to `/discord/interactions`, and the bot replies in the channel.
- **Mentions and direct messages**: a persistent Gateway connection. The bot answers when someone
  `@`-mentions it in a server, or writes to it directly.

Setup in the [Developer Portal](https://discord.com/developers/applications):

1. **General Information**: copy the **Public Key** and **Application ID** into `.env` as `DISCORD_PUBLIC_KEY` and `DISCORD_APPLICATION_ID`.
2. **Bot**: copy the token into `DISCORD_BOT_TOKEN`. Under **Privileged Gateway Intents**, turn on **Message Content Intent**.
   Without it, the bot cannot read the text of server messages. Discord refuses the connection with code 4014, and the server logs it.
3. Restart the container so it loads the keys.
4. Register the `/ask` command:
   ```sh
   mise run discord-register          # or ./scripts/register-discord-commands.sh
   ```
5. **General Information**: set **Interactions Endpoint URL** to `https://totenschloss.example.com/discord/interactions` and save.
   Discord sends a signed PING. The save succeeds only when the server runs with the matching public key.
6. Invite the bot to a server. Use both scopes, so the bot can post messages and the command works:
   `https://discord.com/oauth2/authorize?client_id=<application id>&scope=bot%20applications.commands&permissions=2048`
   (`permissions=2048` is Send Messages.)
7. Try it: type `/ask question: who are the top players?`, or mention the bot with a question.

To check the live connection, look for `gateway connected` and `gateway ready as bot …` in `docker logs`.
A close code of 4004 means the bot token is wrong, and the gateway stops until the container restarts.

## 6. Operations

- **Health**: `GET /up` returns `ok`.
- **Discord connection**: the gateway reconnects with backoff (up to 60 s). It stops for good only on codes Discord says will not clear (bad token, disallowed intents).
- **Data**: `/storage` holds the DuckDB extension cache and spill files. It is safe to delete; it is rebuilt on the next start.
- **Update**: build and push a new image, then restart (`docker restart totenschloss`) or update it in once.
- **Logs**: `docker logs -f totenschloss`.
- **Limits**: 4 chats at once (extra requests get HTTP 429), 30 s per query, 1 GB memory per query session.
  Each chat opens a fresh session against the lake, so the first answer after a restart may take longer while the extensions load.

## Environment

All variables are read once at startup. Empty values count as unset.

| Variable | Default | Required | Purpose |
| --- | --- | --- | --- |
| `PORT` | `8080` locally, `80` in the image | no | HTTP port the server listens on. |
| `STORAGE_PATH` | `storage` locally, `/storage` in the image | no | Directory for DuckDB's extension cache and spill files. |
| `LAKE_CATALOG` | `https://data.deadlock-api.com/v1/catalog.ducklake` | no | DuckLake catalog URL. Must be `https://`, with no spaces or quotes. |
| `INFERENCE_API_KEY` | unset | for chat via Divine | Bearer key for Divine. Setting it selects Divine. |
| `INFERENCE_API` | `http://localhost:9090` | with `INFERENCE_API_KEY` | Divine base URL, for example `https://divine.silenlocatelli.ch`. Set this in production. |
| `INFERENCE_MODEL` | `claude-sonnet-5-5` | no | Model name sent to Divine. The deployed Divine accepts `gpt-5-nano` and `claude-haiku-5-5`. |
| `ANTHROPIC_API_KEY` | unset | for chat without Divine | Anthropic key, sent as `x-api-key`. Used only when `INFERENCE_API_KEY` is unset. |
| `ANTHROPIC_MODEL` | `claude-sonnet-5-5` | no | Model for the direct Anthropic path. |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | no | Base URL for the direct Anthropic path. |
| `DISCORD_PUBLIC_KEY` | unset | for `/ask` | 64 hex characters from the Developer Portal. Enables `/discord/interactions`. |
| `DISCORD_APPLICATION_ID` | unset | only for registration | Read by `scripts/register-discord-commands.sh`. The server does not need it. |
| `DISCORD_BOT_TOKEN` | unset | for live mention and DM replies | Enables the Gateway connection. Also used by `scripts/register-discord-commands.sh`. |

Without `INFERENCE_API_KEY` or `ANTHROPIC_API_KEY`, chat is disabled. `/sql` and `/tables` still work, and Discord answers with a
"not set up" message.

Fixed values (not configurable yet): 30 s query timeout, 1 GB memory per session, 4 concurrent chats.
