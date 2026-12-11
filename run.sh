#!/bin/bash
# Compatible with macOS Bash 3.2 and Ubuntu Bash. No Python, Node, or jq needed.
# Parse the complete runner before execution so edits cannot change an active run.
main() {
set -u
umask 077
terminal_locale=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
export LC_ALL=C
base=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
url_file=""; expected=0; concurrency=1; block_size=4; max_seconds=1800
output_root="$base/results"; azcopy=""; self_test=0; public_blob=0; pid=""; stop_reason=""
sas_expiry="";sas_start=""
diagnostics_only=0;skip_diagnostics=0;plain=0;azcopy_version=10.34.2
azure_test=0;list_regions=0;region="";region_name="";source_mode=sas_url;awake_pid="";idle_sleep_inhibited=0
progress_active=0;progress_length=0;progress_columns=120
progress_width() {
    progress_columns=120
    if [ -t 1 ];then
        progress_columns=$(tput cols 2>/dev/null) || progress_columns=80
        case "$progress_columns" in ''|*[!0-9]*) progress_columns=80;;esac
        [ "$progress_columns" -gt 1 ] || progress_columns=80
        progress_columns=$((progress_columns-1))
    fi
}
show_progress() {
    local line="$1" draw_width
    if [ -t 1 ];then
        line=${line:0:progress_columns}
        draw_width=${#line}
        [ "$progress_length" -le "$draw_width" ] || draw_width=$progress_length
        [ "$draw_width" -le "$progress_columns" ] || draw_width=$progress_columns
        printf '\r'
        terminal_emit progress "$(printf '%-*s' "$draw_width" "$line")"
        progress_length=${#line};progress_active=1
    else
        printf '%s\n' "$line"
    fi
}
finish_progress() {
    if [ "$progress_active" -eq 1 ];then printf '\n';progress_active=0;fi
}
clear_progress() {
    if [ "$progress_active" -eq 1 ];then printf '\r%*s\r' "$progress_length" '';progress_active=0;progress_length=0;fi
}
usage() {
    cat <<'EOF'
Download Diagnostics 0.2.1
Usage: bash run.sh [options]
  --url-file PATH       Read a SAS URL from a local text file; otherwise prompt
  --public-blob         Use a public Azure Blob URL without a SAS token
  --azure-test          Create a fresh regional AzureSpeed link (104.86 MB)
  --region NAME        Azure test region; prompts when omitted interactively
  --list-regions       List region names without starting a download
  --size-mb N           Expected size in decimal MB (e.g. 100, 250, 500, ... 5000)
  --expected-bytes N    Exact expected bytes (alternative to --size-mb)
  --concurrency N       Concurrent requests, 1-32 (default 1)
  --block-size-mib N    Range/chunk size, 1-64 MiB (default 4)
  --max-seconds N       Maximum runtime, 1-86400 seconds (default 1800)
  --output-dir PATH     Parent folder for a new report directory
  --azcopy-path PATH    Use an existing AzCopy 10.34.2 executable
  --diagnostics-only    Check connectivity without downloading the whole file
  --skip-diagnostics    Skip connection probes; run the AzCopy transfer only
  --plain              Disable terminal colors and emoji
  --self-test           Generate a synthetic report without network access
  --help               Show this help
No file body is saved. Run again with another URL to test another file size.
EOF
}
die() { clear_progress;printf 'Error: %s\n' "$1" >&2; exit 2; }
integer() { case "$1" in ''|*[!0-9]*) return 1;; esac; [ "${#1}" -le 12 ]; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage;exit 0;;
        --plain) plain=1;shift;continue;;
        --self-test) self_test=1;shift;continue;;
        --diagnostics-only) diagnostics_only=1;shift;continue;;
        --skip-diagnostics) skip_diagnostics=1;shift;continue;;
        --public-blob) public_blob=1;source_mode=public_blob;shift;continue;;
        --azure-test) azure_test=1;shift;continue;;
        --list-regions) list_regions=1;shift;continue;;
        --region|--url-file|--size-mb|--expected-bytes|--concurrency|--block-size-mib|--max-seconds|--output-dir|--azcopy-path)
            [ "$#" -ge 2 ] || die 'An option is missing its value.';;
        *) die 'Unknown option. Use --help.';;
    esac
    case "$1" in
        --region) region=$2;azure_test=1;;
        --url-file) url_file=$2;;
        --size-mb) integer "$2" && [ "$2" -ge 1 ] && [ "$2" -le 5000 ] || die 'Size must be 1-5000 decimal MB.';expected=$((10#$2 * 1000000));;
        --expected-bytes) integer "$2" && [ "$2" -ge 1 ] && [ "$2" -le 5368709120 ] || die 'Expected bytes must be 1-5368709120.';expected=$((10#$2));;
        --concurrency) integer "$2" && [ "$2" -ge 1 ] && [ "$2" -le 32 ] || die 'Concurrency must be 1-32.';concurrency=$((10#$2));;
        --block-size-mib) integer "$2" && [ "$2" -ge 1 ] && [ "$2" -le 64 ] || die 'Block size must be 1-64 MiB.';block_size=$((10#$2));;
        --max-seconds) integer "$2" && [ "$2" -ge 1 ] && [ "$2" -le 86400 ] || die 'Runtime must be 1-86400 seconds.';max_seconds=$((10#$2));;
        --output-dir) output_root=$2;;
        --azcopy-path) azcopy=$2;;
    esac
    shift 2
done
scratch=$(mktemp -d "${TMPDIR:-/tmp}/download-diagnostics-private-XXXXXX") || die 'Cannot create temporary storage.'
cleanup() {
    finish_progress
    if [ -n "$pid" ];then kill -TERM "$pid" 2>/dev/null || true;wait "$pid" 2>/dev/null || true;fi
    if [ -n "$awake_pid" ];then kill "$awake_pid" 2>/dev/null || true;wait "$awake_pid" 2>/dev/null || true;fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'stop_reason=interrupted; if [ -n "$pid" ];then kill -TERM "$pid" 2>/dev/null || true;fi' INT TERM
# Report generation and live parsing use the same assets for the entire run.
assets="$scratch/assets"
mkdir -p "$assets" || die 'Cannot prepare diagnostic assets.'
cp -R "$base/assets/." "$assets/" || die 'Cannot copy diagnostic assets.'
. "$assets/terminal.sh"
terminal_init
. "$assets/azure-test.sh"
. "$assets/network-probe.sh"
if [ "$diagnostics_only" -eq 1 ] && { [ "$skip_diagnostics" -eq 1 ] || [ "$self_test" -eq 1 ]; };then die 'Choose --diagnostics-only without --skip-diagnostics or --self-test.';fi
if [ "$list_regions" -eq 1 ];then show_regions;exit 0;fi
terminal_heading
if [ "$self_test" -eq 1 ] && [ "$azure_test" -eq 1 ];then die 'Choose --self-test or --azure-test, not both.';fi
if [ "$self_test" -eq 0 ] && [ "$azure_test" -eq 0 ] && [ -z "$url_file" ] && [ "$public_blob" -eq 0 ] && [ -t 0 ];then
    printf 'Download source: 1) Paste a SAS URL  2) Create an Azure test link\nChoice [1]: '
    IFS= read -r choice || die 'Source selection was cancelled.'
    case "$choice" in ''|1) ;;2) azure_test=1;;*) die 'Choose 1 or 2.';;esac
fi
case "$(uname -s)" in Darwin) os=darwin;;Linux) os=linux;;*) die 'Use Run-Windows.cmd on Windows.';;esac
case "$(uname -m)" in arm64|aarch64) arch=arm64;;x86_64|amd64) arch=amd64;;*) die 'This processor is not supported.';;esac
platform="$os-$arch"
if [ "$self_test" -eq 0 ]; then
    if [ "$diagnostics_only" -eq 0 ];then
    [ -n "$azcopy" ] || azcopy="$base/vendor/$platform/azcopy"
    [ -x "$azcopy" ] || die 'AzCopy is missing. Use the OS-specific release ZIP or --azcopy-path.'
    version_output=$("$azcopy" --version 2>/dev/null) || die 'AzCopy could not start.'
    [ "$version_output" = 'azcopy version 10.34.2' ] || die 'This release requires AzCopy 10.34.2.'
    else azcopy_version="not run";fi
    if [ "$azure_test" -eq 1 ];then
        create_azure_test_url
    elif [ -n "$url_file" ]; then
        [ -f "$url_file" ] || die 'URL file not found.'
        [ "$(wc -c < "$url_file")" -le 16384 ] || die 'URL file is too large.'
        url=$(cat -- "$url_file") || die 'Could not read URL file.'
        url=${url%$'\r'}
    else
        [ -t 0 ] || die 'Non-interactive runs need --url-file.'
        if [ "$public_blob" -eq 1 ];then printf 'Paste the public Azure Blob URL (hidden), then press Enter: '
        else printf 'Paste the blob SAS URL (hidden), then press Enter: ';fi
        IFS= read -r -s url;printf '\n'
    fi
    case "$url" in https://*) ;;*) die 'Use an HTTPS URL for a single blob.';;esac
    case "$url" in *$'\n'*|*$'\r'*|*$'\t'*|*' '*|*'"'*|*'\\'*|*'#'*|*'*'*) die 'The URL contains unsupported characters.';;esac
    authority=${url#https://};source_host=${authority%%/*}
    [[ "$source_host" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die 'The URL host is invalid.'
    if [ "$public_blob" -eq 1 ];then
        [[ "$source_host" =~ ^[A-Za-z0-9]+\.blob\.core\.windows\.net$ ]] || die 'Public mode requires an Azure Blob Storage hostname.'
        case "$url" in *'?'*) die 'Public mode requires a blob URL without a query string.';;esac
    else
        [[ "$url" =~ [\?\&]sig=[^\&]+ ]] || die 'The URL does not contain a SAS signature. For a public Azure blob, use --public-blob.'
    fi
    [ "$authority" != "$source_host" ] || die 'Use a URL for one blob.'
    blob_path=${authority#*/};blob_path=${blob_path%%\?*}
    [[ "$blob_path" =~ ^[^/]+/.+[^/]$ || "$blob_path" =~ ^[^/]+/[^/]$ ]] || die 'Include the container and filename in the URL.'
else
    source_host=synthetic.example.invalid;expected=100000000;source_mode=synthetic
fi
mkdir -p -- "$output_root" || die 'Cannot create the output folder.'
report_dir=$(mktemp -d "$output_root/download-diagnostics-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX") || die 'Cannot create the report folder.'
if [ "$self_test" -eq 0 ] && [ "$public_blob" -eq 0 ];then
    sas_times=$(printf '%s\n' "$url" | awk -v sas_metadata=1 -f "$assets/parse-azcopy.awk")
    IFS='|' read -r sas_expiry sas_start <<< "$sas_times"
fi
if [ "$self_test" -eq 0 ] && [ "$os" = darwin ] && [ -x /usr/bin/caffeinate ];then
    /usr/bin/caffeinate -i -w "$$" >/dev/null 2>&1 &
    awake_pid=$!
    if kill -0 "$awake_pid" 2>/dev/null;then idle_sleep_inhibited=1;fi
fi
block_mb=$(awk -v size="$block_size" 'BEGIN {printf "%.2f",size*1048576/1000000}')
clear_progress
size_label='size auto'
if [ "$expected" -gt 0 ];then size_label=$(awk -v size="$expected" 'BEGIN {printf "%.2f MB",size/1000000}');fi
if [ "$self_test" -eq 1 ];then
    terminal_print dim "  Synthetic test | $size_label"
elif [ "$source_mode" = azure_speed_test ];then
    terminal_print dim "  $region_name | $size_label | AzureSpeed public test"
else
    terminal_print dim "  $source_host | $size_label"
fi
printf '%s\n' '{"schema_version":1,"status":"skipped","client":null,"client_version":null,"requests":[],"proxy":{"mode":"unknown","path_match":"not_verified","hostname":null},"local":{"interface":null,"gateway":null,"vpn_hint":"unknown"},"limitations":["Connection checks were skipped for this run."]}' > "$scratch/network-probe.json"
if [ "$self_test" -eq 0 ];then
    terminal_print dim '  Press Ctrl-C to interrupt the file download'
    printf '\n'
    if [ "$skip_diagnostics" -eq 0 ];then
        terminal_status 'Checking DNS, TCP, TLS and file access...'
        run_network_probe "$url" "$scratch" "$assets" "$source_host" || true
        if awk '/"status":"interrupted"/ {found=1} END{exit !found}' "$scratch/network-probe.json";then stop_reason=interrupted;fi
        if [ ! -s "$scratch/network-probe.json" ];then
            printf '%s\n' '{"schema_version":1,"status":"unavailable","client":null,"requests":[],"limitations":["The connection probe did not return evidence."]}' > "$scratch/network-probe.json"
        fi
    fi
fi
started=$(date -u +%Y-%m-%dT%H:%M:%SZ);start_epoch=$(date +%s)
if [ "$stop_reason" = interrupted ];then
    : > "$scratch/output.ndjson";code=130;wall=0
elif [ "$diagnostics_only" -eq 1 ];then
    : > "$scratch/output.ndjson";code=0;wall=0
elif [ "$self_test" -eq 1 ];then
    cp "$assets/self-test.ndjson" "$scratch/output.ndjson";code=0;wall=10
else
    terminal_status 'Downloading...'
    mkdir -p "$scratch/logs" "$scratch/plans"
    # Clear inherited AzCopy tuning so the recorded profile is reproducible.
    while IFS='=' read -r key value;do case "$key" in AZCOPY_*) unset "$key";;esac;done < <(env)
    export AZCOPY_CONCURRENCY_VALUE="$concurrency" AZCOPY_CONCURRENT_FILES=1 AZCOPY_BUFFER_GB=0.25
    export AZCOPY_LOG_LOCATION="$scratch/logs" AZCOPY_JOB_PLAN_LOCATION="$scratch/plans"
    export AZCOPY_DISABLE_SYSLOG=true AZCOPY_REQUEST_TRY_TIMEOUT=1
    {
    "$azcopy" copy "$url" /dev/null --from-to=BlobLocal --recursive=false \
        --overwrite=true --check-md5=NoCheck --check-length=false --block-size-mb="$block_size" \
        --output-type=json --log-level=ERROR --disable-telemetry=true \
        >"$scratch/output.ndjson" 2>"$scratch/stderr.txt" < /dev/null &
    pid=$!;url='';ticks=0
    while kill -0 "$pid" 2>/dev/null;do
        if [ -n "$stop_reason" ];then kill -KILL "$pid" 2>/dev/null || true;break;fi
        now=$(date +%s)
        if [ $((now-start_epoch)) -ge "$max_seconds" ];then
            stop_reason=timeout;kill -KILL "$pid" 2>/dev/null || true;break
        fi
        sleep 1;ticks=$((ticks+1))
        if [ $((ticks%2)) -eq 0 ];then
            # Only numeric/status fields reach the terminal; never echo raw AzCopy output.
            progress_width
            wall_so_far=$(($(date +%s)-start_epoch))
            progress=$(tail -n 100 "$scratch/output.ndjson" | awk -v live=1 -v live_state="$scratch/live-speeds" -v columns="$progress_columns" -v wall_seconds="$wall_so_far" -f "$assets/parse-azcopy.awk")
            show_progress "$progress"
        fi
    done
    wait "$pid" 2>/dev/null;code=$?;pid="";wall=$(($(date +%s)-start_epoch))
    } 2>> "$scratch/stderr.txt"
    progress_width
    progress=$(tail -n 100 "$scratch/output.ndjson" | awk -v live=1 -v live_state="$scratch/live-speeds" -v columns="$progress_columns" -v wall_seconds="$wall" -f "$assets/parse-azcopy.awk")
    case "$progress" in 'Waiting for download progress:'*) ;;*) show_progress "$progress";;esac
    finish_progress
    # Let report generation finish if Ctrl+C is pressed again during shutdown.
    trap '' INT TERM
    if [ "$stop_reason" = interrupted ];then printf 'Transfer stopped. Saving statistics up to the last progress update...\n';fi
fi
cat "$scratch/stderr.txt" "$scratch/logs/"*.log 2>/dev/null > "$scratch/error-evidence.txt"
awk -v timeline="$report_dir/timeline.csv" -v status_file="$scratch/status" -v summary_file="$scratch/summary.txt" \
    -v diagnostic_catalog="$assets/failure-messages.tsv" -v error_file="$scratch/error-evidence.txt" \
    -v sas_expiry="$sas_expiry" -v sas_start="$sas_start" \
    -v source_mode="$source_mode" -v region="$region" -v region_name="$region_name" -v idle_sleep_inhibited="$idle_sleep_inhibited" \
    -v exit_code="$code" -v stop_reason="$stop_reason" -v expected="$expected" \
    -v started="$started" -v platform="$platform" -v source_host="$source_host" \
    -v azcopy_version="$azcopy_version" -v concurrency="$concurrency" -v block_size="$block_size" \
    -v max_seconds="$max_seconds" -v wall_seconds="$wall" -v test_mode="$self_test" \
    -f "$assets/parse-azcopy.awk" "$scratch/output.ndjson" > "$scratch/report-base.json" || die 'Could not generate report.'
awk -v probe_file="$scratch/network-probe.json" -v catalog="$assets/network-findings.tsv" \
    -v diagnostics_only="$diagnostics_only" -v summary_file="$scratch/summary.txt" -v outcome_file="$scratch/status" \
    -f "$assets/network-findings.awk" "$scratch/report-base.json" > "$report_dir/report.json" || die 'Could not generate network findings.'
awk 'FNR==NR {data=data $0 "\n";next} /__REPORT_DATA__/ {print data;next} {print}' \
    "$report_dir/report.json" "$assets/report.html" > "$report_dir/report.html"
outcome=$(cat "$scratch/status")
finish_progress
if [ "$self_test" -eq 1 ];then terminal_print warning 'SELF-TEST ONLY: synthetic data; no network was measured.';fi
terminal_summary "$scratch/summary.txt"
printf '\n'
terminal_print title "Report: $report_dir/report.html"
case "$outcome" in completed|diagnostics_passed) exit 0;;interrupted) exit 130;;*) exit 1;;esac
}
main "$@"
