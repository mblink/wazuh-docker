# Shared by upgrade.sh and rehearse.sh; sourced, not run.
# shellcheck shell=bash disable=SC2034

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUNTIME_DIR=/etc/wazuh-docker-runtime
REHEARSAL_DIR="$RUNTIME_DIR/rehearsal"
ENV_FILE="$RUNTIME_DIR/bondlink/.env.secrets"
CERTS="$ROOT/multi-node/config/wazuh_indexer_ssl_certs"
COMPOSE_FILES=(-f "$ROOT/multi-node/docker-compose.yml" -f "$ROOT/bondlink/docker-compose.override.yml")

INDEXERS=(wazuh1.indexer wazuh2.indexer wazuh3.indexer)
MANAGERS=(wazuh.master wazuh.worker)

ok() { echo "  ok    $*"; }
warn() { echo "  WARN  $*"; }
die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }

compose() { docker compose --env-file "$ENV_FILE" "${COMPOSE_FILES[@]}" "$@"; }

# As the admin_dn client cert, through wazuh1.indexer's published port.
api() {
  local method="$1" path="$2"
  shift 2
  curl -sS --fail-with-body --max-time 60 -X "$method" -H 'Content-Type: application/json' \
    --cacert "$CERTS/root-ca.pem" --cert "$CERTS/admin.pem" --key "$CERTS/admin-key.pem" \
    --resolve wazuh1.indexer:9200:127.0.0.1 "https://wazuh1.indexer:9200/$path" "$@"
}

project() { compose config --format json | jq -er .name; }
pinned_image() { compose config --format json | jq -er --arg s "$1" '.services[$s].image'; }

wait_for() { # <seconds> <description> <command...>
  local deadline=$((SECONDS + $1)) what="$2"
  shift 2
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 5
  done
  ok "$what"
}

preflight() { # <tool...>
  local tool
  [[ $EUID -eq 0 ]] || die "run as root: the certificates and volumes are not readable otherwise"
  for tool in docker jq curl openssl "$@"; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
  [[ -r "$ENV_FILE" ]] || die "$ENV_FILE not found: apply the salt wazuh-docker state first"
}
