#!/usr/bin/env bash
# Read-only audit of Scoop bucket manifests against GitHub attestations (project.md, section 3).
#
#   audit.sh fetch DEST                   shallow-clone Main and Extras into DEST/Main, DEST/Extras
#   audit.sh run OUT.csv STEP DIR...      audit every STEP-th manifest (sorted) of each bucket checkout DIR
#   audit.sh summary OUT.csv              counts per bucket from the last row of each manifest
#   audit.sh show OUT.csv STATUS          rows with that status
#
# Needs bash, jq, openssl, git and an authenticated gh. Rerunning "run" with the same OUT.csv resumes:
# manifests with a final row are skipped, rows with status "error" are retried.
# Nothing here verifies signatures: "attested" means the API returned an attestation whose
# certificate names the repo; the repo is read from the certificate, never from the statement.

set -uo pipefail
export LC_ALL=C

DELAY="${AUDIT_DELAY:-0.25}"
MIN_REMAINING="${AUDIT_MIN_REMAINING:-100}"
MAX_CONSEC_ERRORS=5
HEADER='bucket,manifest,status,url_kind,asset_kind,hash_alg,url_repo,cert_repo,subject_ok,attestations,http,cert_workflow,note,url'

die() { echo "audit: $*" >&2; exit 2; }

emit() {
  local b=$1 m=$2 s=$3 rest
  shift 3
  rest=$(jq -rn '$ARGS.positional | @csv' --args "$@") || die "jq failed writing a row"
  printf '%s,%s,%s,%s\n' "$b" "$m" "$s" "$rest" >> "$OUT"
}

asset_kind() {
  case "${1,,}" in
    *.zip|*.7z|*.tar.gz|*.tgz|*.tar.xz|*.txz|*.tar.bz2|*.tbz2|*.tar.zst|*.tar|*.gz|*.xz|*.bz2|*.rar|*.lzma|*.zst|*.nupkg) echo archive ;;
    *.exe) echo exe ;;
    *.msi) echo msi ;;
    *) echo other ;;
  esac
}

# prints the line that follows the given OID in the openssl x509 -text output held in $CERT
cert_ext() {
  awk -v oid="$1:" 'index($0, oid) && !seen { getline v; print v; seen = 1 }' <<<"$CERT"
}

github_url_of() {
  sed -n 's#^.*\(https://github\.com/[^[:space:]]*\)$#\1#p'
}

# sets QCODE (final HTTP status, 000 on transport failure); attestations land in $TMP/atts.ndjson
query() {
  local repo=$1 hash=$2 page=1 attempt code remaining pause
  QCODE=000
  : > "$TMP/atts.ndjson"
  while :; do
    attempt=0
    while :; do
      attempt=$((attempt + 1))
      gh api -i "repos/$repo/attestations/sha256:$hash?per_page=100&page=$page" > "$TMP/resp" 2> "$TMP/err"
      code=$(awk 'NR == 1 { print $2; exit }' "$TMP/resp")
      [[ $code =~ ^[0-9]{3}$ ]] || code=000
      remaining=$(awk 'tolower($1) == "x-ratelimit-remaining:" { gsub("\r", "", $2); print $2 }' "$TMP/resp")
      [[ $remaining =~ ^[0-9]+$ ]] && LAST_REMAINING=$remaining
      case $code in
        200|404) break ;;
        000|5??|403|429)
          [[ $attempt -ge 3 ]] && break
          pause=$(awk 'tolower($1) == "retry-after:" { gsub("\r", "", $2); print $2 }' "$TMP/resp")
          [[ $pause =~ ^[0-9]+$ ]] || pause=$((attempt * 20))
          sleep "$pause"
          ;;
        *) break ;;
      esac
    done
    if [[ $code != 200 ]]; then
      if [[ $page -gt 1 ]]; then QCODE=000; else QCODE=$code; fi
      return 0
    fi
    sed '1,/^\r\?$/d' "$TMP/resp" | jq -c '.attestations[]?' >> "$TMP/atts.ndjson" || { QCODE=000; return 0; }
    if ! grep -qi '^link:.*rel="next"' "$TMP/resp"; then
      QCODE=200
      return 0
    fi
    page=$((page + 1))
    if [[ $page -gt 20 ]]; then QCODE=000; return 0; fi
    sleep "$DELAY"
  done
}

canon() {
  gh api "repos/$1" --jq .full_name 2> /dev/null | tr '[:upper:]' '[:lower:]'
}

process_manifest() {
  local bucket=$1 file=$2 name fields url hash u frag re kind repo asset eff akind alg h
  name=$(basename "$file" .json)
  [[ -n "${SEEN["$bucket,$name"]:-}" ]] && return 0

  if ! fields=$(jq -r '
      def one: if type == "array" then .[0] else . end;
      ([ {u: .url, h: .hash},
         {u: .architecture."64bit".url, h: .architecture."64bit".hash},
         {u: .architecture.arm64.url, h: .architecture.arm64.hash},
         {u: .architecture."32bit".url, h: .architecture."32bit".hash} ]
       | map(select(.u != null)) | .[0]) // {u: "", h: ""}
      | [ ((.u | one) // "" | tostring), (((.h | one) // "") | tostring) ] | join("\u001f")' "$file" 2> /dev/null); then
    emit "$bucket" "$name" parse_error "" "" "" "" "" "" "" "" "" "manifest is not valid JSON" ""
    return 0
  fi
  IFS=$'\x1f' read -r url hash <<< "$fields"

  if [[ -z $url ]]; then
    emit "$bucket" "$name" na_no_url "" "" "" "" "" "" "" "" "" "" ""
    return 0
  fi

  u=${url%%#*}
  frag=""
  [[ $url == *'#'* ]] && frag=${url#*#}
  re='^https?://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/([^?]+)'
  if [[ $u =~ $re ]]; then
    kind=release_download
    repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    asset=${BASH_REMATCH[4]}
  elif [[ $u =~ ^https?://github\.com/[^/]+/[^/]+/releases/latest/download/ ]]; then
    kind=release_latest
  elif [[ $u =~ ^https?://github\.com/ ]]; then
    kind=github_other
  else
    kind=other_host
  fi
  if [[ $kind != release_download ]]; then
    emit "$bucket" "$name" "na_$kind" "$kind" "" "" "" "" "" "" "" "" "" "$url"
    return 0
  fi

  eff=$asset
  [[ $frag == /* ]] && eff=${frag#/}
  akind=$(asset_kind "$eff")

  h=${hash,,}
  if [[ -z $h ]]; then
    alg=none
  elif [[ $h == *:* ]]; then
    alg=${h%%:*}
    h=${h#*:}
  else
    case ${#h} in 64) alg=sha256 ;; 128) alg=sha512 ;; 40) alg=sha1 ;; 32) alg=md5 ;; *) alg=unknown ;; esac
  fi
  if [[ $alg == sha256 && ! $h =~ ^[0-9a-f]{64}$ ]]; then alg=unknown; fi
  if [[ $alg == none ]]; then
    emit "$bucket" "$name" no_hash "$kind" "$akind" "$alg" "$repo" "" "" "" "" "" "" "$url"
    return 0
  fi
  if [[ $alg != sha256 ]]; then
    emit "$bucket" "$name" hash_not_sha256 "$kind" "$akind" "$alg" "$repo" "" "" "" "" "" "" "$url"
    return 0
  fi

  query "$repo" "$h"
  sleep "$DELAY"
  if [[ $QCODE != 200 && $QCODE != 404 ]]; then
    ERRORS=$((ERRORS + 1))
    emit "$bucket" "$name" error "$kind" "$akind" "$alg" "$repo" "" "" "" "$QCODE" "" "see http column" "$url"
    return 0
  fi
  ERRORS=0
  local n
  n=$(wc -l < "$TMP/atts.ndjson")
  if [[ $QCODE == 404 || $n -eq 0 ]]; then
    emit "$bucket" "$name" not_attested "$kind" "$akind" "$alg" "$repo" "" "" 0 "$QCODE" "" "" "$url"
    return 0
  fi

  local cert payload repos="" first_wf="" subj_all=yes crepo cwf matched=no note="" want san rel_n=0 rel_repo=""
  want=${repo,,}
  while IFS=$'\x1f' read -r cert payload; do
    CERT=$(printf '%s' "$cert" | base64 -d 2> /dev/null | openssl x509 -inform DER -noout -text 2> /dev/null)
    crepo=""
    cwf=""
    if [[ -n $CERT ]]; then
      crepo=$(cert_ext 1.3.6.1.4.1.57264.1.12 | github_url_of)
      crepo=${crepo#https://github.com/}
      crepo=${crepo%.git}
      if [[ -z $crepo ]]; then
        crepo=$(cert_ext 1.3.6.1.4.1.57264.1.5 | tr -d '[:space:]')
      fi
      cwf=$(cert_ext 1.3.6.1.4.1.57264.1.9 | github_url_of)
      crepo=${crepo,,}
      san=$(cert_ext "X509v3 Subject Alternative Name" | tr -d '[:space:]')
      if [[ $san == URI:https://dotcom.releases.github.com ]]; then
        rel_n=$((rel_n + 1))
        rel_repo=$(printf '%s' "$payload" | base64 -d 2> /dev/null | jq -r '.predicate.repository // empty' 2> /dev/null)
      fi
    fi
    if ! printf '%s' "$payload" | base64 -d 2> /dev/null | jq -e --arg h "$h" 'any(.subject[]?; .digest.sha256 == $h)' > /dev/null 2>&1; then
      subj_all=no
    fi
    [[ -z $first_wf ]] && first_wf=$cwf
    if [[ -n $crepo ]]; then
      case ";$repos;" in *";$crepo;"*) ;; *) repos=${repos:+$repos;}$crepo ;; esac
      if [[ $crepo == "$want" ]]; then
        matched=yes
        first_wf=$cwf
      fi
    fi
  done < <(jq -r '[ (.bundle.verificationMaterial.certificate.rawBytes // .bundle.verificationMaterial.x509CertificateChain.certificates[0].rawBytes // ""),
                    (.bundle.dsseEnvelope.payload // "") ] | join("\u001f")' "$TMP/atts.ndjson")

  if [[ -z $repos && $rel_n -gt 0 ]]; then
    emit "$bucket" "$name" release_attested "$kind" "$akind" "$alg" "$repo" "" "$subj_all" "$n" "$QCODE" "" "GitHub release attestation, no repo in certificate; statement names ${rel_repo:-nothing} (not used)" "$url"
    return 0
  fi
  if [[ -z $repos ]]; then
    emit "$bucket" "$name" unparsed "$kind" "$akind" "$alg" "$repo" "" "$subj_all" "$n" "$QCODE" "" "no repo in certificate, or bundle not inline (bundle_url only)" "$url"
    return 0
  fi
  if [[ $matched == no ]]; then
    local want_now r r_now rs
    want_now=$(canon "$repo")
    sleep "$DELAY"
    if [[ -n $want_now ]]; then
      IFS=';' read -ra rs <<< "$repos"
      for r in "${rs[@]}"; do
        r_now=$(canon "$r")
        sleep "$DELAY"
        if [[ -n $r_now && $r_now == "$want_now" ]]; then
          matched=yes
          note="renamed or transferred: certificate names $r"
          break
        fi
      done
    fi
  fi
  if [[ $matched == yes ]]; then
    emit "$bucket" "$name" attested "$kind" "$akind" "$alg" "$repo" "$repos" "$subj_all" "$n" "$QCODE" "$first_wf" "$note" "$url"
  else
    emit "$bucket" "$name" mismatch "$kind" "$akind" "$alg" "$repo" "$repos" "$subj_all" "$n" "$QCODE" "$first_wf" "" "$url"
  fi
}

cmd_fetch() {
  local dest=${1:?usage: audit.sh fetch DEST} b
  mkdir -p "$dest"
  for b in Main Extras; do
    [[ -d $dest/$b/bucket ]] || git clone --depth 1 --quiet "https://github.com/ScoopInstaller/$b" "$dest/$b" || die "clone of $b failed"
  done
}

cmd_run() {
  OUT=${1:?usage: audit.sh run OUT.csv STEP DIR...}
  local step=${2:?missing STEP}
  shift 2
  [[ $step =~ ^[1-9][0-9]*$ ]] || die "STEP must be a positive integer"
  [[ $# -gt 0 ]] || die "no bucket directories given"
  mkdir -p "$(dirname "$OUT")"
  [[ -s $OUT ]] || echo "$HEADER" > "$OUT"
  TMP=$(mktemp -d -p "$(dirname "$OUT")" audit-tmp.XXXXXX) || die "mktemp failed"
  trap 'rm -rf "$TMP"' EXIT

  LAST_REMAINING=$(gh api rate_limit --jq .resources.core.remaining) || die "gh api rate_limit failed (not logged in?)"
  [[ $LAST_REMAINING -gt $MIN_REMAINING ]] || die "only $LAST_REMAINING API calls left; rerun after the reset"

  declare -gA SEEN=()
  local b m st
  while IFS=, read -r b m st _; do
    if [[ $st != error ]]; then SEEN["$b,$m"]=1; fi
  done < <(tail -n +2 "$OUT")

  ERRORS=0
  local dir bucket idx file
  for dir in "$@"; do
    [[ -d $dir/bucket ]] || die "$dir has no bucket/ directory"
    bucket=$(basename "$dir")
    idx=0
    while IFS= read -r file; do
      idx=$((idx + 1))
      [[ $((idx % step)) -eq 0 ]] || continue
      process_manifest "$bucket" "$file"
      if [[ $LAST_REMAINING -le $MIN_REMAINING ]]; then
        die "rate limit down to $LAST_REMAINING; stopped after $bucket/$(basename "$file"); rerun to resume"
      fi
      if [[ $ERRORS -ge $MAX_CONSEC_ERRORS ]]; then
        die "$ERRORS errors in a row; stopped after $bucket/$(basename "$file"); rerun to retry"
      fi
    done < <(find "$dir/bucket" -maxdepth 1 -name '*.json' -type f | sort)
  done
  echo "audit: done, $OUT, $LAST_REMAINING API calls left"
}

cmd_summary() {
  local f=${1:?usage: audit.sh summary OUT.csv}
  awk -F, '
    NR > 1 { last[$1 "," $2] = $0 }
    END {
      for (k in last) {
        n = split(last[k], c, ",")
        for (i = 1; i <= 10; i++) gsub(/"/, "", c[i])
        b = c[1]; st = c[3]; kind = c[4]; ak = c[5]
        buckets[b] = 1
        for (pass = 1; pass <= 2; pass++) {
          bb = (pass == 1) ? b : "ALL"
          cnt[bb, "total"]++
          cnt[bb, "status", st]++
          if (kind == "release_download") {
            cnt[bb, "github_release"]++
            cnt[bb, "kind", ak]++
            cnt[bb, "st_kind", st, ak]++
          }
          if (st == "attested" || st == "mismatch" || st == "unparsed" || st == "release_attested") {
            cnt[bb, "any_att"]++
            if (c[9] == "no") cnt[bb, "subject_bad"]++
          }
          if (st == "attested" || st == "mismatch" || st == "unparsed" || st == "release_attested" || st == "not_attested" || st == "error") cnt[bb, "queried"]++
        }
      }
      buckets["ALL"] = 1
      nst = split("na_no_url na_other_host na_github_other na_release_latest parse_error no_hash hash_not_sha256 attested mismatch release_attested unparsed not_attested error", sts, " ")
      nk = split("archive exe msi other", aks, " ")
      for (b in buckets) {
        print "== " b
        print "manifests processed        " cnt[b, "total"] + 0
        for (i = 1; i <= nst; i++) printf "  status %-20s %d\n", sts[i], cnt[b, "status", sts[i]] + 0
        print "GitHub release-download    " cnt[b, "github_release"] + 0
        for (i = 1; i <= nk; i++) printf "  asset %-8s %d (attested %d, mismatch %d, not_attested %d, error %d)\n", aks[i], cnt[b, "kind", aks[i]] + 0, cnt[b, "st_kind", "attested", aks[i]] + 0, cnt[b, "st_kind", "mismatch", aks[i]] + 0, cnt[b, "st_kind", "not_attested", aks[i]] + 0, cnt[b, "st_kind", "error", aks[i]] + 0
        print "queried (API answered/err) " cnt[b, "queried"] + 0
        print "with attestation           " cnt[b, "any_att"] + 0 "  (subject digest not in statement: " cnt[b, "subject_bad"] + 0 ")"
      }
    }' "$f"
}

cmd_show() {
  local f=${1:?usage: audit.sh show OUT.csv STATUS} want=${2:?missing STATUS}
  awk -F, -v want="$want" 'NR > 1 { last[$1 "," $2] = $0 } END { for (k in last) { split(last[k], c, ","); if (c[3] == want) print last[k] } }' "$f" | sort
}

case "${1:-}" in
  fetch) shift; cmd_fetch "$@" ;;
  run) shift; cmd_run "$@" ;;
  summary) shift; cmd_summary "$@" ;;
  show) shift; cmd_show "$@" ;;
  *) die "usage: audit.sh fetch|run|summary|show ..." ;;
esac
