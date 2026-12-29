#!/bin/sh
# Checks the settings, picks the non-root user to run as, and starts mcp-auth-proxy, which
# runs sharp-search as its stdio backend.
#
# Which user, when the container starts as root (the default; spec §5.1):
#   1. PUID/PGID, if set in .env.
#   2. Otherwise whoever owns the data folder. A folder you create on a NAS belongs to
#      your NAS account, so running as its owner usually works.
#   3. If root owns it (for example Docker created it), it's handed to uid 10001.
set -eu

APP_UID=10001
APP_GID=10001
DATA_DIR="$DATA_PATH"
PYTHON=/usr/local/searxng/.venv/bin/python

# Users picked from the data folder don't exist in /etc/passwd.
export HOME=/tmp

fail() { echo "ERROR: $*" >&2; exit 1; }

# --- Settings (spec §5.2) ---

[ -n "${EXTERNAL_URL:-}" ] || fail "EXTERNAL_URL isn't set. In .env, set it to the server's public HTTPS address, without /mcp."

[ -n "${PASSWORD:-}${PASSWORD_HASH:-}${GOOGLE_CLIENT_ID:-}${GITHUB_CLIENT_ID:-}${OIDC_CLIENT_ID:-}" ] \
  || fail "no sign-in method is set. In .env, set PASSWORD_HASH (see .env.example)."

if [ -n "${PASSWORD:-}" ] && [ -n "${PASSWORD_HASH:-}" ]; then
  fail "PASSWORD and PASSWORD_HASH are both set, and either one would sign in. Remove one from .env."
fi

# The proxy doesn't check the hash, so a broken one would only show up as every password failing.
# shellcheck disable=SC2016 # the $ signs are literal
if [ -n "${PASSWORD_HASH:-}" ] \
  && ! printf '%s\n' "$PASSWORD_HASH" | grep -Eq '^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$'; then
  fail "PASSWORD_HASH isn't a complete bcrypt hash. In .env, put it in single quotes. Without them, Docker Compose cuts out the parts that start with \$."
fi

# --- User (spec §5.1) ---

set -- /usr/local/bin/mcp-auth-proxy -- "$PYTHON" /app/server.py

if [ "$(id -u)" != "0" ]; then
  # Already non-root (for example `user:` in compose).
  exec "$@"
fi

if [ -n "${PUID:-}" ]; then
  RUN_UID="$PUID"
  RUN_GID="${PGID:-$PUID}"
  how="PUID/PGID"
elif [ "$(stat -c %u "$DATA_DIR")" != "0" ]; then
  RUN_UID="$(stat -c %u "$DATA_DIR")"
  RUN_GID="$(stat -c %g "$DATA_DIR")"
  how="owner of $DATA_DIR"
else
  chown "$APP_UID:$APP_GID" "$DATA_DIR"
  RUN_UID="$APP_UID"
  RUN_GID="$APP_GID"
  how="built-in app user"
fi

[ "$RUN_UID" != "0" ] || fail "refusing to run as root. Set PUID and PGID in .env to a non-root user and group."

run_as() { "$PYTHON" -I /usr/local/bin/run_as.py "$RUN_UID" "$RUN_GID" "$@"; }

# shellcheck disable=SC2016 # $1 is expanded by the inner shell
if ! run_as /bin/sh -c 'f="$1/.write-test"; : > "$f" && rm -f "$f"' _ "$DATA_DIR"; then
  cat >&2 <<EOF
ERROR: uid $RUN_UID (gid $RUN_GID, from $how) can't write to $DATA_DIR.
On Synology, folder ACLs decide who can write, not Linux ownership. An account
that writes only through a group (for example administrators) loses that group
here, because the container runs with just one group.
Fix one of these, then restart:
  - Set PUID and PGID in .env to a user and a group that the folder's ACL allows
    to write. Run 'id <user>' over SSH for the numbers. A non-admin user plus a
    group with its own Read & Write entry is the safest choice.
  - Or give the account that owns the folder its own Read & Write entry on it
    (File Station > Properties > Permission > Create).
  - Not on Synology? Recreate the folder as a user that can write to it.
EOF
  exit 1
fi

echo "Running as uid $RUN_UID, gid $RUN_GID ($how)"
exec "$PYTHON" -I /usr/local/bin/run_as.py "$RUN_UID" "$RUN_GID" "$@"
