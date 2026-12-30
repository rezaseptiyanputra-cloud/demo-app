#!/usr/bin/env bash
#
# gen-nkp-env.sh - NKP environment file generator
#
# Builds the nkp-env file used by nutanixdev/nkp-quickstart from live Prism
# Central data. Prism Central is accessed read-only and no cluster is deployed.
#
# Run "bash gen-nkp-env.sh --help" for usage.

set -uo pipefail

ENV_FILE=./nkp-env
CREATE_SCRIPT=./nkp-create-mgmt-cluster.sh
COMPAT_FILE=./nkp_compatibility.json

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'
[[ -t 2 ]] || { R=; G=; Y=; B=; N=; }
RULE=------------------------------------------------------------
info() { echo "  ${G}[ OK ]${N}  $*" >&2; }
warn() { echo "  ${Y}[WARN]${N}  $*" >&2; }
die()  { echo "  ${R}[FAIL]${N}  $*" >&2; exit 1; }
head_() { printf '\n%s%s%s\n%s\n' "$B" "$*" "$N" "$RULE" >&2; }

usage() {
    cat <<'EOF'
NKP Environment File Generator

Builds the nkp-env file for nutanixdev/nkp-quickstart from live Prism Central
data. Prism Central is accessed read-only and no cluster is deployed.

USAGE
  bash gen-nkp-env.sh [OPTION]

OPTIONS
  (none)            Run the full guided configuration.
  --registry-only   Update only the image registry credentials in an existing
                    nkp-env. All other settings are kept.
  -h, --help        Show this help and exit.

BEFORE YOU START
  - Run from the nkp-quickstart directory on the jump host.
  - Required commands: nkp, curl, jq, ping, ip.
  - Upload the NKP Rocky Linux image to Prism Central; keep its original name.
  - Enable DHCP or Nutanix IPAM on the node subnet.
  - Reserve static addresses in the node subnet, outside the DHCP/IPAM pool:
    one for the Kubernetes API VIP and at least one for the load balancer.
  - Have registry credentials ready:
      NKP 2.19 or later   Nutanix-issued username and access token, from
                          https://portal.nutanix.com/page/downloads?product=nkp
      NKP 2.18 or older   Docker Hub username and access token

WHAT IS CHECKED
  - AOS, Prism Central and node image versions against the NKP release
  - VIP and load balancer addresses: subnet, DHCP/IPAM pool, already in use
  - Pod and service CIDR overlap with the node subnet and jump host routes
  - Registry credentials
  Available CPU, memory and storage capacity are NOT checked.

POD AND SERVICE CIDR
  The official NKP defaults are offered: pods 192.168.0.0/16, services
  10.96.0.0/12. If a default overlaps with a detected network, 100.64.0.0/14
  (pods) or 100.68.0.0/16 (services) is suggested instead. Only the node subnet,
  Prism Central and jump host routes are detected; check all other networks
  yourself. These values cannot be changed after the cluster is created.

FILES
  nkp-env                       Written with mode 600. Contains credentials in
                                plain text; do not commit it to Git.
  nkp-create-mgmt-cluster.sh    Updated with CIDR, SSH and registry flags.
  *.bak-YYYYMMDD-HHMMSS         Backup of each file before it is changed.

EXAMPLES
  Full configuration, then deployment:
    cd ~/nkp-quickstart
    bash gen-nkp-env.sh
    tmux new -s nkp
    bash nkp-create-mgmt-cluster.sh

  Replace registry credentials only:
    bash gen-nkp-env.sh --registry-only

  Review the result with passwords hidden:
    sed -E 's/(PASSWORD=).*/\1***/' nkp-env

EXIT STATUS
  0  Completed        1  Error or cancelled        2  Invalid option
EOF
}

MODE=full
if (($# > 1)); then echo "Too many arguments. Try 'bash gen-nkp-env.sh --help'." >&2; exit 2; fi
case "${1:-}" in
    "") ;;
    --registry-only) MODE=registry ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1. Try 'bash gen-nkp-env.sh --help'." >&2; exit 2 ;;
esac

# ---------- input ----------
ask() { # ask VAR "text" "default"
    local val
    read -rp "$2${3:+ [$3]}: " val || die "Input closed unexpectedly."
    printf -v "$1" '%s' "${val:-${3:-}}"
}
ask_secret() { # ask_secret VAR "text"
    local val
    read -rsp "$2: " val || die "Input closed unexpectedly."
    echo >&2
    printf -v "$1" '%s' "$val"
}
yes_no() { # yes_no "text"; defaults to no
    local val
    read -rp "$1 [y/N]: " val || die "Input closed unexpectedly."
    [[ "$val" =~ ^[Yy]$ ]]
}
pick() { # pick VAR_INDEX "title" item...
    local var="$1" title="$2" i sel; shift 2
    echo "$title" >&2
    for ((i = 1; i <= $#; i++)); do printf '  %2d) %s\n' "$i" "${!i}" >&2; done
    while true; do
        read -rp "Select a number [1]: " sel || die "Input closed unexpectedly."
        sel="${sel:-1}"
        if [[ "$sel" =~ ^[0-9]{1,4}$ ]] && ((10#$sel >= 1 && 10#$sel <= $#)); then
            printf -v "$var" '%d' "$((10#$sel - 1))"; return
        fi
        warn "Invalid selection."
    done
}

# ---------- IP ----------
valid_ip() {
    local o
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do ((10#$o <= 255)) || return 1; done
}
ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(((10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d)); }
int2ip() { echo "$(($1 >> 24 & 255)).$(($1 >> 16 & 255)).$(($1 >> 8 & 255)).$(($1 & 255))"; }
valid_cidr() { [[ "$1" == */* ]] && valid_ip "${1%/*}" && [[ "${1#*/}" =~ ^[0-9]{1,2}$ ]] && ((10#${1#*/} >= 1 && 10#${1#*/} <= 32)); }
cidr_first() { local p=$((10#${1#*/})); echo $(($(ip2int "${1%/*}") & (0xFFFFFFFF << (32 - p) & 0xFFFFFFFF))); }
cidr_last()  { local p=$((10#${1#*/})); echo $(($(cidr_first "$1") + (1 << (32 - p)) - 1)); }
overlap() { (($(cidr_first "$1") <= $(cidr_last "$2") && $(cidr_first "$2") <= $(cidr_last "$1"))); }

in_pool() { # is this integer IP inside an IPAM pool?
    local p
    for p in ${POOLS[@]+"${POOLS[@]}"}; do
        (($1 >= $(ip2int "${p%-*}") && $1 <= $(ip2int "${p#*-}"))) && return 0
    done
    return 1
}
ip_used() { # answers ping, or is present in the ARP table
    ping -c1 -W1 "$1" >/dev/null 2>&1 && return 0
    [[ "$(ip neigh show "$1" 2>/dev/null)" == *lladdr* ]]
}
check_ip() { # validate one IP; messages go to stderr
    local n
    valid_ip "$1" || { warn "$1 is not a valid IPv4 address."; return 1; }
    n=$(ip2int "$1")
    ((n > $(cidr_first "$SUBNET_CIDR") && n < $(cidr_last "$SUBNET_CIDR"))) || { warn "$1 is outside subnet $SUBNET_CIDR."; return 1; }
    [[ "$1" != "$GATEWAY" ]] || { warn "$1 is the default gateway."; return 1; }
    [[ "$1" != "$PC" ]] || { warn "$1 is the Prism Central address."; return 1; }
    ! in_pool "$n" || { warn "$1 is inside the IPAM/DHCP pool. Use an address outside the pool."; return 1; }
    ! ip_used "$1" || { warn "$1 is already in use."; return 1; }
}

# ---------- versi ----------
norm_ver() { # pc.2024.3 is older than pc.7.x
    local v; v=$(sed -E 's/^[^0-9]*//' <<<"$1")
    [[ "$v" =~ ^20[0-9][0-9]\. ]] && v="6.$v"
    echo "$v"
}
ver_ge() {
    local a b; a=$(norm_ver "$1"); b=$(norm_ver "$2")
    [[ -n "$a" && -n "$b" && "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -1)" == "$b" ]]
}

# ---------- API ----------
# Credentials reach curl through stdin so they never appear in the process list.
curl_auth() { # curl_auth USER PASS args...
    local u="$1" p="$2"; shift 2
    u="${u//\\/\\\\}"; u="${u//\"/\\\"}"; p="${p//\\/\\\\}"; p="${p//\"/\\\"}"
    printf 'user = "%s:%s"\n' "$u" "$p" | curl -sS -K - --connect-timeout 10 --max-time 60 "$@"
}
API_CODE=; API_BODY=
api() { # api PATH [json-body]
    local out args=(-k -H 'Accept: application/json' -w $'\n%{http_code}')
    [[ $# -gt 1 ]] && args+=(-H 'Content-Type: application/json' --data "$2")
    out=$(curl_auth "$PCUSER" "$PCPASS" "${args[@]}" "https://$PC:$PCPORT/api$1") || { API_CODE=000; API_BODY=; return 1; }
    API_CODE="${out##*$'\n'}"; API_BODY="${out%$'\n'*}"
    [[ "$API_CODE" == 2* ]]
}
LIST=
api_list() { # api_list "name" PATH [FALLBACK_PATH...]; merged result in LIST
    local what="$1" path page count; shift
    for path in "$@"; do
        LIST='[]'; page=0
        while api "$path?\$page=$page&\$limit=100"; do
            count=$(jq -r '(.data // []) | length' <<<"$API_BODY" 2>/dev/null) || break
            LIST=$(jq -c -s '.[0] + (.[1].data // [])' <(echo "$LIST") <(echo "$API_BODY"))
            ((count == 100 && page < 50)) || return 0
            page=$((page + 1))
        done
    done
    case "$API_CODE" in
        000) die "Unable to connect to https://$PC:$PCPORT." ;;
        401) die "Prism Central rejected the login (401). Check the username and password." ;;
        403) die "User $PCUSER is not permitted to read the $what list (403)." ;;
        *)   die "Failed to read the $what list from Prism Central (HTTP $API_CODE)." ;;
    esac
}

# ---------- registry ----------
q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
ask_registry() { # sets DUSER and DPASS
    local code label="Docker Hub" def=
    if ver_ge "$NKP_VERSION" 2.19; then
        label="Nutanix registry"
        echo "  NKP 2.19 and later require Nutanix-issued registry credentials, not a personal" >&2
        echo "  Docker Hub account: https://portal.nutanix.com/page/downloads?product=nkp" >&2
    else
        def=$(jq -r '.auths["https://index.docker.io/v1/"].auth // empty' ~/.docker/config.json 2>/dev/null | base64 -d 2>/dev/null | cut -d: -f1)
    fi
    while true; do
        ask DUSER "$label username" "$def"
        ask_secret DPASS "$label access token"
        [[ -n "$DUSER" && -n "$DPASS" ]] || { warn "Username and access token are both required."; continue; }
        code=$(curl_auth "$DUSER" "$DPASS" -o /dev/null -w '%{http_code}' \
            'https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull')
        case "$code" in
            200) info "$label credentials verified."; return ;;
            401) warn "Docker Hub rejected the username or token." ;;
            *)   warn "Unable to verify credentials with Docker Hub (HTTP ${code:-000})." ;;
        esac
        yes_no "Use these credentials anyway?" && return
    done
}
registry_vars() {
    local mu=registry-1.docker.io mn="$DUSER" mp="$DPASS" nn="" np=""
    if ver_ge "$NKP_VERSION" 2.19; then nn="$DUSER"; np="$DPASS"; mu=; mn=; mp=; fi
    echo "export REGISTRY_MIRROR_URL=$(q "$mu")"
    echo "export REGISTRY_MIRROR_USERNAME=$(q "$mn")"
    echo "export REGISTRY_MIRROR_PASSWORD=$(q "$mp")"
    echo "export NUTANIX_REGISTRY_USERNAME=$(q "$nn")"
    echo "export NUTANIX_REGISTRY_PASSWORD=$(q "$np")"
}
backup_create() { [[ -f "$CREATE_SCRIPT.bak-$STAMP" ]] || cp -p "$CREATE_SCRIPT" "$CREATE_SCRIPT.bak-$STAMP" || die "Backup failed."; }
patch_registry() { # add Nutanix registry flags; without a mirror, NKP uses its default bootstrap image
    ver_ge "$NKP_VERSION" 2.19 || return 0
    if ! grep -q -- '--nutanix-registry-username' "$CREATE_SCRIPT"; then
        grep -qE '^ *--insecure \\$' "$CREATE_SCRIPT" || die "Line '--insecure \\' not found in $CREATE_SCRIPT."
        backup_create
        sed -i -E '/^ *--insecure \\$/a\    ${NUTANIX_REGISTRY_USERNAME:+--nutanix-registry-username "$NUTANIX_REGISTRY_USERNAME"} \\\n    ${NUTANIX_REGISTRY_PASSWORD:+--nutanix-registry-password "$NUTANIX_REGISTRY_PASSWORD"} \\' "$CREATE_SCRIPT"
    fi
    if grep -qE '^ *--(kind|bootstrap)-cluster-image ' "$CREATE_SCRIPT"; then
        backup_create
        sed -i -E 's|^( *)--(kind\|bootstrap)-cluster-image ([^ ]+) \\$|\1${REGISTRY_MIRROR_URL:+--bootstrap-cluster-image \3} \\|' "$CREATE_SCRIPT"
    fi
    bash -n "$CREATE_SCRIPT" || die "The edited script is not valid. Restore it from $CREATE_SCRIPT.bak-$STAMP"
    info "$CREATE_SCRIPT is configured for the Nutanix registry."
}

# ============================================================
head_ "NKP Environment File Generator"
[[ -f "$CREATE_SCRIPT" && -f "$COMPAT_FILE" ]] || die "Run this script from the nkp-quickstart directory. See --help."
for c in curl jq nkp ping ip; do command -v "$c" >/dev/null || die "Required command not found: $c"; done
NKP_VERSION=$(nkp version -o=json 2>/dev/null | jq -r '.nkp.gitVersion // empty')
[[ -n "$NKP_VERSION" ]] || die "Unable to determine the NKP CLI version."
KEY=$(sed -E 's/^v?([0-9]+\.[0-9]+).*/\1/' <<<"$NKP_VERSION")
COMPAT=$(jq -c --arg k "$KEY" '.[$k] // empty' "$COMPAT_FILE")
[[ -n "$COMPAT" ]] || die "NKP $KEY is not listed in $COMPAT_FILE."
K8S_OK=$(jq -r '.nkp_supported_version | map(sub("\\.x$"; "")) | join(" ")' <<<"$COMPAT")
info "NKP CLI $NKP_VERSION (supported Kubernetes: ${K8S_OK// /, })"

umask 077
STAMP=$(date +%Y%m%d-%H%M%S)
if [[ "$MODE" == registry ]]; then
    [[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found."
    ask_registry
    TMP=$(mktemp ./.nkp-env.XXXXXX) || die "Unable to write to this directory."
    trap 'rm -f "$TMP"' EXIT
    { grep -vE '^export (REGISTRY_MIRROR|NUTANIX_REGISTRY)_(URL|USERNAME|PASSWORD)=' "$ENV_FILE"; registry_vars; } >"$TMP"
    bash -n "$TMP" || die "The generated file is not valid. $ENV_FILE was not changed."
    cp -p "$ENV_FILE" "$ENV_FILE.bak-$STAMP" && chmod 600 "$ENV_FILE.bak-$STAMP" || die "Backup failed."
    mv "$TMP" "$ENV_FILE" || die "Unable to write $ENV_FILE."
    info "Registry credentials updated in $ENV_FILE. All other settings are unchanged."
    patch_registry
    exit 0
fi

# ---------- Prism Central ----------
head_ "Step 1 of 6: Prism Central"
while true; do ask PC "Prism Central IP address (not Prism Element)"; valid_ip "$PC" && break; warn "Invalid IP address."; done
PCPORT=9440
ask PCUSER "Prism Central username" "nkp-admin"
ask_secret PCPASS "Password"
[[ -n "$PCPASS" ]] || die "The password cannot be empty."

api_list "cluster" /clustermgmt/v4.0/config/clusters
CLUSTERS="$LIST"
info "Authenticated to Prism Central."
PC_VER=$(jq -r '[.[] | select((.config.clusterFunction // []) | index("PRISM_CENTRAL")) | .config.buildInfo.version // empty][0] // empty' <<<"$CLUSTERS")
mapfile -t ROWS < <(jq -r '.[] | select(((.config.clusterFunction // []) | index("PRISM_CENTRAL")) == null) | [.name, .extId, (.config.buildInfo.version // "?")] | join("|")' <<<"$CLUSTERS")
((${#ROWS[@]})) || die "No AHV cluster is registered or visible to this user."
LABELS=(); for r in "${ROWS[@]}"; do IFS='|' read -r n _ v <<<"$r"; LABELS+=("$n (AOS $v)"); done
pick I "Prism Element cluster:" "${LABELS[@]}"
IFS='|' read -r PE_NAME PE_ID AOS_VER <<<"${ROWS[$I]}"

COMPAT_PASS=0
while IFS=$'\t' read -r min_aos min_pc; do
    ver_ge "$AOS_VER" "$min_aos" && ver_ge "$PC_VER" "$min_pc" && COMPAT_PASS=1
done < <(jq -r '[.aos_min_version, .prism_central_min_version] | transpose[] | @tsv' <<<"$COMPAT")
if ((COMPAT_PASS)); then
    info "AOS $AOS_VER and Prism Central ${PC_VER:-?} meet the NKP $KEY requirements."
else
    warn "AOS $AOS_VER / Prism Central ${PC_VER:-?} do NOT meet the NKP $KEY requirements."
    warn "Minimum: AOS $(jq -r '.aos_min_version|join(" / ")' <<<"$COMPAT"), PC $(jq -r '.prism_central_min_version|join(" / ")' <<<"$COMPAT")"
    yes_no "Continue anyway?" || exit 1
fi

# ---------- project ----------
PROJECT=_internal
if ver_ge "$NKP_VERSION" 2.19; then
    if api /nutanix/v3/projects/list '{"kind":"project","length":250}'; then
        mapfile -t PROJECTS < <(jq -r '.entities[]? | .status.name // .spec.name // empty' <<<"$API_BODY" | grep -vx _internal | sort -u)
        pick I "Prism Central project:" _internal ${PROJECTS[@]+"${PROJECTS[@]}"}
        ((I == 0)) || PROJECT="${PROJECTS[$((I - 1))]}"
    else
        warn "Unable to read the project list. Using _internal."
    fi
fi

# ---------- subnet ----------
head_ "Step 2 of 6: Network"
api_list "subnet" /networking/v4.0/config/subnets /networking/v4.0.a1/config/subnets
mapfile -t ROWS < <(jq -r --arg pe "$PE_ID" '.[]
    | select((.clusterReference // $pe) == $pe)
    | .ipConfig[0].ipv4 as $v
    | [.name, (.networkId // "-" | tostring), ($v.ipSubnet.ip.value // ""), ($v.ipSubnet.prefixLength // "" | tostring), ($v.defaultGateway.value // ""),
       ([$v.poolList[]? | "\(.startIp.value)-\(.endIp.value)"] | join(","))] | join("|")' <<<"$LIST")
((${#ROWS[@]})) || die "No subnet found for cluster $PE_NAME."
LABELS=()
for r in "${ROWS[@]}"; do
    IFS='|' read -r n vlan net pfx _ pool <<<"$r"
    if [[ -n "$pool" ]]; then d="pool $pool"; else d="no Nutanix IPAM pool"; fi
    LABELS+=("$n (VLAN $vlan, ${net:+$net/$pfx, }$d)")
done
pick I "Subnet for the NKP node VMs:" "${LABELS[@]}"
IFS='|' read -r SUBNET _ net pfx GATEWAY pool <<<"${ROWS[$I]}"
[[ $(printf '%s\n' "${ROWS[@]}" | cut -d'|' -f1 | grep -cxF -- "$SUBNET") -eq 1 ]] || warn "More than one subnet is named '$SUBNET'. Rename one of them to avoid ambiguity."
POOLS=(); [[ -z "$pool" ]] || IFS=, read -ra POOLS <<<"$pool"
SUBNET_CIDR="${net:+$net/$pfx}"
while ! valid_cidr "$SUBNET_CIDR"; do ask SUBNET_CIDR "Subnet CIDR (example: 192.168.1.0/24)"; done
if ((${#POOLS[@]} == 0)); then
    warn "This subnet has no Nutanix IPAM pool. NKP requires DHCP, so an external DHCP server must be available."
    while true; do
        ask P "External DHCP range, start-end (leave blank if unknown)"
        [[ -n "$P" ]] || { warn "DHCP range not checked. Confirm that the VIP and load balancer addresses are outside it."; break; }
        if valid_ip "${P%-*}" && valid_ip "${P#*-}" && (($(ip2int "${P%-*}") <= $(ip2int "${P#*-}"))); then POOLS=("$P"); break; fi
        warn "Invalid format. Example: 192.168.1.100-192.168.1.200"
    done
fi

echo "  Searching for available addresses outside the pool..." >&2
SUG=(); i=$(($(cidr_first "$SUBNET_CIDR") + 10)); tried=0
while ((${#SUG[@]} < 3 && tried < 60 && i < $(cidr_last "$SUBNET_CIDR"))); do
    c=$(int2ip "$i")
    if ! in_pool "$i"; then
        tried=$((tried + 1))
        if [[ "$c" != "$GATEWAY" && "$c" != "$PC" ]] && ! ip_used "$c"; then SUG+=("$c"); else SUG=(); fi
    else
        SUG=()
    fi
    i=$((i + 1))
done
((${#SUG[@]} == 3)) || SUG=("" "" "")
warn "Suggested addresses are based on ping/ARP only. Verify them against your IP records."
while true; do ask VIP "Kubernetes API virtual IP (VIP)" "${SUG[0]}"; check_ip "$VIP" && break; done
while true; do
    ask LB "Load balancer IP range" "${SUG[1]:+${SUG[1]}-${SUG[2]}}"
    [[ "$LB" == *-* ]] || LB="$LB-$LB"
    s="${LB%-*}"; e="${LB#*-}"
    valid_ip "$s" && valid_ip "$e" || { warn "Expected format: start_IP-end_IP"; continue; }
    si=$(ip2int "$s"); ei=$(ip2int "$e"); v=$(ip2int "$VIP")
    ((si <= ei)) || { warn "The start address is higher than the end address."; continue; }
    ((ei - si < 64)) || { warn "The range is too large (maximum 64 addresses)."; continue; }
    ((v < si || v > ei)) || { warn "The range includes the API VIP $VIP."; continue; }
    ok=1; for ((i = si; i <= ei; i++)); do check_ip "$(int2ip "$i")" || { ok=0; break; }; done
    ((ok)) && break
done

# Networks the pod/service CIDRs must avoid: node subnet, Prism Central and
# every route known to the jump host.
mapfile -t NETS < <(echo "$SUBNET_CIDR"; echo "$PC/32"; ip -4 route show 2>/dev/null | awk '$1 != "default" {print ($1 ~ /\//) ? $1 : $1 "/32"}')
conflict() { # prints the first network that overlaps with CIDR $1
    local r
    for r in "${NETS[@]}"; do
        valid_cidr "$r" && overlap "$1" "$r" && { echo "$r"; return 0; }
    done
    return 1
}
POD_DEF=192.168.0.0/16; SVC_DEF=10.96.0.0/12   # official NKP defaults
if c=$(conflict "$POD_DEF"); then
    warn "The NKP default pod CIDR $POD_DEF overlaps with $c. Suggesting 100.64.0.0/14 instead."
    POD_DEF=100.64.0.0/14
fi
if c=$(conflict "$SVC_DEF"); then
    warn "The NKP default service CIDR $SVC_DEF overlaps with $c. Suggesting 100.68.0.0/16 instead."
    SVC_DEF=100.68.0.0/16
fi
while true; do
    ask POD_CIDR "Pod CIDR" "$POD_DEF"
    ask SVC_CIDR "Service CIDR" "$SVC_DEF"
    valid_cidr "$POD_CIDR" && valid_cidr "$SVC_CIDR" || { warn "Invalid CIDR."; continue; }
    ! overlap "$POD_CIDR" "$SVC_CIDR" || { warn "The pod and service CIDRs overlap."; continue; }
    if c=$(conflict "$POD_CIDR"); then warn "$POD_CIDR overlaps with $c"; continue; fi
    if c=$(conflict "$SVC_CIDR"); then warn "$SVC_CIDR overlaps with $c"; continue; fi
    break
done

# ---------- storage & image ----------
head_ "Step 3 of 6: Storage and node image"
api_list "storage container" /clustermgmt/v4.0/config/storage-containers /clustermgmt/v4.2/config/storage-containers
mapfile -t ROWS < <(jq -r --arg id "$PE_ID" --arg n "$PE_NAME" '.[] | select(.clusterExtId == $id or (.clusterExtId == null and .clusterName == $n)) | .name' <<<"$LIST" | sort -u)
((${#ROWS[@]})) || die "No storage container found for cluster $PE_NAME."
pick I "Storage container for persistent volumes:" "${ROWS[@]}"; CONTAINER="${ROWS[$I]}"

api_list "image" /vmm/v4.0/content/images
ROWS=()
while IFS= read -r n; do
    [[ "${n,,}" == *rocky* && "$n" =~ (^|[-_.])v?(1\.[0-9]+)\.[0-9]+([-_.]|$) ]] || continue
    [[ " $K8S_OK " == *" ${BASH_REMATCH[2]} "* ]] && ROWS+=("$n")
done < <(jq -r '.[].name' <<<"$LIST" | sort -u)
if ((${#ROWS[@]} == 0)); then
    warn "Images available in Prism Central:"; jq -r '.[].name | "  - " + .' <<<"$LIST" >&2
    die "No NKP Rocky image for Kubernetes ${K8S_OK// / or }. Upload the Rocky image for NKP $KEY and keep its original name."
fi
pick I "NKP node image:" "${ROWS[@]}"; IMAGE="${ROWS[$I]}"

# ---------- cluster ----------
head_ "Step 4 of 6: NKP cluster"
while true; do
    ask NAME "Cluster name" "nkp-lab"
    [[ "$NAME" =~ ^[a-z]([-a-z0-9]{0,38}[a-z0-9])?$ ]] && break
    warn "Use lowercase letters, digits and '-'; start with a letter; maximum 40 characters."
done
ask HOSTNAME_ "Dashboard hostname (leave blank to use the IP address)"
while true; do ask CP "Control plane nodes (1, 3 or 5)" 1; [[ "$CP" =~ ^[135]$ ]] && break; done
while true; do ask WK "Worker nodes" 3; [[ "$WK" =~ ^[1-9][0-9]?$ ]] && break; done
echo "  Estimated default footprint: $((CP * 4 + WK * 8)) vCPU, $((CP * 16 + WK * 32)) GB RAM. Available capacity is not checked." >&2

# ---------- registry image ----------
head_ "Step 5 of 6: Image registry"
ask_registry

SSHKEY="$HOME/.ssh/id_rsa.pub"
[[ -f "$SSHKEY" ]] || { warn "$SSHKEY not found. No SSH key will be configured."; SSHKEY=; }

# The repository script uses these variables unquoted.
for v in "$PE_NAME" "$SUBNET" "$CONTAINER" "$IMAGE"; do
    [[ "$v" != *[[:space:]*?[]* ]] || die "The name '$v' contains spaces or special characters, which the repository script does not support. Rename it in Prism."
done

# ---------- review ----------
head_ "Step 6 of 6: Review"
cat >&2 <<EOF
  NKP cluster        $NAME ($CP control plane, $WK worker)
  Prism Central      $PC (user: $PCUSER)
  Prism Element      $PE_NAME (AOS $AOS_VER)
  Project            $PROJECT
  Subnet             $SUBNET ($SUBNET_CIDR)
  API VIP            $VIP
  Load balancer      $LB
  Pod CIDR           $POD_CIDR
  Service CIDR       $SVC_CIDR
  Storage container  $CONTAINER
  Node image         $IMAGE
  Registry user      $DUSER

EOF
yes_no "Write $ENV_FILE and update $CREATE_SCRIPT?" || { echo "  Cancelled. No files were changed." >&2; exit 1; }

# ---------- write ----------
TMP=$(mktemp ./.nkp-env.XXXXXX) || die "Unable to write to this directory."
trap 'rm -f "$TMP"' EXIT
{
    echo "# nkp-env - generated by gen-nkp-env.sh on $STAMP for NKP $NKP_VERSION"
    echo "# Contains credentials. Do not commit this file to Git."
    w() { echo "export $1=$(q "$2")"; }
    w CLUSTER_NAME "$NAME"
    w CLUSTER_HOSTNAME "$HOSTNAME_"
    w NUTANIX_USER "$PCUSER"
    w NUTANIX_PASSWORD "$PCPASS"
    w NUTANIX_ENDPOINT "$PC"
    w NUTANIX_PORT "$PCPORT"
    w NUTANIX_PROJECT "$PROJECT"
    w LB_IP_RANGE "$LB"
    w CONTROL_PLANE_ENDPOINT_IP "$VIP"
    w CONTROL_PLANE_REPLICAS "$CP"
    w WORKER_NODES_REPLICAS "$WK"
    w NUTANIX_MACHINE_TEMPLATE_IMAGE_NAME "$IMAGE"
    w NUTANIX_PRISM_ELEMENT_CLUSTER_NAME "$PE_NAME"
    w NUTANIX_SUBNET_NAME "$SUBNET"
    w NUTANIX_STORAGE_CONTAINER_NAME "$CONTAINER"
    registry_vars
    w CSI_HYPERVISOR_ATTACHED true
    w SSH_PUBLIC_KEY_FILE "$SSHKEY"
    w CP_CATEGORIES ""
    w WORKER_CATEGORIES ""
    w POD_CIDR "$POD_CIDR"
    w SERVICE_CIDR "$SVC_CIDR"
} >"$TMP"
bash -n "$TMP" || die "The generated file is not valid. $ENV_FILE was not changed."
[[ ! -f "$ENV_FILE" ]] || cp -p "$ENV_FILE" "$ENV_FILE.bak-$STAMP" || die "Backup failed."
chmod 600 "$ENV_FILE".bak-* 2>/dev/null
mv "$TMP" "$ENV_FILE" || die "Unable to write $ENV_FILE."
info "$ENV_FILE written (mode 600). Previous version: $ENV_FILE.bak-$STAMP"

if grep -q -- '--kubernetes-pod-network-cidr \$POD_CIDR' "$CREATE_SCRIPT"; then
    info "$CREATE_SCRIPT already uses POD_CIDR. CIDR settings left unchanged."
elif grep -qE -- '--kubernetes-(pod-network|service)-cidr|--ssh-username' "$CREATE_SCRIPT"; then
    warn "$CREATE_SCRIPT was edited manually. CIDR settings left unchanged."
    warn "Confirm it contains: --kubernetes-pod-network-cidr $POD_CIDR and --kubernetes-service-cidr $SVC_CIDR"
elif ! grep -qE '^ *--insecure \\$' "$CREATE_SCRIPT"; then
    die "Line '--insecure \\' not found. Add the CIDR flags to $CREATE_SCRIPT manually."
else
    backup_create
    sed -i -E '/^ *--insecure \\$/a\    --kubernetes-pod-network-cidr $POD_CIDR \\\n    --kubernetes-service-cidr $SERVICE_CIDR \\\n    --ssh-username nutanix \\' "$CREATE_SCRIPT"
    bash -n "$CREATE_SCRIPT" || die "The edited $CREATE_SCRIPT is not valid. Restore it from $CREATE_SCRIPT.bak-$STAMP"
    info "Pod/service CIDR and SSH username added to $CREATE_SCRIPT."
fi
patch_registry

cat >&2 <<EOF

Configuration complete. Nothing has been deployed yet.

Next steps:
  1. tmux new -s nkp
  2. bash nkp-create-mgmt-cluster.sh
EOF
