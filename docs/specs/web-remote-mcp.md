# web-remote-mcp Spec

## 1. Goals and Non-Goals

Goal: give claude.ai, the Claude apps, scheduled tasks and other remote MCP clients the search and fetch tools of [sharp-search](https://github.com/Belluxx/sharp-search), from a container on the user's own NAS, behind an OAuth sign-in only the user can pass. It follows the pattern of [icloud-remote-mcp](https://github.com/lukehollenback/icloud-remote-mcp) and [obsidian-headless-mcp](https://github.com/lukehollenback/obsidian-headless-mcp): one image, one Cloudflare Tunnel, one `.env`.

Non-goals:

- **Changing the tools.** Search and fetch behave as sharp-search ships them, so upgrades stay a version bump.
- **Several users.** There is one sign-in password. A shared server would need accounts and rate limits that a personal one doesn't.
- **Publishing a port on the NAS.** Cloud-hosted clients need a public HTTPS address, which the tunnel provides without opening the router.

## 2. Architecture

`cloudflared → mcp-auth-proxy (:8080) → sharp-search over stdio → SearXNG on loopback (:8888)`. mcp-auth-proxy starts sharp-search as its child and serves its tools over streamable HTTP at `/mcp`. The image is built on sharp-search's published image and adds the proxy, compiled from source.

## 3. Sign-In

Anyone can reach the public address, so the proxy decides who gets in. A client registers itself, the user signs in with the password in a browser and approves, and the client gets an access token and a refresh token.

- **AC-S1** `/.well-known/oauth-authorization-server` is served, names `EXTERNAL_URL` as the issuer, and advertises only PKCE `S256`.
- **AC-S2** A request to `/mcp` with no token, a made-up token or a tampered token gets 401. Without a token, the response points at the resource metadata.
- **AC-S3** A wrong password is refused and the approval page stays locked.
- **AC-S4** The right password, given as `PASSWORD_HASH` in `.env`, leads through approval to an access token and a refresh token that work.
- **AC-S5** Registration with a plain-HTTP public redirect address, authorization without PKCE, a wrong PKCE verifier and a reused authorization code are all refused.
- **AC-S6** Refreshing returns a new refresh token. Reusing the old one after the grace period is refused and revokes the new one.
- **AC-S7** Clients stay signed in when the container is recreated, because keys and registrations persist in `data/`.

## 4. Tools

- **AC-T1** A signed-in client sees exactly two tools, `search` and `fetch`, both marked read-only.
- **AC-T2** `fetch` refuses addresses that aren't public: the LAN, loopback and link-local metadata addresses.
- **AC-T3** `search` gets its answer from the SearXNG inside the container.
- **AC-T4** The bot-check solver runs under the compose file's restrictions.

## 5. Runtime

The container starts as root only to pick a user and check that it can write to `data/`. Then it switches to that user for good.

### 5.1 User

- **AC-R1** Without `PUID`, everything runs as the owner and group of `data/`.
- **AC-R2** `PUID` and `PGID` override the owner. `PGID` defaults to `PUID`.
- **AC-R3** A `data/` owned by root is handed to uid and gid 10001, which then run everything.
- **AC-R4** If the chosen user can't write to `data/`, the container prints how to fix it and exits.
- **AC-R5** `PUID=0` is refused.
- **AC-R6** No process runs as root once the server is up.

### 5.2 Settings

- **AC-C1** A missing `EXTERNAL_URL` stops the container with an error that names it.
- **AC-C2** With no sign-in method set, the container stops with an error. `PASSWORD`, `PASSWORD_HASH` and the proxy's Google, GitHub and OIDC client IDs count as methods.
- **AC-C3** A `PASSWORD_HASH` that isn't a complete bcrypt hash, such as the example value or one that lost its `$` parts because it wasn't quoted, stops the container with an error.
- **AC-C4** Setting both `PASSWORD` and `PASSWORD_HASH` stops the container, because either one would sign in.
- **AC-C5** `PASSWORD` in plain text works in place of `PASSWORD_HASH`.

### 5.3 Isolation

- **AC-I1** Only the sign-in gate is reachable from other containers. SearXNG isn't.
- **AC-I2** Files in `data/` are readable only by their owner.
- **AC-I3** The password and its hash never appear in the logs.
- **AC-I4** The tunnel token isn't passed to the container that reads web pages.
- **AC-I5** The container has no Docker volumes, only the `data/` folder, so SearXNG's settings always come from the current image (see §6).

### 5.4 Lifecycle

- **AC-L1** `docker stop` shuts the server down cleanly within 5 seconds.
- **AC-L2** If sharp-search dies, the container restarts and serves again.
- **AC-L3** The image's health check passes once the gate answers.

## 6. Resolved Decisions

- **Built on sharp-search's published image, not from its source.** Its Dockerfile compiles a Deno binary and extends SearXNG. Copying that here would have to be kept in step with every release. The image is pinned by digest, and its `org.opencontainers.image.revision` label names the commit it was built from.
- **stdio, not sharp-search's `--http` mode.** `--http` listens on every interface without authentication and rejects requests whose `Origin` isn't localhost. Over stdio there is no second port, and the proxy exits when its child does.
- **SearXNG's settings are moved out of `/etc/searxng`.** The base image declares that path as a volume. Compose carries such volumes over when it recreates a container, so an upgraded image would keep running on the old settings. `SEARXNG_SETTINGS_PATH` points at a copy elsewhere in the image, and compose mounts a tmpfs over both declared volumes.
- **`STOPSIGNAL SIGINT`.** mcp-auth-proxy handles only SIGINT. As PID 1 it would ignore Docker's default SIGTERM and be killed after 10 seconds.
- **No skill.** Two self-describing tools don't need one.
- **Merging to `main` is the release.** One person runs this, and CI tests every merge before publishing `:latest`, so version tags only added a manual step. Going back uses the `sha-<commit>` tag of an earlier build.
