#!/usr/bin/env bash
# Run after an oncoanalyser run has ended (by the trigger). could be completed,failed, cancelled.
# 1. Check run status
# 2. COMPLETED or FAILED: build the json ( call oncoanalyser2json.py)
# 3. ingest the json into the DB
# THE REST: DJERBA + DELIVERY

# Usage: oncoanalyser_post_run.sh -d <run_dir>

# ==========
# status: based on WorkflowStats line in .nextflow.log

set -eo pipefail
umask 007

SCRIPTS=~/MoH_Phase2_Automation
PT_CLI="pt-cli --url-root https://project-tracking.c3g-app.sd4h.ca/ --project MOH-Q"
JENKINS_URL_FILE=~/.config/jenkins/notification_url.txt


usage() {
  echo "Usage: $(basename "$0") -d <run_dir>"
  exit 1
}

while getopts 'hd:' OPTION; do
  case "$OPTION" in
    d) run_dir="$OPTARG" ;;
    *) usage ;;
  esac
done
[[ "$run_dir" ]] || usage
group=$(basename "$run_dir")

# newest samplesheet: samplesheets/<timestamp>/<group>.samplesheet.csv
samplesheet=""
for f in "$run_dir"/samplesheets/*/"$group".samplesheet.csv; do
  [ -f "$f" ] && samplesheet=$f
done
if [ ! -d "$run_dir" ] || [ -z "$samplesheet" ]; then
  echo "ERROR: $run_dir or samplesheets/<timestamp>/$group.samplesheet.csv not found"
  exit 1
fi
timestamp=$(basename "$(dirname "$samplesheet")")   # launch timestamp, needed for the json

results=$run_dir/results/$group
log=$run_dir/.nextflow.log
json=$run_dir/$group.oncoanalyser.$timestamp.json 
out=$run_dir/$group.oncoanalyser_$timestamp.out

# 1. CHECK THE RUN

# NOT STARTED: no Slurm .out for the latest launch
if [ ! -f "$out" ]; then
  echo "NOT STARTED: no $(basename "$out")."
  exit 0
fi

# COMPLETED
if grep -q "Pipeline completed successfully" "$log"; then
  # check the orange report exists
  tumor_dna=$(awk -F, '$4=="tumor" && $5=="dna" {print $3; exit}' "$samplesheet")
  orange=$results/orange/$tumor_dna.orange.pdf
  if [ ! -s "$orange" ]; then
    status=FAILED
    echo "FAILED: missing $orange."
  else
    status=COMPLETED
  fi

# FAILED
elif grep -q "Pipeline completed with errors" "$log"; then
  status=FAILED
  failed_step=$(grep "Error executing process" "$log" | tail -1 | sed 's/.*Error executing process > //' || true)
  reason=$(grep -A1 "^Caused by:" "$log" | grep -v -e "^Caused by:" -e "^--" | tail -1 | sed 's/^ *//' || true)
  echo "  failed step: $failed_step"
  echo "  reason:      $reason"

# CANCELLED: no closing line in NF log ,use the .out from slurm
elif cancel_line=$(grep -m1 'CANCELLED AT' "$out"); then  status=FAILED
  reason=$(echo "$cancel_line" | grep -oi 'due to [^*]*' || true)
  [ -z "$reason" ] && reason="cancelled"
  echo "CANCELLED: head job killed by Slurm"
  echo "  reason:      $reason"

else
  echo "NOT ENDED: no closing line in .nextflow.log or $(basename "$out") (might be still running or stuck)."
  exit 1
fi
echo "$status"

# 2. UPDATE JSON
source ~/project_tracking_cli/.venv/bin/activate
if ! python3 "$SCRIPTS"/analysis/oncoanalyser2json.py -i "$run_dir" -t "$timestamp" -g "$group" -o "$json"; then
  echo "ERROR: oncoanalyser2json.py failed for $group"
  exit 1
deactivate
fi

# 3. INGEST
source ~/project_tracking_cli/.venv/bin/activate
$PT_CLI ingest analysis --input-json "$json"
echo "$group ($status) ingested. (post-oncoanalyser run)"

# trigger jenkins after failed run
if [ "$status" = FAILED ]; then
  if ! curl -sS \
         -H "Content-Type: application/json" \
         -X POST \
         -d '{"group": "'"$group"'"}' \
         $(cat "$JENKINS_URL_FILE"); then
    echo "Jenkins notification failed for $group."
  fi
  exit 0
fi

# 4. DJERBA REPORT -> <run_dir>/djerba/
if ! "$SCRIPTS"/report/djerba_report.sh -d "$run_dir" -g "$group" -f; then
  echo "WARNING: Djerba report failed for $group"
fi

# 5. DELIVERY
delivery_log="$run_dir/tmp/${group}_c3g-data-repos_$(date +%FT%H.%M.%S)_delivery.log"
nohup "$SCRIPTS"/delivery/oncoanalyser_delivery.sh -i "$run_dir" -g "$group" > "$delivery_log" 2>&1 &
echo "Delivery started. See log file $delivery_log"

# 6. RELAUNCH if the group has readsets this run did not use
"$SCRIPTS"/analysis/oncoanalyser_launch.sh -g "$group"
