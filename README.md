<div align="center">
  <img src="assets/icon.svg" alt="web-remote-mcp logo" width="64" height="64">
  <h1>web-remote-mcp<br><sub>Web Search and Page Fetching for Claude, From Your NAS</sub></h1>
  <a href="https://github.com/lukehollenback/web-remote-mcp/actions/workflows/publish.yml"><img src="https://img.shields.io/github/actions/workflow/status/lukehollenback/web-remote-mcp/publish.yml?label=build%20and%20test" alt="Build and test"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/lukehollenback/web-remote-mcp" alt="License"></a>
</div>

Gives Claude (web, mobile, scheduled tasks) and other MCP clients a web search and a page fetcher that run in a container on your own NAS or server. The tools come from [sharp-search](https://github.com/Belluxx/sharp-search), which gets past many bot checks without a browser or API keys. An OAuth sign-in and a Cloudflare Tunnel make them reachable from anywhere, by you only. It's the same pattern as [icloud-remote-mcp](https://github.com/lukehollenback/icloud-remote-mcp) and [obsidian-headless-mcp](https://github.com/lukehollenback/obsidian-headless-mcp).

## How It Fits Together

```
Claude ──HTTPS──► Cloudflare ──tunnel──► cloudflared ──HTTP──► mcp-auth-proxy ──stdio──► sharp-search ──► the web
                                         └───────────── Docker network on your NAS ─────────────┘
```

| Piece | Container | What it does |
|---|---|---|
| [sharp-search](https://github.com/Belluxx/sharp-search) | `web-remote-mcp` | The `search` tool asks a private [SearXNG](https://github.com/searxng/searxng), which queries several search engines and merges the results. The `fetch` tool returns a page as Markdown. |
| [mcp-auth-proxy](https://github.com/sigbit/mcp-auth-proxy) | `web-remote-mcp` | The sign-in gate, and the only thing the container exposes. It serves `/mcp` and answers only requests that carry a token it issued. |
| [cloudflared](https://github.com/cloudflare/cloudflared) | `web-cloudflared` | Connects the tunnel, which gives the server a public HTTPS address without opening ports on your router. |

Claude's cloud calls the server, so a VPN or LAN address won't work. To use Tailscale Funnel or a reverse proxy instead of Cloudflare, delete the `cloudflared` service and point yours at `web:8080`.

You need Docker with Compose on an always-on machine (`amd64` or `arm64`) and a domain on Cloudflare (the free plan is enough).

## Setup

### Step 1: Create the folder.

Make a folder (for example `/volume1/docker/web-remote-mcp` on Synology) with `docker-compose.yml` from this repo, a copy of `.env.example` named `.env`, and an empty folder named `data`. Create `data` as your own NAS user, because the server runs as whoever owns it.

**On Synology,** folder ACLs decide who can write, not Linux ownership. An admin account usually writes only through the `administrators` group, and that membership is lost in the container. Use a non-admin user plus a group that has its own Read & Write entry on the folder (File Station → Properties → Permission), and put their numbers in `.env` as `PUID` and `PGID`. If you already did this for one of the sibling projects, use the same numbers. Otherwise, `id <user>` over SSH shows them. The [icloud-remote-mcp README](https://github.com/lukehollenback/icloud-remote-mcp#on-synology-pick-the-user-the-container-runs-as) walks through it.

### Step 2: Make a sign-in password.

This prints a new password and its hash on a Mac:

```bash
pw=$(openssl rand -hex 32); echo "Password: $pw"; printf '%s' "$pw" | htpasswd -niBC 12 "" | tr -d ':\n'; echo; unset pw
```

Save the password in your password manager. Put the hash in `.env` as `PASSWORD_HASH`, in single quotes, because it contains `$` signs.

### Step 3: Create the tunnel.

In the Cloudflare dashboard, go to **Networking → Tunnels → Create tunnel → Docker** and copy the token into `.env` as `CLOUDFLARE_TUNNEL_TOKEN`. Give this project its own tunnel, so you can stop or rebuild it without touching the others.

Add a public hostname such as `web.example.com` with service **HTTP** and URL `web:8080`. Set `EXTERNAL_URL` in `.env` to `https://web.example.com`. If Cloudflare won't add the hostname before the tunnel has connected once, do step 4 first.

### Step 4: Start it.

```bash
docker compose up -d
```

```bash
docker compose logs -f web
```

Or in Synology's Container Manager: **Project → Create**, choose the folder, and use the existing `docker-compose.yml`. The log should say `Starting server`. If a setting is wrong, it says which one.

### Step 5: Connect Claude.

In claude.ai, go to **Customize → Connectors → + → Add custom connector** and enter `https://web.example.com/mcp`. Leave the OAuth fields blank. Sign in with your password and approve. For scheduled tasks, set both tools to "Always allow" so unattended runs don't stall.

For Claude Code:

```bash
claude mcp add --transport http web https://web.example.com/mcp
```

Claude also has its own web search. To make it use this one, turn the built-in search off for the chat or name the connector in your request.

## Configuration

Set these in `.env`, then run `docker compose up -d` again. mcp-auth-proxy's [other settings](https://github.com/sigbit/mcp-auth-proxy/blob/main/docs/docs/configuration.md) work there too, including Google, GitHub and OIDC sign-in.

| Variable | Default | Description |
|---|---|---|
| `EXTERNAL_URL` | Required | Public HTTPS address, without `/mcp` |
| `PASSWORD_HASH` | Required, or `PASSWORD` | bcrypt hash of the sign-in password |
| `PASSWORD` | Unset | The sign-in password in plain text. Set one of the two, never both. |
| `CLOUDFLARE_TUNNEL_TOKEN` | Required for the tunnel | Cloudflare Tunnel token |
| `CONSENT_TITLE`, `CONSENT_DESCRIPTION` | Empty | Text on the approval page |
| `PUID`, `PGID` | Owner of `data` | User and group the server runs as |

## Security

- **Pages can try to steer Claude.** A web page can contain instructions aimed at an AI, and `fetch` will open any public URL, so a hostile page could try to make Claude put private data into an address it visits. That matters most in chats where Claude can also read your mail, calendar or vault. Keep this connector off in those chats, or keep `fetch` on "Ask" instead of "Always allow".
- **Your network stays out of reach.** `fetch` connects only to public addresses, also after redirects, so it can't open your router or NAS. SearXNG listens only inside the container.
- **Requests come from your home IP address.** Sites and search engines see your connection, and heavy use can get it rate-limited. For blocked pages, sharp-search retries with the user agents of link-preview bots such as Slack's.
- **The sign-in page has no lockout.** Use a long random password. For more protection, add a Cloudflare rate-limiting rule on `/.auth/login` and `/.idp/register`.
- **Only approve connections you started.** Before you click **Authorize**, check that the page says the result goes to `https://claude.ai/...`.
- **The container is locked down.** It never serves as root, its filesystem is read-only, and the tunnel token isn't passed to it. sharp-search does share a user with the sign-in gate, so a flaw in its page parsing could expose the keys in `data`.
- **Cloudflare sees the traffic.** The tunnel ends TLS there, so your searches and the pages pass through Cloudflare in the clear.

To sign out every client, stop the container, empty `data` and start it again.

## Upkeep

**Updating your server.** Every change merged to `main` is tested, then published as `:latest`, which `docker-compose.yml` uses. The same command updates cloudflared, which also follows `:latest`.

```bash
docker compose pull && docker compose up -d
```

To run that weekly on Synology, use Task Scheduler with a script that first changes to the project folder, and add `-p <project name>` after both `docker compose` if Container Manager created the project.

**To go back to an earlier build,** replace `latest` in `docker-compose.yml` with `sha-` and the first seven characters of that commit, such as `sha-1a2b3c4`, and run the same command. Every build is listed on the [package page](https://github.com/lukehollenback/web-remote-mcp/pkgs/container/web-remote-mcp). This also pins it, so nothing updates until you change it back.

**Upgrading what's in the image.** Your server doesn't need this. sharp-search, mcp-auth-proxy and Go are pinned, so a new version only arrives through a pull request. The script finds newer ones, and `--apply` writes them into the Dockerfile:

```bash
scripts/upgrade.sh --apply
```

Each week, Dependabot also opens pull requests for all of them except mcp-auth-proxy. Search engines change often, so an old sharp-search slowly stops finding things. Upgrade it first when results get thin.

**Testing.** This needs Docker, and starts the image with the real `docker-compose.yml`:

```bash
docker build -t web-remote-mcp:test . && tests/container_test.sh web-remote-mcp:test
```

[docs/specs/web-remote-mcp.md](docs/specs/web-remote-mcp.md) says what the tests check and why the image is built the way it is.

**Releasing.** Merge a pull request. If the tests pass, the image is published, and servers on a schedule install it by themselves. If the change needs a new setting or an edit to `docker-compose.yml`, update your server's files before you merge.

## Troubleshooting

| What you see | What to do |
|---|---|
| `isn't a complete bcrypt hash`, or `variable is not set` warnings from Compose | Put `PASSWORD_HASH` in single quotes in `.env`. |
| `can't write to /data` | Set `PUID` and `PGID`. See step 1. |
| `No results found. Engines that failed: ...` | The search engines are rate-limiting your address. Wait a while, or upgrade sharp-search. |
| The connector stops working | After 30 days without use its sign-in expires → reconnect it in Claude. Otherwise check the log and that the tunnel is connected in Cloudflare. |
