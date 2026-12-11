# Bash 3.2. Run bounded, read-only checks in a subshell; never change caller traps.
run_network_probe() (
    umask 077
    np_url=${1-};np_scratch=${2-};np_assets=${3-};np_host=${4-}
    np_dir="$np_scratch/network-probe-private";np_pid="";np_status=complete
    mkdir -p "$np_dir" || return 0
    np_started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    np_version="";np_proxy_mode=none_detected;np_proxy_host="";np_interface="";np_gateway="";np_vpn=unknown
    np_signal() {
        np_status=interrupted
        if [ -n "$np_pid" ];then kill -TERM "$np_pid" 2>/dev/null || true;fi
    }
    trap np_signal INT TERM
    np_context() {
        printf 'status\t%s\nhostname\t%s\nstarted_utc\t%s\nclient_version\t%s\nproxy_mode\t%s\nproxy_hostname\t%s\ninterface\t%s\ngateway\t%s\nvpn_hint\t%s\n' \
            "$np_status" "$np_host" "$np_started" "$np_version" "$np_proxy_mode" "$np_proxy_host" "$np_interface" "$np_gateway" "$np_vpn" > "$np_dir/context.tsv"
    }
    # Do not trust the caller's URL validation, or allow curl config injection.
    np_valid=1
    [[ "$np_host" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || np_valid=0
    [ "${#np_host}" -le 260 ] && [ "${#np_url}" -le 16384 ] || np_valid=0
    case "$np_url" in https://*) ;;*) np_valid=0;;esac
    case "$np_url" in *$'\n'*|*$'\r'*|*$'\t'*|*' '*|*'"'*|*'\'*|*'#'*) np_valid=0;;esac
    np_authority=${np_url#https://};np_authority=${np_authority%%/*}
    [ "$np_authority" = "$np_host" ] || np_valid=0
    if [ "$np_valid" -eq 0 ];then
        np_status=unavailable;printf 'invalid_input\n' > "$np_dir/limitation"
    elif ! command -v curl >/dev/null 2>&1;then
        np_status=unavailable;printf 'missing_curl\n' > "$np_dir/limitation"
    else
        np_version=$(curl -q --version 2>/dev/null | awk 'NR==1 && $1=="curl" && $2 ~ /^[0-9]+[.][0-9]+([.][0-9]+)?$/ {print $2}')
        np_proxy=${https_proxy:-${HTTPS_PROXY:-${all_proxy:-${ALL_PROXY:-}}}}
        if [ -n "$np_proxy" ];then
            np_proxy_mode=environment
            np_proxy_host=${np_proxy#*://};np_proxy_host=${np_proxy_host##*@};np_proxy_host=${np_proxy_host%%/*}
        elif [ "$(uname -s)" = Darwin ] && command -v scutil >/dev/null 2>&1;then
            # Observe only; curl may not use the system/PAC configuration.
            scutil --proxy > "$np_dir/system-proxy.txt" 2>/dev/null || true
            if awk '/(HTTPSEnable|ProxyAutoConfigEnable|ProxyAutoDiscoveryEnable)[[:space:]]*:[[:space:]]*1/ {found=1} END{exit !found}' "$np_dir/system-proxy.txt";then
                np_proxy_mode=system_detected
                np_proxy_host=$(awk '$1=="HTTPSProxy" && $2==":" {print $3;exit}' "$np_dir/system-proxy.txt")
            fi
        fi
        printf 'url = "%s"\n' "$np_url" > "$np_dir/request.conf"
        np_url="";np_proxy=""
        np_format='http_status=%{http_code}\nproxy_http_status=%{http_connect}\nremote_ip=%{remote_ip}\nremote_port=%{remote_port}\nlocal_ip=%{local_ip}\ntime_namelookup_seconds=%{time_namelookup}\ntime_connect_seconds=%{time_connect}\ntime_appconnect_seconds=%{time_appconnect}\ntime_starttransfer_seconds=%{time_starttransfer}\ntime_total_seconds=%{time_total}\ndownloaded_bytes=%{size_download}\ntls_verify_result=%{ssl_verify_result}\n'
        for np_method in HEAD GET;do
            [ "$np_status" != interrupted ] || break
            np_name=$(printf '%s' "$np_method" | tr '[:upper:]' '[:lower:]')
            # RLIMIT_FSIZE also bounds older curl builds when a server sends an
            # unknown-length body and ignores Range. Socket buffers may over-read
            # slightly before abort; at most 64 KiB of body can be captured.
            (
                ulimit -c 0
                ulimit -f 64
                if [ "$np_method" = HEAD ];then
                    exec curl -q --globoff --config "$np_dir/request.conf" --silent --show-error --proto '=https' \
                        --head --connect-timeout 4 --max-time 8 --retry 0 --max-redirs 0 \
                        --dump-header "$np_dir/$np_name.headers" --output /dev/null --write-out "$np_format"
                else
                    exec curl -q --globoff --config "$np_dir/request.conf" --silent --show-error --proto '=https' \
                        --range 0-0 --connect-timeout 4 --max-time 8 --retry 0 --max-redirs 0 --max-filesize 65536 \
                        --dump-header "$np_dir/$np_name.headers" --output "$np_dir/$np_name.body" --write-out "$np_format"
                fi
            ) > "$np_dir/$np_name.metrics" 2> "$np_dir/$np_name.error" &
            np_pid=$!
            wait "$np_pid" 2>/dev/null;np_exit=$?
            if [ "$np_status" = interrupted ];then
                kill -TERM "$np_pid" 2>/dev/null || true;wait "$np_pid" 2>/dev/null || true
            fi
            np_pid=""
            printf '%s\n' "$np_exit" > "$np_dir/$np_name.exit"
        done
        # Use the actual connected peer, which may be a proxy, for route context.
        np_peer=$(awk -v mode=remote -v directory="$np_dir" -f "$np_assets/network-probe.awk")
        if [ "$np_status" != interrupted ] && [ -n "$np_peer" ];then
            if [ "$(uname -s)" = Darwin ] && command -v route >/dev/null 2>&1;then
                route -n get "$np_peer" > "$np_dir/route.txt" 2>/dev/null || true
                np_interface=$(awk '$1=="interface:" {print $2;exit}' "$np_dir/route.txt")
                np_gateway=$(awk '$1=="gateway:" {print $2;exit}' "$np_dir/route.txt")
            elif command -v ip >/dev/null 2>&1;then
                ip -o route get "$np_peer" > "$np_dir/route.txt" 2>/dev/null || true
                np_interface=$(awk '{for(i=1;i<NF;i++)if($i=="dev"){print $(i+1);exit}}' "$np_dir/route.txt")
                np_gateway=$(awk '{for(i=1;i<NF;i++)if($i=="via"){print $(i+1);exit}}' "$np_dir/route.txt")
            fi
            case "$np_interface" in utun*|tun*|tap*|wg*|ppp*) np_vpn=possible;;esac
        fi
    fi
    trap '' INT TERM
    np_context
    awk -v directory="$np_dir" -f "$np_assets/network-probe.awk" > "$np_scratch/network-probe.json"
    rm -rf -- "$np_dir"
    return 0
)
