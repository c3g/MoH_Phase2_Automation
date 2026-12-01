#!/usr/bin/env bash

# Deliver results/ of one oncoanalyser run to the bucket with Globus
# using Globus sync 
# Only called once the run is COMPLETED

set -eo pipefail
umask 007

THIS_SCRIPT=$(basename "$0")

usage() {
    echo "script usage: $THIS_SCRIPT -h -i <run_dir> -g <group> [-d <destination>] [-N]"
    echo "Usage:"
    echo " -h                  Display this help message."
    echo " -i <run_dir>        Run folder of the analysis (holds results)."
    echo " -g <group>          Group to deliver."
    echo " -d <destination>    Destination of the delivery (Default: c3g-data-repos)."
    echo " -N                  Do not add this delivery to the e-mail notification queue."
    exit 1
}

destination="c3g-data-repos"
notify=true
# E-mail notification queue: one line per delivered group, read once a day by
# delivery/send_delivery_digest.sh (same default path in both scripts).
NOTIFY_QUEUE="${NOTIFY_QUEUE:-$HOME/moh_delivery_notify/queue.tsv}"

while getopts 'hi:g:d:N' OPTION; do
    case "$OPTION" in
        i) run_dir="$OPTARG" ;;
        g) group="$OPTARG" ;;
        d) destination="$OPTARG" ;;
        N) notify=false ;;
        *) usage ;;
    esac
done

if [[ ! "$run_dir" || ! "$group" ]]; then
    echo -e "ERROR: Missing mandatory argument -i and/or -g.\n"
    usage
fi

# Source: Cardinal
SRC_PLATFORM="cardinal"
SRC_EP="00aa3ab7-8dc3-4c89-81bc-1d006c31a36f"
SRC_BASE_PATH="/project/60007/MOH_PHASE2/MAIN"

# Destination: the bucket
case "$destination" in
    c3g-data-repos)
        DEST_EP="973962f0-127f-401c-a428-26a9fae7417e"
        ;;
    *)
        echo "ERROR: Unknown destination: $destination"
        exit 1
        ;;
esac

# Run folder
run_dir=$(realpath "$run_dir")
src=$run_dir/results

if [[ "$src" != "$SRC_BASE_PATH"/* ]]; then #make sure rundir path starts with base path
    echo "ERROR: $src not under the Globus collection base path $SRC_BASE_PATH."
    exit 1
fi

# Where results go in the bucket: MOH-Q/<institution>/<cohort>/<specimen>/<group>/results
specimen=$(basename "$(dirname "$run_dir")")
# cohort + institution of the specimen from the DB
unset PYTHONPATH
source ~/project_tracking_cli/.venv/bin/activate
read -r cohort institution < <(pt-cli --url-root https://project-tracking.c3g-app.dev-sd4h.ca/ --project MOH-Q route "/project/MOH-Q/specimens?json={\"specimen_name\":\"${specimen}\"}" \
    | jq -r '.DB_ACTION_OUTPUT[0] | "\(.cohort) \(.institution)"') || true
if [ -z "$institution" ] || [ "$cohort" = "null" ] || [ "$institution" = "null" ]; then
    echo "ERROR: cohort/institution of $specimen not found in the DB."
    exit 1
fi
DEST_PATH="$institution/$cohort/$specimen/$group/results"

#TIMESTAMPS
TIMESTAMP=$(date +%FT%H.%M.%S) #for josn lists filenamses
timestamp_start=$(date "+%Y-%m-%dT%H.%M.%S") #tell db the delivery starttime

# LIST ADN JSONS
LISTFILE="$run_dir/tmp/${group}_${TIMESTAMP}_${destination}_delivery.list" #batchfile for transfer
TRANSFERRED_JSON="$run_dir/tmp/${group}_${TIMESTAMP}_${destination}_transferred.json" #keep all files copied by globus
DELIVERY_JSON="$run_dir/${group}.delivery.${TIMESTAMP}.json" #output of delivery2json (ingested in the db)

# One batch line per item of results/, except logs/ and pipeline_info/ (not delivered)
: > "$LISTFILE"
for item in "$src"/*; do
    name=$(basename "$item")
    case "$name" in
        logs|pipeline_info) continue ;;
    esac
    if [ -d "$item" ]; then
        echo "--recursive ${item#"$SRC_BASE_PATH"} $DEST_PATH/$name" >> "$LISTFILE"
    else
        echo "${item#"$SRC_BASE_PATH"} $DEST_PATH/$name" >> "$LISTFILE"
    fi
done

# Load globus module
module use /cvmfs/soft.mugqic/CentOS6/modulefiles
module load mugqic/globus-cli/3.24.0

ENV_DIR="$HOME/.config/globus_cli"
ENV_FILE="$ENV_DIR/Cardinal_to_c3g-data-reposMOH-Q.sh"
if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: Expected environment file '$ENV_FILE' not found." >&2
    exit 1
fi
source "$ENV_FILE"

sub_id="$(globus task generate-submission-id)"
# Start the batch transfer
task_id="$(globus transfer --sync-level mtime --jmespath 'task_id' --format=UNIX --submission-id "$sub_id" --label "$group" --batch "$LISTFILE" $SRC_EP $DEST_EP)"
echo -e "Waiting on 'globus transfer' task '$task_id'.\nTo monitor the transfer see: https://app.globus.org/activity/$task_id/overview"

echo "$task_id" > "$run_dir/tmp/${group}_${TIMESTAMP}_globus_task_id"

# retry to get status for 30 mins
fails=0
until status=$(globus task show "$task_id" --jmespath status --format=UNIX 2>/dev/null) \
      && [[ "$status" =~ ^(SUCCEEDED|FAILED)$ ]]; do
    if [ -z "$status" ]; then
        fails=$((fails + 1))
        [ "$fails" -ge 30 ] && { echo "ERROR: cannot get status of task $task_id for 30 min"; exit 1; }
    else
        fails=0
    fi
    sleep 60
done

if [ "$status" != "SUCCEEDED" ]; then
    echo "$task_id failed! ($status)"
    exit 1
fi

#list all transferred files (retry: the copy is already done, don't lose the list)
for attempt in 1 2 3; do
    globus task show --successful-transfers "$task_id" -F json > "$TRANSFERRED_JSON" && break
    sleep 10
done
[ -s "$TRANSFERRED_JSON" ] || { echo "ERROR: no transferred files list for task $task_id"; exit 1; }

module unload mugqic/globus-cli/3.24.0
unset PYTHONPATH 

# Files of the specimen in the DB
DB_FILES_DNA="$run_dir/tmp/${group}_${TIMESTAMP}_db_files_DNA.json"
DB_FILES_RNA="$run_dir/tmp/${group}_${TIMESTAMP}_db_files_RNA.json"
for type in DNA RNA; do
    pt-cli --url-root https://project-tracking.c3g-app.dev-sd4h.ca/ --project MOH-Q digest delivery \
        --specimen_name "$specimen" --endpoint "$SRC_PLATFORM" --experiment_nucleic_acid_type "$type" \
        -o "$run_dir/tmp/${group}_${TIMESTAMP}_db_files_${type}.json"
done

timestamp_end=$(date "+%Y-%m-%dT%H.%M.%S")

# Delivery json -> DB
~/MoH_Phase2_Automation/delivery/delivery2json.py --input "$TRANSFERRED_JSON" --db_files "$DB_FILES_DNA" "$DB_FILES_RNA" --source $SRC_PLATFORM --destination $destination --output "$DELIVERY_JSON" --operation_cmd_line "globus transfer --sync-level mtime --jmespath 'task_id' --format=UNIX --submission-id $sub_id --label $group --batch $LISTFILE $SRC_EP $DEST_EP" --start $timestamp_start --stop $timestamp_end
echo "Ingesting delivery $DELIVERY_JSON..."

pt-cli --url-root https://project-tracking.c3g-app.dev-sd4h.ca/ --project MOH-Q ingest delivery --input-json "$DELIVERY_JSON" --no-delete

# E-mail notification: nothing is sent here. The delivered path is only added to the
# notification queue; send_delivery_digest.sh, run once a day, sends ONE e-mail per user
# listing the cases delivered to them since the last run.
# Queue line: <date time> TAB <group> TAB </path/on/the/destination/collection>
# flock: two deliveries, or a delivery and the daily job, never write the queue at once.
# Not fatal: the delivery and its ingestion are done at this point.
if [ "$notify" = true ]; then
    mkdir -p "$(dirname "$NOTIFY_QUEUE")"
    if ( flock -w 60 9 || exit 1
         printf '%s\t%s\t%s\n' "$(date '+%F %T')" "$group" "/$DEST_PATH" >> "$NOTIFY_QUEUE"
       ) 9>"$NOTIFY_QUEUE.lock"; then
        echo "Delivery of $group added to the notification queue ($NOTIFY_QUEUE)."
    else
        echo "WARNING: could not add $group to the notification queue; the delivery itself succeeded."
    fi
fi
