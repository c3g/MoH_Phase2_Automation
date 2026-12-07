#!/usr/bin/env bash

# E-mail notification of delivered oncoanalyser results.
# 1. oncoanalyser_delivery.sh adds group to a queue file upon deliver.
# 2. This script takes entries in the queue file and calls globus_delivery_notify.py
# 3. That script finds who has Globus access to each path and sends one
#    e-mail per person, listing all the cases delivered to them.

set -eo pipefail
umask 007

THIS_SCRIPT=$(basename "$0")

usage() {
    echo "script usage: $THIS_SCRIPT -h [-s | -t <email>] [-q <queue_file>] [-x <fixture.json>]"
    echo "Usage:"
    echo " -h                  Display this help message."
    echo " -s                  Send full notifications (default: dry run, e-mails printed only)."
    echo " -t <email>          Test: send everything to this address only; the queue is kept."
    echo " -q <queue_file>     Process queue in this file instead of the default queue."
    echo " -x <fixture.json>   Use a test fixture instead of Globus (with the dry run or -t)."
    exit 1
}

SCRIPT_DIR=$(dirname "$(realpath "$0")")
NOTIFY_QUEUE="${NOTIFY_QUEUE:-$HOME/moh_delivery_notify/queue.tsv}"
NOTIFY_CONFIG="${NOTIFY_CONFIG:-$HOME/moh_delivery_notify/notify.json}"
NOTIFY_DIR=$(dirname "$NOTIFY_QUEUE")
ARCHIVE_DIR="$NOTIFY_DIR/archive"
TIMESTAMP=$(date +%FT%H.%M.%S)

mode="dry"
test_to=""
queue=""
fixture=""

while getopts 'hst:q:x:' OPTION; do
    case "$OPTION" in
        s) mode="send" ;;
        t) mode="test"; test_to="$OPTARG" ;;
        q) queue="$OPTARG" ;;
        x) fixture="$OPTARG" ;;
        *) usage ;;
    esac
done

if [ ! -s "$NOTIFY_CONFIG" ]; then
    echo "ERROR: required config $NOTIFY_CONFIG not found in $NOTIFY_DIR."
    exit 1
fi

if [ "$mode" = "send" ] && [ -n "$fixture" ]; then
    echo "ERROR: -x (fixture) is for testing only; it cannot be used with -s."
    exit 1
fi

mkdir -p "$ARCHIVE_DIR"
echo "=== $(date '+%F %T') $THIS_SCRIPT, mode: $mode ==="

# ---------------------------------------------------------------------------
# 1. Take the queue of deliveries for which to send notifications
# ---------------------------------------------------------------------------
from_queue=false
if [ -n "$queue" ]; then
    if [ ! -s "$queue" ]; then
        echo "ERROR: $queue not found or empty."
        exit 1
    fi
else
    if [ ! -s "$NOTIFY_QUEUE" ]; then
        echo "Queue empty ($NOTIFY_QUEUE): nothing to send."
        exit 0
    fi
    from_queue=true
    queue="$NOTIFY_DIR/batch_${TIMESTAMP}.tsv"
    # With -s the queue is emptied (moved), under the same lock as the delivery script.
    # In dry run and test mode it is only copied, so the real run still finds it.
    if [ "$mode" = "send" ]; then
        ( flock -w 60 9 || exit 1; mv "$NOTIFY_QUEUE" "$queue" ) 9>"$NOTIFY_QUEUE.lock"
    else
        ( flock -w 60 9 || exit 1; cp "$NOTIFY_QUEUE" "$queue" ) 9>"$NOTIFY_QUEUE.lock"
    fi
fi

# One --path per delivered folder (column 3), without duplicates
mapfile -t paths < <(cut -f3 "$queue" | sed '/^$/d' | sort -u)
if [ "${#paths[@]}" -eq 0 ]; then
    echo "No delivered path in $queue: nothing to send."
    exit 0
fi
echo "$(wc -l < "$queue") line(s) in $queue, ${#paths[@]} delivered folder(s):"
printf '  %s\n' "${paths[@]}"

path_args=()
for p in "${paths[@]}"; do
    path_args+=(--path "$p")
done

# ---------------------------------------------------------------------------
# 2. Send (or print) one e-mail per person with globus_delivery_notify.py
# ---------------------------------------------------------------------------
mode_args=()
case "$mode" in
    dry)  mode_args+=(--dry-run) ;;
    test) mode_args+=(--to "$test_to") ;;
esac
if [ -n "$fixture" ]; then
    mode_args+=(--fixture "$fixture")
else
    module use /cvmfs/soft.mugqic/CentOS6/modulefiles
    module load mugqic/globus-cli/3.24.0
    # source robot credentials
    GLOBUS_ENV_FILE="${GLOBUS_ENV_FILE:-$HOME/.config/globus_cli/c3g-data-reposMOH-Q.sh}"
    if [ -f "$GLOBUS_ENV_FILE" ]; then
        source "$GLOBUS_ENV_FILE"
        echo "Globus credentials: $GLOBUS_ENV_FILE"
    fi
fi

report="$ARCHIVE_DIR/report_${TIMESTAMP}_${mode}.json"
# copy of emails is kept in ARCHIVE_DIR
emails_dir="$ARCHIVE_DIR/emails_${TIMESTAMP}_${mode}"
if python3 "$SCRIPT_DIR"/globus_delivery_notify.py --config "$NOTIFY_CONFIG" "${path_args[@]}" "${mode_args[@]}" \
        --show --save-dir "$emails_dir" --report "$report"; then
    status=ok
else
    status=failed
fi
echo "Report: $report"
echo "Emails: $emails_dir"

# ---------------------------------------------------------------------------
# 3. Archive the current queue
# ---------------------------------------------------------------------------
if [ "$mode" = "send" ]; then
    if [ "$status" = ok ]; then
        mv "$queue" "$ARCHIVE_DIR/sent_${TIMESTAMP}.tsv"
        echo "Done: queue archived as $ARCHIVE_DIR/sent_${TIMESTAMP}.tsv"
    else
        failed="$NOTIFY_DIR/failed_${TIMESTAMP}.tsv"
        mv "$queue" "$failed"
        echo "WARNING: sending failed for at least one recipient. Batch kept as $failed."
        echo "         Others may already have received it: check $report before resending with -q $failed"
        exit 1
    fi
else
    # dry run or test: the batch was a copy (or a file given with -q): leave the current queue as it is
    if [ "$from_queue" = true ]; then
        rm -f "$queue"
    fi
    echo "Done ($mode): nothing taken out of the queue."
    [ "$status" = ok ] || exit 1
fi
