#!/usr/bin/env bash
# pve-ssh-doctor.sh – prüft und repariert das SSH-Vertrauen zwischen Proxmox-VE-Clusterknoten.
#
# Jeder Node repariert seine EIGENEN Einträge (Hostkeys, Root-Key, authorized_keys, Symlinks)
# und räumt veraltete Einträge anderer Nodes weg. Daher: auf ALLEN Nodes mit --fix laufen lassen,
# danach einmal ohne --fix prüfen.
#
# Backups aller geänderten Dateien: /root/pve-ssh-doctor-backup/<zeitstempel>/

set -uo pipefail

usage() {
  cat <<'EOF'
Aufruf: pve-ssh-doctor.sh [--fix] [-y] [--no-connect] [-q]

  (ohne Option)  nur prüfen, nichts ändern
  --fix          gefundene Probleme reparieren (Rückfrage pro Fix)
  -y, --yes      ohne Rückfrage reparieren (für Ansible/Batch)
  --no-connect   keine Netzwerktests (ssh, ssh-keyscan) zu anderen Nodes
  -q, --quiet    nur WARN/FAIL und Ergebnis ausgeben

Exit-Code: 0 = keine Fehler, 1 = Fehler gefunden, 2 = Aufruf-/Umgebungsfehler
EOF
}

FIX=0 YES=0 CONNECT=1 QUIET=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --fix) FIX=1 ;;
    -y|--yes) YES=1 ;;
    --no-connect) CONNECT=0 ;;
    -q|--quiet) QUIET=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unbekannte Option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

PVE=/etc/pve
PRIV_AK=$PVE/priv/authorized_keys
PRIV_KH=$PVE/priv/known_hosts
SYS_KH=/etc/ssh/ssh_known_hosts
RSSH=/root/.ssh
AK=$RSSH/authorized_keys
USER_KH=$RSSH/known_hosts
KEY=$RSSH/id_rsa
DROPIN=/etc/ssh/sshd_config.d/00-pve-cluster.conf
BACKUP_DIR=/root/pve-ssh-doctor-backup/$(date +%Y%m%d-%H%M%S)
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes -o PasswordAuthentication=no)

# ---------- Ausgabe ----------
if [[ -t 1 ]]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'; else R='' G='' Y='' B='' N=''; fi
NOK=0 NWARN=0 NFAIL=0 NFIXED=0
ok()      { NOK=$((NOK+1));   (( QUIET )) || printf '  %s[OK]%s    %s\n' "$G" "$N" "$*"; }
warn()    { NWARN=$((NWARN+1)); printf '  %s[WARN]%s  %s\n' "$Y" "$N" "$*"; }
fail()    { NFAIL=$((NFAIL+1)); printf '  %s[FAIL]%s  %s\n' "$R" "$N" "$*"; }
fixed()   { NFIXED=$((NFIXED+1)); printf '  %s[FIXED]%s %s\n' "$G" "$N" "$*"; }
info()    { printf '          %s\n' "$*"; }
section() { printf '\n%s== %s ==%s\n' "$B" "$*" "$N"; }

summary() {
  printf '\n%s== Ergebnis auf %s ==%s  OK: %d  WARN: %d  FAIL: %d' "$B" "${NODE:-?}" "$N" "$NOK" "$NWARN" "$NFAIL"
  (( FIX )) && printf '  FIXED: %d' "$NFIXED"
  echo
  [[ -d $BACKUP_DIR ]] && echo "Backups: $BACKUP_DIR"
  return 0
}

# ---------- Fix-Mechanik ----------
ask() {
  (( YES )) && return 0
  local a
  # Prompt und Eingabe über /dev/tty, damit sie auch bei umgeleitetem stdout/stderr sichtbar sind
  { exec 3<>/dev/tty; } 2>/dev/null || return 1
  printf '          → %s [j/N] ' "$1" >&3
  read -r a <&3 || { exec 3>&-; return 1; }
  exec 3>&-
  [[ $a =~ ^[jJyY]$ ]]
}

# fix "Beschreibung" befehl [args...]
fix() {
  local desc=$1; shift
  if (( ! FIX )); then info "Fix (mit --fix): $desc"; return 1; fi
  ask "$desc?" || { info "übersprungen"; return 1; }
  if "$@"; then fixed "$desc"; return 0; fi
  fail "Fix fehlgeschlagen: $desc"; return 1
}

# wie fix, aber nur wenn /etc/pve beschreibbar ist
fixpve() {
  if (( FIX && ! QUORATE )); then
    warn "Fix übersprungen (nicht quorate, /etc/pve read-only): $1"; return 1
  fi
  fix "$@"
}

backup() {
  local f dst
  for f; do
    [[ -e $f ]] || continue
    dst=$BACKUP_DIR/${f//\//_}
    [[ -e $dst ]] && continue          # erste (originale) Version behalten
    mkdir -p "$BACKUP_DIR" && cp -L "$f" "$dst"
  done
  return 0
}

# Zeile anhängen, vorher fehlendes Newline am Dateiende ergänzen
append_line() {
  local f=$1 line=$2
  [[ -s $f && -n $(tail -c1 "$f") ]] && echo >>"$f"
  printf '%s\n' "$line" >>"$f"
}

# ---------- known_hosts-Helfer ----------
# "typ key" aller Einträge für HOST in DATEI (Klartext und gehashte Einträge)
kh_keys() { ssh-keygen -F "$1" -f "$2" 2>/dev/null | awk '!/^[#@]/ && NF>=3 {print $2" "$3}'; }

# 0, wenn ein Eintrag für einen Keytyp, den die Referenz kennt, einen anderen Key hat
has_stale() {
  local t k
  while read -r t k; do
    [[ -n $t ]] || continue
    grep -qxF "$t $k" <<<"$2" && continue
    grep -q "^$t " <<<"$2" && return 0
  done <<<"$1"
  return 1
}

# Einträge für HOSTs aus DATEI entfernen – ohne rename, damit es auch auf pmxcfs klappt
kh_remove() {
  local file=$1 tmp h rc; shift
  [[ -f $file ]] || return 0
  backup "$file"
  tmp=$(mktemp) || return 1
  cat "$file" >"$tmp"
  for h; do ssh-keygen -q -f "$tmp" -R "$h" >/dev/null 2>&1; done
  cat "$tmp" >"$file"; rc=$?
  rm -f "$tmp" "$tmp.old"
  return $rc
}

uniq_words() { tr ' ' '\n' | awk 'NF && !s[$0]++' | tr '\n' ' '; }
resolve()    { getent hosts "$1" | awk '{print $1; exit}'; }
is_ip()      { [[ $1 =~ ^[0-9.]+$ || $1 == *:* ]]; }

# Nodeliste aus corosync.conf: "name addr1 addr2 ..."
parse_nodes() {
  awk '
    /^[[:space:]]*node[[:space:]]*\{/          { innode=1; name=""; addrs=""; next }
    innode && /^[[:space:]]*name:/             { name=$2 }
    innode && /^[[:space:]]*ring[0-9]+_addr:/  { addrs=addrs" "$2 }
    innode && /\}/                             { print name addrs; innode=0 }
  ' "$PVE/corosync.conf"
}

# ---------- Fix-Funktionen ----------
relink_ak() {
  touch "$PRIV_AK" || return 1
  if [[ -f $AK && ! -L $AK ]]; then
    backup "$AK" "$PRIV_AK"
    grep -vxFf "$PRIV_AK" "$AK" >>"$PRIV_AK"   # Keys übernehmen, die noch fehlen
  fi
  ln -sfn "$PRIV_AK" "$AK"
}

relink_kh() {
  backup "$SYS_KH"
  touch "$PRIV_KH" && ln -sfn "$PRIV_KH" "$SYS_KH"
}

regen_pub() {
  backup "$KEY.pub"
  ssh-keygen -y -P '' -f "$KEY" | sed "s/\$/ root@$NODE/" >"$KEY.pub"
}

add_pub() {
  backup "$PRIV_AK"
  append_line "$PRIV_AK" "$(cat "$KEY.pub")"
}

fix_sshd() {
  backup "$DROPIN"
  printf '%s\n' '# angelegt von pve-ssh-doctor – PVE-Cluster braucht root-Login per Key zwischen den Nodes' \
    'PermitRootLogin prohibit-password' 'PubkeyAuthentication yes' >"$DROPIN"
  if ! sshd -t; then rm -f "$DROPIN"; return 1; fi
  systemctl reload ssh || return 1
  if [[ -n $(check_sshd) ]]; then
    info "Problem besteht weiter – vermutlich ein Match-Block oder AuthorizedKeysFile in sshd_config"
    return 1
  fi
}

fix_own_hostkeys() {
  local f h k out
  if (( ${#STALE_HOSTS[@]} )); then
    for f in "${KH_FILES[@]}"; do kh_remove "$f" "${STALE_HOSTS[@]}" || return 1; done
  fi
  backup "$PRIV_KH"
  out=$(pvecm updatecerts 2>&1) || { info "pvecm updatecerts: $out"; return 1; }
  # Was updatecerts nicht einträgt (z. B. weitere Ring-IPs), selbst ergänzen
  for h in $OWN_HOSTS; do
    [[ -n $(kh_keys "$h" "$PRIV_KH") ]] && continue
    for k in /etc/ssh/ssh_host_*_key.pub; do
      append_line "$PRIV_KH" "$h $(awk '{print $1" "$2}' "$k")"
    done
  done
}

# Gibt Probleme der effektiven sshd-Config aus (leer = ok)
check_sshd() {
  local cfg prl pka
  cfg=$(sshd -T -C "user=root,host=$PEER,addr=$PEERIP" 2>/dev/null) \
    || { echo "sshd -T fehlgeschlagen (Config-Fehler? 'sshd -t' prüfen)"; return; }
  prl=$(awk '$1=="permitrootlogin"{print $2}' <<<"$cfg")
  pka=$(awk '$1=="pubkeyauthentication"{print $2}' <<<"$cfg")
  [[ $prl =~ ^(yes|prohibit-password|without-password)$ ]] || echo "PermitRootLogin=$prl"
  [[ $pka == yes ]] || echo "PubkeyAuthentication=$pka"
  grep -q '\.ssh/authorized_keys' <<<"$(awk '$1=="authorizedkeysfile"' <<<"$cfg")" \
    || echo "AuthorizedKeysFile enthält nicht .ssh/authorized_keys"
}

ssh_test() { # ssh_test fail|warn "Label" ssh-args...
  local lvl=$1 label=$2 out rc why; shift 2
  out=$(ssh "${SSH_OPTS[@]}" "$@" true 2>&1 </dev/null); rc=$?
  (( rc == 0 )) && { ok "$label"; return 0; }
  case $out in
    *"IDENTIFICATION HAS CHANGED"*)                         why="Hostkey geändert – veralteter known_hosts-Eintrag" ;;
    *"host key is known"*|*"Host key verification failed"*) why="Hostkey unbekannt – fehlt in known_hosts" ;;
    *"Permission denied"*)  why="Login abgelehnt – Key fehlt beim Ziel oder sshd dort verbietet root (Script auf dem Ziel laufen lassen)" ;;
    *"Could not resolve"*)  why="Name nicht auflösbar" ;;
    *"refused"*)            why="Verbindung abgelehnt – läuft sshd auf dem Ziel?" ;;
    *"timed out"*|*"No route"*|*"unreachable"*) why="nicht erreichbar (Netz/Firewall)" ;;
    *)                      why="Fehler (rc=$rc)" ;;
  esac
  "$lvl" "$label: $why"
  info "ssh: $(head -n1 <<<"$out")"
  return 1
}

# =====================================================================
[[ $EUID -eq 0 ]] || { echo "Bitte als root ausführen." >&2; exit 2; }
command -v pvecm >/dev/null || { echo "pvecm nicht gefunden – kein Proxmox-VE-Node?" >&2; exit 2; }

NODE=$(hostname -s)
printf '%spve-ssh-doctor auf %s%s  (Modus: %s)\n' "$B" "$NODE" "$N" "$( ((FIX)) && echo reparieren || echo 'nur prüfen')"

# ---------- 1. Cluster ----------
section "Cluster-Dateisystem"
if mountpoint -q "$PVE"; then ok "$PVE ist gemountet"
else fail "$PVE nicht gemountet – pve-cluster läuft nicht"; info "systemctl status pve-cluster corosync"; summary; exit 1; fi
[[ -f $PVE/corosync.conf ]] || { fail "Kein Cluster ($PVE/corosync.conf fehlt)"; summary; exit 1; }

QUORATE=0
if grep -Eq '^Quorate:[[:space:]]+Yes' <<<"$(pvecm status 2>/dev/null)"; then QUORATE=1; ok "Cluster ist quorate"
else fail "Cluster nicht quorate – /etc/pve ist read-only, Fixes dort nicht möglich"; fi

declare -A ADDRS RESOLVED
NODES=()
while read -r n a; do [[ -n $n ]] || continue; NODES+=("$n"); ADDRS[$n]=$a; done < <(parse_nodes)
(( ${#NODES[@]} )) || { fail "Keine Nodes in corosync.conf gefunden"; summary; exit 1; }
if [[ -n ${ADDRS[$NODE]+x} ]]; then ok "$NODE steht in corosync.conf (Nodes: ${NODES[*]})"
else fail "Hostname '$NODE' steht nicht in corosync.conf (${NODES[*]}) – Hostname geändert?"; summary; exit 1; fi

NEWMODE=0
compgen -G "$PVE/nodes/*/ssh_known_hosts" >/dev/null && NEWMODE=1

# ---------- 2. Namensauflösung ----------
section "Namensauflösung"
for n in "${NODES[@]}"; do
  ip=$(resolve "$n")
  if [[ -z $ip ]]; then
    fail "$n: nicht auflösbar"; info "z. B. in /etc/hosts: ${ADDRS[$n]%% *} $n"; continue
  fi
  RESOLVED[$n]=$ip
  if [[ $n == "$NODE" && ( $ip == 127.* || $ip == ::1 ) ]]; then
    fail "$n (dieser Node) löst auf $ip auf – PVE braucht die echte IP in /etc/hosts"
  elif [[ " ${ADDRS[$n]} " == *" $ip "* ]]; then
    ok "$n → $ip (= Corosync-Adresse)"
  else
    warn "$n → $ip, Corosync nutzt ${ADDRS[$n]}"
    info "ok bei getrenntem Management-/Cluster-Netz, sonst /etc/hosts prüfen"
  fi
done

# ---------- 3. sshd ----------
section "sshd"
if systemctl is-active -q ssh; then ok "sshd läuft"
else fail "sshd läuft nicht"; fix "sshd starten" systemctl enable --now ssh; fi

PEER=$NODE
for n in "${NODES[@]}"; do [[ $n != "$NODE" ]] && { PEER=$n; break; }; done
PEERIP=${ADDRS[$PEER]%% *}
is_ip "$PEERIP" || PEERIP=$(resolve "$PEERIP")
probs=$(check_sshd)
if [[ -z $probs ]]; then
  ok "root-Login per Pubkey erlaubt (effektive Config für Zugriff von $PEER/$PEERIP)"
else
  while read -r p; do fail "sshd: $p"; done <<<"$probs"
  if grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
    fix "Drop-in $DROPIN anlegen (PermitRootLogin prohibit-password, PubkeyAuthentication yes), sshd neu laden" fix_sshd
  else
    info "sshd_config hat kein Include für sshd_config.d – bitte manuell anpassen"
  fi
fi

if compgen -G "/etc/ssh/ssh_host_*_key.pub" >/dev/null; then ok "Hostkeys in /etc/ssh vorhanden"
else fail "keine Hostkeys in /etc/ssh"; fix "Hostkeys erzeugen (ssh-keygen -A)" ssh-keygen -A; fi

# ---------- 4. Root-Key ----------
section "Root-SSH-Schlüssel"
if [[ -n $(find /root -maxdepth 0 -perm /022) ]]; then
  fail "/root ist für group/other beschreibbar (sshd StrictModes verweigert dann Keys)"
  fix "chmod go-w /root" chmod go-w /root
fi
if [[ ! -d $RSSH ]]; then
  fail "$RSSH fehlt"; fix "$RSSH anlegen" install -d -m 700 "$RSSH"
elif [[ -n $(find "$RSSH" -maxdepth 0 -perm /022) ]]; then
  fail "$RSSH ist für group/other beschreibbar"; fix "chmod 700 $RSSH" chmod 700 "$RSSH"
else
  ok "$RSSH Rechte ok"
fi

if [[ ! -f $KEY ]]; then
  fail "$KEY fehlt (PVE nutzt den RSA-Key von root)"
  fix "neuen RSA-Key erzeugen" ssh-keygen -q -t rsa -b 4096 -N '' -C "root@$NODE" -f "$KEY"
else
  if [[ -n $(find "$KEY" -perm /077) ]]; then
    fail "$KEY ist für group/other lesbar (ssh verweigert ihn)"; fix "chmod 600 $KEY" chmod 600 "$KEY"
  fi
  derived=$(ssh-keygen -y -P '' -f "$KEY" 2>/dev/null | awk '{print $2}')
  if [[ -z $derived ]]; then
    fail "$KEY nicht lesbar (Passphrase oder defekt) – BatchMode-SSH geht so nicht"
  elif [[ ! -f $KEY.pub || $(awk '{print $2}' "$KEY.pub") != "$derived" ]]; then
    fail "$KEY.pub fehlt oder passt nicht zum privaten Key"; fix "$KEY.pub aus privatem Key neu erzeugen" regen_pub
  else
    ok "$KEY und .pub vorhanden und passend"
  fi
fi
MYPUB=$(awk '{print $2}' "$KEY.pub" 2>/dev/null)

# ---------- 5. authorized_keys ----------
section "authorized_keys"
if [[ -L $AK && $(readlink -f "$AK") == "$PRIV_AK" ]]; then
  ok "$AK → $PRIV_AK"
elif [[ -L $AK ]]; then
  fail "$AK zeigt auf $(readlink "$AK") statt $PRIV_AK"; fixpve "Symlink korrigieren" relink_ak
elif [[ -f $AK ]]; then
  fail "$AK ist eine normale Datei statt Symlink auf $PRIV_AK"
  fixpve "Keys nach $PRIV_AK übernehmen und Symlink setzen" relink_ak
else
  fail "$AK fehlt"; fixpve "Symlink auf $PRIV_AK anlegen" relink_ak
fi

if [[ -n $MYPUB ]]; then
  if grep -qF "$MYPUB" "$PRIV_AK" 2>/dev/null; then ok "eigener Root-Pubkey steht in $PRIV_AK"
  else fail "eigener Root-Pubkey fehlt in $PRIV_AK – andere Nodes lassen $NODE nicht rein"; fixpve "Pubkey eintragen" add_pub; fi
fi

# ---------- 6. eigene Hostkeys ----------
section "Eigene Hostkeys im Cluster"
if [[ -L $SYS_KH && $(readlink -f "$SYS_KH") == "$PRIV_KH" ]]; then
  ok "$SYS_KH → $PRIV_KH"
else
  if (( NEWMODE )); then warn "$SYS_KH ist kein Symlink auf $PRIV_KH (PVE intern nutzt Per-Node-Dateien, für 'ssh root@node' trotzdem relevant)"
  else fail "$SYS_KH ist kein Symlink auf $PRIV_KH"; fi
  fixpve "Symlink setzen (alte Datei wird gesichert)" relink_kh
fi

OWN_HOSTS=$(echo "$NODE ${ADDRS[$NODE]} ${RESOLVED[$NODE]:-}" | uniq_words)
OWN_REF=$(awk '{print $1" "$2}' /etc/ssh/ssh_host_*_key.pub 2>/dev/null)
KH_FILES=("$PRIV_KH")
(( NEWMODE )) && KH_FILES+=("$PVE/nodes/$NODE/ssh_known_hosts")
STALE_HOSTS=()
NEED_UPDATE=0
for f in "${KH_FILES[@]}"; do
  for h in $OWN_HOSTS; do
    [[ $f == "$PVE/nodes/"* && $h != "$NODE" ]] && continue   # Per-Node-Datei kennt nur den Namen
    entries=$(kh_keys "$h" "$f")
    if [[ -z $entries ]]; then
      if [[ $h == "$NODE" ]]; then fail "$f: kein Eintrag für $h"; else warn "$f: kein Eintrag für $h"; fi
      NEED_UPDATE=1
    elif has_stale "$entries" "$OWN_REF"; then
      fail "$f: veralteter Hostkey für $h (passt nicht zu /etc/ssh/ssh_host_*_key.pub)"
      STALE_HOSTS+=("$h"); NEED_UPDATE=1
    else
      ok "$f: $h korrekt"
    fi
  done
done
(( NEED_UPDATE )) && fixpve "veraltete Einträge für $NODE entfernen, 'pvecm updatecerts' ausführen, fehlende ergänzen" fix_own_hostkeys

# ---------- 7. Hostkeys der anderen Nodes ----------
section "Hostkeys der anderen Nodes"
for n in "${NODES[@]}"; do
  [[ $n == "$NODE" ]] && continue
  hosts=$(echo "$n ${ADDRS[$n]} ${RESOLVED[$n]:-}" | uniq_words)
  addr=${ADDRS[$n]%% *}

  ref_pmx=""
  [[ -s $PVE/nodes/$n/ssh_known_hosts ]] && ref_pmx=$(awk '!/^[#@]/ && NF>=3 {print $2" "$3}' "$PVE/nodes/$n/ssh_known_hosts")
  ref_live=""
  if (( CONNECT )); then
    ref_live=$(ssh-keyscan -T 3 "$addr" 2>/dev/null | awk '!/^[#@]/ && NF>=3 {print $2" "$3}')
    [[ -z $ref_live ]] && warn "$n ($addr): ssh-keyscan ohne Antwort – Port 22 erreichbar?"
  fi
  if [[ -n $ref_pmx && -n $ref_live ]]; then
    if has_stale "$ref_pmx" "$ref_live"; then
      fail "$n: im Cluster veröffentlichter Hostkey ≠ tatsächlicher Hostkey – Node neu installiert? Script auf $n mit --fix ausführen"
    else
      ok "$n: veröffentlichter Hostkey passt zum Live-Key"
    fi
  fi

  ref=${ref_live:-$ref_pmx}
  [[ -n $ref ]] || { warn "$n: keine Referenz für den Hostkey – übersprungen"; continue; }
  [[ -z $(kh_keys "$n" "$PRIV_KH") ]] && warn "$PRIV_KH: kein Eintrag für $n – Script auf $n mit --fix ausführen"

  for f in "$PRIV_KH" "$USER_KH"; do
    [[ -f $f ]] || continue
    stale=()
    for h in $hosts; do
      entries=$(kh_keys "$h" "$f")
      [[ -n $entries ]] && has_stale "$entries" "$ref" && stale+=("$h")
    done
    if (( ${#stale[@]} )); then
      fail "$f: veralteter Hostkey für ${stale[*]}"
      if [[ $f == "$PRIV_KH" ]]; then
        fixpve "Einträge für ${stale[*]} aus $f entfernen (Node $n trägt sich beim eigenen --fix neu ein)" kh_remove "$f" "${stale[@]}"
      else
        fix "Einträge für ${stale[*]} aus $f entfernen" kh_remove "$f" "${stale[@]}"
      fi
    else
      ok "$f: Einträge für $n ok"
    fi
  done
done

# ---------- 8. Verbindungstest ----------
if (( CONNECT )); then
  section "SSH-Verbindungstest von $NODE aus"
  for n in "${NODES[@]}"; do
    [[ $n == "$NODE" ]] && continue
    addr=${ADDRS[$n]%% *}
    ssh_test fail "$n per Name" "root@$n"
    ssh_test fail "$n per $addr mit HostKeyAlias=$n (wie PVE intern)" -o HostKeyAlias="$n" "root@$addr"
    ssh_test warn "$n per $addr ohne Alias" "root@$addr"
  done
fi

summary

if (( FIX && NFIXED )); then
  printf '\n%s== Nachprüfung ==%s\n' "$B" "$N"
  args=(-q); (( CONNECT )) || args+=(--no-connect)
  bash "$0" "${args[@]}"
  rc=$?
  (( rc )) && echo "Hinweis: Manche Fehler verschwinden erst, wenn das Script auf ALLEN Nodes mit --fix lief."
  exit $rc
fi

(( NFAIL == 0 )) && exit 0 || exit 1
