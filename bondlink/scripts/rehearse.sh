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
# For the move itself, after a rehearsal, straight from the old host:
#   rehearse.sh key                              make a temporary SSH key, print the line that lets it read the old host
#   rehearse.sh sync <user@host> <ssh port>      copy what changed; the old stack can be running
#   rehearse.sh sync <user@host> <ssh port> --final   the same with the old stack down: the data to start on
#   rehearse.sh key --delete                     delete the key here
#
# copy can be run again, from a newer copy, once the stack is stopped. Do not reboot while the copy is
# attached: its filesystem labels are the same as this host's. While the stack is up, do not apply a
# manager configuration or rules change: Salt recreates the managers with email on.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SOURCE=/mnt/wazuh-source
START_TIMEOUT=1800
SYNC_KEY=/root/.ssh/wazuh-sync
COPY_UNIT=wazuh-rehearse-copy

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

RSYNC=(-aHAXS --numeric-ids --delete)
SOURCE_RUNNING=""
sync_dir() { # <source> <target> [rsync option...]
  local src="$1" dst="$2" started=$SECONDS
  shift 2
  mkdir -p "$dst"
  rsync "${RSYNC[@]}" "$@" "$src/" "$dst/" || {
    local code=$?
    # 24: a file went away during the copy, as they do under a running stack.
    [[ "$code" == 24 && -n "$SOURCE_RUNNING" ]] || die "rsync of $dst failed ($code)"
  }
  ok "$dst ($((SECONDS - started))s)"
}

# A file mounted inside a volume stays mounted on the host after its container is gone, and cannot be replaced.
clear_mounts() { # <volume directory>
  local target
  while read -r target; do
    [[ "$target" != "$1"/* ]] || umount "$target"
  done < <(findmnt -rno TARGET | tac)
}

sync_data() { # <source prefix> <volume...>
  local from="$1" project v name dir opts
  shift
  project="$(project)"
  step "Volumes"
  for v in "$@"; do
    name="${project}_$v"
    docker volume inspect "$name" >/dev/null 2>&1 ||
      docker volume create --label "com.docker.compose.project=$project" \
        --label "com.docker.compose.volume=$v" "$name" >/dev/null
    opts=()
    # The vulnerability feed is downloaded again when missing.
    [[ "$v" != *-wazuh-queue ]] || opts=(--exclude=/vd/feed --exclude=/vd_updater)
    dir="$(docker volume inspect --format '{{.Mountpoint}}' "$name")"
    clear_mounts "$dir"
    sync_dir "$from/var/lib/docker/volumes/$name/_data" "$dir" "${opts[@]}"
  done

  step "Snapshots and imports"
  sync_dir "$from/mnt/backups" /mnt/backups
  sync_dir "$from/var/wazuh/imports" /var/wazuh/imports
}

cmd_copy() {
  local project v dir volumes started=$SECONDS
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

  sync_data "$SOURCE" "${volumes[@]}"
  echo
  echo "Copied in $((SECONDS - started))s."
}

cmd_key() {
  if [[ "${1:-}" == --delete ]]; then
    rm -f "$SYNC_KEY" "$SYNC_KEY.pub"
    ok "deleted here: remove its line from the old host's authorized_keys too"
    return
  fi
  [[ $# -eq 0 ]] || die "usage: key [--delete]"
  if [[ ! -f "$SYNC_KEY" ]]; then
    install -d -m 0700 "$(dirname "$SYNC_KEY")"
    ssh-keygen -q -t ed25519 -N '' -C "wazuh-sync $(hostname -s)" -f "$SYNC_KEY"
  fi
  echo "Add this line to ~/.ssh/authorized_keys on the old host, for a user with passwordless sudo there."
  echo "It lets this host read every file on that one, and nothing else, until you remove it:"
  echo
  # sudo drops the variable that rrsync takes its command from.
  echo "restrict,from=\"$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')\",command=\"sudo SSH_ORIGINAL_COMMAND=\\\"\$SSH_ORIGINAL_COMMAND\\\" rrsync -ro /\" $(<"$SYNC_KEY.pub")"
}

port_open() { timeout 5 bash -c '</dev/tcp/"$1"/"$2"' _ "$1" "$2" 2>/dev/null; }

cmd_sync() {
  local from="${1:-}" port="${2:-}" final="${3:-}" host volumes changed started=$SECONDS
  [[ "$from" == ?*@?* && "$port" =~ ^[0-9]+$ && $# -le 3 && ( -z "$final" || "$final" == --final ) ]] ||
    die "usage: sync <user@host> <ssh port> [--final]"
  host="${from#*@}"
  [[ -f "$SYNC_KEY" ]] || die "no $SYNC_KEY: run 'key' first"
  not_in_service
  stack_down
  [[ -f "$CERTS/wazuh.master.pem" ]] || die "no certificates here: rehearse with 'copy' and 'cert' first"
  grep -qx "DNS:$(host_name)" <<<"$(cert_names)" || die "the master's certificate does not name this host: run 'cert' first"
  port_open "$host" "$port" || die "cannot reach $host:$port"
  if [[ -z "$final" ]]; then SOURCE_RUNNING=1
  elif port_open "$host" 1514 || port_open "$host" 9200; then die "the stack on $host is running: take it down before --final"; fi

  RSYNC+=(-e "ssh -p $port -i $SYNC_KEY -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR -o ServerAliveInterval=30")
  mapfile -t volumes < <(compose config --volumes)
  # The certificates are not copied: 'cert' reissued the one here.
  sync_data "$from:" "${volumes[@]}"
  echo
  if [[ -z "$final" ]]; then
    echo "Copied in $((SECONDS - started))s. Do not start on this data: it changed during the copy."
    return
  fi

  # A second look finds nothing to copy unless something still writes there.
  step "Check that the source did not change"
  RSYNC+=(--dry-run --itemize-changes)
  changed="$(sync_data "$from:" "${volumes[@]}")" || die "the check failed: $changed"
  changed="$(grep -E '^([<>ch.*][^ ]{10}|\*deleting) ' <<<"$changed" || true)"
  [[ -z "$changed" ]] || die "$host still writes to its data, so the copy is not usable: $(head -5 <<<"$changed")"
  ok "nothing changed"
  echo
  echo "Copied and checked in $((SECONDS - started))s."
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

# Audit rules log every file a login session changes, and Wazuh raises an alert for each: a copy would flood
# the running stack. A systemd unit has no login user, so the rules skip it.
outside_login() { # <args...>
  local login
  login="$(cat /proc/self/loginuid 2>/dev/null)" || return 0
  [[ "$login" != 4294967295 ]] || return 0
  echo "Running as $COPY_UNIT.service. Ctrl-C does not stop it: systemctl stop $COPY_UNIT"
  exec systemd-run --quiet --collect --wait --pipe --unit="$COPY_UNIT" --setenv=HOME=/root \
    "$ROOT/bondlink/scripts/rehearse.sh" "$@"
}

preflight rsync

cmd="${1:-}"
shift || true
case "$cmd" in
copy | sync) outside_login "$cmd" "$@"; "cmd_$cmd" "$@" ;;
mount | cert | start | stop | unmount | key) "cmd_$cmd" "$@" ;;
*) sed -n '2,25s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
