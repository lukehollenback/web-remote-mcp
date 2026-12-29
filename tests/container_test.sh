#!/usr/bin/env bash
# Tests an image with the real docker-compose.yml, without the tunnel.
#
#   docker build -t web-remote-mcp:test . && tests/container_test.sh web-remote-mcp:test
#
# Needs Docker with Compose, curl and python3, but not root. Leaves nothing behind.
# Ids in brackets are criteria in docs/specs/web-remote-mcp.md.
set -euo pipefail

IMAGE="${1:?usage: container_test.sh IMAGE}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
RUN="wrmtest$$"
PORT=18080
URL="http://127.0.0.1:$PORT"
TUNNEL_TOKEN=test-tunnel-token

# A throwaway password and its bcrypt hash (cost 5), used only by these tests.
PASSWORD=web-remote-mcp-test-password
# shellcheck disable=SC2016
HASH='$2y$05$UzcEU0whvN3qo1XDm4ufYOLf5W3eoqnsjlOR9gQ7a5l9RtaxYwWIG'

FAILED=0
CASES=()

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED=$((FAILED + 1)); }
check() { # message, command...
  local message="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$message"; else fail "$message"; fi
}
refute() { # message, command...
  local message="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "$message"; else pass "$message"; fi
}

name() { echo "$RUN-$1"; }

# The repo's compose file, with its relative paths resolved inside the case's folder.
compose() { # case, arguments...
  local case="$1"; shift
  docker compose -p "$(name "$case")" --project-directory "$WORK/$case" \
    -f "$REPO/docker-compose.yml" -f "$WORK/$case/override.yml" "$@"
}

# Root inside a container, so the tests can set owners without being root themselves.
as_root() { # shell command, run in $WORK
  docker run --rm --network none --user 0 -v "$WORK:/work" -w /work --entrypoint sh "$IMAGE" -c "$1"
}

new_case() { # case, data owner ("" leaves it to root), .env lines on stdin
  local case="$1" owner="$2"
  CASES+=("$case")
  mkdir -p "$WORK/$case/data"
  { echo "CLOUDFLARE_TUNNEL_TOKEN=$TUNNEL_TOKEN"; cat; } > "$WORK/$case/.env"
  printf 'services:\n  web:\n    image: %s\n    container_name: %s\n' "$IMAGE" "$(name "$case")" \
    > "$WORK/$case/override.yml"
  as_root "chown ${owner:-0:0} $case/data"
}

cleanup() {
  for case in "${CASES[@]}"; do compose "$case" down -v -t 0 >/dev/null 2>&1 || true; done
  as_root 'rm -rf /work/*' || true
  rm -rf "$WORK"
}
trap cleanup EXIT

wait_for() { # seconds, command...
  local deadline=$((SECONDS + $1)); shift
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.3
  done
}

logs() { docker logs "$(name "$1")" 2>&1; }
logged() { grep -qF -- "$2" <<<"$(logs "$1")"; }
gate_up() { curl -fsS "$URL/.well-known/oauth-authorization-server"; }
tools_listed() {
  local answer
  answer="$(curl -fsS "$URL/mcp" -H "Authorization: Bearer $(cat "$WORK/token")" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')" && grep -q '"search"' <<<"$answer"
}

# --- Settings and users: one container each, started together ------------------

ok_env() { printf 'EXTERNAL_URL=%s\nPASSWORD=%s\n' "$URL" "$PASSWORD"; }

new_case nourl 2000:2000 <<<"PASSWORD=$PASSWORD"
new_case noauth 2000:2000 <<<"EXTERNAL_URL=$URL"
new_case example 2000:2000 <<<"$(grep -E '^(EXTERNAL_URL|PASSWORD_HASH)=' "$REPO/.env.example")"
new_case unquoted 2000:2000 <<<"$(printf 'EXTERNAL_URL=%s\nPASSWORD_HASH=%s\n' "$URL" "$HASH")"
new_case both 2000:2000 <<<"$(ok_env; echo "PASSWORD_HASH='$HASH'")"
new_case puid 2000:2000 <<<"$(ok_env; echo PUID=3000; echo PGID=3001)"
new_case puidonly 3000:3000 <<<"$(ok_env; echo PUID=3000)"
new_case rootowned "" <<<"$(ok_env)"
new_case locked 2000:2000 <<<"$(ok_env)"
new_case zero 2000:2000 <<<"$(ok_env; echo PUID=0)"
as_root 'chown 3000:3001 puid/data; chmod 555 locked/data'

# A refused start must end, not loop, so these cases drop the restart policy.
for case in "${CASES[@]}"; do echo '    restart: "no"' >> "$WORK/$case/override.yml"; done

pids=()
for case in "${CASES[@]}"; do
  compose "$case" up -d web >"$WORK/$case.up" 2>&1 & pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid" || true; done

refused() { # case, message in the log: the container has exited with an error
  wait_for 30 exited "$1" && logged "$1" "$2"
}
exited() { [ "$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$(name "$1")")" = "exited 1" ]; }
runs_as() { # case, message in the log: the server came up
  wait_for 30 logged "$1" "Starting server" && logged "$1" "$2"
}

check "[AC-C1] a missing EXTERNAL_URL is refused" refused nourl "EXTERNAL_URL isn't set"
check "[AC-C2] a missing sign-in method is refused" refused noauth "no sign-in method is set"
check "[AC-C3] the example PASSWORD_HASH is refused" refused example "isn't a complete bcrypt hash"
check "[AC-C3] an unquoted PASSWORD_HASH is refused" refused unquoted "isn't a complete bcrypt hash"
check "[AC-C4] PASSWORD with PASSWORD_HASH is refused" refused both "are both set"
check "[AC-R2] PUID and PGID override the owner" runs_as puid "Running as uid 3000, gid 3001 (PUID/PGID)"
check "[AC-R2] PGID defaults to PUID" runs_as puidonly "Running as uid 3000, gid 3000 (PUID/PGID)"
check "[AC-R3] a root-owned folder goes to the built-in user" runs_as rootowned "Running as uid 10001, gid 10001"
check "[AC-R3] and is handed over" test "$(as_root 'stat -c %u:%g rootowned/data')" = 10001:10001
check "[AC-R4] an unwritable folder is refused" refused locked "can't write to /data"
check "[AC-R5] PUID=0 is refused" refused zero "refusing to run as root"
for case in "${CASES[@]}"; do compose "$case" down -v -t 0 >/dev/null 2>&1 & done; wait

# --- The main container ---------------------------------------------------------

publish() { printf '    ports: ["127.0.0.1:%s:8080"]\n' "$PORT" >> "$WORK/$1/override.yml"; }

# Its own password check, so that the main case can use PASSWORD_HASH.
new_case plain 2000:2000 <<<"$(ok_env)"
publish plain
compose plain up -d web >/dev/null 2>&1
wait_for 30 gate_up || { logs plain; exit 1; }
sign_in_page() { # password -> HTTP status
  curl -s -o /dev/null -w '%{http_code}' --data-urlencode "password=$1" --data-urlencode "rd=/" "$URL/.auth/login"
}
check "[AC-C5] PASSWORD in plain text signs in" test "$(sign_in_page "$PASSWORD")" = 302
check "[AC-C5] another password doesn't" test "$(sign_in_page wrong)" = 400
compose plain down -v -t 0 >/dev/null 2>&1

new_case main 2000:2001 <<EOF
EXTERNAL_URL=$URL
PASSWORD_HASH='$HASH'
REFRESH_TOKEN_GRACE_PERIOD=2s
EOF
publish main
MAIN="$(name main)"
compose main up -d web >/dev/null 2>&1
wait_for 30 gate_up || { logs main; exit 1; }

# The smoke test prints its own results.
python3 "$REPO/tests/smoke_test.py" "$URL" "$PASSWORD" 2 "$WORK/token" || FAILED=$((FAILED + 1))

solve() {
  echo '{"url":"https://site.example/","html":"<script>location.href=\"/passed\"</script>"}' \
    | docker exec -i -u 2000:2001 "$MAIN" /app/challenge
}
check "[AC-T4] the bot-check solver runs a page's script" grep -qF 'https://site.example/passed' <<<"$(solve)"

check "[AC-R1] runs as the folder's owner" logged main "Running as uid 2000, gid 2001 (owner of /data)"
owners="$(docker top "$MAIN" -eo uid,gid,pid,args | tail -n +2)"
echo "$owners"
check "[AC-R6] every process has that user and group" test "$(awk '{print $1, $2}' <<<"$owners" | sort -u)" = "2000 2001"

# Another container on the same network, as cloudflared is.
neighbor() { docker run --rm --network "$(name main)_default" --entrypoint wget "$IMAGE" -q -T 5 -O /dev/null "$1"; }
check "[AC-I1] a neighbor reaches the gate" neighbor http://web:8080/.well-known/oauth-authorization-server
refute "[AC-I1] a neighbor can't reach SearXNG" neighbor http://web:8888/
check "[AC-T3] which does listen on loopback" docker exec "$MAIN" wget -q -O /dev/null http://127.0.0.1:8888/

files="$(as_root 'find main/data -type f')"
check "[AC-I2] data/ holds the server's keys" test -n "$files"
check "[AC-I2] and only its owner can read them" test -z "$(as_root 'find main/data -type f ! -perm 600')"
refute "[AC-I3] no secret in the logs" grep -qF -e "$PASSWORD" -e "$HASH" -e "$(cat "$WORK/token")" <<<"$(logs main)"
refute "[AC-I4] no tunnel token in the container" grep -qF "$TUNNEL_TOKEN" <<<"$(docker inspect "$MAIN")"
check "[AC-I5] data/ is the only mount, with no volumes" \
  test "$(docker inspect -f '{{range .Mounts}}{{.Type}}:{{.Destination}} {{end}}' "$MAIN")" = "bind:/data "
healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$MAIN")" = healthy ]; }
check "[AC-L3] the health check passes" wait_for 30 healthy

restarted() { [ "$(docker inspect -f '{{.RestartCount}}' "$MAIN")" -ge 1 ]; }
check "[AC-L2] sharp-search can be killed" docker exec -u 2000:2001 "$MAIN" pkill -9 -f /app/server.py
check "[AC-L2] the container restarts" wait_for 30 restarted
check "[AC-L2] and serves again" wait_for 30 tools_listed

compose main up -d --force-recreate web >/dev/null 2>&1
check "[AC-S7] a client stays signed in after a recreate" wait_for 30 tools_listed

start=$SECONDS
docker stop "$MAIN" >/dev/null
check "[AC-L1] docker stop takes under 5 seconds" test $((SECONDS - start)) -lt 5
check "[AC-L1] and ends cleanly" test "$(docker inspect -f '{{.State.ExitCode}}' "$MAIN")" = 0

echo
[ "$FAILED" -eq 0 ] || { echo "$FAILED check(s) failed. Container log:"; logs main | tail -60; exit 1; }
echo "All container checks passed"
