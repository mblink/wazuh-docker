#!/usr/bin/env bash
# Start a copy of another host's stack on this one, to rehearse a move. See ../README.md
# "Rehearsing a move to another host".
#
# Usage (as root, on the new host), in this order:
#   rehearse.sh mount <EBS volume id | device>   mount a copy of the old host's root volume, read-only
#   rehearse.sh copy                             copy its volumes, snapshots, imports and certificates
#   rehearse.sh cert                             add this host's name to the master's certificate
#   upgrade.sh pull                              pull the images, test our config and rules in them
#   rehearse.sh start                            start without CloudWatch, email or index lifecycle jobs
#   upgrade.sh verify                            read-only: is the stack working?
#   rehearse.sh stop                             remove the containers, keep the data
#   rehearse.sh unmount                          unmount the copy, before detaching it
#
# copy can be run again, from a newer copy, once the stack is stopped. Do not reboot while the copy is
# attached: its filesystem labels are the same as this host's. While the stack is up, do not apply a
# manager configuration or rules change: Salt recreates the managers with email on.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SOURCE=/mnt/wazuh-source
REHEARSAL_DIR="$RUNTIME_DIR/rehearsal"
START_TIMEOUT=1800

rehearsal_compose() { compose -f "$ROOT/bondlink/docker-compose.rehearsal.yml" "$@"; }

# copy deletes what the source does not have, so it must never run on the host that is in service.
not_in_service() {
  local t
  for t in wazuh-snapshot-create.timer wazuh-snapshot-prune.timer; do
    ! systemctl is-enabled --quiet "$t" 2>/dev/null || die "$t is enabled: this host is in service"
  done
}

stack_down() { [[ -z "$(rehearsal_compose --profile '*' ps -aq)" ]] || die "the stack has containers here: run 'stop' first"; }
mounted() { mountpoint -q "$SOURCE" || die "nothing is mounted on $SOURCE: run 'mount' first"; }

cmd_mount() {
  local dev="${1:-}" part=""
  [[ -n "$dev" ]] || die "usage: mount <EBS volume id | device>"
  ! mountpoint -q "$SOURCE" || die "$SOURCE is already mounted"
  if [[ "$dev" == vol-* ]]; then
    dev="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${dev/-/}"
    [[ -b "$dev" ]] || die "$1 is not attached to this host"
  fi
  # The root filesystem is the largest ext4 on the disk.
  while read -r _ part; do
    [[ "$(blkid -p -s TYPE -o value "$part")" != ext4 ]] || break
    part=""
  done < <(lsblk -bnrpo SIZE,NAME "$dev" | sort -rn)
  [[ -n "$part" ]] || die "no ext4 filesystem on $dev"
  ! findmnt -S "$part" >/dev/null || die "$part is already mounted"
  mkdir -p "$SOURCE"
  mount -o ro,nosuid,nodev,noexec "$part" "$SOURCE"
  if [[ ! -d "$SOURCE/var/lib/docker/volumes/$(project)_master-wazuh-etc" ]]; then
    umount "$SOURCE"
    die "$part holds no volumes of this stack"
  fi
  ok "$part mounted on $SOURCE"
  warn "do not reboot until it is unmounted and detached"
}

sync_dir() { # <source> <target> [rsync option...]
  local src="$1" dst="$2" started=$SECONDS
  shift 2
  mkdir -p "$dst"
  rsync -aHAXS --numeric-ids --delete "$@" "$src/" "$dst/"
  ok "$dst ($((SECONDS - started))s)"
}

# A file mounted inside a volume stays mounted on the host after its container is gone, and cannot be replaced.
clear_mounts() { # <volume directory>
  local target
  while read -r target; do
    [[ "$target" != "$1"/* ]] || umount "$target"
  done < <(findmnt -rno TARGET | tac)
}

cmd_copy() {
  local project v name dir volumes opts started=$SECONDS
  mounted
  not_in_service
  stack_down
  project="$(project)"
  mapfile -t volumes < <(compose config --volumes)
  for v in "${volumes[@]}"; do
    [[ -d "$SOURCE/var/lib/docker/volumes/${project}_$v/_data" ]] || die "the source has no volume ${project}_$v"
  done
  for dir in /mnt/backups /var/wazuh/imports "$CERTS"; do [[ -d "$SOURCE$dir" ]] || die "the source has no $dir"; done

  # A second copy keeps the certificate that 'cert' reissued.
  step "Certificates"
  if [[ ! -e "$CERTS/root-ca.pem" ]]; then sync_dir "$SOURCE$CERTS" "$CERTS"
  elif cmp -s "$SOURCE$CERTS/root-ca.pem" "$CERTS/root-ca.pem"; then ok "already here"
  else die "$CERTS holds another CA's certificates: move them away first"; fi

  step "Volumes"
  for v in "${volumes[@]}"; do
    name="${project}_$v"
    docker volume inspect "$name" >/dev/null 2>&1 ||
      docker volume create --label "com.docker.compose.project=$project" \
        --label "com.docker.compose.volume=$v" "$name" >/dev/null
    opts=()
    # The vulnerability feed is downloaded again when missing.
    [[ "$v" != *-wazuh-queue ]] || opts=(--exclude=/vd/feed --exclude=/vd_updater)
    dir="$(docker volume inspect --format '{{.Mountpoint}}' "$name")"
    clear_mounts "$dir"
    sync_dir "$SOURCE/var/lib/docker/volumes/$name/_data" "$dir" "${opts[@]}"
  done

  step "Snapshots and imports"
  sync_dir "$SOURCE/mnt/backups" /mnt/backups
  sync_dir "$SOURCE/var/wazuh/imports" /var/wazuh/imports
  echo
  echo "Copied in $((SECONDS - started))s."
}

host_name() { echo "$(hostname -s)$(sed -n 's/^ *ip: __HOST__//p' "$ROOT/bondlink/config/certs.yml")"; }
cert_names() { openssl x509 -in "$CERTS/wazuh.master.pem" -noout -ext subjectAltName | grep -oE '(DNS|IP Address):[^, ]+'; }

cmd_cert() {
  local host days end tmp names
  [[ -f "$CERTS/wazuh.master.pem" ]] || die "no certificates here: run 'copy' first"
  host="$(host_name)"
  names="$(cert_names)"
  if grep -qx "DNS:$host" <<<"$names"; then ok "the master's certificate already names $host"; return; fi
  not_in_service
  stack_down

  end="$(openssl x509 -in "$CERTS/root-ca.pem" -noout -enddate | cut -d= -f2)"
  days=$((($(date -d "$end" +%s) - $(date +%s)) / 86400))
  # The function's variables are gone when EXIT runs, so expand now.
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -r '$tmp'" EXIT
  cat >"$tmp/ext" <<EXT
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage=digitalSignature,nonRepudiation,keyEncipherment,dataEncipherment
subjectAltName=$(paste -sd, <<<"${names//IP Address:/IP:}"),DNS:$host
EXT
  # Same key and subject, signed by the same CA: whatever trusts the CA keeps working.
  openssl x509 -x509toreq -in "$CERTS/wazuh.master.pem" -signkey "$CERTS/wazuh.master-key.pem" -out "$tmp/csr" 2>/dev/null
  openssl x509 -req -in "$tmp/csr" -CA "$CERTS/root-ca.pem" -CAkey "$CERTS/root-ca.key" \
    -set_serial "0x$(openssl rand -hex 16)" -sha256 -days "$days" -extfile "$tmp/ext" -out "$tmp/pem" 2>/dev/null
  openssl verify -CAfile "$CERTS/root-ca.pem" -verify_hostname "$host" "$tmp/pem" >/dev/null || die "the new certificate does not verify"
  # uid 999 is wazuh: wazuh-apid stops the master when it does not own these.
  install -o 999 -g 999 -m 0400 "$tmp/pem" "$CERTS/wazuh.master.pem"
  chown 999:999 "$CERTS/wazuh.master-key.pem"
  ok "the master's certificate names $(cert_names | paste -sd' ')"
}

# Copies of the runtime configs for docker-compose.rehearsal.yml. The directory is root-only, as they hold keys.
write_quiet_configs() {
  local f
  install -d -m 0700 "$REHEARSAL_DIR"
  for f in wazuh_manager.conf wazuh_worker.conf; do
    sed 's:<email_notification>yes<:<email_notification>no<:' "$RUNTIME_DIR/$f" >"$REHEARSAL_DIR/$f"
    grep -q '<email_notification>no<' "$REHEARSAL_DIR/$f" || die "$f has no email_notification setting"
  done
  for f in "${INDEXERS[@]/%/.yml}"; do
    { cat "$RUNTIME_DIR/$f"; printf '\nplugins.index_state_management.enabled: false\n'; } >"$REHEARSAL_DIR/$f"
  done
}

indexers_green() { api GET _cluster/health 2>/dev/null | jq -e '.status == "green" and .number_of_nodes == 3' >/dev/null 2>&1; }
lifecycle_off() {
  api GET '_nodes/settings?flat_settings=true' |
    jq -e '[.nodes[].settings["plugins.index_state_management.enabled"]] == ["false", "false", "false"]' >/dev/null
}

cmd_start() {
  local s host
  not_in_service
  stack_down
  host="$(host_name)"
  [[ -f "$CERTS/wazuh.master.pem" ]] || die "no certificates here: run 'copy' first"
  grep -qx "DNS:$host" <<<"$(cert_names)" || die "the master's certificate does not name $host: run 'cert' first"
  for s in "${INDEXERS[@]}" "${MANAGERS[@]}" wazuh.dashboard; do
    docker image inspect "$(pinned_image "$s")" >/dev/null 2>&1 || die "$s's image is not here: run 'upgrade.sh pull' first"
  done

  step "Start"
  write_quiet_configs
  rehearsal_compose up -d
  wait_for "$START_TIMEOUT" "indexer cluster green" indexers_green || die "the indexers are not green after ${START_TIMEOUT}s: docker logs $(compose ps -aq wazuh1.indexer)"
  if ! lifecycle_off; then
    cmd_stop
    die "index lifecycle jobs were on, so the stack was stopped"
  fi
  ok "index lifecycle jobs are off"
  echo
  echo "Started. Run 'upgrade.sh verify' in a few minutes."
}

cmd_stop() {
  not_in_service
  # Never with -v: the volumes are the copy.
  rehearsal_compose --profile '*' down
  rm -f "$REHEARSAL_DIR"/{wazuh_manager,wazuh_worker}.conf "$REHEARSAL_DIR"/wazuh{1,2,3}.indexer.yml
  ok "stopped; the data is kept"
}

cmd_unmount() {
  mounted
  umount "$SOURCE"
  rmdir "$SOURCE"
  ok "unmounted: detach the volume now"
}

preflight rsync

cmd="${1:-}"
shift || true
case "$cmd" in
mount | copy | cert | start | stop | unmount) "cmd_$cmd" "$@" ;;
*) sed -n '2,19s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
