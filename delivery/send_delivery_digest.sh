#!/usr/bin/env bash

# send_delivery_digest.sh
#
# E-mail notification of delivered oncoanalyser results, option B ("daily digest").
#
#   1. oncoanalyser_delivery.sh adds one line per delivered group to a queue file:
#        <date time> TAB <group> TAB </delivered/path/on/the/collection>
#   2. This script, run once a day (cron, scrontab or Jenkins), takes everything in
#      the queue and calls globus_delivery_notify.py once with all the delivered
#      paths. That script finds who has Globus access to each path and sends ONE
#      e-mail per person, listing all the cases delivered to them.
#
# Modes
#   (default)   dry run: the e-mails are printed, nothing is sent, the queue is kept.
#   -t <email>  test: everything is sent to this address only, the queue is kept.
#   -s          send for real: the batch is taken out of the queue first, then
#               archived as sent, or kept aside as failed_<date>.tsv.
#
# A batch is never sent twice by accident:
#   - with -s it is MOVED out of the queue before anything is sent, so deliveries
#     made meanwhile go into a new queue and wait for the next run;
#   - if sending fails for some recipients, the batch is kept as failed_<date>.tsv
#     and NOT put back in the queue (others may already have received it). Check
#     the report, then resend it on purpose with -f <file> if needed.
#
# Daily run (Jenkins "Build periodically", e.g. weekdays at 8:10: "10 8 * * 1-5"),
# with the SAME account as the deliveries (the queue is in its home):
#   bash /path/to/MoH_Phase2_Automation/delivery/send_delivery_digest.sh -s
# The job fails (exit 1) when sending failed or Globus asks to re-authenticate.
#
# Settings (sender, collection, template, ...) are read from $NOTIFY_CONFIG,
# default: delivery/notify.json, next to this script (in the repo).
#
# The queue location can be changed for a test, e.g.:
#   NOTIFY_QUEUE=/project/60007/MOH2_DEV/PM/notif_queue/queue.tsv bash send_delivery_digest.sh

set -eo pipefail
umask 007

THIS_SCRIPT=$(basename "$0")

usage() {
    echo "script usage: $THIS_SCRIPT -h [-s | -t <email>] [-f <batch_file>] [-x <fixture.json>]"
    echo "Usage:"
    echo " -h                  Display this help message."
    echo " -s                  Send for real (default: dry run, e-mails printed only)."
    echo " -t <email>          Test: send everything to this address only; the queue is kept."
    echo " -f <batch_file>     Process this file (e.g. a failed batch) instead of the queue."
    echo " -x <fixture.json>   Use a test fixture instead of Globus (with the dry run or -t)."
    exit 1
}

# globus_delivery_notify.py is looked for in the same folder as this script
SCRIPT_DIR=$(dirname "$(realpath "$0")")
NOTIFY_QUEUE="${NOTIFY_QUEUE:-$HOME/moh_delivery_notify/queue.tsv}"   # same path as in oncoanalyser_delivery.sh
NOTIFY_CONFIG="${NOTIFY_CONFIG:-$SCRIPT_DIR/notify.json}"
NOTIFY_DIR=$(dirname "$NOTIFY_QUEUE")
ARCHIVE_DIR="$NOTIFY_DIR/archive"
TIMESTAMP=$(date +%FT%H.%M.%S)

mode="dry"
test_to=""
batch=""
fixture=""

while getopts 'hst:f:x:' OPTION; do
    case "$OPTION" in
        s) mode="send" ;;
        t) mode="test"; test_to="$OPTARG" ;;
        f) batch="$OPTARG" ;;
        x) fixture="$OPTARG" ;;
        *) usage ;;
    esac
done

if [ ! -s "$NOTIFY_CONFIG" ]; then
    echo "ERROR: config $NOTIFY_CONFIG not found (see delivery/notify.json in the repo)."
    exit 1
fi

if [ "$mode" = "send" ] && [ -n "$fixture" ]; then
    echo "ERROR: -x (fixture) is for testing only; it cannot be used with -s."
    exit 1
fi

mkdir -p "$ARCHIVE_DIR"
echo "=== $(date '+%F %T') $THIS_SCRIPT, mode: $mode ==="

# ---------------------------------------------------------------------------
# 1. Take the batch of deliveries to notify
# ---------------------------------------------------------------------------
from_queue=false
if [ -n "$batch" ]; then
    if [ ! -s "$batch" ]; then
        echo "ERROR: $batch not found or empty."
        exit 1
    fi
else
    if [ ! -s "$NOTIFY_QUEUE" ]; then
        echo "Queue empty ($NOTIFY_QUEUE): nothing to send."
        exit 0
    fi
    from_queue=true
    batch="$NOTIFY_DIR/batch_${TIMESTAMP}.tsv"
    # With -s the queue is emptied (moved), under the same lock as the delivery script.
    # In dry run and test mode it is only copied, so the real run still finds it.
    if [ "$mode" = "send" ]; then
        ( flock -w 60 9 || exit 1; mv "$NOTIFY_QUEUE" "$batch" ) 9>"$NOTIFY_QUEUE.lock"
    else
        ( flock -w 60 9 || exit 1; cp "$NOTIFY_QUEUE" "$batch" ) 9>"$NOTIFY_QUEUE.lock"
    fi
fi

# One --path per delivered folder (column 3), without duplicates
mapfile -t paths < <(cut -f3 "$batch" | sed '/^$/d' | sort -u)
if [ "${#paths[@]}" -eq 0 ]; then
    echo "No delivered path in $batch: nothing to send."
    exit 0
fi
echo "$(wc -l < "$batch") line(s) in $batch, ${#paths[@]} delivered folder(s):"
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
    # the globus CLI (same module as the delivery); a cron shell may not know "module"
    type module >/dev/null 2>&1 || source /etc/profile
    module use /cvmfs/soft.mugqic/CentOS6/modulefiles
    module load mugqic/globus-cli/3.24.0
    # Globus service client that is Access Manager of the users' collection (MOHQ, 0c239687),
    # so it can list its permissions (set up by Paul). Avoids the "session reauthentication"
    # of a personal login.
    GLOBUS_ENV_FILE="${GLOBUS_ENV_FILE:-$HOME/.config/globus_cli/c3g-data-reposMOH-Q.sh}"
    if [ -f "$GLOBUS_ENV_FILE" ]; then
        source "$GLOBUS_ENV_FILE"
        echo "Globus credentials: $GLOBUS_ENV_FILE"
    fi
fi

report="$ARCHIVE_DIR/report_${TIMESTAMP}_${mode}.json"
# A copy of every email (one text file per recipient) is kept next to the report,
# and the emails are also printed in the output (Jenkins log), in every mode.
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
# 3. Archive the batch
# ---------------------------------------------------------------------------
if [ "$mode" = "send" ]; then
    if [ "$status" = ok ]; then
        mv "$batch" "$ARCHIVE_DIR/sent_${TIMESTAMP}.tsv"
        echo "Done: batch archived as $ARCHIVE_DIR/sent_${TIMESTAMP}.tsv"
    else
        failed="$NOTIFY_DIR/failed_${TIMESTAMP}.tsv"
        mv "$batch" "$failed"
        echo "WARNING: sending failed for at least one recipient. Batch kept as $failed."
        echo "         Others may already have received it: check $report before resending with -f $failed"
        exit 1
    fi
else
    # dry run or test: the batch was a copy (or a file given with -f): leave the queue as it is
    if [ "$from_queue" = true ]; then
        rm -f "$batch"
    fi
    echo "Done ($mode): nothing taken out of the queue."
    [ "$status" = ok ] || exit 1
fi
