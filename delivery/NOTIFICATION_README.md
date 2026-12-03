# Delivery e-mail notification (option B: daily digest)

Proposal, not yet in production. Nothing is sent unless `send_delivery_digest.sh -s` is run.

## How it works

1. `oncoanalyser_delivery.sh` delivers one group, then adds ONE line to a queue file
   (`$NOTIFY_QUEUE`, default `~/moh_delivery_notify/queue.tsv`):
   `<date time> TAB <group> TAB </MOH-Q/<institution>/<cohort>/<specimen>/<group>/results>`
   No e-mail is sent at delivery time. `-N` skips the queue.
2. `send_delivery_digest.sh`, run once a day, takes the whole queue and calls
   `globus_delivery_notify.py` once with all the delivered paths.
3. `globus_delivery_notify.py` reads the access rules of the guest collection users
   download from, keeps the rules covering each delivered folder (expanding Globus
   groups), and sends ONE e-mail per person listing all their cases.

## Files

| File | Role |
|---|---|
| `delivery/oncoanalyser_delivery.sh` | delivery; NEW: adds the delivered path to the queue at the end (`-N` to skip) |
| `delivery/send_delivery_digest.sh` | NEW: daily digest from the queue (dry run by default) |
| `delivery/globus_delivery_notify.py` | recipients from Globus access rules + e-mails; NEW `collection_root` setting |
| `delivery/notify_template_moh-q.txt` | NEW: e-mail text (French first, then English), with placeholders |
| `delivery/notify.json` | the config, read by default by `send_delivery_digest.sh` (`NOTIFY_CONFIG` to use another one) |
| `tests/notify_fixture.json` | offline test data |
| `tests/notify_fixture_phase1_layout.json` | NEW: offline test data shaped like the Phase 1 collection (`/CM/MoHQ-CM-1/`) |

## Daily run (Jenkins)

One Jenkins job, "Build periodically" (e.g. `H 8 * * 1-5`), run on Cardinal with the account
that makes the deliveries (the queue is in its home), executing:

    bash /path/to/MoH_Phase2_Automation/delivery/send_delivery_digest.sh -s

Needs, for that account: the config `delivery/notify.json` (in the repo, or `NOTIFY_CONFIG`),
and Globus credentials allowed to list the collection's permissions
and read the Globus groups used in them. The digest sources the credentials of the service
client that is Access Manager of MOHQ (0c239687): `~/.config/globus_cli/c3g-data-reposMOH-Q.sh`
(set up by Paul), or `GLOBUS_ENV_FILE`. The delivery's own client is not allowed on MOHQ
(high-assurance collection).
Every run prints the emails in its output (Jenkins log) and keeps a copy of each one in
`archive/emails_<date>_<mode>/<recipient>.txt`, next to `report_<date>_<mode>.json`.
Exit code 1 (job failed) when sending failed or Globus asks to re-authenticate.
Empty queue: nothing sent, exit 0.

## Modes of send_delivery_digest.sh

| Command | E-mails | Queue |
|---|---|---|
| `send_delivery_digest.sh` | printed only (dry run) | kept |
| `send_delivery_digest.sh -t me@example.org` | all sent to that address only | kept |
| `send_delivery_digest.sh -s` | sent to the real recipients | emptied, archived |
| `send_delivery_digest.sh -f failed_<date>.tsv -s` | resend a failed batch on purpose | |

`-x <fixture.json>` replaces Globus with test data (dry run or `-t` only).

## collection_root

The delivery writes `/MOH-Q/CM/MoHQ-CM-1/...`, but on the Phase 1 guest collection the
rules are written `/CM/MoHQ-CM-1/`. With `"collection_root": "/MOH-Q"` the prefix is removed
before matching the rules and in the Globus link of the e-mail. Without it, nobody is
notified.

## E-mail template

The text is not in the code: it is read from `template` (default `notify_template_moh-q.txt`,
next to the script). First line `Subject: ...`, a blank line, then the body.
Placeholders, filled from the config or computed:

| Placeholder | Value |
|---|---|
| `{project}` | `project` (config) |
| `{n_cases}` | number of cases for this person |
| `{cases}` | case names (specimen folder), comma-separated (`case_list: csv`) or one per line (`lines`) |
| `{globus_link}` | `globus_link` (config), or the root of the collection on app.globus.org |
| `{identity}` | the person's Globus identity (username) |
| `{access_form}`, `{portal}`, `{contact}` | config |
| `{name}` | the person's name in Globus (not used in the MoH-Q template) |

For another project: copy the template and/or the config, change the values. No code change.
`subject_prefix` (e.g. `[TEST]`) is put before the subject; empty in production.

## Sending from Cardinal

`sendmail` refuses user accounts on Cardinal, but the local mail server accepts mail on
`localhost:25`. Set `"sendmail": ""` in the config to send through it (tested: e-mails sent
from the `mohq@` alias arrive at McGill and C3G addresses).

## Google Workspace SMTP relay (verified sender) -- in use, tested 2026-11-30

Sent through Cardinal's local server, the mails arrive but show as "unverified" (not signed
for computationalgenomics.ca). With the Google Workspace SMTP relay, Google signs them (DKIM)
as moh-q@ (primary address, not the mohq@ alias). Admin console: Apps > Google Workspace >
Gmail > Routing > SMTP relay service: allowed senders "Only addresses in my domains",
authentication "Only accept mail from the specified IP addresses" (Cardinal's outgoing IP),
"Require TLS encryption". Then in the config:

    "sendmail": "",
    "smtp": {"host": "smtp-relay.gmail.com", "port": 587, "starttls": true}

## Globus re-authentication

The collection can ask to re-authenticate the session ("Session reauthentication required").
The script then stops and shows Globus's message with the `globus session update ...` command
to run. For the daily job, the account it runs with must stay authenticated.

## Offline tests

    bash delivery/send_delivery_digest.sh -x tests/notify_fixture.json          # needs a queue
    python3 delivery/globus_delivery_notify.py --dry-run --fixture tests/notify_fixture_phase1_layout.json \
        --collection-root /MOH-Q --path /MOH-Q/CM/MoHQ-CM-1/MoHQ-CM-1-123/MoHQ-CM-1-123_G1/results

## Open questions

- The delivery writes to the bucket (`DEST_EP` `973962f0...`, only C3G rules on `/`). Users
  read it through the guest collection `0c239687...` (same folders, per-cohort rules): that is
  the `collection_id` to use, with an empty `collection_root`. Permissions: read with the
  client in `c3g-data-reposMOH-Q.sh` (Access Manager, tested OK). Groups: to check.
- `min_path_depth`: should an institution-wide group rule (e.g. `/CM/`) be notified?
- Daily run: Jenkins (decided with Mareike and Paul), to set up.
- Same account for delivery and digest (the queue is in the home), or a shared `NOTIFY_QUEUE`.
- Sender, reply-to and contact: `moh-q@computationalgenomics.ca`, sent through the Google
  Workspace SMTP relay (set up by François, Cardinal's IP 198.168.189.7 allowed). Tested OK.
