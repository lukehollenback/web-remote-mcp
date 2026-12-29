# web-remote-mcp
#
# Puts sharp-search (web search and page fetching as an MCP server) behind
# mcp-auth-proxy (an OAuth 2.1 sign-in gate that also turns a stdio MCP server into a
# streamable HTTP one). Design and reasons: docs/specs/web-remote-mcp.md.
#
# Supply chain: images are pinned by digest, and mcp-auth-proxy is pinned to a tag AND
# the commit that tag pointed to when it was reviewed. If the tag is ever moved, the
# build fails instead of silently building different code. Go module downloads are
# checked against the project's go.sum.
#
# To upgrade: run scripts/upgrade.sh (see "Upgrading" in the README).

ARG PROXY_VERSION=v2.11.5
ARG PROXY_COMMIT=54220d9811390a37f65104d2372a228cdb7b3fe2

FROM --platform=$BUILDPLATFORM golang:1.27.5-trixie@sha256:9e90ede802d84ae4c908cea5ebd9751386bd5c925d94e51c45b38844341e4e50 AS proxy

ARG PROXY_VERSION
ARG PROXY_COMMIT
ARG TARGETOS
ARG TARGETARCH

ENV CGO_ENABLED=0 \
    GOTOOLCHAIN=local \
    GOFLAGS=-mod=readonly

WORKDIR /src
RUN set -eu; \
    git clone -q --depth 1 --branch "$PROXY_VERSION" https://github.com/sigbit/mcp-auth-proxy.git .; \
    actual="$(git rev-parse HEAD)"; \
    if [ "$actual" != "$PROXY_COMMIT" ]; then \
      echo "ERROR: mcp-auth-proxy tag $PROXY_VERSION is at $actual, expected $PROXY_COMMIT" >&2; exit 1; \
    fi; \
    GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -buildvcs=false -ldflags="-s -w" \
      -o /out/mcp-auth-proxy .

FROM ghcr.io/belluxx/sharp-search-mcp:1.2.1@sha256:c287371ac2885bb761e1e5cb63719c61935ad2fa2252118439ee8fa436a600d3

ARG PROXY_VERSION

LABEL org.opencontainers.image.title="web-remote-mcp" \
      org.opencontainers.image.description="Web search and page fetching as a remote MCP server with OAuth sign-in, for Claude custom connectors" \
      org.opencontainers.image.source="https://github.com/lukehollenback/web-remote-mcp" \
      org.opencontainers.image.url="https://github.com/lukehollenback/web-remote-mcp" \
      org.opencontainers.image.documentation="https://github.com/lukehollenback/web-remote-mcp#readme" \
      org.opencontainers.image.licenses="MIT AND AGPL-3.0-or-later" \
      io.github.lukehollenback.mcp-auth-proxy.version="$PROXY_VERSION"

# The base image runs as searxng. The entrypoint needs root to pick a user (spec §5.1).
USER root

# /etc/searxng is a declared volume in the base image, so settings there would outlive an
# upgrade (spec §6, AC-I5).
RUN mkdir -p /data /opt/searxng \
 && cp /etc/searxng/settings.yml /opt/searxng/settings.yml \
 && chmod 755 /opt/searxng && chmod 644 /opt/searxng/settings.yml

COPY --from=proxy /out/mcp-auth-proxy /usr/local/bin/mcp-auth-proxy
COPY licenses/ /usr/share/licenses/web-remote-mcp/
COPY --chmod=644 run_as.py /usr/local/bin/run_as.py
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh

# Runtime defaults. The proxy's other settings can be added in .env.
ENV LISTEN=:8080 \
    NO_AUTO_TLS=true \
    DATA_PATH=/data \
    SEARXNG_SETTINGS_PATH=/opt/searxng/settings.yml

EXPOSE 8080

# mcp-auth-proxy shuts down on SIGINT only (spec §6, AC-L1).
STOPSIGNAL SIGINT

# Healthy once the gate answers OAuth discovery (AC-L3). If sharp-search dies, the proxy
# exits too and Docker restarts the container (AC-L2).
HEALTHCHECK --interval=60s --timeout=10s --start-period=60s --start-interval=2s --retries=3 \
  CMD wget -q -O /dev/null "http://127.0.0.1${LISTEN}/.well-known/oauth-authorization-server" || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
