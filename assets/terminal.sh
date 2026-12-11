# Bash 3.2 terminal presentation. Never decorate machine-readable reports.
terminal_init() {
    terminal_color=0;terminal_emoji=0;terminal_modern=0
    [ "${plain:-0}" -eq 0 ] && [ "${DOWNLOAD_DIAGNOSTICS_PLAIN:-0}" != 1 ] && [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] || return 0
    case "${TERM_PROGRAM:-}" in iTerm.app|Apple_Terminal|WezTerm|vscode|ghostty) terminal_modern=1;;esac
    [ -z "${WT_SESSION:-}${KITTY_WINDOW_ID:-}" ] || terminal_modern=1
    if [ -z "${NO_COLOR+x}" ];then
        terminal_colors=$(tput colors 2>/dev/null) || terminal_colors=0
        case "$terminal_colors" in ''|*[!0-9]*) terminal_colors=0;;esac
        if [ "$terminal_colors" -ge 8 ] || [ "$terminal_modern" -eq 1 ];then terminal_color=1;fi
    fi
    case "${terminal_locale:-}" in *UTF-8*|*utf-8*|*UTF8*|*utf8*) [ "$terminal_modern" -eq 0 ] || terminal_emoji=1;;esac
    return 0
}
terminal_emit() {
    local tone="$1" value="$2" code=""
    if [ "$terminal_color" -eq 1 ];then
        case "$tone" in title|section) code='1;36';;progress) code='36';;success) code='1;32';;warning) code='1;33';;error) code='1;31';;dim) code='2';;esac
    fi
    if [ -n "$code" ];then printf '\033[%sm%s\033[0m' "$code" "$value";else printf '%s' "$value";fi
}
terminal_print() { terminal_emit "$1" "$2";printf '\n'; }
terminal_heading() {
    local prefix=""
    [ "$terminal_emoji" -eq 0 ] || prefix='🔎 '
    terminal_print title "${prefix}Download Diagnostics  v0.2.1"
}
terminal_status() { progress_width;show_progress "$1"; }
terminal_summary() {
    local line tone prefix state_tone=error
    case "$outcome" in completed|diagnostics_passed) state_tone=success;;interrupted|diagnostics_inconclusive) state_tone=warning;;esac
    [ "$self_test" -eq 0 ] || state_tone=warning
    while IFS= read -r line || [ -n "$line" ];do
        tone='';prefix=''
        case "$line" in
            'DOWNLOAD RESULTS'|'DOWNLOAD FAILED'|'CONNECTIVITY CHECK')
                tone=$state_tone
                if [ "$terminal_emoji" -eq 1 ];then
                    case "$tone" in success) prefix='✅ ';;warning) prefix='⚠️ ';;*) prefix='❌ ';;esac
                fi;;
            '  TRANSFER'|'  CONNECTION'|'  REQUESTS'|'  TEST DETAILS') tone=section;;
            '  Result '*) tone=$state_tone;;
            '  Next step:'*) tone=warning;;
            '---'*|'MB decimal '*|'Probe times '*|'The test was interrupted;'*) tone=dim;;
        esac
        terminal_print "$tone" "$prefix$line"
    done < "$1"
}
