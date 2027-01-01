# Arguments: deadline in seconds, read-only Bash check. Keep probe output
# (including credentials and transient errors) out of both tmux and the inbox.
timer=$(type -P timeout || type -P gtimeout) || {
    echo 'watch needs timeout or gtimeout (coreutils)'
    exit 127
}
# timeout puts the probe in a separate process group. Forward the pane's
# hangup so stopping the job also stops an in-flight probe and its children.
trap 'kill -TERM "$timer_pid" 2>/dev/null; exit 129' HUP INT TERM
"$timer" -k 2 "$1" "$BASH" -c '
    while :; do
        "$BASH" -o pipefail -c "$1" </dev/null >/dev/null 2>&1
        status=$?
        case $status in
            0) exit 0 ;;
            1) sleep 2 || exit 2 ;;
            *) echo "check failed with exit $status"; exit 2 ;;
        esac
    done
' watch "$2" &
timer_pid=$!
wait "$timer_pid"
status=$?
case $status in
    0) echo 'check passed' ;;
    124|137) echo 'watch timed out; state not verified' ;;
esac
exit "$status"
