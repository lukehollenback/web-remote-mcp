---
name: verify
description: How to build, test and runtime-verify a change to web-remote-mcp. Read before verifying any change to the Dockerfile, entrypoint, compose file, tests or scripts.
---

# Verify

1. Lint: `shellcheck entrypoint.sh scripts/*.sh tests/*.sh` (without it installed: `uvx --from shellcheck-py shellcheck ...`). For workflow changes: `uvx --from actionlint-py actionlint`.
2. Build: `docker build -t web-remote-mcp:test .`
3. Test: `tests/container_test.sh web-remote-mcp:test` (about 20 seconds). It uses the real `docker-compose.yml`, needs port 18080, and covers every criterion in `docs/specs/web-remote-mcp.md`.
4. `scripts/upgrade.sh` changes: run it in a copy of the repo with older pins, and check that `--apply` restores the current files.

## Not Covered by the Tests

A real search and a real page fetch need the open internet, so the tests don't make them. Check them from a signed-in client, or run sharp-search alone from the image: `printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"fetch","arguments":{"url":"https://example.com/"}}}' | docker run -i --rm --user 10001 --entrypoint /usr/local/searxng/.venv/bin/python web-remote-mcp:test /app/server.py`

## Learned the Hard Way

- `COPY --chmod=644 file /new/dir/file` also creates the folder with mode 644, which nobody without `DAC_OVERRIDE` can enter. Copy into a folder that exists.
- BusyBox's `setpriv` in the base image can't change users, hence `run_as.py`.
- In a Claude Code cloud container, start Docker with `dockerd &`. The Go stage needs the proxy: build with `--network host --build-arg HTTPS_PROXY=$HTTPS_PROXY`, and replace the Go image through `--build-context <pinned golang ref>=docker-image://<a copy with /root/.ccr/ca-bundle.crt as its CA file>`. Live searches and fetches fail there on the proxy's certificate until you also mount that CA file read-only over the container's `/etc/ssl/certs/ca-certificates.crt` and certifi's `cacert.pem`.
