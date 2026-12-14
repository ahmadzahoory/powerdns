#!/usr/bin/env bash
# Run from Google Cloud Shell. Intended for fresh Ubuntu 24.04 PowerDNS 4.x lab.
set -uo pipefail
ZONE=${ZONE:-us-central1-a}
PROJECT=${PROJECT:-$(gcloud config get-value project 2>/dev/null)}
if [[ -z "$PROJECT" || "$PROJECT" == '(unset)' ]]; then echo 'Set a GCP project first: gcloud config set project PROJECT_ID'; exit 1; fi
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/common" <<'COMMON'
set -uo pipefail
export LC_ALL=C
labels=() results=() details=()
record() { labels+=("$1"); results+=("$2"); details+=("$3"); printf '\n[%s] %s: %s\n' "$2" "$1" "$3"; }
run() {
 local label=$1 rc; shift
 printf '\n--- %s ---\n$ ' "$label"; printf '%q ' "$@"; printf '\n'
 "$@"; rc=$?
 if ((rc==0)); then record "$label" PASS 'exit=0'; else record "$label" FAIL "exit=$rc"; fi
 return "$rc"
}
summary() {
 local i pass=0 fail=0
 printf '\n%-46s | %-6s | %s\n' 'CHECK' 'RESULT' 'ACTUAL OUTPUT / DETAIL'
 printf '%s\n' '---------------------------------------------------------------------------------------------------------'
 for i in "${!labels[@]}"; do
  printf '%-46s | %-6s | %s\n' "${labels[i]}" "${results[i]}" "${details[i]}"
  if [[ ${results[i]} == PASS ]]; then ((pass+=1)); else ((fail+=1)); fi
 done
 printf '\nTOTAL=%d PASS=%d FAIL=%d\n' "$((pass+fail))" "$pass" "$fail"
 ((fail==0))
}
# Compare exact RDATA, status and authoritative flag; show full dig output.
query() {
 local label=$1 server=$2 name=$3 type=$4 wantstatus=$5 expected=$6 mode=$7 ttl=$8
 local out rc status flags actual values ok=1
 local -a args=(dig "@$server" "$name" "$type" +time=3 +tries=1)
 [[ $mode == auth ]] && args+=(+norecurse)
 printf '\n--- %s ---\n$ ' "$label"; printf '%q ' "${args[@]}"; printf '\n'
 out=$("${args[@]}" 2>&1); rc=$?; printf '%s\n' "$out"
 status=$(sed -n 's/.*status: \([A-Z]*\),.*/\1/p' <<< "$out" | head -1)
 flags=$(sed -n 's/^;; flags: \([^;]*\);.*/\1/p' <<< "$out" | head -1)
 values=$(awk -v t="$type" '$0 !~ /^;/ && $3=="IN" && $4==t { $1=$2=$3=$4=""; sub(/^ +/,""); print }' <<< "$out")
 actual=$(paste -sd ';' <<< "$values")
 [[ $rc == 0 && $status == "$wantstatus" ]] || ok=0
 if [[ $mode == auth && $wantstatus != REFUSED ]]; then [[ " $flags " == *' aa '* ]] || ok=0; fi
 if [[ $mode == recur ]]; then [[ " $flags " == *' ra '* ]] || ok=0; fi
 case "$expected" in
  ANY) [[ -n $values ]] || ok=0;;
  SOA) [[ $values =~ ^ns1\.lab\.test\.\ [^[:space:]]+\ [0-9]+\ [0-9]+\ [0-9]+\ [0-9]+\ [0-9]+$ ]] || ok=0;;
  NONE) [[ -z $values ]] || ok=0;;
  *) [[ $values == "$expected" ]] || ok=0;;
 esac
 if [[ $ttl != '-' ]]; then awk -v t="$type" -v ttl="$ttl" '$0 !~ /^;/ && $3=="IN" && $4==t {n++; if ($2!=ttl) bad=1} END {exit !(n && !bad)}' <<< "$out" || ok=0; fi
 if ((ok)); then record "$label" PASS "${status:-NO RESPONSE}; ${actual:-no answer}"; else record "$label" FAIL "${status:-NO RESPONSE}; ${actual:-no answer}; expected $wantstatus / $expected"; fi
}
COMMON
cat "$WORK/common" > "$WORK/auth"
cat >> "$WORK/auth" <<'AUTH'
pdns() { sudo -u pdns pdnsutil "$@"; }
main() {
 run 'Authoritative service active' sudo systemctl is-active pdns || return
 run 'PowerDNS version' pdns_server --version || return
 # Fresh zones only: never overwrite an existing zone.
 local zones
 zones=$(pdns list-all-zones) || { record 'Read existing zones' FAIL 'pdnsutil failed'; return 1; }
 if grep -Eq '^(lab\.test|0\.168\.192\.in-addr\.arpa)\.?$' <<< "$zones"; then record 'Fresh zone precheck' FAIL 'Target zone already exists; no changes made'; return 1; fi
 record 'Fresh zone precheck' PASS 'Both target zones absent'
 echo '========== TASK 3: FORWARD ZONE =========='
 run 'Create forward zone' pdns create-zone lab.test ns1.lab.test. || return
 for pair in ns1:192.168.0.10 recursor:192.168.0.20 client:192.168.0.100 web:192.168.0.100 app:192.168.0.100 mail:192.168.0.100 health:192.168.0.100; do
  run "Add A ${pair%%:*}" pdns add-record lab.test "${pair%%:*}" A 300 "${pair#*:}" || return
 done
 run 'Add CNAME www' pdns add-record lab.test www CNAME 300 web.lab.test. || return
 run 'Add apex MX' pdns add-record lab.test lab.test MX 300 '10 mail.lab.test.' || return
 run 'Add apex TXT' pdns add-record lab.test lab.test TXT 300 '"PowerDNS LMDB Lab"' || return
 run 'List forward zone' pdns list-zone lab.test || return
 run 'Validate forward zone' pdns check-zone lab.test || return
 echo '========== TASK 4: REVERSE ZONE =========='
 run 'Create reverse zone' pdns create-zone 0.168.192.in-addr.arpa ns1.lab.test. || return
 for pair in 10:ns1 20:recursor 100:client; do
  run "Add PTR ${pair%%:*}" pdns add-record 0.168.192.in-addr.arpa "${pair%%:*}" PTR 300 "${pair#*:}.lab.test." || return
 done
 run 'List reverse zone' pdns list-zone 0.168.192.in-addr.arpa || return
 run 'Validate reverse zone' pdns check-zone 0.168.192.in-addr.arpa || return
 run 'List all zones' pdns list-all-zones || return
 run 'Restart Authoritative' sudo systemctl restart pdns || return
 run 'Authoritative active after restart' sudo systemctl is-active pdns || return
 echo '========== TASK 5: AUTHORITATIVE TESTS =========='
 query 'Forward SOA' 192.168.0.10 lab.test SOA NOERROR SOA auth -
 query 'Forward NS' 192.168.0.10 lab.test NS NOERROR ns1.lab.test. auth -
 for pair in ns1:192.168.0.10 recursor:192.168.0.20 client:192.168.0.100 web:192.168.0.100 app:192.168.0.100 mail:192.168.0.100 health:192.168.0.100; do
  query "A ${pair%%:*}" 192.168.0.10 "${pair%%:*}.lab.test" A NOERROR "${pair#*:}" auth 300
 done
 query 'CNAME www' 192.168.0.10 www.lab.test CNAME NOERROR web.lab.test. auth 300
 query 'MX apex' 192.168.0.10 lab.test MX NOERROR '10 mail.lab.test.' auth 300
 query 'TXT apex' 192.168.0.10 lab.test TXT NOERROR '"PowerDNS LMDB Lab"' auth 300
 query 'Reverse SOA' 192.168.0.10 0.168.192.in-addr.arpa SOA NOERROR SOA auth -
 query 'Reverse NS' 192.168.0.10 0.168.192.in-addr.arpa NS NOERROR ns1.lab.test. auth -
 for pair in 10:ns1 20:recursor 100:client; do
  query "PTR ${pair%%:*}" 192.168.0.10 "${pair%%:*}.0.168.192.in-addr.arpa" PTR NOERROR "${pair#*:}.lab.test." auth 300
 done
 query 'Nonexistent name' 192.168.0.10 ftp.lab.test A NXDOMAIN NONE auth -
 query 'External query refused' 192.168.0.10 google.com A REFUSED NONE auth -
}
main; summary
AUTH
cat "$WORK/common" > "$WORK/recur"
cat >> "$WORK/recur" <<'RECUR'
main() {
 echo '========== TASK 6: RECURSOR =========='
 run 'Update packages' sudo apt-get update || return
 run 'Install Recursor and DNS utilities' sudo apt-get install -y pdns-recursor dnsutils || return
 run 'Recursor version' pdns_recursor --version || return
 local backup=/etc/powerdns/recursor.conf.bak.$(date +%Y%m%d-%H%M%S)
 run 'Back up configuration' sudo cp -a /etc/powerdns/recursor.conf "$backup" || return
 run 'Stop Recursor' sudo systemctl stop pdns-recursor || return
 printf '\n--- Write Recursor configuration ---\n$ sudo tee /etc/powerdns/recursor.conf\n'
 if sudo tee /etc/powerdns/recursor.conf <<'CONFIG'
# PowerDNS Recursor - unsigned DNS lab
local-address=192.168.0.20,127.0.0.1
local-port=53
allow-from=192.168.0.0/24,127.0.0.0/8
forward-zones=lab.test=192.168.0.10:53,0.168.192.in-addr.arpa=192.168.0.10:53
serve-rfc1918=no
dnssec=off
loglevel=4
CONFIG
 then record 'Write Recursor configuration' PASS 'Configuration written'; else record 'Write Recursor configuration' FAIL 'Unable to write'; sudo cp -a "$backup" /etc/powerdns/recursor.conf; sudo systemctl restart pdns-recursor; return 1; fi
 if ! run 'Validate Recursor configuration' sudo pdns_recursor --config=check; then sudo cp -a "$backup" /etc/powerdns/recursor.conf; sudo systemctl restart pdns-recursor; return 1; fi
 run 'Enable Recursor' sudo systemctl enable pdns-recursor || return
 if ! run 'Restart Recursor' sudo systemctl restart pdns-recursor; then sudo journalctl -u pdns-recursor -n 50 --no-pager; sudo cp -a "$backup" /etc/powerdns/recursor.conf; sudo systemctl restart pdns-recursor; return 1; fi
 run 'Recursor service status' sudo systemctl --no-pager status pdns-recursor || return
 run 'Recursor listening TCP/UDP 53' bash -c 'o=$(sudo ss -H -tulpn "sport = :53"); printf "%s\n" "$o"; for ip in 192.168.0.20 127.0.0.1; do for proto in tcp udp; do awk -v ip="$ip:53" -v p="$proto" '\''$1==p && $5==ip && /pdns_recursor/ {found=1} END {exit !found}'\'' <<< "$o" || exit 1; done; done' || true
 run 'Recursor journal' sudo journalctl -u pdns-recursor -n 50 --no-pager || true
 query 'Forwarded internal A' 192.168.0.20 web.lab.test A NOERROR 192.168.0.100 recur -
 query 'Forwarded reverse PTR' 192.168.0.20 100.0.168.192.in-addr.arpa PTR NOERROR client.lab.test. recur -
 query 'Internal NXDOMAIN' 192.168.0.20 ftp.lab.test A NXDOMAIN NONE recur -
 query 'External recursion google.com' 192.168.0.20 google.com A NOERROR ANY recur -
}
main; summary
RECUR
for f in auth recur; do bash -n "$WORK/$f" || exit 1; done
LOG="powerdns-tasks-3-6-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOG") 2>&1
printf 'Project: %s | Zone: %s\n' "$PROJECT" "$ZONE"
remote() { gcloud compute ssh "$1" --project="$PROJECT" --zone="$ZONE" --tunnel-through-iap --command='bash -s' < "$2"; }
remote dnsauth "$WORK/auth"; auth_rc=$?
if ((auth_rc==0)); then remote dnsrecur "$WORK/recur"; recur_rc=$?; else recur_rc=125; echo 'Recursor stage skipped because Authoritative stage failed.'; fi
printf '\n%-30s | %-8s\n' 'FINAL LAB STAGE' 'RESULT'
printf '%s\n' '---------------------------------------------'
printf '%-30s | %s\n' 'Tasks 3-5: dnsauth' "$( ((auth_rc==0)) && echo PASS || echo FAIL )"
case "$recur_rc" in 0) s=PASS;; 125) s=SKIPPED;; *) s=FAIL;; esac
printf '%-30s | %s\n' 'Task 6: dnsrecur' "$s"
printf '\nFull command output and detailed test tables: %s\n' "$LOG"
((auth_rc==0 && recur_rc==0))
