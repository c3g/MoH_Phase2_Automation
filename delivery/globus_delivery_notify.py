#!/usr/bin/env python3
"""
Email users when new MoH-Q results have been delivered on the Globus guest collection.

Recipients are derived from the collection's access rules (ACLs): every identity
that can read a delivered path -- directly, or through a Globus group -- receives
ONE email listing the case(s) delivered under the paths it has access to.

Delivered paths are expected to follow the bucket layout
    /MOH-Q/<institution>/<cohort>/<specimen>/<group>/results
but any path works; only the case description in the email is affected.

Requirements
  * `globus` CLI on PATH, logged in with an identity that can list the
    collection's permissions (administrator or access_manager role on the
    guest collection) and read Globus groups used in those permissions.
  * A mail transport: /usr/sbin/sendmail, or an SMTP relay (see config).

Config (JSON, default ~/.config/moh_delivery/notify.json), all keys optional:
  {
    "collection_id":   "0c239687-345e-420e-9d1d-f0002604658f",
    "collection_name": "C3G data repos",
    "from":            "MoH-Q Bioinformatics <moh-q@computationalgenomics.ca>",
    "reply_to":        "moh-q@computationalgenomics.ca",
    "cc":              [],
    "bcc":             [],
    "exclude":         ["service-account@example.org"],
    "min_path_depth":  2,
    "sendmail":        "/usr/sbin/sendmail",     # "" = skip sendmail, use smtp below
    "smtp":            {"host": "localhost", "port": 25},
    "template":        "notify_template_moh-q.txt",
    "project":         "MoH-Q",
    "globus_link":     "",                       # "" = root of the collection
    "access_form":     "https://forms.gle/...",
    "portal":          "computationalgenomics.ca/mohq",
    "contact":         "moh-q@computationalgenomics.ca",
    "case_list":       "csv",                    # or "lines"
    "subject_prefix":  ""                        # e.g. "[TEST]"
  }
  min_path_depth: ignore access rules whose path is shallower than this
  (depth of "/" is 0, "/MOH-Q/" is 1, "/MOH-Q/<institution>/" is 2), so that
  C3G staff with a rule on the whole collection are not emailed for every case.

Examples
  globus_delivery_notify.py --path /MOH-Q/CHUM/MoHQ-CM-1/MoHQ-CM-1-123/MoHQ-CM-1-123-1DT/results --dry-run
  globus_delivery_notify.py --path ... --path ... --report notification.json
"""

import argparse
import json
import logging
import os
import shutil
import smtplib
import subprocess
import sys
from collections import OrderedDict
from datetime import datetime, timezone
from email.message import EmailMessage
from email.utils import formatdate, parseaddr
from urllib.parse import quote

logging.basicConfig(format='%(levelname)s: %(asctime)s - %(message)s', level=logging.INFO)
logger = logging.getLogger(__name__)

DEFAULT_CONFIG_FILE = os.path.expanduser("~/.config/moh_delivery/notify.json")
# Globus username domains that are identifiers, not e-mail boxes
NOT_MAILBOX_DOMAINS = {"globusid.org", "orcid.org", "clients.auth.globus.org"}
DEFAULTS = {
    "collection_id": "0c239687-345e-420e-9d1d-f0002604658f",   # users' guest collection on the bucket (DEST_EP 973962f0 = same folders)
    "collection_name": "C3G data repos",
    "from": "MoH-Q Bioinformatics <noreply@computationalgenomics.ca>",
    "reply_to": None,
    "cc": [],
    "bcc": [],
    "exclude": [],
    "min_path_depth": 2,
    # Where the guest collection (the one users download from) starts, in the
    # delivery's paths. Ex: "/MOH-Q" when the delivery writes /MOH-Q/CM/MoHQ-CM-1/...
    # but the access rules are written /CM/MoHQ-CM-1/ (Phase 1 collection layout).
    # "" = the paths are the same on both sides.
    "collection_root": "",
    "sendmail": "/usr/sbin/sendmail",
    "smtp": {"host": "localhost", "port": 25},
    # Text put before the template's subject, e.g. "[TEST]". Empty in production.
    "subject_prefix": "",
    # Email text: a file whose first line is "Subject: ..." followed by a blank line
    # and the body. Relative paths are looked up next to this script.
    # Placeholders: {project} {n_cases} {cases} {globus_link} {identity}
    #               {access_form} {portal} {contact} {name}
    "template": "notify_template_moh-q.txt",
    "project": "MoH-Q",
    # Link given to users; empty = the root of the collection on the Globus web app.
    "globus_link": "",
    "access_form": "https://forms.gle/AB1Mqm7ox9faQUKq7",
    "portal": "computationalgenomics.ca/mohq",
    "contact": "moh-q@computationalgenomics.ca",
    # How {cases} is written: "csv" (one line, comma-separated) or "lines" (one per line).
    "case_list": "csv",
}
GLOBUS_FILE_MANAGER = "https://app.globus.org/file-manager"


# --------------------------------------------------------------------------- #
# Globus CLI wrappers
# --------------------------------------------------------------------------- #
def globus_json(args):
    """Run a globus CLI command and return its JSON output."""
    cmd = ["globus"] + list(args) + ["--format", "json"]
    logger.debug("running: %s", " ".join(cmd))
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip()
        if "reauthentication" in detail.lower() or "re-authenticate" in detail.lower():
            detail = ("Globus asks to re-authenticate the session: run the 'globus session update ...' "
                      "command below, then try again.\n" + detail)
        raise RuntimeError("'{}' failed (exit {}):\n{}".format(" ".join(cmd), proc.returncode, detail))
    return json.loads(proc.stdout)


def _data_list(doc, key):
    """Accept either a bare list or an API document holding the list under `key`."""
    if isinstance(doc, list):
        return doc
    if isinstance(doc, dict):
        return doc.get(key) or doc.get("DATA") or []
    return []


class GlobusSource:
    """Permissions, group members and identities, from the globus CLI."""

    def __init__(self, collection_id):
        self.collection_id = collection_id

    def permissions(self):
        return _data_list(globus_json(["endpoint", "permission", "list", self.collection_id]), "DATA")

    def group_members(self, group_id):
        doc = globus_json(["group", "member", "list", group_id])
        members = _data_list(doc, "memberships")
        return [m["identity_id"] for m in members
                if m.get("identity_id") and m.get("status", "active") == "active"]

    def identities(self, ids):
        out = {}
        ids = list(ids)
        for i in range(0, len(ids), 100):          # the Auth API caps lookups per call
            chunk = ids[i:i + 100]
            doc = globus_json(["get-identities"] + chunk)
            for ident in _data_list(doc, "identities"):
                out[ident["id"]] = ident
        return out


class FixtureSource:
    """Same interface, fed from a JSON file -- for testing without Globus.
    {"permissions": [...access docs...],
     "groups": {"<group_id>": ["<identity_id>", ...]},
     "identities": {"<identity_id>": {"id":..., "email":..., "username":..., "name":...}}}
    """

    def __init__(self, path, collection_id):
        with open(path) as fh:
            self.fx = json.load(fh)
        self.collection_id = collection_id

    def permissions(self):
        return self.fx.get("permissions", [])

    def group_members(self, group_id):
        return self.fx.get("groups", {}).get(group_id, [])

    def identities(self, ids):
        table = self.fx.get("identities", {})
        return {i: table[i] for i in ids if i in table}


# --------------------------------------------------------------------------- #
# Paths and cases
# --------------------------------------------------------------------------- #
def norm_dir(path):
    """'/a/b/' form: leading and trailing slash, no duplicate slashes."""
    parts = [p for p in path.strip().split("/") if p]
    return "/" + "/".join(parts) + ("/" if parts else "")


def path_depth(path):
    return len([p for p in path.split("/") if p])


def rule_covers(rule_path, delivered_path):
    return norm_dir(delivered_path).startswith(norm_dir(rule_path))


def to_collection_path(path, root):
    """Delivery path -> the same folder as seen on the guest collection.
    Ex: root "/MOH-Q": /MOH-Q/CM/MoHQ-CM-1/x/ -> /CM/MoHQ-CM-1/x/.
    Returns None when the path is not under root (not visible on that collection)."""
    path = norm_dir(path)
    if not root or norm_dir(root) == "/":
        return path
    root = norm_dir(root)
    if not path.startswith(root):
        return None
    return "/" + path[len(root):]


def describe_case(path):
    """Read <institution>/<cohort>/<specimen>/<group> from the END of the path
    (best effort), so it works with or without a leading /MOH-Q."""
    parts = [p for p in path.split("/") if p]
    if parts and parts[-1].lower() == "results":
        parts = parts[:-1]
    parts = parts[-4:]
    parts = [None] * (4 - len(parts)) + parts
    keys = ["institution", "cohort", "specimen", "group"]
    case = OrderedDict(zip(keys, parts))
    case["path"] = norm_dir(path)
    return case


def file_manager_link(collection_id, path):
    return "{}?origin_id={}&origin_path={}".format(GLOBUS_FILE_MANAGER, collection_id, quote(norm_dir(path), safe=""))


def rule_expired(rule, now):
    exp = rule.get("expiration_date")
    if not exp:
        return False
    try:
        exp_dt = datetime.fromisoformat(exp.replace("Z", "+00:00"))
    except ValueError:
        return False
    if exp_dt.tzinfo is None:
        exp_dt = exp_dt.replace(tzinfo=timezone.utc)
    return exp_dt < now


# --------------------------------------------------------------------------- #
# Recipient resolution
# --------------------------------------------------------------------------- #
def resolve_recipients(source, delivered_paths, min_path_depth, exclude):
    """Return (recipients, warnings).
    recipients: OrderedDict email -> {"identity": {...}, "cases": [case, ...]}
    """
    warnings = []
    now = datetime.now(timezone.utc)
    rules = source.permissions()
    logger.info("%d access rule(s) on collection %s", len(rules), source.collection_id)

    # identity_id -> set of delivered paths it may read
    ident_paths = OrderedDict()
    group_cache = {}
    for rule in rules:
        rpath = rule.get("path") or "/"
        ptype = rule.get("principal_type")
        principal = rule.get("principal")
        if rule_expired(rule, now):
            continue
        if path_depth(rpath) < min_path_depth:
            logger.debug("skipping shallow rule %s (%s %s)", rpath, ptype, principal)
            continue
        covered = [p for p in delivered_paths if rule_covers(rpath, p)]
        if not covered:
            continue
        if ptype == "identity":
            members = [principal]
        elif ptype == "group":
            if principal not in group_cache:
                try:
                    group_cache[principal] = source.group_members(principal)
                except Exception as exc:    # noqa: BLE001
                    warnings.append("could not list members of group {}: {}".format(principal, exc))
                    group_cache[principal] = []
            members = group_cache[principal]
        else:
            warnings.append("rule {} on {} grants '{}' access: nobody to notify for it".format(rule.get("id"), rpath, ptype))
            continue
        for ident in members:
            ident_paths.setdefault(ident, set()).update(covered)

    if not ident_paths:
        return OrderedDict(), warnings

    identities = source.identities(ident_paths.keys())
    recipients = OrderedDict()
    exclude_lc = {e.lower() for e in exclude}
    for ident_id, paths in ident_paths.items():
        info = identities.get(ident_id)
        if not info:
            warnings.append("identity {} could not be resolved; not notified".format(ident_id))
            continue
        email = info.get("email")
        if not email:
            username = info.get("username", "")
            # Some Globus usernames look like addresses but are not mailboxes
            # (xxx@globusid.org, ORCID ids, service clients): never use them as e-mail.
            if "@" in username and username.lower().split("@")[-1] in NOT_MAILBOX_DOMAINS:
                warnings.append("identity {} ({}) has no email and its username is not a mailbox; not notified".format(ident_id, username))
                continue
            if "@" in username:
                email = username
                warnings.append("identity {} has no visible email, using username {}".format(ident_id, username))
            else:
                warnings.append("identity {} ({}) has no email; not notified".format(ident_id, username))
                continue
        if email.lower() in exclude_lc or info.get("username", "").lower() in exclude_lc:
            logger.info("excluded: %s", email)
            continue
        entry = recipients.setdefault(email.lower(), {"identity": info, "email": email, "cases": []})
        for p in sorted(paths):
            if all(c["path"] != norm_dir(p) for c in entry["cases"]):
                entry["cases"].append(describe_case(p))
    return recipients, warnings


# --------------------------------------------------------------------------- #
# Email
# --------------------------------------------------------------------------- #
class _KeepUnknown(dict):
    """format_map helper: leaves {unknown} placeholders as they are."""
    def __missing__(self, key):
        return "{" + key + "}"


def find_template(name):
    if os.path.isabs(name) or os.path.exists(name):
        return name
    here = os.path.join(os.path.dirname(os.path.realpath(__file__)), name)
    return here if os.path.exists(here) else name


def load_template(name):
    """Return (subject, body) from a template file: 'Subject: ...', blank line, body."""
    with open(find_template(name), encoding="utf-8") as fh:
        text = fh.read()
    first, _, body = text.partition("\n")
    if not first.lower().startswith("subject:"):
        raise ValueError("template {}: the first line must start with 'Subject:'".format(name))
    return first.split(":", 1)[1].strip(), body.lstrip("\n")


def case_names(cases):
    """Case names to list in the email (the specimen folder, e.g. MoHQ-CS-235-2), no duplicates."""
    names = []
    for c in cases:
        n = c.get("specimen") or c.get("group") or c["path"]
        if n not in names:
            names.append(n)
    return sorted(names)


def build_message(recipient, cfg, collection_id):
    names = case_names(recipient["cases"])
    ident = recipient["identity"]
    values = {
        "project": cfg.get("project", ""),
        "n_cases": len(names),
        "cases": ", ".join(names) if cfg.get("case_list", "csv") == "csv" else "\n".join("  - " + n for n in names),
        "globus_link": cfg.get("globus_link") or file_manager_link(collection_id, "/"),
        "identity": ident.get("username") or recipient["email"],
        "name": (ident.get("name") or "").strip(),
        "access_form": cfg.get("access_form", ""),
        "portal": cfg.get("portal", ""),
        "contact": cfg.get("contact", ""),
    }
    subject_tpl, body_tpl = load_template(cfg["template"])
    subject = subject_tpl.format_map(_KeepUnknown(values))
    if cfg.get("subject_prefix"):
        subject = "{} {}".format(cfg["subject_prefix"], subject)

    msg = EmailMessage()
    msg["Subject"] = subject
    msg["From"] = cfg["from"]
    msg["To"] = recipient["email"]
    if cfg.get("cc"):
        msg["Cc"] = ", ".join(cfg["cc"])
    if cfg.get("reply_to"):
        msg["Reply-To"] = cfg["reply_to"]
    msg["Date"] = formatdate(localtime=True)
    msg.set_content(body_tpl.format_map(_KeepUnknown(values)))
    return msg


def send_message(msg, cfg, bcc):
    """Send via sendmail if present, else SMTP."""
    rcpts = [parseaddr(a)[1] for a in msg.get_all("To", []) + msg.get_all("Cc", [])] + list(bcc)
    rcpts = [r for r in rcpts if r]
    sendmail = cfg.get("sendmail")
    if sendmail and shutil.which(sendmail):
        proc = subprocess.run([sendmail, "-i", "-f", parseaddr(cfg["from"])[1]] + rcpts,
                              input=msg.as_string(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              universal_newlines=True)
        if proc.returncode != 0:
            raise RuntimeError("sendmail failed (exit {}): {}".format(proc.returncode, proc.stderr.strip()))
        return "sendmail"
    smtp = cfg.get("smtp") or {}
    with smtplib.SMTP(smtp.get("host", "localhost"), int(smtp.get("port", 25)), timeout=60) as server:
        if smtp.get("starttls"):
            server.starttls()
        if smtp.get("user"):
            server.login(smtp["user"], smtp.get("password", ""))
        server.send_message(msg, from_addr=parseaddr(cfg["from"])[1], to_addrs=rcpts)
    return "smtp"


# --------------------------------------------------------------------------- #
def load_config(path):
    cfg = json.loads(json.dumps(DEFAULTS))
    if path and os.path.exists(path):
        with open(path) as fh:
            user = json.load(fh)
        cfg.update({k: v for k, v in user.items() if v is not None})
        logger.info("config: %s", path)
    elif path and path != DEFAULT_CONFIG_FILE:
        raise FileNotFoundError(path)
    return cfg


def main():
    parser = argparse.ArgumentParser(prog="globus_delivery_notify.py",
                                     description="Email users with Globus access to newly delivered MoH-Q results.")
    parser.add_argument("-p", "--path", action="append", required=True,
                        help="Delivered path on the collection (repeatable), e.g. /MOH-Q/<institution>/<cohort>/<specimen>/<group>/results")
    parser.add_argument("-c", "--collection", help="Guest collection UUID (default: from config).")
    parser.add_argument("--config", default=DEFAULT_CONFIG_FILE, help="JSON config file (default: %(default)s).")
    parser.add_argument("--to", action="append", help="Send only to these address(es) instead of the resolved recipients (testing).")
    parser.add_argument("--min-depth", type=int, help="Ignore access rules shallower than this path depth (default: from config).")
    parser.add_argument("--collection-root", help="Prefix removed from the delivered paths to get the collection's paths, e.g. /MOH-Q (default: from config).")
    parser.add_argument("-n", "--dry-run", action="store_true", help="Resolve recipients and print the emails; send nothing.")
    parser.add_argument("--report", help="Write a JSON report of recipients and send status.")
    parser.add_argument("--fixture", help="JSON fixture replacing the globus CLI (testing).")
    parser.add_argument("--show", action="store_true", help="Also print each email when sending (the dry run always prints them).")
    parser.add_argument("--save-dir", help="Save a copy of each email (text) in this folder, one file per recipient.")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    if args.verbose:
        logger.setLevel(logging.DEBUG)

    cfg = load_config(args.config)
    collection = args.collection or cfg["collection_id"]
    min_depth = args.min_depth if args.min_depth is not None else int(cfg["min_path_depth"])
    root = args.collection_root if args.collection_root is not None else cfg.get("collection_root", "")
    paths = []
    for p in args.path:
        cp = to_collection_path(p, root)
        if cp is None:
            logger.warning("%s is not under the collection root %s: skipped", norm_dir(p), root)
        else:
            if cp != norm_dir(p):
                logger.info("%s -> %s on the collection", norm_dir(p), cp)
            paths.append(cp)
    if not paths:
        logger.error("no delivered path left after applying the collection root %r", root)
        sys.exit(1)

    source = FixtureSource(args.fixture, collection) if args.fixture else GlobusSource(collection)
    recipients, warnings = resolve_recipients(source, paths, min_depth, cfg.get("exclude", []))
    for w in warnings:
        logger.warning(w)

    if args.to:   # test override: everything goes to the given addresses, with all cases
        recipients = OrderedDict(
            (addr.lower(), {"identity": {"name": "", "username": "(test) " + addr}, "email": addr, "cases": [describe_case(p) for p in paths]})
            for addr in args.to)

    report = {"collection_id": collection, "paths": paths, "timestamp": datetime.now().isoformat(timespec="seconds"),
              "dry_run": args.dry_run, "warnings": warnings, "notifications": []}
    if not recipients:
        logger.warning("no recipient found for %s; nobody notified.", ", ".join(paths))

    if args.save_dir:
        os.makedirs(args.save_dir, exist_ok=True)

    failures = 0
    for email, rec in recipients.items():
        msg = build_message(rec, cfg, collection)
        readable = "\n".join("{}: {}".format(h, msg[h]) for h in ("Subject", "From", "Reply-To", "To", "Cc") if msg[h])
        readable += "\n\n" + msg.get_content()
        if args.save_dir:
            fname = "".join(ch if ch.isalnum() or ch in "@.-_" else "_" for ch in rec["email"]) + ".txt"
            with open(os.path.join(args.save_dir, fname), "w", encoding="utf-8") as fh:
                fh.write(readable)
        entry = {"email": rec["email"], "name": rec["identity"].get("name"), "username": rec["identity"].get("username"),
                 "cases": [c["path"] for c in rec["cases"]], "status": None}
        if args.dry_run or args.show:
            print("=" * 78)
            print(readable)
        if args.dry_run:
            entry["status"] = "dry-run"
        else:
            try:
                entry["status"] = "sent:" + send_message(msg, cfg, cfg.get("bcc", []))
                logger.info("notified %s (%d case(s))", rec["email"], len(rec["cases"]))
            except Exception as exc:    # noqa: BLE001
                failures += 1
                entry["status"] = "error: {}".format(exc)
                logger.error("sending to %s failed: %s", rec["email"], exc)
        report["notifications"].append(entry)

    if args.report:
        with open(args.report, "w", encoding="utf-8") as fh:
            json.dump(report, fh, indent=4, ensure_ascii=False)
        logger.info("report: %s", args.report)

    logger.info("%d recipient(s), %d failure(s)%s", len(recipients), failures, " [dry run]" if args.dry_run else "")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
