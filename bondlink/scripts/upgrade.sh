#!/usr/bin/env bash
# Upgrade the running stack to the images this checkout pins. See ../README.md
# "Upgrading a running stack" for the order and the rollback of the indexers.
#
# Usage (as root, on the wazuh-docker host):
#   upgrade.sh check                                read-only: is this host ready?
#   upgrade.sh pull                                 pull the images, test our config and rules in them
#   upgrade.sh snapshot                             take an indexer snapshot (salt, shipped to S3)
#   upgrade.sh deploy --yes                         indexers one by one, managers (archived first), dashboard
#   upgrade.sh verify                               read-only: is the upgraded stack working?
#   upgrade.sh rollback-managers <archive> --yes    put the managers' old volumes and image back
#
# deploy skips services already on their pinned image, so it can be run again after a failure.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ENV_FILE=/etc/wazuh-docker-runtime/bondlink/.env.secrets
RUNTIME_DIR=/etc/wazuh-docker-runtime
# Not /mnt/backups: it is world-writable and synced to S3, and the archives hold agent keys.
ARCHIVE_ROOT=/var/backups/wazuh-upgrade
CERTS="$ROOT/multi-node/config/wazuh_indexer_ssl_certs"
SNAPSHOT_REPO=purgatory
SNAPSHOT_MAX_AGE_HOURS=4
MIN_FREE_GB=25
NODE_TIMEOUT=600
SETTLE_TIMEOUT=3600

INDEXERS=(wazuh1.indexer wazuh2.indexer wazuh3.indexer)
MANAGERS=(wazuh.master wazuh.worker)
MANAGER_VOLUMES=(wazuh-api-configuration wazuh-etc wazuh-queue wazuh-var-multigroups wazuh-integrations
  wazuh-active-response wazuh-agentless wazuh-wodles filebeat-etc filebeat-var)

FAILED=0
ok() { echo "  ok    $*"; }
warn() { echo "  WARN  $*"; }
bad() { echo "  FAIL  $*"; FAILED=1; }
die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }

compose() {
  docker compose --env-file "$ENV_FILE" \
    -f "$ROOT/multi-node/docker-compose.yml" -f "$ROOT/bondlink/docker-compose.override.yml" "$@"
}

# As the admin_dn client cert, through wazuh1.indexer's published port.
api() {
  local method="$1" path="$2"
  shift 2
  curl -sS --fail-with-body --max-time 60 -X "$method" -H 'Content-Type: application/json' \
    --cacert "$CERTS/root-ca.pem" --cert "$CERTS/admin.pem" --key "$CERTS/admin-key.pem" \
    --resolve wazuh1.indexer:9200:127.0.0.1 "https://wazuh1.indexer:9200/$path" "$@"
}

pinned_image() { compose config --format json | jq -er --arg s "$1" '.services[$s].image'; }
container() { compose ps -aq "$1"; }
running_image() {
  local id
  id="$(container "$1")"
  [[ -n "$id" ]] && docker inspect --format '{{.Config.Image}}' "$id"
}
is_running() { [[ -n "$(compose ps -q --status running "$1")" ]]; }
on_pinned_image() { is_running "$1" && [[ "$(running_image "$1")" == "$(pinned_image "$1")" ]]; }
volume_dir() { docker volume inspect --format '{{.Mountpoint}}' "$(project)_$1"; }
project() { compose config --format json | jq -er .name; }
node_of() { echo "${1#wazuh.}"; } # wazuh.master -> master, the prefix of its volumes

active_agents() { # connected to either manager; only the master can list them
  { compose exec -T wazuh.master /var/ossec/bin/agent_control -lc 2>/dev/null || true; } | awk '/, Active$/' | wc -l
}

latest_snapshot() {
  # A repository that does not exist yet answers 404: the same as no snapshot.
  { api GET "_snapshot/$SNAPSHOT_REPO/_all" 2>/dev/null || true; } |
    jq -r '.snapshots // [] | sort_by(.start_time_in_millis) | last // empty
           | "\(.snapshot) \(.state) \(.end_time_in_millis / 1000 | floor)"'
}

fresh_snapshot() {
  local name state end
  read -r name state end <<<"$(latest_snapshot)" || true
  [[ "${state:-}" == SUCCESS ]] || { echo "latest snapshot ${name:-(none)} is ${state:-missing}"; return 1; }
  local age=$((($(date +%s) - end) / 3600))
  echo "latest snapshot $name: SUCCESS, ${age}h old"
  ((age < SNAPSHOT_MAX_AGE_HOURS))
}

# ---------------------------------------------------------------------------

cmd_check() {
  local s v free health zero

  step "Configuration"
  if compose config -q; then ok "compose files merge"; else bad "compose config is invalid"; fi
  for v in API_USERNAME API_PASSWORD DASHBOARD_USERNAME DASHBOARD_PASSWORD INDEXER_USERNAME INDEXER_PASSWORD; do
    grep -qE "^$v=.+" "$ENV_FILE" || bad "$v is empty or missing in $ENV_FILE"
  done
  # wazuh-apid chowns these unless uid 999 owns them, and cannot on a read-only mount.
  for v in wazuh.master.pem wazuh.master-key.pem; do
    if [[ "$(stat -c %u:%g "$CERTS/$v")" == 999:999 ]]; then ok "$v is owned by 999:999"
    else bad "$v is not owned by 999:999: wazuh-apid would stop the master from starting"; fi
  done
  for v in "$CERTS"/*.pem; do
    [[ "$v" == *-key.pem ]] || openssl x509 -in "$v" -noout -checkend 2592000 >/dev/null ||
      bad "$(basename "$v") expires within 30 days"
  done

  step "Services"
  for s in "${INDEXERS[@]}" "${MANAGERS[@]}" wazuh.dashboard; do
    if ! is_running "$s"; then bad "$s is not running"
    elif on_pinned_image "$s"; then ok "$s already runs the pinned image"
    else ok "$s will be upgraded"; fi
  done
  if on_pinned_image wazuh.master && ! on_pinned_image wazuh1.indexer; then
    warn "a highstate has already recreated the managers: finish with 'deploy'"
  fi

  step "Indexer cluster"
  health="$(api GET _cluster/health)" || die "cannot reach the indexer"
  if jq -e '.status == "green" and .number_of_nodes == 3' <<<"$health" >/dev/null; then ok "green, 3 nodes"
  else bad "$(jq -r '"\(.status), \(.number_of_nodes) nodes, \(.unassigned_shards) unassigned shards"' <<<"$health")"; fi
  zero="$(api GET '_cat/indices?h=rep,index&format=json' | jq -r '.[] | select(.rep == "0") | .index')"
  if [[ -n "$zero" ]]; then
    warn "$(wc -l <<<"$zero") indices have no replica and are unavailable while their node restarts:"
    sed -E 's/[0-9.]+w?$/*/' <<<"$zero" | sort | uniq -c | sed 's/^/        /'
    if grep -q '^wazuh-alerts' <<<"$zero"; then bad "an alerts index has no replica"; fi
  fi
  if v="$(fresh_snapshot)"; then ok "$v"; else warn "$v: run 'snapshot' before 'deploy'"; fi

  step "Disk and agents"
  free="$(df -BG --output=avail "$(docker info --format '{{.DockerRootDir}}')" | tail -1 | tr -dc 0-9)"
  if ((free >= MIN_FREE_GB)); then ok "${free}G free"; else bad "${free}G free, need ${MIN_FREE_GB}G"; fi
  ok "$(active_agents) active agents"

  echo
  ((FAILED == 0)) || die "not ready"
  echo "Ready."
}

cmd_pull() {
  local s img etc conf out
  step "Pull"
  compose pull --policy missing "${INDEXERS[@]}" "${MANAGERS[@]}" wazuh.dashboard

  step "Test the configuration in the new manager image"
  img="$(pinned_image wazuh.master)"
  for s in "${MANAGERS[@]}"; do
    etc="$(volume_dir "$(node_of "$s")-wazuh-etc")"
    conf="$RUNTIME_DIR/wazuh_manager.conf"
    [[ "$s" == wazuh.master ]] || conf="$RUNTIME_DIR/wazuh_worker.conf"
    # The image installs internal_options.conf only at a container's first start.
    if out="$(docker run --rm --network none --entrypoint bash \
      -v "$conf:/ossec.conf:ro" -v "$RUNTIME_DIR/rules:/var/ossec/bondlink/rules:ro" \
      -v "$etc/rules:/var/ossec/etc/rules:ro" -v "$etc/decoders:/var/ossec/etc/decoders:ro" \
      -v "$etc/lists:/var/ossec/etc/lists:ro" "$img" -ec '
        cp -p /var/ossec/data_tmp/exclusion/var/ossec/etc/internal_options.conf /var/ossec/etc/
        install -o root -g wazuh -m 0660 /ossec.conf /var/ossec/etc/ossec.conf
        for d in analysisd remoted modulesd; do /var/ossec/bin/wazuh-$d -t; done' 2>&1)" &&
      ! grep -qE 'ERROR|CRITICAL' <<<"$out"; then ok "$s: configuration and rules load"
    else bad "$s"; tail -20 <<<"$out" | sed 's/^/        /'; fi
  done
  ((FAILED == 0)) || die "the new image rejects our configuration"
}

cmd_snapshot() {
  step "Indexer snapshot"
  salt-call --retcode-passthrough --out=json snapshot_index.create | jq '.local | {success, snapshot_id, error}'
  local v
  v="$(fresh_snapshot)" || die "$v"
  ok "$v"
}

allocation() { # null, or a cluster.routing.allocation.enable value
  local value="$1"
  [[ "$value" == null ]] || value="\"$value\""
  api PUT _cluster/settings -d "{\"persistent\":{\"cluster.routing.allocation.enable\":$value}}" >/dev/null
}

restore_allocation() {
  allocation null 2>/dev/null ||
    echo "warning: could not re-enable shard allocation; run 'deploy' again, or reset" \
      "cluster.routing.allocation.enable to null once wazuh1.indexer is up" >&2
}

# Green, or yellow only through replicas that cannot go to a node older than their primary's:
# those are assigned once that older node is upgraded, and lose nothing when it stops.
settled() {
  local health nodes shards
  health="$(api GET _cluster/health 2>/dev/null)" || return 1
  jq -e '.number_of_nodes == 3' <<<"$health" >/dev/null || return 1
  jq -e '.status == "green"' <<<"$health" >/dev/null && return 0
  jq -e '.status == "yellow" and .initializing_shards == 0 and .relocating_shards == 0
         and .delayed_unassigned_shards == 0 and .number_of_pending_tasks == 0' <<<"$health" >/dev/null || return 1
  nodes="$(api GET '_cat/nodes?h=name,version&format=json')" || return 1
  shards="$(api GET '_cat/shards?h=index,shard,prirep,state,node&format=json')" || return 1
  jq -ne --argjson n "$nodes" --slurpfile s <(echo "$shards") '
    ($n | map(.version) | unique) as $versions
    | ($n | map({(.name): .version}) | add) as $v
    | ($s[0] | map(select(.prirep == "p" and .state == "STARTED") | {("\(.index)/\(.shard)"): $v[.node]}) | add) as $primary
    | ($versions | length) == 2
      and all($s[0][] | select(.state != "STARTED");
              .prirep == "r" and $primary["\(.index)/\(.shard)"] == ($versions | max_by(split(".") | map(tonumber))))' >/dev/null
}

wait_for() { # <seconds> <description> <command...>
  local deadline=$((SECONDS + $1)) what="$2"
  shift 2
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 5
  done
  ok "$what"
}

nodes_joined() { api GET _cluster/health 2>/dev/null | jq -e '.number_of_nodes == 3' >/dev/null 2>&1; }

upgrade_indexers() {
  local s elected order=()
  elected="$(api GET '_cat/cluster_manager?h=node' | tr -d '[:space:]')"
  # The elected cluster manager last, so the cluster holds one election, not several.
  for s in "${INDEXERS[@]}"; do [[ "$s" == "$elected" ]] || order+=("$s"); done
  order+=("$elected")

  trap restore_allocation EXIT
  allocation null
  for s in "${order[@]}"; do
    if on_pinned_image "$s"; then ok "$s already upgraded"; continue; fi
    step "$s"
    wait_for "$SETTLE_TIMEOUT" "cluster settled" settled || die "the cluster did not settle; $s was not touched"
    allocation primaries
    api POST _flush >/dev/null || warn "flush incomplete; recovery will take longer"
    compose up -d --no-deps "$s"
    wait_for "$NODE_TIMEOUT" "$s rejoined" nodes_joined || die "$s did not rejoin: docker logs $(container "$s")"
    allocation null
    wait_for "$SETTLE_TIMEOUT" "shards recovered" settled || die "shards did not recover after $s"
  done
  trap - EXIT
}

archive_managers() { # <dir>
  local s v dir="$1"
  install -d -m 0700 "$ARCHIVE_ROOT" "$dir"
  # The image and INDEXER_URL go back together: 4.14.0 to 4.14.3 cannot parse a list of URLs.
  {
    echo "services:"
    for s in "${MANAGERS[@]}"; do
      docker inspect "$(container "$s")" | jq -r --arg s "$s" '.[0].Config
        | (.Env[] | select(startswith("INDEXER_URL=")) | ltrimstr("INDEXER_URL=")) as $url
        | "  \($s):\n    image: \(.Image)\n    environment:\n      INDEXER_URL: \($url | tojson)"'
    done
  } >"$dir/rollback.yml"
  for s in "${MANAGERS[@]}"; do
    for v in "${MANAGER_VOLUMES[@]}"; do
      # The vulnerability feed is 15G and is downloaded again when missing.
      tar -C "$(volume_dir "$(node_of "$s")-$v")" --numeric-owner --xattrs --acls --warning=no-file-ignored \
        --exclude=./vd/feed --exclude=./vd_updater -cf - . | zstd -q -3 -T0 -o "$dir/$(node_of "$s")-$v.tar.zst"
    done
  done
  touch "$dir/complete"
  ok "managers archived in $dir ($(du -sh "$dir" | cut -f1))"
}

start_managers() { # [extra compose file]
  compose ${1:+-f "$1"} up -d --no-deps "${MANAGERS[@]}"
  # nginx resolves the managers' addresses only at its own start.
  compose restart nginx
  wait_for "$NODE_TIMEOUT" "manager daemons running" managers_up || die "the managers did not start"
  wait_for 120 "Filebeat reaches the indexers" filebeat_up || die "Filebeat cannot reach the indexers: no alert is indexed"
}

managers_up() {
  local s
  for s in "${MANAGERS[@]}"; do
    [[ -z "$(missing_daemons "$s")" ]] || return 1
  done
}

filebeat_up() {
  local s
  for s in "${MANAGERS[@]}"; do compose exec -T "$s" filebeat test output >/dev/null 2>&1 || return 1; done
}

missing_daemons() {
  local status d
  # wazuh-control exits non-zero while any optional daemon is stopped.
  status="$(compose exec -T "$1" /var/ossec/bin/wazuh-control status 2>/dev/null || true)"
  for d in clusterd modulesd remoted analysisd execd db authd apid; do
    grep -q "^wazuh-$d is running" <<<"$status" || echo "wazuh-$d"
  done
}

cmd_deploy() {
  local v dir
  [[ "${1:-}" == --yes ]] || die "deploy restarts production services; pass --yes"
  for v in "${INDEXERS[@]}" "${MANAGERS[@]}" wazuh.dashboard; do
    docker image inspect "$(pinned_image "$v")" >/dev/null 2>&1 || die "$v's image is not here: run 'pull' first"
  done
  if on_pinned_image wazuh1.indexer || on_pinned_image wazuh2.indexer || on_pinned_image wazuh3.indexer; then
    ok "resuming: an indexer is already upgraded, so the snapshot check is skipped"
  else
    v="$(fresh_snapshot)" || die "$v: run 'snapshot' first"
    ok "$v"
  fi

  upgrade_indexers

  if on_pinned_image wazuh.master && on_pinned_image wazuh.worker; then
    ok "managers already upgraded"
  else
    step "Managers (agents queue events until they are back)"
    dir="$ARCHIVE_ROOT/$(date +%Y%m%dT%H%M%S)"
    install -d -m 0700 "$ARCHIVE_ROOT" "$dir"
    active_agents >"$dir/active-agents"
    compose stop -t 120 "${MANAGERS[@]}"
    # Whatever stops the archive, do not leave the managers down.
    trap 'echo "archive failed: starting the managers again" >&2; docker start $(container wazuh.master) $(container wazuh.worker)' EXIT
    archive_managers "$dir"
    trap - EXIT
    start_managers
  fi

  step "Dashboard"
  compose up -d --no-deps wazuh.dashboard
  echo
  echo "Deployed. Run 'upgrade.sh verify' in a few minutes, once the agents are back."
}

dashboard_up() { [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:80/)" =~ ^(200|302)$ ]]; }

cmd_verify() {
  local s v before now recent
  step "Images and daemons"
  for s in "${INDEXERS[@]}" "${MANAGERS[@]}" wazuh.dashboard; do
    if on_pinned_image "$s"; then ok "$s runs the pinned image"; else bad "$s does not run the pinned image"; fi
  done
  for s in "${MANAGERS[@]}"; do
    v="$(missing_daemons "$s" | xargs)"
    if [[ -z "$v" ]]; then ok "$s daemons running"; else bad "$s: not running: $v"; fi
    if compose exec -T "$s" filebeat test output >/dev/null 2>&1; then ok "$s: Filebeat reaches the indexers"
    else bad "$s: filebeat test output fails"; fi
  done
  v="$(compose exec -T wazuh.master /var/ossec/bin/cluster_control -l 2>/dev/null | awk 'NR > 1 {print $3}' | sort | uniq -c | xargs)"
  if [[ "$v" =~ ^2\ [0-9.]+$ ]]; then ok "manager cluster: 2 nodes on ${v#2 }"; else bad "manager cluster: ${v:-no answer}"; fi

  step "Data"
  v="$(api GET _cluster/health | jq -r '"\(.status), \(.number_of_nodes) nodes"')"
  if [[ "$v" == "green, 3 nodes" ]]; then ok "indexer cluster $v"; else bad "indexer cluster $v"; fi
  v="$(api GET '_cluster/settings?flat_settings=true' | jq -r '.persistent["cluster.routing.allocation.enable"] // "default"')"
  if [[ "$v" == default ]]; then ok "shard allocation enabled"; else bad "shard allocation is still '$v'"; fi
  recent="$(api POST 'wazuh-alerts-4.x-*/_count' -d '{"query":{"range":{"timestamp":{"gte":"now-10m"}}}}' | jq .count)"
  if ((recent > 0)); then ok "$recent alerts indexed in the last 10 minutes"; else bad "no alert indexed in the last 10 minutes"; fi

  step "Agents, dashboard and email"
  now="$(active_agents)"
  before="$(find "$ARCHIVE_ROOT" -name active-agents 2>/dev/null | sort | tail -1)"
  if [[ -z "$before" ]]; then warn "$now active agents (no count from before the upgrade)"
  elif ((now >= $(<"$before"))); then ok "$now active agents ($(<"$before") before)"
  else bad "$now active agents, $(<"$before") before"; fi
  if dashboard_up; then ok "dashboard answers"; else bad "dashboard does not answer on :80"; fi
  for s in "${MANAGERS[@]}"; do
    v="$(compose exec -T "$s" sed -n 's:.*<smtp_server>\(.*\)</smtp_server>.*:\1:p' /var/ossec/etc/ossec.conf | head -1)"
    compose exec -T "$s" grep -q '<email_notification>yes' /var/ossec/etc/ossec.conf || continue
    if ! grep -q '^wazuh-maild is running' <<<"$(compose exec -T "$s" /var/ossec/bin/wazuh-control status 2>/dev/null)"; then
      bad "$s: wazuh-maild is not running"
    elif compose exec -T "$s" timeout 5 bash -c "</dev/tcp/$v/25" 2>/dev/null; then ok "$s: wazuh-maild running, $v:25 reachable"
    else bad "$s: cannot reach $v:25"; fi
  done

  echo
  ((FAILED == 0)) || die "verification failed"
  echo "Verified."
}

cmd_rollback_managers() {
  local dir="${1:-}" s v target
  [[ -n "$dir" && "${2:-}" == --yes ]] ||
    die "usage: rollback-managers <archive dir> --yes (replaces the managers' volumes)"
  dir="$(cd "$dir" && pwd)"
  [[ -f "$dir/complete" ]] || die "$dir is not a complete archive"
  for s in "${MANAGERS[@]}"; do
    for v in "${MANAGER_VOLUMES[@]}"; do zstd -qt "$dir/$(node_of "$s")-$v.tar.zst"; done
  done

  compose -f "$dir/rollback.yml" pull --policy missing "${MANAGERS[@]}"

  step "Restore the managers from $dir"
  compose stop -t 120 "${MANAGERS[@]}"
  for s in "${MANAGERS[@]}"; do
    for v in "${MANAGER_VOLUMES[@]}"; do
      target="$(volume_dir "$(node_of "$s")-$v")"
      [[ -n "$target" && -d "$target" ]] || die "no volume for $s $v"
      find "$target" -mindepth 1 -delete
      zstd -qdc "$dir/$(node_of "$s")-$v.tar.zst" | tar -C "$target" --numeric-owner --xattrs --acls -xpf -
    done
  done
  start_managers "$dir/rollback.yml"
  echo
  echo "Rolled back. Revert the image pins in git too: the next recreate uses what the checkout pins."
}

[[ $EUID -eq 0 ]] || die "run as root: the certificates and volumes are not readable otherwise"
for tool in docker jq curl zstd openssl; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
[[ -r "$ENV_FILE" ]] || die "$ENV_FILE not found: apply the salt wazuh-docker state first"

cmd="${1:-}"
shift || true
case "$cmd" in
check | pull | snapshot | deploy | verify) "cmd_$cmd" "$@" ;;
rollback-managers) cmd_rollback_managers "$@" ;;
*) sed -n '2,15s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
