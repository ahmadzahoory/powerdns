#!/usr/bin/env bash
# Run locally on dnsauth (PowerDNS Authoritative 4.x).
# Fresh zones or explicit --repair mode. No Recursor installation or SSH operations.
MODE=${1:-fresh}
if [[ $MODE != fresh && $MODE != --repair ]]; then echo "Usage: $0 [--repair]"; exit 2; fi
set -uo pipefail
LOG="powerdns-tasks-3-5-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOG") 2>&1
printf 'Server: %s | Log: %s\n' "$(hostname)" "$LOG"
set -uo pipefail
export LC_ALL=C
labels=() results=() details=()
record() { labels+=("$1"); results+=("$2"); details+=("$3"); printf '\n[%s] %s: %s\n' "$2" "$1" "$3"; }
run() {
 local label=$1 rc; shift
 printf '\n--- %s ---\n$ ' "$label"; if [[ $1 == pdns ]]; then printf 'sudo -u pdns pdnsutil '; printf '%q ' "${@:2}"; else printf '%q ' "$@"; fi; printf '\n'
 local tmp
 tmp=$(mktemp) || { record "$label" FAIL 'Cannot create temporary output file'; return 1; }
 "$@" 2>&1 | tee "$tmp"; rc=${PIPESTATUS[0]}
 local detail
 detail=$(awk 'NF {last=$0} END {print last}' "$tmp")
 rm -f "$tmp"
 if ((rc==0)); then record "$label" PASS "exit=0; ${detail:-no output}"; else record "$label" FAIL "exit=$rc; ${detail:-no output}"; fi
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
 values=$(awk -v t="$type" '/^;; ANSWER SECTION:/ {a=1; next} /^;;/ {a=0} a && $3=="IN" && $4==t { $1=$2=$3=$4=""; sub(/^ +/,""); print }' <<< "$out")
 actual=$(paste -sd ';' <<< "$values")
 [[ $rc == 0 && $status == "$wantstatus" ]] || ok=0
 if [[ $mode == auth && $wantstatus != REFUSED ]]; then [[ " $flags " == *' aa '* ]] || ok=0; fi
 if [[ $mode == recur ]]; then [[ " $flags " == *' ra '* ]] || ok=0; fi
 case "$expected" in
  ANY) [[ -n $values ]] || ok=0;;
  SOA) [[ $values =~ ^[^[:space:]]+\ [^[:space:]]+\ [0-9]+\ [0-9]+\ [0-9]+\ [0-9]+\ [0-9]+$ ]] || ok=0;;
  NONE) [[ -z $values ]] || ok=0;;
  *) [[ $values == "$expected" ]] || ok=0;;
 esac
 if [[ $ttl != '-' ]]; then awk -v t="$type" -v ttl="$ttl" '/^;; ANSWER SECTION:/ {a=1; next} /^;;/ {a=0} a && $3=="IN" && $4==t {n++; if ($2!=ttl) bad=1} END {exit !(n && !bad)}' <<< "$out" || ok=0; fi
 if ((ok)); then record "$label" PASS "${status:-NO RESPONSE}; ${actual:-no answer}"; else record "$label" FAIL "${status:-NO RESPONSE}; ${actual:-no answer}; expected $wantstatus / $expected"; fi
}
pdns() { sudo -u pdns pdnsutil "$@"; }
main() {
 run 'Required commands' bash -c 'command -v pdnsutil && command -v dig && command -v pdns_server' || return
 run 'Authoritative IP present' bash -c 'ip -4 -o addr show | grep -F " 192.168.0.10/"' || return
 run 'Authoritative service active'  sudo systemctl is-active pdns || return
 run 'PowerDNS version' bash -c '
   output=$(pdns_server --version 2>&1); rc=$?
   printf "%s\n" "$output"
   if [[ $rc != 0 && $rc != 99 ]]; then exit "$rc"; fi
   version=$(printf "%s\n" "$output" | grep -m1 -E "PowerDNS Authoritative Server [0-9]+\.[0-9]+") || exit 1
   printf "Detected: %s (original exit=%s)\n" "$version" "$rc"
 ' || return
 local zones forward reverse serial=2026121401
 zones=$(pdns list-all-zones) || { record 'Read existing zones' FAIL 'pdnsutil failed'; return 1; }
 forward=0; reverse=0
 grep -Eq '^lab\.test\.?$' <<< "$zones" && forward=1
 grep -Eq '^0\.168\.192\.in-addr\.arpa\.?$' <<< "$zones" && reverse=1
 if [[ $MODE == --repair ]]; then
  if (( !forward || !reverse )); then record 'Repair precheck' FAIL 'Both existing lab zones required'; return 1; fi
  record 'Repair precheck' PASS 'Both lab zones exist'
  local backup
  backup=$(mktemp -d ./powerdns-zone-backup-XXXXXXXX) || return 1
  pdns list-zone lab.test > "$backup/forward.zone" || return 1
  pdns list-zone 0.168.192.in-addr.arpa > "$backup/reverse.zone" || return 1
  record 'Zone record backup' PASS "$backup (record exports only)"
  # Preserve any higher existing serial by refusing to lower it.
  local old
  for old in $(awk '$4=="SOA" {print $7}' "$backup/forward.zone" "$backup/reverse.zone"); do
   if [[ ! $old =~ ^[0-9]+$ ]] || (( old >= 4294967295 )); then record 'SOA serial check' FAIL "Unsupported serial: $old"; return 1; fi
   if (( old >= serial )); then serial=$((old+1)); fi
  done
  for typ in MX TXT; do
   if awk -v t="$typ" '$1=="lab.test.lab.test" || $1=="lab.test.lab.test." {if ($4==t) found=1} END {exit !found}' "$backup/forward.zone"; then
    run "Remove misplaced $typ" pdns delete-rrset lab.test lab.test "$typ" || return
   fi
  done
 else
  if ((forward || reverse)); then record 'Fresh zone precheck' FAIL 'Existing zone detected; use --repair for the previous lab deployment'; return 1; fi
  record 'Fresh zone precheck' PASS 'Both target zones absent'
 fi
 echo '========== TASK 3: FORWARD ZONE =========='
 if [[ $MODE == fresh ]]; then
  run 'Create forward zone' pdns create-zone lab.test ns1.lab.test. || return
  for pair in ns1:192.168.0.10 recursor:192.168.0.20 client:192.168.0.100 web:192.168.0.100 app:192.168.0.100 mail:192.168.0.100 health:192.168.0.100; do
   run "Add A ${pair%%:*}" pdns add-record lab.test "${pair%%:*}" A 300 "${pair#*:}" || return
  done
  run 'Add CNAME www' pdns add-record lab.test www CNAME 300 web.lab.test. || return
 fi
 run 'Set apex MX' pdns replace-rrset lab.test @ MX 300 '10 mail.lab.test.' || return
 run 'Set apex TXT' pdns replace-rrset lab.test @ TXT 300 '"PowerDNS LMDB Lab"' || return
 run 'Set forward SOA' pdns replace-rrset lab.test @ SOA 3600 "ns1.lab.test. hostmaster.lab.test. $serial 10800 3600 604800 3600" || return
 run 'List forward zone' pdns list-zone lab.test || return
 run 'Validate forward zone' pdns check-zone lab.test || return
 echo '========== TASK 4: REVERSE ZONE =========='
 if [[ $MODE == fresh ]]; then
  run 'Create reverse zone' pdns create-zone 0.168.192.in-addr.arpa ns1.lab.test. || return
  for pair in 10:ns1 20:recursor 100:client; do
   run "Add PTR ${pair%%:*}" pdns add-record 0.168.192.in-addr.arpa "${pair%%:*}" PTR 300 "${pair#*:}.lab.test." || return
  done
 fi
 run 'Set reverse SOA' pdns replace-rrset 0.168.192.in-addr.arpa @ SOA 3600 "ns1.lab.test. hostmaster.lab.test. $serial 10800 3600 604800 3600" || return
 run 'List reverse zone' pdns list-zone 0.168.192.in-addr.arpa || return
 run 'Validate reverse zone' pdns check-zone 0.168.192.in-addr.arpa || return
 run 'List all zones' pdns list-all-zones || return
 run 'Restart Authoritative' sudo systemctl restart pdns || return
 run 'Authoritative active after restart' sudo systemctl is-active pdns || return
 echo '========== TASK 5: AUTHORITATIVE TESTS =========='
 query 'Forward SOA' 192.168.0.10 lab.test SOA NOERROR "ns1.lab.test. hostmaster.lab.test. $serial 10800 3600 604800 3600" auth 3600
 query 'Forward NS' 192.168.0.10 lab.test NS NOERROR ns1.lab.test. auth -
 for pair in ns1:192.168.0.10 recursor:192.168.0.20 client:192.168.0.100 web:192.168.0.100 app:192.168.0.100 mail:192.168.0.100 health:192.168.0.100; do
  query "A ${pair%%:*}" 192.168.0.10 "${pair%%:*}.lab.test" A NOERROR "${pair#*:}" auth 300
 done
 query 'CNAME www' 192.168.0.10 www.lab.test CNAME NOERROR web.lab.test. auth 300
 query 'MX apex' 192.168.0.10 lab.test MX NOERROR '10 mail.lab.test.' auth 300
 query 'TXT apex' 192.168.0.10 lab.test TXT NOERROR '"PowerDNS LMDB Lab"' auth 300
 query 'Reverse SOA' 192.168.0.10 0.168.192.in-addr.arpa SOA NOERROR "ns1.lab.test. hostmaster.lab.test. $serial 10800 3600 604800 3600" auth 3600
 query 'Reverse NS' 192.168.0.10 0.168.192.in-addr.arpa NS NOERROR ns1.lab.test. auth -
 for pair in 10:ns1 20:recursor 100:client; do
  query "PTR ${pair%%:*}" 192.168.0.10 "${pair%%:*}.0.168.192.in-addr.arpa" PTR NOERROR "${pair#*:}.lab.test." auth 300
 done
 query 'Misplaced MX absent' 192.168.0.10 lab.test.lab.test MX NXDOMAIN NONE auth -
 query 'Misplaced TXT absent' 192.168.0.10 lab.test.lab.test TXT NXDOMAIN NONE auth -
 query 'Nonexistent name' 192.168.0.10 ftp.lab.test A NXDOMAIN NONE auth -
 query 'External query refused' 192.168.0.10 google.com A REFUSED NONE auth -
}
main
rc=$?
if ((rc != 0)); then record "Remaining steps" FAIL "Execution stopped; dependent steps not run"; fi
summary
exit $?
