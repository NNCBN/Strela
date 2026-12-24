#!/usr/bin/env bash
# CKB peer monitor for Bash + curl + jq.
# Polls every 20 seconds. Performs a 1-minute read-only preview, 
# RUN enters live mode. EXIT stops without changes.

CKB_RPC_URL="${CKB_RPC_URL:-http://127.0.0.1:8114}"
LOG_DIR="${LOG_DIR:-$PWD/ckb_monitor}"

DECENTRALIZATION_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/ckb-peer-monitor"
DECENTRALIZATION_CONFIG_FILE="$DECENTRALIZATION_CONFIG_DIR/decentralization-level"
DECENTRALIZATION_LEVEL="normal"
GROUP_SIZE=5

GROUP_COUNT_MODE_FILE="$DECENTRALIZATION_CONFIG_DIR/groups-to-consider"
GROUP_COUNT_MODE="connected"

POLL_SECONDS=20
PREVIEW_SECONDS=60
BAN_HOURS=36
BAN_DURATION="0x7b98a00"       # 36 hours in milliseconds
PING_THRESHOLD_MS=1800
MAX_RPC_ATTEMPTS=3

LOG_FILE="$LOG_DIR/monitor.log"
STATE_FILE="$LOG_DIR/groups.tsv"

mkdir -p "$LOG_DIR"

BAN_HISTORY_FILE="$LOG_DIR/banned_peers.tsv"
touch "$BAN_HISTORY_FILE"

touch "$LOG_FILE" "$STATE_FILE"

# NodeID -> rolling list of valid ping samples, in milliseconds.
declare -A PING_SAMPLES=()
# preview-group array for Review skipped groups
declare -A PREVIEW_GROUP_IP=()
# NodeID -> consecutive explicit-null ping readings.
declare -A MISSING_PINGS=()
# NodeID -> already acted upon during this connection.
declare -A ACTED=()
# IP/group -> number of currently connected NodeIDs using it.
declare -A IP_NODE_COUNT=()
# Group -> label and last-seen timestamp.
declare -A GROUP_LABEL=()
declare -A GROUP_LAST_SEEN=()
declare -A LAST_DISPLAYED_GROUPS=()
# Provider labels selected for the low-peer rule; keep fixed for this run.
declare -A SELECTED_PROVIDER_LABELS=()
SELECTED_PROVIDER_LABELS_READY=0

log() {
    local line
    line="[$(date --iso-8601=seconds)] $*"

    if (( ${UI_ACTIVE:-0} )); then
        printf '%s\n' "$line" >>"$LOG_FILE"
    else
        printf '%s\n' "$line" | tee -a "$LOG_FILE"
    fi
}

rpc() {
    # Usage: rpc method json_params
    local method="$1" params="$2" attempt response
    local payload

    payload=$(jq -cn --arg method "$method" --argjson params "$params" \
        '{id:1,jsonrpc:"2.0",method:$method,params:$params}') || return 1

    for ((attempt=1; attempt<=MAX_RPC_ATTEMPTS; attempt++)); do
        response=$(curl --connect-timeout 5 --max-time 12 -fsS \
            -H 'Content-Type: application/json' \
            -d "$payload" "$CKB_RPC_URL" 2>/dev/null) || response=""

        if [[ -n "$response" ]] &&
           jq -e 'has("result") and (.error == null)' >/dev/null 2>&1 <<<"$response"; then
            printf '%s\n' "$response"
            return 0
        fi

        (( attempt < MAX_RPC_ATTEMPTS )) && sleep 1
    done

    return 1
}

valid_ipv4() {
    local ip="$1" a b c d extra octet
    IFS=. read -r a b c d extra <<<"$ip"
    [[ -z "$extra" && $a =~ ^[0-9]{1,3}$ && $b =~ ^[0-9]{1,3}$ &&
       $c =~ ^[0-9]{1,3}$ && $d =~ ^[0-9]{1,3}$ ]] || return 1
    for octet in "$a" "$b" "$c" "$d"; do
        (( 10#$octet <= 255 )) || return 1
    done
}

ipv4_group() {
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    printf '%d-%d-%d-0-24' "$((10#$a))" "$((10#$b))" "$((10#$c))"
}

normalize_ipv6() {
    # Expand a literal IPv6 address to eight lowercase, four-digit hextets.
    # Scope identifiers and IPv4-embedded forms are intentionally rejected.
    local ip="${1,,}" left right part zeros count i
    local -a lhs=() rhs=() all=()

    ip="${ip%%\%*}"
    [[ "$ip" == *.* ]] && return 1
    [[ "$ip" == *::* ]] || [[ "$ip" == *:* ]] || return 1

    if [[ "$ip" == *::* ]]; then
        left="${ip%%::*}"
        right="${ip#*::}"
        [[ "$right" == *::* ]] && return 1
        [[ -n "$left" ]] && IFS=: read -r -a lhs <<<"$left"
        [[ -n "$right" ]] && IFS=: read -r -a rhs <<<"$right"
        (( ${#lhs[@]} + ${#rhs[@]} < 8 )) || return 1
        zeros=$((8 - ${#lhs[@]} - ${#rhs[@]}))
        all=("${lhs[@]}")
        for ((i=0; i<zeros; i++)); do all+=("0"); done
        all+=("${rhs[@]}")
    else
        IFS=: read -r -a all <<<"$ip"
        (( ${#all[@]} == 8 )) || return 1
    fi

    (( ${#all[@]} == 8 )) || return 1
    local -a expanded=()
    for part in "${all[@]}"; do
        [[ "$part" =~ ^[0-9a-f]{1,4}$ ]] || return 1
        printf -v part '%04x' "$((16#$part))"
        expanded+=("$part")
    done
    local IFS=:
    printf '%s\n' "${expanded[*]}"
}

# hex Strela IPv4 helper
strela_label_for_group() {
    local group="$1" a b c d prefix
    local h1 h2 h3 h4 hp

    IFS='-' read -r a b c d prefix <<<"$group"

    if [[ ! "$a" =~ ^[0-9]+$ || ! "$b" =~ ^[0-9]+$ ||
          ! "$c" =~ ^[0-9]+$ || ! "$d" =~ ^[0-9]+$ ||
          ! "$prefix" =~ ^[0-9]+$ ]]; then
        printf 'Strela\n'
        return
    fi

    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 && prefix <= 32 )) || {
        printf 'Strela\n'
        return
    }

    printf -v h1 '%02x' "$((10#$a))"
    printf -v h2 '%02x' "$((10#$b))"
    printf -v h3 '%02x' "$((10#$c))"
    printf -v h4 '%02x' "$((10#$d))"
    printf -v hp '%x' "$((10#$prefix))"
    printf 'Strela-%s%s%s%s-%s\n' "$h1" "$h2" "$h3" "$h4" "$hp"
}

ip_group() {
    local ip="$1" normalized

    case "$ip" in
        */32)  ip="${ip%/32}" ;;
        */128) ip="${ip%/128}" ;;
        */*)   return 1 ;;  # Don't treat a subnet/range as an individual IP
    esac

    if valid_ipv4 "$ip"; then
        ipv4_group "$ip"
        return 0
    fi
    if normalized=$(normalize_ipv6 "$ip"); then
        printf 'IPv6-%s\n' "${normalized//:/-}"
        return 0
    fi
    return 1
}

load_group_state() {
    local group label last_seen
		while IFS=$'\t' read -r group label last_seen; do
			[[ -n "$group" ]] || continue

			GROUP_LABEL["$group"]="$label"
			GROUP_LAST_SEEN["$group"]="${last_seen:-0}"
		done <"$STATE_FILE"
}

save_group_state() {
    local group now cutoff
    local tmp="$STATE_FILE.tmp"
    now=$(date +%s)
    cutoff=$((now - BAN_HOURS * 3600))

    : >"$tmp"
    for group in "${!GROUP_LAST_SEEN[@]}"; do
        if (( ${GROUP_LAST_SEEN[$group]:-0} >= cutoff )); then
            printf '%s\t%s\t%s\n' \
                "$group" "${GROUP_LABEL[$group]:-}" "${GROUP_LAST_SEEN[$group]}" >>"$tmp"
        else
            unset 'GROUP_LAST_SEEN[$group]' 'GROUP_LABEL[$group]'
        fi
    done
    mv "$tmp" "$STATE_FILE"
}

group_for_display() {
    local group="$1"

    if [[ "$group" =~ ^([0-9]+)-([0-9]+)-([0-9]+)-0-24$ ]]; then
        printf '%s.%s.%s.0/24\n' \
            "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
    elif [[ "$group" == IPv6-* ]]; then
        printf '%s/128\n' "${group#IPv6-}" | tr '-' ':'
    else
        printf '%s\n' "$group"
    fi
}

print_random_star_row() {
    local i gap
    for ((i = 0; i < 5; i++)); do
        gap=$((RANDOM % 9 + 1))
        printf '%*s*' "$gap" ''
    done
    printf '\n'
}

prompt_group_label() {
    local group="$1"
    local review="${2:-}"
    local display_group choice label

    display_group=$(group_for_display "$group")

    if [[ ! -r /dev/tty ]]; then
        printf '[skipped]\n'
        return
    fi

    ui_content_cursor >/dev/tty

		if [[ "$review" == "review" ]]; then
			printf '\nReviewing group/network: %s\n' "$display_group" >/dev/tty
        else
			# display Strela ASCII Art
            {
                printf '    *       *          *\n'
                while IFS= read -r line; do
                    printf '*  %s  *\n' "$line"
                done <<'ART'
  ____  _            _
 / ___|| |_ _ __ ___| | __ _
 \___ \| __| '__/ _ \ |/ _` |
  ___) | |_| | |  __/ | (_| |
 |____/ \__|_|  \___|_|\__,_|
ART
                printf '       *         *       *\n'
            } >/dev/tty
				# Strip the CIDR suffix for that IP display
				whois_ip="${display_group%%/*}"
		printf 'Search online Whois IP: %s\n\n' "$whois_ip" >/dev/tty
        fi

        printf '%s\n' \
            '(1) Amazon       - (2) Alibaba' \
            '(3) Cloudflare   - (4) Google' \
            '(5) Hostinger    - (6) Internap' \
            '(7) Ionos        - (8) Microsoft' \
            '(9) OVH          - (0) RadishCloud' \
            '(E) Enter different name' \
            '(N) Next — no name / no provider found; keep skipped' \
            '(S) Strela found? Unique peer; possibly a residential IP' \
            'Choice [1-9, 0, E, N, S]: ' >/dev/tty

    local deadline=$((SECONDS + 180))
    local remaining

    while true; do
        remaining=$((deadline - SECONDS))
        if (( remaining <= 0 )); then
            printf '\nNaming timed out; peer added to skipped groups.\n' >/dev/tty
            printf '[skipped]\n'
            return
        fi

        printf '\rNo interaction: naming will be skipped in %02d:%02d. ' \
            "$((remaining / 60))" "$((remaining % 60))" >/dev/tty

        if IFS= read -r -s -n 1 -t 1 choice </dev/tty; then
            printf '\n' >/dev/tty
        else
            continue
        fi

        case "${choice,,}" in
            1) printf 'Amazon\n'; return ;;
            2) printf 'Alibaba\n'; return ;;
            3) printf 'Cloudflare\n'; return ;;
            4) printf 'Google\n'; return ;;
            5) printf 'Hostinger\n'; return ;;
            6) printf 'Internap\n'; return ;;
            7) printf 'Ionos\n'; return ;;
            8) printf 'Microsoft\n'; return ;;
            9) printf 'OVH\n'; return ;;
            0) printf 'RadishCloud\n'; return ;;
            n)
                printf '[skipped]\n'
                return
                ;;
            s)
                # Store this exact value: provider_counts uses it to form
                # the per-group key Strela@<group>.
                printf 'Strela\n'
                return
                ;;
            e)
                while true; do
                    IFS= read -r -p 'Enter provider or group name (max 18 characters): ' \
                        label </dev/tty || label=""

                    if [[ -z "$label" ]]; then
                        printf 'Name cannot be empty.\n' >/dev/tty
                    elif (( ${#label} > 18 )); then
                        printf 'Name is too long; use 18 characters or fewer.\n' >/dev/tty
                    else
                        printf '%s\n' "$label"
                        return
                    fi
                done
                ;;
            *)
                printf 'Invalid choice. Choose a listed option.\n' >/dev/tty
                ;;
        esac
    done
}

group_label_for() {
    local group="$1" ip="$2" label

    if [[ -n "${GROUP_LABEL[$group]+x}" ]]; then
        GROUP_LAST_SEEN["$group"]="$(date +%s)"
        return
    fi

	printf 'Peer IP: %s\n' "$ip" >/dev/tty
    label=$(prompt_group_label "$group")
    GROUP_LABEL["$group"]="$label"
    GROUP_LAST_SEEN["$group"]="$(date +%s)"
}

choose_group_label() {
    local group="$1"
    local review="${2:-}"

    prompt_group_label "$group" "$review"
}

review_skipped_groups() {
    local group label
    local -a skipped=()

    for group in "${!GROUP_LABEL[@]}"; do
        [[ "${GROUP_LABEL[$group]}" == "[skipped]" ]] && skipped+=("$group")
    done

    if (( ${#skipped[@]} == 0 )); then
        printf 'There are no skipped groups to review.\n'
        return
    fi

    printf '\nReviewing %d skipped group(s):\n' "${#skipped[@]}"
    for group in "${skipped[@]}"; do
        printf '\nGroup: %s\n' "$group"
        label=$(choose_group_label "$group" review)
        GROUP_LABEL["$group"]="$label"
    done
}

load_decentralization_level() {
    local saved_level=""

    if [[ -r "$DECENTRALIZATION_CONFIG_FILE" ]]; then
        IFS= read -r saved_level < "$DECENTRALIZATION_CONFIG_FILE" || true
    fi

    case "$saved_level" in
        normal) DECENTRALIZATION_LEVEL="normal"; GROUP_SIZE=5 ;;
        strong) DECENTRALIZATION_LEVEL="strong"; GROUP_SIZE=6 ;;
        heavy)  DECENTRALIZATION_LEVEL="heavy";  GROUP_SIZE=7 ;;
        ultra)  DECENTRALIZATION_LEVEL="ultra";  GROUP_SIZE=8 ;;
        extreme) DECENTRALIZATION_LEVEL="extreme"; GROUP_SIZE=9 ;;
        *)      DECENTRALIZATION_LEVEL="normal"; GROUP_SIZE=5 ;;
    esac
}

save_decentralization_level() {
    local level="$1"
    local size tmp_file

    case "$level" in
        normal) size=5 ;;
        strong) size=6 ;;
        heavy)  size=7 ;;
        ultra)  size=8 ;;
        extreme) size=9 ;;
        *) return 1 ;;
    esac

    mkdir -p "$DECENTRALIZATION_CONFIG_DIR" || return 1
    tmp_file="$DECENTRALIZATION_CONFIG_FILE.tmp"

    printf '%s\n' "$level" > "$tmp_file" || return 1
    mv "$tmp_file" "$DECENTRALIZATION_CONFIG_FILE" || return 1

    DECENTRALIZATION_LEVEL="$level"
    GROUP_SIZE="$size"
}

load_group_count_mode() {
    local saved_mode=""

    if [[ -r "$GROUP_COUNT_MODE_FILE" ]]; then
        IFS= read -r saved_mode < "$GROUP_COUNT_MODE_FILE" || true
    fi

    case "$saved_mode" in
        connected|all_saved) GROUP_COUNT_MODE="$saved_mode" ;;
        *) GROUP_COUNT_MODE="connected" ;;
    esac
}

save_group_count_mode() {
    local mode="$1"
    local tmp_file

    case "$mode" in
        connected|all_saved) ;;
        *) return 1 ;;
    esac

    mkdir -p "$DECENTRALIZATION_CONFIG_DIR" || return 1
    tmp_file="$GROUP_COUNT_MODE_FILE.tmp"

    printf '%s\n' "$mode" > "$tmp_file" || return 1
    mv "$tmp_file" "$GROUP_COUNT_MODE_FILE" || return 1

    GROUP_COUNT_MODE="$mode"
}

provider_peer_limit() {
    local total=${1:?total peer count required}
    [[ $total =~ ^[0-9]+$ ]] || return 1
    echo $(( total / GROUP_SIZE + 1 ))
}

provider_counts() {
    local peer_lines="$1"
    local include_skipped="${2:-}"
	local peer_json node_id ip group label key total=0
    local -A seen_nodes=() counts=() labels_for_peer=()

    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" ]] || continue
        [[ -n "${seen_nodes[$node_id]+x}" ]] && continue

        # Provider limits apply only to outgoing peers.
        jq -e '.is_outbound == true' >/dev/null 2>&1 <<<"$peer_json" || continue

        seen_nodes["$node_id"]=1
        total=$((total + 1))
        labels_for_peer=()

        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            group=$(ip_group "$ip") || continue
            label="${GROUP_LABEL[$group]:-}"

			[[ -n "$label" ]] || continue
			if [[ "$label" == "[skipped]" && "$include_skipped" != "include_skipped" ]]; then
			continue
			fi

if [[ "$label" == "Strela" ]]; then
    key="Strela@$group"
else
    key="$label"
fi
labels_for_peer["$key"]=1


        done < <(peer_ips "$peer_json")

        for label in "${!labels_for_peer[@]}"; do
            counts["$label"]=$(( ${counts[$label]:-0} + 1 ))
        done
    done <<<"$peer_lines"

    local limit
    limit=$(provider_peer_limit "$total") || return 1

    for label in "${!counts[@]}"; do
        printf '%s\t%d\t%d\n' "$label" "${counts[$label]}" "$limit"
    done | sort
}



fetch_peers() {
    local response
    response=$(rpc get_peers '[]') || return 1
    jq -ce '.result[]?' <<<"$response"
}

# Prints unique literal IPs found in a peer record, one per line.
peer_ips() {
    local peer_json="$1" addr kind value
    local -A found=()

    while IFS= read -r addr; do
        [[ -n "$addr" ]] || continue
        IFS='/' read -r -a parts <<<"$addr"
        for ((i=0; i+1<${#parts[@]}; i++)); do
            kind="${parts[$i]}"
            value="${parts[$((i+1))]}"
            if [[ "$kind" == "ip4" ]] && valid_ipv4 "$value"; then
                found["$value"]=1
            elif [[ "$kind" == "ip6" ]] && normalize_ipv6 "$value" >/dev/null; then
                found["$(normalize_ipv6 "$value")"]=1
            fi
        done
    done < <(jq -r '.addresses[]? | .address // empty' <<<"$peer_json")

    for value in "${!found[@]}"; do
        printf '%s\n' "$value"
    done
}

ping_value_ms() {
    local value="$1"
    [[ "$value" =~ ^0[xX][0-9a-fA-F]+$ ]] || return 1
    printf '%d\n' "$((16#${value:2}))"
}

median_of_three() {
    local -a values
    read -r -a values <<<"$1"
    (( ${#values[@]} == 3 )) || return 1
    printf '%s\n' "${values[@]}" | sort -n | sed -n '2p'
}

banned_addresses() {
    local response
    response=$(rpc get_banned_addresses '[]') || return 1
    jq -r '.result[]?.address // empty' <<<"$response"
}

action_peer() {
    local node_id="$1" reason="$2" peer_json="$3"
    local -a ips=()
    local ip response banned_list params
    local -A unique=()

    while IFS= read -r ip; do
        [[ -n "$ip" ]] && unique["$ip"]=1
    done < <(peer_ips "$peer_json")
    ips=("${!unique[@]}")

    # A status-check failure means no action this cycle.
    banned_list=$(banned_addresses) || {
        log "Skipping action for $node_id: ban-status RPC failed."
        return 1
    }

    if (( ${#ips[@]} == 1 )); then
        ip="${ips[0]}"
        local already_banned=0
        grep -Fxq -- "$ip" <<<"$banned_list" && already_banned=1

        if (( ! already_banned )); then
            params=$(jq -cn --arg ip "$ip" --arg duration "$BAN_DURATION" \
                --arg reason "$reason" \
                '[$ip,"insert",$duration,false,$reason]') || return 1

            response=$(rpc set_ban "$params") || {
                log "Skipping removal of $node_id: set_ban failed for $ip."
                return 1
            }
            log "Banned unique candidate IP $ip for 36 hours. Reason: $reason"
        else
            log "IP $ip is already listed as banned."
        fi
    elif (( ${#ips[@]} > 1 )); then
        log "Ambiguous IPs for $node_id (${ips[*]}): no IP ban; removing only by NodeID."
    else
        log "No literal IP found for $node_id: no IP ban; removing only by NodeID."
    fi

    params=$(jq -cn --arg node_id "$node_id" '[$node_id]') || return 1
    response=$(rpc remove_node "$params") || {
        log "remove_node failed for $node_id."
        return 1
    }
    log "Removed peer $node_id. Reason: $reason"
}

# Add history file. Record a peer only after its IP bans succeeded and remove_node succeeded.
record_banned_peer() {
    local group="$1" node_id="$2" ips="$3"
    local now expires label ips_csv

    now=$(date +%s)
    expires=$((now + BAN_HOURS * 3600))
    label="${GROUP_LABEL[$group]:-[unlabeled]}"

    # Keep each record on one TSV row.
    label="${label//$'\t'/ }"
    label="${label//$'\n'/ }"
    ips_csv="${ips// /,}"

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$now" "$expires" "$group" "$label" "$node_id" "$ips_csv" \
        >>"$BAN_HISTORY_FILE"
}

strela_label_for_group() {
    local group="$1" a b c d prefix
    local h1 h2 h3 h4 hp

    IFS='-' read -r a b c d prefix <<<"$group"

    if [[ "$a$b$c$d$prefix" =~ ^[0-9]+$ ]] &&
       (( a <= 255 && b <= 255 && c <= 255 && d <= 255 && prefix <= 32 )); then
        printf -v h1 '%02x' "$((10#$a))"
        printf -v h2 '%02x' "$((10#$b))"
        printf -v h3 '%02x' "$((10#$c))"
        printf -v h4 '%02x' "$((10#$d))"
        printf -v hp '%x' "$((10#$prefix))"
        printf 'Strela-%s%s%s%s-%s\n' "$h1" "$h2" "$h3" "$h4" "$hp"
    else
        printf 'Strela\n'
    fi
}

# A history entry like 5.3.3.8 won’t match the RPC entry 5.3.3.8/32.
# Canonicalize both sides before comparing. helper show_banned_groups():
canonical_ban_ip() {
    local ip="$1" normalized

    case "$ip" in
        */32)  ip="${ip%/32}" ;;
        */128) ip="${ip%/128}" ;;
        */*)   return 1 ;;
    esac

    if valid_ipv4 "$ip"; then
        printf '%s\n' "$ip"
        return 0
    fi

    if normalized=$(normalize_ipv6 "$ip"); then
        printf '%s\n' "$normalized"
        return 0
    fi

    return 1
}

# Add banned-group review view. Relies on the recorded history file.
show_banned_groups() {
    local now group label node_id ips_csv expires created
    local ip all_banned key choice index
    local -a groups=() ips=()
    local -A group_nodes=() group_labels=() group_seen=()
    local provider_key
	local -A provider_counts=() provider_seen=()

    [[ -r /dev/tty ]] || {
        printf 'No interactive terminal available.\n'
        return 1
    }

    local banned_list
    banned_list=$(banned_addresses) || {
        printf 'Could not fetch banned addresses from the CKB node.\n'
        return 1
    }

	# add a set of canonicalized active-ban IPs after fetching banned_list
	local address ip_key
	local -A banned_ip_set=()

	while IFS= read -r address; do
		[[ -n "$address" ]] || continue
		ip_key=$(canonical_ban_ip "$address") || continue
		banned_ip_set["$ip_key"]=1
	done <<<"$banned_list"

    now=$(date +%s)

    while IFS=$'\t' read -r created expires group label node_id ips_csv; do
        [[ -n "$group" && -n "$node_id" ]] || continue
        (( expires > now )) || continue

        # Include only records whose full set of IPs is still listed as banned.
        all_banned=1
        IFS=, read -r -a ips <<<"$ips_csv"
        for ip in "${ips[@]}"; do
			ip_key=$(canonical_ban_ip "$ip") || {
				all_banned=0
				break
			}

			if [[ -z "${banned_ip_set[$ip_key]+x}" ]]; then
				all_banned=0
				break
			fi
		done
        (( all_banned )) || continue

		# show BAN peers per group names
        label="${label:-$group}"
        provider_key="$label|$node_id"
        if [[ -z "${provider_seen[$provider_key]+x}" ]]; then
            provider_seen["$provider_key"]=1
            provider_counts["$label"]=$(( ${provider_counts[$label]:-0} + 1 ))
        fi

        key="$group|$node_id"
        [[ -n "${group_seen[$key]+x}" ]] && continue
        group_seen["$key"]=1
        group_labels["$group"]="$label"
        group_nodes["$group"]+="${group_nodes[$group]:+ }$node_id"
    done <"$BAN_HISTORY_FILE"

    for group in "${!group_nodes[@]}"; do
        read -r -a ips <<<"${group_nodes[$group]}"
        (( ${#ips[@]} >= 2 )) && groups+=("$group")
    done

	# show BAN peers per group names
	printf '\nActive-ban records by provider:\n'
	if (( ${#provider_counts[@]} == 0 )); then
		printf 'No matching active-ban records found in the history file.\n'
	else
		while IFS= read -r label; do
			[[ -n "$label" ]] || continue
			printf '%s — %d peers\n' "$label" "${provider_counts[$label]}"
		done < <(printf '%s\n' "${!provider_counts[@]}" | sort -f)
	fi

    if (( ${#groups[@]} == 0 )); then
        printf 'No groups with multiple active-ban records found.\n'
        return 0
    fi

    mapfile -t groups < <(
        for group in "${groups[@]}"; do
            printf '%s\t%s\n' "${group_labels[$group]}" "$group"
        done | sort -k1,1 -k2,2 | cut -f2-
    )

    printf '\nGroups with multiple active-ban records:\n'
    local shown=$(( ${#groups[@]} < 10 ? ${#groups[@]} : 10 ))
    for ((index=0; index<shown; index++)); do
        group="${groups[$index]}"
        read -r -a ips <<<"${group_nodes[$group]}"
        printf '%d) Group %s — contains %d active-ban records\n' \
            "$(( (index + 1) % 10 ))" "$group" "${#ips[@]}"
    done
    (( ${#groups[@]} > 10 )) && printf 'Showing the first 10 groups.\n'
		printf 'Type a number and press Enter to show its NodeIDs, or N to return: '

		choice=""
		ui_read_submenu choice || return 0

    [[ "${choice,,}" == "n" ]] && return 0
    [[ "$choice" =~ ^[0-9]$ ]] || return 0

    index=$((10#$choice))
    (( index == 0 )) && index=10
    (( index >= 1 && index <= shown )) || return 0

    group="${groups[$((index - 1))]}"
    printf '\nGroup %s — %s\n' \
        "$group" "$(group_for_display "$group")"
    read -r -a ips <<<"${group_nodes[$group]}"
    for node_id in "${ips[@]}"; do
        printf '  NodeID: %s\n' "$node_id"
    done
}

# This returns 0 only when every targeted peer was removed after ban.
# enforce_provider_limits() can keep calling it with || true for now: it refreshes 
# the peer list afterward either way, while the return code and logs distinguish 
# completed, declined, and incomplete actions.
action_group() {
    local group="$1" peer_lines="$2" reason="$3" max_remove="${4:-1}"
    local peer_json node_id ip candidate_ip params display_group
    local banned_list failed removed targeted
    local -A node_ips=() unique_ips=() ban_ok=()
    local -a nodes=() ips=()

		[[ "$max_remove" =~ ^[1-9][0-9]*$ ]] || {
			log "Invalid peer removal limit: $max_remove; no action taken."
			return 1
		}

    display_group=$(group_for_display "$group")

		while IFS= read -r peer_json; do
			[[ -n "$peer_json" ]] || continue
			jq -e '.is_outbound == true' >/dev/null 2>&1 <<<"$peer_json" || continue

			node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
			[[ -n "$node_id" ]] || continue
			[[ -n "${node_ips[$node_id]+x}" ]] && continue

			local -a matching_ips=()
			while IFS= read -r ip; do
				[[ -n "$ip" ]] || continue
				[[ "$(ip_group "$ip")" == "$group" ]] || continue
				matching_ips+=("$ip")
			done < <(peer_ips "$peer_json")

			(( ${#matching_ips[@]} > 0 )) || continue
			(( ${#nodes[@]} < max_remove )) || break

			node_ips["$node_id"]="${matching_ips[*]}"
			nodes+=("$node_id")

			for ip in "${matching_ips[@]}"; do
				unique_ips["$ip"]=1
			done
		done <<<"$peer_lines"

    targeted=${#nodes[@]}
    if (( targeted == 0 )); then
        log "No connected peers found in $display_group; no action taken."
        return 1
    fi

if ! confirm_timed \
    "Improving decentralization: remove $targeted peer(s) from $display_group?"; then
    log "No action taken for $display_group."
    return 1
fi

    banned_list=$(banned_addresses) || {
        log "Could not check existing bans for $display_group; no peers removed."
        return 2
    }

    # Ban every distinct matching IP before attempting any removals.
    for ip in "${!unique_ips[@]}"; do
        if grep -Fxq -- "$ip" <<<"$banned_list"; then
            ban_ok["$ip"]=1
            continue
        fi

        params=$(jq -cn \
            --arg ip "$ip" \
            --arg duration "$BAN_DURATION" \
            --arg reason "$reason" \
            '[$ip,"insert",$duration,false,$reason]') || continue

        if rpc set_ban "$params" >/dev/null; then
            ban_ok["$ip"]=1
            log "Connection from $ip temporarily blocked for $BAN_HOURS hours."
        else
            log "Ban failed for $ip."
        fi
    done

    removed=0
    failed=0

    for node_id in "${nodes[@]}"; do
        read -r -a ips <<<"${node_ips[$node_id]}"
        local peer_bans_succeeded=1

        for candidate_ip in "${ips[@]}"; do
            if [[ -z "${ban_ok[$candidate_ip]+x}" ]]; then
                peer_bans_succeeded=0
                break
            fi
        done

        if (( ! peer_bans_succeeded )); then
            failed=$((failed + 1))
            log "Peer $node_id was not removed because not all its group IPs were banned."
            continue
        fi

        params=$(jq -cn --arg node_id "$node_id" '[$node_id]') || {
            failed=$((failed + 1))
            continue
        }

		if rpc remove_node "$params" >/dev/null; then
			removed=$((removed + 1))
			record_banned_peer "$group" "$node_id" "${ips[*]}"
			log "Removed connected peer $node_id from $display_group."
		else

            failed=$((failed + 1))
            log "Could not remove connected peer $node_id from $display_group."
        fi
    done

    log "$display_group: removed $removed of $targeted targeted peer(s); $failed action(s) incomplete."

    if (( failed == 0 && removed == targeted )); then
        return 0
    fi
    return 2
}

process_cycle() {
    local mode="$1" peer_json node_id raw_ping ping ips ip group reason median
    local new_group_count=0
    local -A current_nodes=() ip_node_count=() seen_groups=()
    local -A peer_json_by_id=()

    local peer_lines
    peer_lines=$(fetch_peers) || {
        if [[ "$mode" == "live" ]]; then
            log "get_peers failed after retries; skipping this cycle."
        fi
        return 1
    }

    # First pass: build the connected peer set and IP-to-NodeID counts.
    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" ]] || continue
        current_nodes["$node_id"]=1
        peer_json_by_id["$node_id"]="$peer_json"

        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            ip_node_count["$ip"]=$(( ${ip_node_count[$ip]:-0} + 1 ))
            group=$(ip_group "$ip") || continue

            if [[ "$mode" == "preview" ]]; then
                if [[ -z "${PREVIEW_GROUP_IP[$group]+x}" ]]; then
                    PREVIEW_GROUP_IP["$group"]="$ip"
                fi
            else
                if [[ -z "${seen_groups[$group]+x}" ]]; then
                    seen_groups["$group"]=1
                    if [[ -z "${GROUP_LABEL[$group]+x}" ]]; then
                        new_group_count=$((new_group_count + 1))
                    fi
                fi
				group_label_for "$group" "$ip"
            fi
        done < <(peer_ips "$peer_json")
    done <<<"$peer_lines"

			if [[ "$mode" == "live" ]] && (( new_group_count > 0 )); then
                printf '\nYou’ve reviewed all %d newly found group(s) in this scan. ' "$new_group_count"
                printf 'Your labels help track possible provider concentration. '
                printf 'A naming prompt will appear when another new group is detected.\n\n'
fi

    # Drop counters for peers no longer connected.
    for node_id in "${!MISSING_PINGS[@]}"; do
        [[ -n "${current_nodes[$node_id]+x}" ]] || unset 'MISSING_PINGS[$node_id]'
    done
    for node_id in "${!PING_SAMPLES[@]}"; do
        [[ -n "${current_nodes[$node_id]+x}" ]] || unset 'PING_SAMPLES[$node_id]'
    done
    for node_id in "${!ACTED[@]}"; do
        [[ -n "${current_nodes[$node_id]+x}" ]] || unset 'ACTED[$node_id]'
    done

    # Call provider-limit enforcement function. 
    # Uses the two-second confirmation helper.
	if [[ "$mode" == "live" ]]; then
		enforce_provider_limits "$peer_lines"
	fi

    # Second pass: update ping state and apply policy.
    for node_id in "${!current_nodes[@]}"; do
        peer_json="${peer_json_by_id[$node_id]}"
        raw_ping=$(jq -r '.last_ping_duration // "null"' <<<"$peer_json")

        if [[ "$raw_ping" == "null" ]]; then
            MISSING_PINGS["$node_id"]=$(( ${MISSING_PINGS[$node_id]:-0} + 1 ))
        elif ping=$(ping_value_ms "$raw_ping"); then
            MISSING_PINGS["$node_id"]=0
            local sample_list="${PING_SAMPLES[$node_id]:-}"
            sample_list="${sample_list:+$sample_list }$ping"
            local -a samples
            read -r -a samples <<<"$sample_list"
            if (( ${#samples[@]} > 3 )); then
                sample_list="${samples[1]} ${samples[2]} ${samples[3]}"
            fi
            PING_SAMPLES["$node_id"]="$sample_list"
        else
            # Invalid/malformed ping is not a valid sample and is not counted
            # as an explicit peer-specific missing ping.
            continue
        fi

        [[ "$mode" == "live" ]] || continue
        [[ -n "${ACTED[$node_id]+x}" ]] && continue

        reason=""
        if (( ${MISSING_PINGS[$node_id]:-0} >= 3 )); then
            reason="three consecutive missing-ping readings"
        elif [[ -n "${PING_SAMPLES[$node_id]:-}" ]]; then
            read -r -a samples <<<"${PING_SAMPLES[$node_id]}"
            if (( ${#samples[@]} == 3 )); then
                median=$(median_of_three "${PING_SAMPLES[$node_id]}")
                if (( median > PING_THRESHOLD_MS )); then
                    reason="median ping ${median} ms exceeds ${PING_THRESHOLD_MS} ms"
                fi
            fi
        fi

        if [[ -n "$reason" ]]; then
            if action_peer "$node_id" "$reason" "$peer_json"; then
                ACTED["$node_id"]=1
            fi
        fi
    done

    save_group_state
    return 0
}

print_preview_report() {
    local peer_lines="$1" peer_json node_id ip group
    local new_groups=0
    local -A peer_count=() group_count=()

    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" ]] && peer_count["$node_id"]=1

        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            group=$(ip_group "$ip") || continue
            group_count["$group"]=1
        done < <(peer_ips "$peer_json")
    done <<<"$peer_lines"

    for group in "${!PREVIEW_GROUP_IP[@]}"; do
        if [[ -z "${GROUP_LABEL[$group]+x}" ]]; then
            new_groups=$((new_groups + 1))
        fi
    done

    printf '\n===== One-minute startup preview =====\n'
    printf 'Peers in latest successful sample: %d\n' "${#peer_count[@]}"
    printf 'Address groups observed: %d\n' "${#group_count[@]}"
    printf 'New groups needing a name or default choice: %d\n' "$new_groups"
    printf 'No bans or removals were made during preview.\n'
    printf 'Live checks will run every %d seconds.\n' "$POLL_SECONDS"
    printf '========================================\n\n'
}

show_connected_groups() {
    local peer_lines peer_json node_id ip group label samples sample sum count avg
	local display_group ping_display
    local -A node_by_group=() group_node_count=()
    local -a sample_values=()
    local outbound_peers=0 incoming_peers=0

    peer_lines=$(fetch_peers) || {
        printf 'Could not fetch peers from the CKB node.\n'
        return 1
    }

    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" ]] || continue

        if jq -e '.is_outbound == true' >/dev/null 2>&1 <<<"$peer_json"; then
            outbound_peers=$((outbound_peers + 1))
        elif jq -e '.is_outbound == false' >/dev/null 2>&1 <<<"$peer_json"; then
            incoming_peers=$((incoming_peers + 1))
        fi

        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            group=$(ip_group "$ip") || continue

            if [[ -z "${node_by_group[$group]+x}" ]]; then
                node_by_group["$group"]="$node_id"
                group_node_count["$group"]=1
            elif [[ "${node_by_group[$group]}" != "$node_id" ]]; then
                group_node_count["$group"]=$(( ${group_node_count[$group]:-1} + 1 ))
            fi
        done < <(peer_ips "$peer_json")
    done <<<"$peer_lines"

	# Notice appears next time you choose Show connected groups after
	# a previously displayed group has disappeared, Call it Peer here.
    for group in "${!LAST_DISPLAYED_GROUPS[@]}"; do
        if [[ -z "${node_by_group[$group]+x}" ]]; then
            printf 'Info: Peer of %s is no longer connected.\n' \
                "${LAST_DISPLAYED_GROUPS[$group]}"
        fi
    done

    LAST_DISPLAYED_GROUPS=()
    for group in "${!node_by_group[@]}"; do
        LAST_DISPLAYED_GROUPS["$group"]="${GROUP_LABEL[$group]:-$group}"
    done

    if (( ${#node_by_group[@]} == 0 )); then
        printf 'No connected peer groups found.\n'
        return 0
    fi

    printf '\nConnected groups and recent ping averages:\n'
    printf '%-20s %-24s %8s %s\n' \
        'Provider' 'Group' 'Peers' 'Recent ping'
    printf '%-20s %-24s %8s %s\n' \
        '--------' '-----' '-----' '------------'

    while IFS=$'\t' read -r label group; do
			# Menu 1 Strela hex display
			[[ "$label" == "Strela" ]] && label=$(strela_label_for_group "$group")
        node_id="${node_by_group[$group]}"
        display_group=$(group_for_display "$group")
        count="${group_node_count[$group]:-1}"

        if (( count > 1 )); then
            ping_display='—'
        else
            samples="${PING_SAMPLES[$node_id]:-}"
            if [[ -z "$samples" ]]; then
                ping_display='no valid samples yet'
            else
                read -r -a sample_values <<<"$samples"
                sum=0
                count_samples=0

                for sample in "${sample_values[@]}"; do
                    [[ "$sample" =~ ^[0-9]+$ ]] || continue
                    sum=$((sum + sample))
                    count_samples=$((count_samples + 1))
                done

                if (( count_samples == 0 )); then
                    ping_display='no valid samples yet'
                elif (( count_samples == 1 )); then
                    ping_display="${sum} ms"
                else
                    avg=$((sum / count_samples))
                    ping_display="${avg} ms (${count_samples} samples)"
                fi
            fi

            count="${group_node_count[$group]:-1}"
        fi

        printf '%-20s %-24s %8d %s\n' \
            "$label" "$display_group" "$count" "$ping_display"
    done < <(
        for group in "${!node_by_group[@]}"; do
            printf '%s\t%s\n' "${GROUP_LABEL[$group]:-$group}" "$group"
        done | sort -f -k1,1 -k2,2
    )

        printf '%s\n' '--------------------'
        printf 'Connected peers: outbound %d | incoming %d\n' \
            "$outbound_peers" "$incoming_peers"

    printf '\n'
}

show_provider_summary() {
	local peer_lines banned_list label connected cap address group
	local total_peers outbound_peers incoming_peers
    local -A avoided_by_provider=()
    local has_unlabeled=0

    peer_lines=$(fetch_peers) || {
        printf 'Could not fetch peers from the CKB node.\n'
        return 1
    }

    banned_list=$(banned_addresses) || {
        printf 'Could not fetch banned addresses from the CKB node.\n'
        return 1
    }

    while IFS= read -r address; do
        [[ -n "$address" ]] || continue

        group=$(ip_group "$address") || continue
        label="${GROUP_LABEL[$group]:-[unlabeled]}"

        avoided_by_provider["$label"]=$(( ${avoided_by_provider[$label]:-0} + 1 ))
        [[ "$label" == "[unlabeled]" ]] && has_unlabeled=1
    done <<<"$banned_list"

    printf '\nProvider connections (avoided count is IP/range entries):\n'

		outbound_peers=$(jq -s '[.[] | select(.is_outbound == true) | .node_id // empty] | unique | length' <<<"$peer_lines")
		incoming_peers=$(jq -s '[.[] | select(.is_outbound == false) | .node_id // empty] | unique | length' <<<"$peer_lines")
		total_peers=$((outbound_peers + incoming_peers))

	printf 'Outgoing peers: %s | Incoming peers: %s | Total connected: %s\n' \
    "$outbound_peers" "$incoming_peers" "$total_peers"
	printf 'Provider limits are calculated from outgoing peers only.\n'

    printf '%-20s %10s %10s %12s\n' \
        'Provider' 'Connected' 'Allowed' 'Avoided IPs'
    printf '%-20s %10s %10s %12s\n' \
        '--------' '---------' '-------' '-----------'

    while IFS=$'\t' read -r label connected cap; do
			# Menu 3 Strela hex Display
			if [[ "$label" == Strela@* ]]; then
			group="${label#Strela@}"
			label=$(strela_label_for_group "$group")
			fi
        [[ -n "$label" ]] || continue
        printf '%-20s %10d %10d %12d\n' \
            "$label" "$connected" "$cap" "${avoided_by_provider[$label]:-0}"
    done < <(provider_counts "$peer_lines" include_skipped)

    if (( has_unlabeled )); then
        printf '%-20s %10s %10s %12d\n' \
            '[unlabeled]' '-' '-' "${avoided_by_provider[[unlabeled]]}"
    fi
}

median_ping_display() {
    local samples="$1"
    local -a values sorted

    read -r -a values <<<"$samples"
    case ${#values[@]} in
        0) printf 'collecting samples' ;;
        1) printf '%s ms (1 sample)' "${values[0]}" ;;
        2)
            mapfile -t sorted < <(printf '%s\n' "${values[@]}" | sort -n)
            printf '%d ms (2 samples)' "$(((sorted[0] + sorted[1]) / 2))"
            ;;
        3) printf '%s ms (median)' "$(median_of_three "$samples")" ;;
        *) printf 'unavailable' ;;
    esac
}

show_connected_group_details() {
    local peer_lines peer_json node_id ip group label
    local node median
    local -A nodes_by_group=() node_seen=()

    peer_lines=$(fetch_peers) || {
        printf 'Could not fetch peers from the CKB node.\n'
        return 1
    }

    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" ]] || continue

        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            group=$(ip_group "$ip") || continue

            if [[ -z "${node_seen["$group|$node_id"]+x}" ]]; then
                node_seen["$group|$node_id"]=1
                nodes_by_group["$group"]+="${nodes_by_group[$group]:+ }$node_id"
            fi
        done < <(peer_ips "$peer_json")
    done <<<"$peer_lines"

    if (( ${#nodes_by_group[@]} == 0 )); then
        printf 'No connected peer groups found.\n'
        return 0
    fi

    printf '\nConnected groups: NodeIDs and median ping\n'
    while IFS=$'\t' read -r label group; do
        printf '\n%s — %s\n' "$label" "$(group_for_display "$group")"

        read -r -a nodes <<<"${nodes_by_group[$group]}"
        for node in "${nodes[@]}"; do
            median=$(median_ping_display "${PING_SAMPLES[$node]:-}")
            printf '  %s — %s\n' "$node" "$median"
        done
    done < <(
        for group in "${!nodes_by_group[@]}"; do
            printf '%s\t%s\n' "${GROUP_LABEL[$group]:-[unlabeled]}" "$group"
        done | sort -k1,1 -k2,2
    )
}

# UI state and helpers.
UI_ACTIVE=0
UI_LINES=0
UI_COLS=0
UI_CONTENT_BOTTOM=0
UI_RULE=""

UI_SCREEN_LABEL="Start Menu"
UI_FOOTER_PROMPT="Monitoring"
UI_FOOTER_COUNTDOWN=""
UI_MONITOR_FRAME=""

UI_LAST_CHOICE=""
UI_LAST_CHOICE_AT=0

# BAN automatically by default
# 0 immediately selects Y; change to return 1 if you want N instead
BAN_CONFIRM_TIMEOUT=${BAN_CONFIRM_TIMEOUT:-2}

confirm_timed() {
    local prompt="$1"
    local choice=""
    local timeout="${BAN_CONFIRM_TIMEOUT:-0}"

    [[ -r /dev/tty ]] || return 1

    if (( ${UI_ACTIVE:-0} )); then
        local row=${UI_CONTENT_BOTTOM:-0}
        local message="$prompt Y/N (default Y in ${timeout}s): "
        local input_col=${#message}

        tput cup "$row" 0
        tput el
        printf '%.*s' "$((UI_COLS - 1))" "$message"
        ui_draw_footer

        (( input_col >= UI_COLS )) && input_col=$((UI_COLS - 1))
        tput cup "$row" "$input_col"
    else
        printf '%s — Y/N? ' "$prompt" >/dev/tty
    fi

    if (( timeout == 0 )); then
        choice="Y"
    elif IFS= read -r -t "$timeout" -n 1 choice </dev/tty; then
        :
    else
        choice="Y"  # Timeout defaults to confirm.
    fi

    if (( ${UI_ACTIVE:-0} )); then
        ui_clear_content
        # Call your normal screen-render function here, if one is available.
                local status_row=$((UI_LINES - 2))
				tput cup "$status_row" 0
				tput el
        ui_draw_footer
    else
        printf '\n%s\n' "$([[ "${choice,,}" == "n" ]] && printf 'Cancelled' || printf 'Confirmed')" \
            >/dev/tty
    fi

    [[ "${choice,,}" != "n" ]]
}

ui_init() {
    [[ -t 1 && -r /dev/tty ]] || return 1
    command -v tput >/dev/null || return 1
    [[ -n "${TERM:-}" && "$TERM" != "dumb" ]] || return 1

    UI_LINES=$(tput lines) || return 1
    UI_COLS=$(tput cols) || return 1
    (( UI_LINES >= 12 && UI_COLS >= 40 )) || return 1

    # Reserve only the bottom row for the status bar.
	UI_CONTENT_BOTTOM=$((UI_LINES - 3))
    printf -v UI_RULE '%*s' "$UI_COLS" ''
    UI_RULE="${UI_RULE// /-}"

    tput csr 0 "$UI_CONTENT_BOTTOM" || return 1
    UI_ACTIVE=1
    ui_content_cursor
}

ui_content_cursor() {
    (( UI_ACTIVE )) || return 0
    tput cup 0 0
}

ui_clear_content() {
    (( UI_ACTIVE )) || return 0

    local row
    for ((row=0; row<=UI_CONTENT_BOTTOM; row++)); do
        tput cup "$row" 0
        tput el
    done
    tput cup 0 0
}

ui_draw_footer() {
    (( UI_ACTIVE )) || return 0

    local row=$((UI_LINES - 1))
    local left right

    left="${UI_FOOTER_PROMPT:-Monitoring} ${UI_MONITOR_FRAME:-} — ${UI_SCREEN_LABEL:-Start Menu}"
    right="${UI_FOOTER_COUNTDOWN:-}"

    tput cup "$row" 0
    tput el

    if [[ -n "$right" ]]; then
        printf '%s' "$left"
        tput cup "$row" "$((UI_COLS - ${#right}))"
        printf '%s' "$right"
    else
        printf '%s' "$left"
    fi
}

ui_draw_input_status() {
    (( UI_ACTIVE )) || return 0

    local row=$((UI_LINES - 2))

    tput cup "$row" 0
    tput el

    if [[ -n "$UI_LAST_CHOICE" ]] &&
       (( SECONDS - UI_LAST_CHOICE_AT < 20 )); then
        printf 'Last choice: %s' "$UI_LAST_CHOICE"
    else
        UI_LAST_CHOICE=""
    fi
}

# this helper gives submenu input a 180-second inactivity deadline and updates the persistent footer once per second. It stores a complete line in the variable named by its first argument; return status 2 means timeout.

ui_read_submenu() {
    local result_var="$1"
    local buffer="" chunk="" status remaining deadline
    
    local input_row=$((UI_LINES - 2))
    local input_prefix="Input: "

    deadline=$((SECONDS + 180))
    UI_FOOTER_PROMPT="Choose 1, 2, 3, A, B..."
	UI_FOOTER_COUNTDOWN="Back to Start in: 03:00"

    ui_draw_footer
    tput cup "$input_row" 0
    tput el
    printf '%s' "$input_prefix"
    tput cup "$input_row" "${#input_prefix}"

    while :; do
    
        remaining=$((deadline - SECONDS))
        if (( remaining <= 0 )); then
            UI_FOOTER_COUNTDOWN="Back to Start in: 00:00"
            ui_draw_footer
            ui_draw_input_status
            return 2
        fi

        printf -v UI_FOOTER_COUNTDOWN 'Back to Start in: %02d:%02d' \
            "$((remaining / 60))" "$((remaining % 60))"

        tput sc
        ui_draw_footer
        tput rc

        chunk=""
        IFS= read -r -t 1 chunk </dev/tty
        status=$?

        if [[ -n "$chunk" ]]; then
            buffer+="$chunk"
            deadline=$((SECONDS + 180))
        fi

        if (( status == 0 )); then
            printf -v "$result_var" '%s' "$buffer"
                UI_LAST_CHOICE="$buffer"
				UI_LAST_CHOICE_AT=$SECONDS
				ui_draw_input_status
            UI_FOOTER_COUNTDOWN=""
            return 0
        fi

        # A read timeout can still return characters typed so far.
        # Keep those characters and continue waiting for Enter.
    done
}

ui_hide_footer() {
    (( UI_ACTIVE )) || return 0
    tput cup "$((UI_LINES - 1))" 0
    tput el
}

ui_cleanup() {
    (( UI_ACTIVE )) || return 0

    tput csr 0 "$((UI_LINES - 1))" >/dev/tty
    tput clear >/dev/tty
    tput cup 0 0 >/dev/tty

    UI_ACTIVE=0
}

UI_WAS_ACTIVE=0

show_info() {
    cat <<'EOF'
CKB peer monitor information

If in doubt, keep the default name by skipping the naming step!
Use simple, easily recognizable names such as DigitalOcean, Apple, etc.
Naming groups helps to distribute across providers.
Do not create arbitrary group names; use the actual provider names.

Use a provider name only when your lookup was successful:
To identify the provider of an IP address, you can use a search engine, a Whois
service, or your preferred AI. Only mask the actual IP address in your search
if you are certain that doing so will not result in incorrect search results.

Do not create arbitrary group names; use the provider names consistently.

Sometimes the system will ask for the same IP address again, especially over
the course of several days. That is the expected behavior.

Use the menu to review connected groups, labels, providers, and avoided groups.
EOF
}

show_the_idea() {
    cat <<'EOF'
The Idea

This program improves the decentralization of the Nervos Network.

When you run a Nervos Network node—as is the case with the Neuron Wallet,
for example—peer discovery automatically selects other nodes for your network
node to connect to.

These peers are often hosted on platforms provided by hosting providers or
cloud services. This has the disadvantage of reducing decentralization.

This program helps the Nervos Network because it allows you to view and
identify connections. To do this, you’ll need to search the internet to find
out which provider operates the nodes connected to you.

Use a search engine, a WhoIs service, or artificial intelligence. To do this,
copy the peer's IP address and paste it into a search engine. This will tell
you which provider operates the node. Common examples include Amazon,
Microsoft, and Google.
EOF
}

show_specs() {
    local peer_lines peer_json node_id outbound_count=0 incoming_count=0 allowed
	local choice mode_display pause_input
	
	    case "$GROUP_COUNT_MODE" in
        all_saved) mode_display="All saved groups" ;;
        *)         mode_display="Connected groups only" ;;
    esac

    printf 'Groups considered for decentralization: %s\n\n' "$mode_display"
    printf '1) Connected groups only\n'
    printf '2) All saved groups, including groups without connected peers\n'
    printf 'N) Keep current setting\n'
    printf 'Choice: '

		if ! ui_read_submenu choice; then
			return 2
		fi

    case "${choice,,}" in
        1|connected)
            if save_group_count_mode connected; then
                printf 'Setting saved: connected groups only.\n\n'
            else
                printf 'Could not save the setting; it was not changed.\n\n'
            fi
            ;;
        2|all|all_saved)
            if save_group_count_mode all_saved; then
                printf 'Setting saved: all saved groups.\n\n'
            else
                printf 'Could not save the setting; it was not changed.\n\n'
            fi
            ;;
        n|keep|"")
            printf 'Setting unchanged.\n\n'
            ;;
        *)
            printf 'Invalid choice; setting unchanged.\n\n'
            ;;
    esac

    peer_lines=$(fetch_peers) || {
        printf 'Could not fetch peers from the CKB node.\n'
        return 1
    }

    # Count unique NodeIDs.
    local -A outbound_nodes=() incoming_nodes=()

    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" ]] || continue

        if jq -e '.is_outbound == true' >/dev/null 2>&1 <<<"$peer_json"; then
            outbound_nodes["$node_id"]=1
        elif jq -e '.is_outbound == false' >/dev/null 2>&1 <<<"$peer_json"; then
            incoming_nodes["$node_id"]=1
        fi
    done <<<"$peer_lines"

    outbound_count=${#outbound_nodes[@]}
    incoming_count=${#incoming_nodes[@]}
    allowed=$(provider_peer_limit "$outbound_count") || {
        printf 'Could not calculate the provider peer limit.\n'
        return 1
    }

    printf 'Specs — Current Connection Rules\n\n'
    local i range_start range_end range_limit

    printf 'Selected decentralization level: %s (group size %d)\n' \
        "$DECENTRALIZATION_LEVEL" "$GROUP_SIZE"
    printf 'The ranges specified:\n'

    for ((i=0; i<5; i++)); do
        range_start=$((i * GROUP_SIZE))
        range_end=$((range_start + GROUP_SIZE - 1))
        range_limit=$((i + 1))
        printf '  %-2d–%-2d → %d peer%s per provider\n' \
            "$range_start" "$range_end" "$range_limit" \
            "$([[ $range_limit == 1 ]] && printf '' || printf 's')"
    done

    printf 'Each additional group of %d increases the limit by one.\n\n' \
        "$GROUP_SIZE"

    printf 'There are currently %d outgoing peer%s connected to your network node. ' \
        "$outbound_count" "$([[ $outbound_count == 1 ]] && printf '' || printf 's')"
    printf 'Therefore, according to the currently established standards, up to %d ' \
        "$allowed"
    printf 'peer%s per provider can connect at the same time.\n\n' \
        "$([[ $allowed == 1 ]] && printf '' || printf 's')"
    printf 'There are currently %d incoming peer%s connected. Incoming peers are shown separately and are not included in the provider limit.\n' \
        "$incoming_count" "$([[ $incoming_count == 1 ]] && printf '' || printf 's')"
        
    printf 'To increase the maximum number of allowed connections, you must change '
    printf 'this number in the ckb.toml file and restart the CKB node.\n'
    
        printf '\nPress Enter to return to the Info menu.'
    if ! ui_read_submenu pause_input; then
    return 2
fi
}

choose_decentralization_level() {
    local choice level

    printf 'Choose a decentralization level:\n'
    printf '1) Normal — one additional peer per 5 outgoing peers\n'
    printf '2) Strong — one additional peer per 6 outgoing peers\n'
    printf '3) Heavy  — one additional peer per 7 outgoing peers\n'
    printf '4) Ultra  — one additional peer per 8 outgoing peers\n'
    printf '5) Extreme — one additional peer per 9 outgoing peers\n'
    printf 'N) Cancel\n\n'
    printf 'Current level: %s\n' "$DECENTRALIZATION_LEVEL"
    printf 'Choice: '

    ui_read_submenu choice || return 2

    case "${choice,,}" in
        1|normal) level="normal" ;;
        2|strong) level="strong" ;;
        3|heavy)  level="heavy" ;;
        4|ultra)  level="ultra" ;;
        5|extreme) level="extreme" ;;
        n|cancel|"") return 0 ;;
        *)
            printf 'Invalid choice; setting unchanged.\n'
            return 0
            ;;
    esac

    if save_decentralization_level "$level"; then
        printf 'Decentralization level saved as %s.\n' "$DECENTRALIZATION_LEVEL"
    else
        printf 'Could not save the setting; the level was not changed.\n'
    fi
}

show_avoid_prompt_info() {
    cat <<'EOF'
What is the "temporarily avoid connections" prompt?

========================================
Improving decentralization now: temporarily avoid 
connections from 123.123.123.0/24?
Y to confirm; N to cancel. Default: Y after 2 seconds.
========================================

This message describes the process that this program performs automatically. It temporarily avoids connections to certain peers from the same provider. This improves decentralization. The default setting automates this. This message is displayed briefly and, while it allows the user to interact with it, this is not normally necessary. Just wait until these lines of text disappear; the program is running normally.
EOF
}

show_provider_group_ranking() {
    local peer_lines summary row connected cap group_count choice mode_display

    while true; do
    
            ui_clear_content
			ui_content_cursor
    
        case "$GROUP_COUNT_MODE" in
            all_saved) mode_display="All saved groups" ;;
            *)         mode_display="Connected groups only" ;;
        esac

        printf '\nProvider Group Ranking\n'
        printf 'Groups counted: %s\n\n' "$mode_display"
        printf '%-24s %8s %8s %8s\n' \
            "Provider label" "Groups" "Peers" "Limit"

        peer_lines=$(fetch_peers) || {
            printf 'Could not fetch peers from the CKB node.\n'
            return 1
        }

        summary=$(provider_counts "$peer_lines") || {
            printf 'Could not calculate provider counts.\n'
            return 1
        }

        if [[ -z "$summary" ]]; then
            printf 'No providers with connected outbound peers found.\n'
        else
            while IFS=$'\t' read -r row connected cap; do
                [[ -n "$row" ]] || continue
                group_count=$(provider_label_group_count "$row" "$peer_lines") || continue
                printf '%-24s %8d %8d %8d\n' \
                    "$row" "$group_count" "$connected" "$cap"
            done <<<"$summary"
        fi

        printf '\n1) Connected groups only\n'
        printf '2) All saved groups\n'
        printf 'N) Return\nChoice: '
        ui_read_submenu choice || return 2

        ui_clear_content
        ui_content_cursor

        case "${choice,,}" in
            1|connected)
                if save_group_count_mode connected; then
                    printf 'Setting saved: connected groups only.\n'
                else
                    printf 'Could not save the setting.\n'
                fi
                ;;
            2|all|all_saved)
                if save_group_count_mode all_saved; then
                    printf 'Setting saved: all saved groups.\n'
                else
                    printf 'Could not save the setting.\n'
                fi
                ;;
            n|back|"")
                return 0
                ;;
            *)
                printf 'Invalid choice; setting unchanged.\n'
                ;;
        esac
    done
}

show_info_menu() {
    local choice pause_input submenu_status

    UI_SCREEN_LABEL="Info"

    while true; do
        ui_content_cursor
        printf 'Info\n\n'
        printf '1) Info\n'
        printf '2) The Idea\n'
        printf '3) Specs\n'
        printf '4) What is the "temporarily avoid connections" prompt?\n'
        printf '5) Change decentralization level\n'
        printf '6) Provider group ranking\n'
        printf 'N) Return to monitor\n\n'
        printf 'Choice: '

        if ! ui_read_submenu choice; then
            # Inactivity timeout: return to the Start Menu.
            return 0
        fi

        case "${choice,,}" in
            1|i|info)
                ui_clear_content
                ui_content_cursor
                show_info
                printf '\nPress Enter to return to the Info menu.'
                ui_read_submenu pause_input || return 0
                ui_clear_content
                ;;
            2|t|idea)
                ui_clear_content
                ui_content_cursor
                show_the_idea
                printf '\nPress Enter to return to the Info menu.'
                ui_read_submenu pause_input || return 0
                ui_clear_content
                ;;
            3|s|specs)
                ui_clear_content
                ui_content_cursor
                show_specs
                submenu_status=$?
                (( submenu_status == 2 )) && return 0
                ui_clear_content
                ;;
            4|w|prompt)
                ui_clear_content
                ui_content_cursor
                show_avoid_prompt_info
                printf '\nPress Enter to return to the Info menu.'
                ui_read_submenu pause_input || return 0
                ui_clear_content
                ;;
            5|level|decentralization)
                ui_clear_content
                ui_content_cursor
                choose_decentralization_level
                submenu_status=$?
                (( submenu_status == 2 )) && return 0
                printf '\nPress Enter to return to the Info menu.'
                ui_read_submenu pause_input || return 0
                ui_clear_content
                ;;
            6|ranking|groups)
                ui_clear_content
                ui_content_cursor
                show_provider_group_ranking
                submenu_status=$?
                (( submenu_status == 2 )) && return 0
                ui_clear_content
                ;;
            n|q|back|"")
                return 0
                ;;
            *)
                printf 'Invalid choice. Choose 1, 2, 3, 4, 5, 6 or N.\n'
                ;;
        esac
    done
}

manage_groups() {
    local peer_lines peer_json node_id ip group choice index selected
    local label display_group status_message="" provider_label selected_provider
    local -a groups=() peers=() no_peer_groups=() connected_groups=() provider_labels=() provider_groups=()
    local -A group_seen=() group_peers=() peer_seen=() provider_seen=() provider_group_count=() provider_group_list=()

    [[ -r /dev/tty ]] || {
        printf 'No interactive terminal available.\n'
        return 1
    }

    peer_lines=$(fetch_peers) || {
        printf 'Could not fetch peers from the CKB node.\n'
        return 1
    }

    # Include groups already saved, even if they currently have no peers.
    for group in "${!GROUP_LABEL[@]}"; do
        group_seen["$group"]=1
    done

    # Add currently connected groups and record their peer IDs and IPs.
    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" ]] || continue

        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            group=$(ip_group "$ip") || continue
            group_seen["$group"]=1

            if [[ -z "${peer_seen["$group|$node_id"]+x}" ]]; then
                peer_seen["$group|$node_id"]=1
                group_peers["$group"]+="${group_peers[$group]:+; }$node_id"
            fi
            group_peers["$group|ips"]+="${group_peers[$group|ips]:+ }$ip"
        done < <(peer_ips "$peer_json")
    done <<<"$peer_lines"

    if (( ${#group_seen[@]} == 0 )); then
        printf 'No groups found.\n'
        return 0
    fi

    mapfile -t groups < <(printf '%s\n' "${!group_seen[@]}" | sort)

		for group in "${groups[@]}"; do
		if [[ -n "${group_peers[$group]+x}" ]]; then
			connected_groups+=("$group")
		else
			no_peer_groups+=("$group")
		fi
	done
	
    # Start of Build the provider-label index.
    for group in "${groups[@]}"; do
        provider_label="${GROUP_LABEL[$group]:-[unnamed]}"
        [[ "$provider_label" == "[unnamed]" || "$provider_label" == "[skipped]" ]] && continue
        [[ "$provider_label" == "Strela" ]] && provider_label=$(strela_label_for_group "$group")

        provider_seen["$provider_label"]=1
        provider_group_count["$provider_label"]=$(( ${provider_group_count[$provider_label]:-0} + 1 ))
        provider_group_list["$provider_label"]+="${provider_group_list[$provider_label]:+ }$group"
    done

    mapfile -t provider_labels < <(printf '%s\n' "${!provider_seen[@]}" | sort)

    # End of Build the provider-label index.

    while true; do
        ui_clear_content
        ui_content_cursor
        groups=()

        printf '\nGroups with no connected peers:\n'
        for group in "${no_peer_groups[@]}"; do
            index=${#groups[@]}
            groups+=("$group")
            label="${GROUP_LABEL[$group]:-[unnamed]}"
            [[ "$label" == "Strela" ]] && label=$(strela_label_for_group "$group")
            display_group=$(group_for_display "$group")
            printf '%d) %-18s %s\n' "$((index + 1))" "$label" "$display_group"
        done

        printf '\nGroups with connected peers:\n'
        for group in "${connected_groups[@]}"; do
            index=${#groups[@]}
            groups+=("$group")
            label="${GROUP_LABEL[$group]:-[unnamed]}"
            [[ "$label" == "Strela" ]] && label=$(strela_label_for_group "$group")
            display_group=$(group_for_display "$group")
            printf '%d) %-18s %s\n' "$((index + 1))" "$label" "$display_group"
        done
        
				# print status_message below the listed groups
                if [[ -n "$status_message" ]]; then
					printf '\n%s\n' "$status_message"
					status_message=""
				fi
        
        printf 'P) Sort by Provider Label\nN) Return\nChoice: '

		ui_read_submenu choice || return 0

        if [[ "${choice,,}" == "p" ]]; then
            selected=""

            while true; do
                ui_clear_content
				ui_content_cursor
                printf '\nGroups by provider label:\n'

                if (( ${#provider_labels[@]} == 0 )); then
                    printf 'No named provider groups found.\n'
                    printf 'N) Back\nChoice: '
                    ui_read_submenu choice || return 0
                    break
                fi

                for index in "${!provider_labels[@]}"; do
                    provider_label="${provider_labels[$index]}"
                    printf '%d) %s: %s %s\n' \
                        "$((index + 1))" \
                        "$provider_label" \
                        "${provider_group_count[$provider_label]}" \
                        "$([[ "${provider_group_count[$provider_label]}" == "1" ]] && printf 'group' || printf 'groups')"
                done

                printf 'N) Back to groups\nChoice: '
                ui_read_submenu choice || return 0
                [[ "${choice,,}" == "n" ]] && break

                [[ "$choice" =~ ^[0-9]+$ ]] || {
                    printf 'Enter a provider number or N.\n'
                    continue
                }

                index=$((10#$choice - 1))
                (( index >= 0 && index < ${#provider_labels[@]} )) || {
                    printf 'That provider number is out of range.\n'
                    continue
                }

                selected_provider="${provider_labels[$index]}"
                read -r -a provider_groups <<<"${provider_group_list[$selected_provider]}"

                while true; do
                    ui_clear_content
					ui_content_cursor
                    printf '\n%s groups:\n' "$selected_provider"

                    for index in "${!provider_groups[@]}"; do
                        group="${provider_groups[$index]}"
                        display_group=$(group_for_display "$group")
                        printf '%d) %s\n' "$((index + 1))" "$display_group"
                    done

                    printf 'N) Back to provider labels\nChoice: '
					ui_read_submenu choice || return 0
                    [[ "${choice,,}" == "n" ]] && break

                    [[ "$choice" =~ ^[0-9]+$ ]] || {
                        printf 'Enter a group number or N.\n'
                        continue
                    }

                    index=$((10#$choice - 1))
                    (( index >= 0 && index < ${#provider_groups[@]} )) || {
                        printf 'That group number is out of range.\n'
                        continue
                    }

                    selected="${provider_groups[$index]}"
                    break 2
                done
            done

            [[ -z "$selected" ]] && continue
        else
            [[ "${choice,,}" == "n" ]] && return 0
            [[ "$choice" =~ ^[0-9]+$ ]] || {
                printf 'Enter a group number, P, or N.\n'
                continue
            }

            index=$((10#$choice - 1))
            (( index >= 0 && index < ${#groups[@]} )) || {
                printf 'That group number is out of range.\n'
                continue
            }

            selected="${groups[$index]}"
        fi
			label="${GROUP_LABEL[$selected]:-[unnamed]}"
			[[ "$label" == "Strela" ]] && label=$(strela_label_for_group "$selected")
			display_group=$(group_for_display "$selected")

        ui_clear_content
        ui_content_cursor

        printf '\n%s — %s\n' "$label" "$display_group"
        if [[ -n "${group_peers[$selected]+x}" ]]; then
            printf 'Connected NodeIDs: %s\n' "${group_peers[$selected]}"
            printf 'Connected IPs: %s\n' "${group_peers[$selected|ips]}"
        else
            printf 'No peers from this group are currently connected.\n'
        fi

        printf '\nR) Remove this group’s label and send it to Review skipped groups\n'
        printf 'N) Back to groups\nChoice: '
			ui_read_submenu choice || return 0

        case "${choice,,}" in
            r|remove)
                GROUP_LABEL["$selected"]="[skipped]"
                GROUP_LAST_SEEN["$selected"]="$(date +%s)"
                save_group_state
				status_message="Marked $display_group as skipped. Rename it in Menu 2 — Review skipped groups."
                ;;
            n|back|"")
                ;;
            *)
                printf 'No change made.\n'
                ;;
        esac
    done
}

ui_draw_start_menu() {
    ui_clear_content
    ui_content_cursor
    UI_SCREEN_LABEL="Start Menu"
    UI_FOOTER_PROMPT="Monitoring"
    UI_FOOTER_COUNTDOWN=""

    printf 'CKB Peer Monitor — Start Menu\n\n'
    printf '1) Connected groups\n'
    printf '2) Review skipped groups\n'
    printf '3) Provider summary\n'
    printf '4) Info\n'
    printf '5) Manage groups\n'
    printf '6) Group NodeIDs/pings\n'
    printf '7) Peer Removal History\n'
    printf 'Q) Quit\n\n'
    printf 'Choose an option. Peer checks run every %d seconds.\n' "$POLL_SECONDS"
}

show_menu() {
    local choice="" tick=0 frame_index=0 seconds_left pause_input
    local ticks_per_poll=$(( (POLL_SECONDS * 10 + 2) / 3 ))
    local -a frames=('.' '..' '...' '....' '...' '..')

    ui_draw_start_menu

    while (( tick < ticks_per_poll )); do
        seconds_left=$((POLL_SECONDS - tick * 3 / 10))
        (( seconds_left < 1 )) && seconds_left=1

        UI_MONITOR_FRAME="${frames[$frame_index]}"
        UI_FOOTER_PROMPT="Monitoring"
        UI_SCREEN_LABEL="Start Menu"
        UI_FOOTER_COUNTDOWN="${seconds_left}s"
        ui_draw_footer
        ui_draw_input_status

        choice=""
        if IFS= read -r -s -n 1 -t 0.3 choice </dev/tty; then
            case "${choice,,}" in
                1|g)
                    ui_clear_content
                    UI_SCREEN_LABEL="Connected Groups"
                    show_connected_groups
                    printf '\nPress Enter to return to the Start Menu.'
                    ui_read_submenu pause_input || true
                    ;;
                2|r)
                    ui_clear_content
                    UI_SCREEN_LABEL="Review Skipped Groups"
                    review_skipped_groups
                    save_group_state
                    printf '\nPress Enter to return to the Start Menu.'
                    ui_read_submenu pause_input || true
                    ;;
                3|p)
                    ui_clear_content
                    UI_SCREEN_LABEL="Provider Summary"
                    show_provider_summary
                    printf '\nPress Enter to return to the Start Menu.'
                    ui_read_submenu pause_input || true
                    ;;
                4|i)
                    ui_clear_content
                    UI_SCREEN_LABEL="Info"
                    show_info_menu
                    ;;
                5|s)
                    ui_clear_content
                    UI_SCREEN_LABEL="Manage Groups"
                    manage_groups
                    ;;
                6|d)
                    ui_clear_content
                    UI_SCREEN_LABEL="Connected Group Details"
                    show_connected_group_details
                    printf '\nPress Enter to return to the Start Menu.'
                    ui_read_submenu pause_input || true
                    ;;
                7|b)
                    ui_clear_content
                    UI_SCREEN_LABEL="Peer Removal History"
                    show_banned_groups
                    printf '\nPress Enter to return to the Start Menu.'
                    ui_read_submenu pause_input || true
                    ;;
                q)
                    ui_cleanup
                    printf 'Stopping monitor.\n'
                    exit 0
                    ;;
                *)
                    ui_clear_content
                    ui_content_cursor
                    printf 'Unknown choice.\n'
                    sleep 1
                    ;;
            esac

            ui_draw_start_menu
            tick=0
            continue
        fi

        frame_index=$(( (frame_index + 1) % ${#frames[@]} ))
        tick=$((tick + 1))
    done
}

handle_preview_groups() {
    local group choice
    local -a new_groups=()

    for group in "${!PREVIEW_GROUP_IP[@]}"; do
        [[ -z "${GROUP_LABEL[$group]+x}" ]] && new_groups+=("$group")
    done

    (( ${#new_groups[@]} > 0 )) || return 0

    printf '\nWhat would you like to do with the %d new group(s)?\n' "${#new_groups[@]}"
    printf '1) Name new Groups\n'
    printf '2) Keep default Names\n'

    if [[ ! -r /dev/tty ]]; then
        printf 'No interactive terminal; keeping the default group IDs.\n'
        choice=2
    else
        IFS= read -r -p 'Choose 1 or 2: ' choice </dev/tty || choice=2
    fi

    case "$choice" in
        1)
            for group in "${new_groups[@]}"; do
                group_label_for "$group" "${PREVIEW_GROUP_IP[$group]}"
            done
            ;;
        2|*)
            for group in "${new_groups[@]}"; do
                GROUP_LABEL["$group"]="[skipped]"
                GROUP_LAST_SEEN["$group"]="$(date +%s)"
            done
            printf '\nNaming skipped. Default group IDs are kept. '
            printf 'You can name these groups later with “Review skipped groups”.\n'
            ;;
    esac

    save_group_state
}

groups_for_provider() {
    local provider="$1" peer_lines="$2"
    local -A found=()
    local peer_json ip group target_group

    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
			# outbound check
			jq -e '.is_outbound == true' >/dev/null 2>&1 <<<"$peer_json" || continue
        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            group=$(ip_group "$ip") || continue
				if [[ "$provider" == Strela@* ]]; then
				target_group="${provider#Strela@}"
				[[ "$group" == "$target_group" ]] && found["$group"]=1
				else
					[[ "${GROUP_LABEL[$group]:-}" == "$provider" ]] && found["$group"]=1
				fi
        done < <(peer_ips "$peer_json")
    done <<<"$peer_lines"

    printf '%s\n' "${!found[@]}" | sort
}

outbound_group_count() {
    local target_group="$1" peer_lines="$2"
    local peer_json node_id ip group count=0
    local -A seen=()

    while IFS= read -r peer_json; do
        [[ -n "$peer_json" ]] || continue
        jq -e '.is_outbound == true' >/dev/null 2>&1 <<<"$peer_json" || continue

        node_id=$(jq -r '.node_id // empty' <<<"$peer_json")
        [[ -n "$node_id" && -z "${seen[$node_id]+x}" ]] || continue

        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            group=$(ip_group "$ip") || continue
            if [[ "$group" == "$target_group" ]]; then
                seen["$node_id"]=1
                count=$((count + 1))
                break
            fi
        done < <(peer_ips "$peer_json")
    done <<<"$peer_lines"

    printf '%d\n' "$count"
}

provider_label_group_count() {
    local provider="$1" peer_lines="$2"
    local group label target_group count=0
    local -A found=()

    if [[ "$GROUP_COUNT_MODE" == "all_saved" ]]; then
        for group in "${!GROUP_LABEL[@]}"; do
            label="${GROUP_LABEL[$group]:-}"
            [[ -n "$label" && "$label" != "[skipped]" ]] || continue

            if [[ "$provider" == Strela@* ]]; then
                target_group="${provider#Strela@}"
                [[ "$label" == "Strela" && "$group" == "$target_group" ]] &&
                    found["$group"]=1
            else
                [[ "$label" == "$provider" ]] && found["$group"]=1
            fi
        done
    else
        while IFS= read -r group; do
            [[ -n "$group" ]] && found["$group"]=1
        done < <(groups_for_provider "$provider" "$peer_lines")
    fi

    count=${#found[@]}
    printf '%d\n' "$count"
}

enforce_provider_limits() {
    local peer_lines="$1"
    local summary ranked candidate
    local row connected cap group label tier count random_key needed

    local -A tried_groups=()

    while true; do
        summary=$(provider_counts "$peer_lines") || return 1

        # Rank every eligible candidate across all over-limit provider labels:
        # tier 0 = non-Strela; tier 1 = Strela.
		# Within a tier, provider labels with more groups come first.
        ranked=$(
            {
                while IFS=$'\t' read -r row connected cap; do
                    [[ -n "$row" ]] || continue
                    (( connected > cap )) || continue
                    needed=$((connected - cap))

                    while IFS= read -r group; do
                    
                        [[ -n "$group" ]] || continue
                        [[ -n "${tried_groups[$group]+x}" ]] && continue

                        label="${GROUP_LABEL[$group]:-}"
                        if [[ "$label" == "Strela" ]]; then
                            tier=1
                        else
                            tier=0
                        fi

						count=$(provider_label_group_count "$row" "$peer_lines") || continue
                        random_key=$RANDOM

						printf '%d\t%d\t%d\t%s\t%d\n' \
						"$tier" "$count" "$random_key" "$group" "$needed"

                    done < <(groups_for_provider "$row" "$peer_lines")
                done <<<"$summary"
            } | sort -k1,1n -k2,2nr -k3,3n
        )

        [[ -n "$ranked" ]] || return 0

			candidate="${ranked%%$'\n'*}"
			IFS=$'\t' read -r tier count random_key group needed <<<"$candidate"
			tried_groups["$group"]=1

			label="${GROUP_LABEL[$group]:-[unlabeled]}"
			action_group "$group" "$peer_lines" \
			"Provider $label is above its current peer limit." "$needed" || true

        peer_lines=$(fetch_peers) || {
            log "Could not refresh peers after checking provider limits."
            return 1
        }
    done
}

main() {
    SELECTED_PROVIDER_LABELS=()
    SELECTED_PROVIDER_LABELS_READY=0

    command -v curl >/dev/null || { echo "Missing required command: curl" >&2; return 1; }
    command -v jq >/dev/null || { echo "Missing required command: jq" >&2; return 1; }

	load_decentralization_level
	load_group_count_mode
	load_group_state

    local choice="" start now next_tick peer_lines last_peer_lines=""
    local elapsed remaining

	printf 'Start phase initiated ....\n'
	printf 'What to do now? - RUN: start live mode now | EXIT: quit\n'

    printf '\nThis monitor expects your local CKB Node to be running.\n'
    printf 'Start CKB first, then run this script. Tested with v0.210.0\n\n'

    start=$(date +%s)
    next_tick=$start

    while true; do
        if IFS= read -r -s -n 1 -t 0.1 choice </dev/tty; then
            case "${choice,,}" in
                r)
                    printf '\nStarting live mode.\n'
                    break
                    ;;
                q)
                    ui_cleanup
                    printf '\nStopping monitor.\n'
                    return 0
                    ;;
            esac
        fi

        now=$(date +%s)
        elapsed=$((now - start))
        remaining=$((PREVIEW_SECONDS - elapsed))

        if (( remaining <= 0 )); then
            break
        fi

        printf '\rStart phase initiated .... %02d:%02d remaining ' \
            "$((remaining / 60))" "$((remaining % 60))"

        if (( now >= next_tick )); then
            process_cycle preview || true
            peer_lines=$(fetch_peers 2>/dev/null) && last_peer_lines="$peer_lines"
            next_tick=$((now + POLL_SECONDS))
        fi

        choice=""
        if IFS= read -r -t 1 choice </dev/tty 2>/dev/null; then
            case "${choice^^}" in
                RUN|R)
                    break
                    ;;
                EXIT|E|Q|QUIT)
                    printf '\nExited without entering live mode.\n'
                    return 0
                    ;;
                *)
                    printf '\nType RUN to start live mode now, or EXIT to quit.\n'
                    ;;
            esac
        fi
    done

    printf '\r\033[K'
	print_preview_report "$last_peer_lines"
	handle_preview_groups
	sleep 18
	ui_draw_footer

    # Start fresh live counters; preview readings never trigger actions.
    PING_SAMPLES=()
    MISSING_PINGS=()
    ACTED=()

    ui_init || {
        printf 'Could not initialize the terminal menu. Use Konsole with tput available.\n' >&2
        return 1
    }

    log "Entering live monitoring."

while true; do
    # Run peer checks and any prompts/logging in the normal terminal.
        process_cycle live || true
        ui_draw_footer

        ui_clear_content
    show_menu
done
}

trap 'ui_cleanup; printf "\nStopped.\n"; exit 0' INT TERM
main "$@"
