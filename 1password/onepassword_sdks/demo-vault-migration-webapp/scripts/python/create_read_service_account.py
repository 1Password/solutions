#!/usr/bin/env python3
"""Creates a service account that can read items in the vaults you pick.

Run it with --name and a CSV of vaults, and it creates a service account with
read_items access to each one. The CSV only needs a vaultName or vaultUUID
column (name, vault, id and uuid work too, in any case). If it has an include
column, only rows set to yes are used. The vault_access_report.csv from
shared_vaults_permissions_mapping.py works as is.

If you don't have a CSV yet, --list-vaults writes every vault you can see to
service_account_vaults.csv next to this script, with include set to yes. Delete
the rows you don't want, or set include to no, then run it with --name.

A service account can have up to 200 vaults. Its vault access can't be changed
once it's created, so the script stops if any row in the CSV doesn't match a
vault, and asks before creating anything. Only regular vaults can be used, so
Private, Personal and Employee vaults, the default Shared vault, and vaults
transferred from people who were removed (type TRANSFER) are left out.

The token is shown once on screen and never written to disk or the logs, so
save it in 1Password straight away. Every run writes audit.log and errors.log to
logs/service_account_<timestamp>/.

Options:
  --list-vaults  Write the CSV of vaults and stop.
  --name         The name for the new service account.
  --file         The CSV of vaults to read, or to write with --list-vaults.
                 Defaults to service_account_vaults.csv next to this script.
  --expires-in   How long the token lasts, like 90d, 12h or 2w. Leave it out and
                 the token doesn't expire.
  --account      The 1Password account to use (sign-in address or shorthand),
                 if you're signed in to more than one.
  --yes          Create it without asking. Needed when not running in a terminal.
  --dry-run      Check the CSV and show what would be created, without creating.
  --op-debug     For tracking down a failed create. Logs each vault's type, item
                 count and dates to audit.log, and runs the create with op's
                 --debug flag. That output goes in op_debug.log, but only if the
                 create fails, so the token never ends up in it.

Examples:
  python3 create_read_service_account.py --name "Migration reader" --file my-vaults.csv --dry-run
  python3 create_read_service_account.py --list-vaults
  python3 create_read_service_account.py --name "Migration reader" --expires-in 30d

Requires macOS or Linux, Python 3.9 or later and the 1Password CLI v2.25 or
later, signed in as an Owner.
"""
import argparse
import csv
import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path
from typing import Optional

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_CSV = SCRIPT_DIR / "service_account_vaults.csv"
CSV_COLUMNS = ["include", "vaultName", "vaultUUID"]
MAX_VAULTS = 200
PERMISSION = "read_items"
MAX_RETRIES = 3
OP_TIMEOUT_SECONDS = 30
CREATE_TIMEOUT_SECONDS = 120
THREADS = 10
YES_VALUES = {"yes", "y", "true", "1", "x"}
COLUMN_NAMES = {
    "include": {"include"},
    "vaultName": {"vaultname", "name", "vault"},
    "vaultUUID": {"vaultuuid", "vaultid", "uuid", "id"},
}

PERMANENT_ERRORS = [
    "does not have access",
    "not found",
    "isn't a vault",
    "not authorized",
    "no accounts for filter",
]

IS_TTY = sys.stdout.isatty()
USE_COLOR = IS_TTY and not os.environ.get("NO_COLOR")
BOLD, DIM, RED, GREEN, YELLOW, CYAN, RESET = (
    ("\033[1m", "\033[2m", "\033[91m", "\033[92m", "\033[93m", "\033[96m", "\033[0m")
    if USE_COLOR else ("",) * 7
)

_run_started = datetime.now()
_logs_dir = SCRIPT_DIR / "logs" / f"service_account_{_run_started.strftime('%Y-%m-%d_%H-%M-%S')}"
_audit_path = _logs_dir / "audit.log"
_errors_path = _logs_dir / "errors.log"
_debug_path = _logs_dir / "op_debug.log"
_error_count = 0
_account: Optional[str] = None


# Prints a section heading
def heading(title: str) -> None:
    print(f"\n{BOLD}{title}{RESET}")


# Prints a label and value lined up with the rest of the section
def field(label: str, value) -> None:
    print(f"  {label:<22} {value}")


# Prints an error, notes it in the error log if there is one, and stops the script
def stop(message: str) -> None:
    write_error_log("STOPPED", message.splitlines()[0], "\n".join(message.splitlines()[1:]))
    print(f"{RED}{message}{RESET}", file=sys.stderr)
    sys.exit(1)


# Writes a timestamped line to the audit log
def write_audit(message: str) -> None:
    if _audit_path.exists():
        with _audit_path.open("a", encoding="utf-8") as f:
            f.write(f"{datetime.now().strftime('%H:%M:%S')}  {message}\n")


# Writes a timestamped entry to the error log
def write_error_log(status: str, subject: str, detail: str = "") -> None:
    global _error_count
    if status in ("FAILED", "STOPPED"):
        _error_count += 1
    if not _errors_path.exists():
        return
    with _errors_path.open("a", encoding="utf-8") as f:
        f.write(f"{datetime.now().strftime('%H:%M:%S')}  {status:<12} {subject}\n")
        if detail:
            f.write(f"{'':<24}{detail}\n")


# Runs an op command, retrying up to MAX_RETRIES times unless the error won't go away
def run_op(args: list, what: str, retries: int = MAX_RETRIES, timeout: int = OP_TIMEOUT_SECONDS) -> tuple:
    # op --version doesn't take --account, and fails with "unknown command" if it's given one
    cmd = ["op"] + args + (["--account", _account] if _account and args != ["--version"] else [])
    err = ""
    for attempt in range(retries + 1):
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
            if r.returncode == 0:
                return True, r.stdout, ""
            err = re.sub(r"^\[ERROR\]\s*(\d{4}/\d\d/\d\d \d\d:\d\d:\d\d\s*)?", "", r.stderr.strip())
        except subprocess.TimeoutExpired:
            err = f"timed out after {timeout}s"
        except Exception as exc:
            err = str(exc)
        if attempt == retries or any(p in err.lower() for p in PERMANENT_ERRORS):
            break
        write_error_log(f"RETRY {attempt + 1}/{retries}", what, err)
        time.sleep(2 ** attempt)
    return False, "", err


# Turns op's JSON output into a list, treating empty output as an empty list
def parse_json(text: str) -> list:
    return (json.loads(text) or []) if text and text.strip() else []   # op prints null for an empty list


# Stops early unless the CLI is at least version 2.25
def check_cli_version() -> str:
    ok, stdout, err = run_op(["--version"], "check the CLI version")
    if not ok:
        stop(f"Couldn't check the 1Password CLI version: {err}")
    version = stdout.strip()
    try:
        major, minor = (int(p) for p in version.split(".")[:2])
    except ValueError:
        stop(f"Couldn't read the 1Password CLI version: {version}")
    if major != 2 or minor < 25:
        stop("Requires 1Password CLI v2.25 or higher. See https://developer.1password.com/docs/cli/get-started.")
    return version


# Shows who we're running as, and stops if the CLI isn't signed in as a person
def show_header(cli_version: str, mode: str) -> dict:
    ok, stdout, err = run_op(["whoami", "--format=json"], "whoami")
    if not ok:
        stop(f"Not signed in to 1Password ({err}). Run op signin first.")
    me = json.loads(stdout)
    if str(me.get("user_type", "")).upper() == "SERVICE_ACCOUNT":
        stop("The CLI is using a service account token (OP_SERVICE_ACCOUNT_TOKEN).\n"
             "Unset it and sign in as an Owner to create service accounts.")
    title = "Read only service account"
    line = "─" * (len(title) + 4)
    print(f"\n{CYAN}╭{line}╮{RESET}\n{CYAN}│{RESET}  {BOLD}{title}{RESET}  {CYAN}│{RESET}\n{CYAN}╰{line}╯{RESET}")
    print(f"  {DIM}{'Account':<11}{RESET}{me.get('url', '?').replace('https://', '').rstrip('/')}")
    print(f"  {DIM}{'Signed in':<11}{RESET}{me.get('email', '?')}")
    print(f"  {DIM}{'CLI':<11}{RESET}{cli_version}")
    print(f"  {DIM}{'Mode':<11}{RESET}{GREEN if mode == 'Create' else YELLOW}{mode}{RESET}")
    return me


# Starts both logs so they exist even if the run stops early
def start_logs(me: dict, mode: str) -> None:
    _logs_dir.mkdir(parents=True, exist_ok=True)
    header = (f"Read only service account ({mode})\nStarted    {_run_started.strftime('%Y-%m-%d %H:%M:%S')}\n"
              f"Signed in  {me.get('email', '?')}\nAccount    {me.get('url', '?')}\n\n")
    _audit_path.write_text(header, encoding="utf-8")
    _errors_path.write_text(header, encoding="utf-8")


# Looks up a vault's type, like USER_CREATED, PERSONAL, EVERYONE or TRANSFER
def vault_type(vault: dict) -> str:
    if vault.get("type"):
        return vault["type"].upper()
    ok, stdout, err = run_op(["vault", "get", vault["id"], "--format=json"], f"get vault {vault['name']}")
    if not ok:
        write_error_log("FAILED", f"get vault {vault['name']}", err)
        return ""
    return str(json.loads(stdout).get("type", "")).upper()


# Lists every vault we can see, with and without the manage_vault filter so none are missed
def list_vaults() -> list:
    vaults = {}
    for extra in ([], ["--permission=manage_vault"]):
        ok, stdout, err = run_op(["vault", "list", "--format=json"] + extra, "list vaults")
        if not ok:
            stop(f"Couldn't list vaults: {err}")
        for v in parse_json(stdout):
            vaults[v["id"]] = v
    return sorted(vaults.values(), key=lambda v: v["name"].lower())


# Looks up each vault's type 10 at a time and splits out the ones a service account can't use
def split_by_type(vaults: list) -> tuple:
    print(f"  {DIM}Checking the type of {len(vaults)} vaults...{RESET}", end="\r" if IS_TTY else "\n", flush=True)
    with ThreadPoolExecutor(max_workers=THREADS) as pool:
        for v, kind in zip(vaults, pool.map(vault_type, vaults)):
            v["type"] = kind
    if IS_TTY:
        sys.stdout.write("\033[K")
    usable = [v for v in vaults if v["type"] in ("USER_CREATED", "")]
    built_in = [v for v in vaults if v["type"] not in ("USER_CREATED", "")]
    return usable, built_in


# Writes the vaults to the CSV with include set to yes, ready to edit
def write_vault_csv(path: Path, vaults: list) -> None:
    with path.open("w", newline="", encoding="utf-8-sig") as f:
        writer = csv.writer(f)
        writer.writerow(CSV_COLUMNS)
        for v in vaults:
            writer.writerow(["yes", v["name"], v["id"]])


# Lowercases a header and drops spaces, underscores and dashes
def normalize_header(header: str) -> str:
    return re.sub(r"[\s_-]", "", (header or "").lower())


# Works out which CSV column is which, ignoring case, spaces and underscores
def find_columns(fieldnames: list) -> dict:
    found = {}
    for header in fieldnames:
        key = normalize_header(header)
        for column, names in COLUMN_NAMES.items():
            if key in names and column not in found:
                found[column] = header
    return found


# Reads the CSV and returns the rows to use, which is every row unless there's an include column
def read_vault_csv(path: Path) -> tuple:
    if not path.exists():
        stop(f"Can't find {path}. Point --file at your CSV, or run with --list-vaults to make one.")
    with path.open(newline="", encoding="utf-8-sig") as f:
        reader = csv.DictReader(f)
        columns = find_columns(reader.fieldnames or [])
        if "vaultName" not in columns and "vaultUUID" not in columns:
            stop(f"{path.name} needs a vaultName or vaultUUID column (name, vault, id or uuid work too).\n"
                 f"Found: {', '.join(reader.fieldnames or []) or 'no header row'}")
        rows = [{c: (row.get(columns[c]) or "").strip() if c in columns else "" for c in COLUMN_NAMES}
                for row in reader]
    has_include = "include" in columns
    picked = [r for r in rows if (r["vaultUUID"] or r["vaultName"])
              and (not has_include or r["include"].lower() in YES_VALUES)]
    return picked, len(rows), has_include


# Matches each picked row to a live vault by ID, or by name when the ID is blank
def match_rows(rows: list, vaults: list) -> tuple:
    by_id = {v["id"]: v for v in vaults}
    by_name = {}
    for v in vaults:
        by_name.setdefault(v["name"].lower(), []).append(v)
    matched, issues, seen = {}, [], set()
    for r in rows:
        key = (r["vaultUUID"], r["vaultName"].lower())
        if key in seen:
            continue
        seen.add(key)
        label = r["vaultName"] or r["vaultUUID"]
        if r["vaultUUID"]:
            if r["vaultUUID"] in by_id:
                matched[r["vaultUUID"]] = by_id[r["vaultUUID"]]
            else:
                issues.append((label, f"no vault with ID {r['vaultUUID']}"))
            continue
        found = by_name.get(r["vaultName"].lower(), [])
        if len(found) == 1:
            matched[found[0]["id"]] = found[0]
        elif len(found) > 1:
            issues.append((label, f"{len(found)} vaults have this name, add the vaultUUID"))
        else:
            issues.append((label, "no vault with this name"))
    return sorted(matched.values(), key=lambda v: v["name"].lower()), issues


# Looks up each vault and logs its type, item count and dates, to help spot an odd one
def log_vault_details(vaults: list) -> None:
    print(f"  {DIM}Looking up {len(vaults)} vaults for the log...{RESET}")
    write_audit("Vault details (name, ID, type, items, created, updated):")
    for v in vaults:
        ok, stdout, err = run_op(["vault", "get", v["id"], "--format=json"], f"get vault {v['name']}")
        if not ok:
            write_audit(f"  {v['name']} ({v['id']})  couldn't look up: {err}")
            continue
        d = json.loads(stdout)
        write_audit(f"  {v['name']} ({v['id']})  type={d.get('type', '?')}  items={d.get('items', '?')}"
                    f"  created={d.get('created_at', '?')}  updated={d.get('updated_at', '?')}")


# Runs the create once, with op's --debug output when asked, and only keeps that output if it failed
def create_service_account(args: list, debug: bool) -> tuple:
    cmd = ["op"] + (["--debug"] if debug else []) + args + (["--account", _account] if _account else [])
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=CREATE_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        return False, "", f"timed out after {CREATE_TIMEOUT_SECONDS}s"
    except Exception as exc:
        return False, "", str(exc)
    if r.returncode == 0:
        return True, r.stdout, ""
    if debug:
        _debug_path.write_text(r.stderr, encoding="utf-8")
    errors = [line for line in r.stderr.splitlines() if line.startswith("[ERROR]")]
    last = errors[-1] if errors else r.stderr.strip().splitlines()[-1] if r.stderr.strip() else ""
    return False, "", re.sub(r"^\[ERROR\]\s*(\d{4}/\d\d/\d\d \d\d:\d\d:\d\d\s*)?", "", last.strip())


# Lists the chosen vaults whose ID shows up in op's error or warning lines. Names aren't used since
# a vault called something like "Service Account" would match the error text itself
def vaults_in_error(vaults: list, text: str) -> list:
    lowered = text.lower()
    return [v for v in vaults if v["id"].lower() in lowered]


# Shows a path relative to here when it's under here, otherwise in full
def nice_path(path: Path) -> str:
    rel = os.path.relpath(path)
    return str(path) if rel.startswith("..") else rel


# Lists vault names, cutting the list short after a few
def show_vault_names(vaults: list, limit: int = 15) -> None:
    for v in vaults[:limit]:
        print(f"    {DIM}•{RESET} {v['name']}")
    if len(vaults) > limit:
        print(f"    {DIM}+{len(vaults) - limit} more, all listed in {nice_path(_audit_path)}{RESET}")


# Writes the CSV of vaults for the user to edit
def run_list_vaults(path: Path) -> None:
    if path.exists():
        if not sys.stdin.isatty():
            stop(f"{path} already exists. Move it, or pass --file with a new name.")
        try:
            answer = input(f"\n  {BOLD}{nice_path(path)}{RESET} already exists. Replace it? [y/N] ").strip().lower()
        except EOFError:
            answer = ""
        if answer not in ("y", "yes"):
            print(f"  {DIM}Left it as it is.{RESET}\n")
            sys.exit(0)
    heading("Reading")
    usable, built_in = split_by_type(list_vaults())
    field("Vaults found", len(usable))
    if built_in:
        field("Left out", f"{len(built_in)} {DIM}({', '.join(v['name'] for v in built_in)}){RESET}")
    write_vault_csv(path, usable)
    write_audit(f"Wrote {len(usable)} vaults to {path}")
    for v in built_in:
        write_audit(f"Left out {v['name']} ({v['id']}), type {v['type']}, service accounts can't use it")

    heading("Next")
    print(f"  1. Open {BOLD}{nice_path(path)}{RESET}")
    print("  2. Delete the vaults you don't want, or set include to no")
    print("  3. Run this again with --name \"Your service account name\"")
    if len(usable) > MAX_VAULTS:
        print(f"\n  {YELLOW}There are {len(usable)} vaults but a service account can have {MAX_VAULTS} at most,"
              f" so you'll need to drop at least {len(usable) - MAX_VAULTS}.{RESET}")
    print(f"\n  {DIM}Logs in {nice_path(_logs_dir)}{RESET}")


# Asks before creating, since a service account's vaults can't be changed afterwards
def confirm(name: str, count: int) -> bool:
    if not sys.stdin.isatty():
        stop("Not running in a terminal, so there's no way to ask. Add --yes to create it anyway.")
    answer = input(f"\n  Create {BOLD}{name}{RESET} with read access to {count} vaults? [y/N] ").strip().lower()
    return answer in ("y", "yes")


# Prints the token once, in a box that's easy to spot
def show_token(token: str) -> None:
    line = "─" * (len(token) + 4)
    print(f"\n  {GREEN}╭{line}╮{RESET}\n  {GREEN}│{RESET}  {BOLD}{token}{RESET}  {GREEN}│{RESET}\n  {GREEN}╰{line}╯{RESET}")
    print(f"  {YELLOW}This is the only time the token is shown. Save it in 1Password now.{RESET}")
    print(f"  {DIM}It isn't saved anywhere else, including the logs.{RESET}")


# Checks the CSV, shows the plan and creates the service account
def run_create(path: Path, name: str, expires_in: Optional[str], dry_run: bool, yes: bool, op_debug: bool) -> int:
    heading("Reading")
    rows, total_rows, has_include = read_vault_csv(path)
    field("Rows in CSV", total_rows)
    field("Set to include" if has_include else "Rows with a vault", len(rows))
    vaults, issues = match_rows(rows, list_vaults())
    vaults, built_in = split_by_type(vaults)
    issues += [(v["name"], f"service accounts can't use this vault (type {v['type']})") for v in built_in]
    field("Matched to vaults", len(vaults))

    write_audit(f"Read {total_rows} rows from {path}, {len(rows)} set to include, {len(vaults)} matched")
    for label, reason in issues:
        write_error_log("NOT MATCHED", label, reason)

    if issues:
        heading(f"{RED}Couldn't match {len(issues)} row(s){RESET}")
        for label, reason in issues[:10]:
            print(f"  {RED}✗{RESET} {label}  {DIM}{reason}{RESET}")
        if len(issues) > 10:
            print(f"  {DIM}+{len(issues) - 10} more in {nice_path(_errors_path)}{RESET}")
        print(f"\n  {YELLOW}Fix these in the CSV or set include to no, then run it again.{RESET}")
        print(f"  {DIM}Nothing was created, since a service account's vaults can't be changed later.{RESET}")
        return 1
    if not vaults:
        stop("No vaults to add. Check the CSV has vault names or IDs, and that some rows are set to include.")
    if len(vaults) > MAX_VAULTS:
        stop(f"{len(vaults)} vaults are set to include, but a service account can have {MAX_VAULTS} at most.\n"
             f"Set include to no on at least {len(vaults) - MAX_VAULTS} of them.")

    heading("Would create" if dry_run else "Creating")
    field("Name", name)
    field("Permission", PERMISSION)
    field("Expires", f"in {expires_in}" if expires_in else "never")
    field("Vaults", len(vaults))
    show_vault_names(vaults)
    write_audit(f"Service account {name!r}, {PERMISSION}, expires {('in ' + expires_in) if expires_in else 'never'}")
    for v in vaults:
        write_audit(f"  {v['name']} ({v['id']})")

    if op_debug:
        log_vault_details(vaults)

    if dry_run:
        write_audit("Dry run, nothing created")
        print(f"\n  {YELLOW}Dry run, nothing was created.{RESET}")
        return 0
    if not yes and not confirm(name, len(vaults)):
        write_audit("Cancelled at the prompt")
        print(f"  {DIM}Cancelled, nothing was created.{RESET}")
        return 0

    args = ["service-account", "create", name, "--raw"]
    for v in vaults:
        args += ["--vault", f"{v['id']}:{PERMISSION}"]
    if expires_in:
        args += ["--expires-in", expires_in]
    write_audit(f"Running op {'--debug ' if op_debug else ''}service-account create with {len(vaults)} --vault options")
    ok, stdout, err = create_service_account(args, op_debug)
    token = stdout.strip()
    if not ok or not token:
        reason = err or "op didn't return a token"
        write_error_log("FAILED", f"create service account {name}", reason)
        write_audit(f"FAILED to create {name!r}: {reason}")
        print(f"\n  {RED}✗ Couldn't create the service account:{RESET} {reason}")
        debug_text = _debug_path.read_text(encoding="utf-8") if _debug_path.exists() else ""
        problem_lines = [line for line in debug_text.splitlines() if re.search(r"\[ERROR\]|\|\s*(ERROR|WARN)\s*\|", line)]
        named = vaults_in_error(vaults, "\n".join([reason] + problem_lines))
        if named:
            print(f"  {YELLOW}The error output mentions:{RESET} {', '.join(v['name'] for v in named)}")
            write_error_log("MENTIONED", "vaults named in the error output", ", ".join(f"{v['name']} ({v['id']})" for v in named))
        if op_debug and debug_text:
            print(f"  {DIM}Full op debug output in {nice_path(_debug_path)}. It can include account"
                  f" details, so look through it before sharing.{RESET}")
        elif not op_debug:
            print(f"  {DIM}Run it again with --op-debug to log op's debug output and each vault's details.{RESET}")
        if "timed out" in reason:
            print(f"  {YELLOW}It may still have been made. Check Developer > Directory in 1Password"
                  f" before trying again, so you don't end up with two.{RESET}")
        return 1

    write_audit(f"Created {name!r} with {PERMISSION} on {len(vaults)} vaults (token not logged)")
    print(f"\n  {GREEN}✓{RESET} Created {BOLD}{name}{RESET} with read access to {len(vaults)} vaults")
    show_token(token)
    return 0


# Reads the options and runs the chosen step
def main() -> None:
    global _account
    ap = argparse.ArgumentParser(description="Create a service account that can read items in the vaults you pick.")
    ap.add_argument("--list-vaults", action="store_true", help="Write the CSV of vaults and stop")
    ap.add_argument("--name", help="The name for the new service account")
    ap.add_argument("--file", default=str(DEFAULT_CSV), help="The CSV of vaults to read, or to write with --list-vaults (default: service_account_vaults.csv here)")
    ap.add_argument("--expires-in", help="How long the token lasts, like 90d, 12h or 2w (default: never)")
    ap.add_argument("--account", help="1Password account shorthand or sign-in address")
    ap.add_argument("--yes", action="store_true", help="Create it without asking")
    ap.add_argument("--dry-run", action="store_true", help="Check the CSV and show what would be created")
    ap.add_argument("--op-debug", action="store_true",
                    help="Log each vault's details, and op's debug output if the create fails")
    args = ap.parse_args()
    _account = args.account

    if args.list_vaults == bool(args.name):
        ap.error("use either --list-vaults, or --name to create the service account")
    if args.name and not args.name.strip():
        ap.error("--name can't be blank")
    if args.expires_in and not re.fullmatch(r"(\d+[smhdw])+", args.expires_in):
        ap.error("--expires-in should look like 90d, 12h, 2w or 1w2d")

    mode = "List vaults" if args.list_vaults else ("Dry run" if args.dry_run else "Create")
    version = check_cli_version()
    me = show_header(version, mode)
    start_logs(me, mode)
    path = Path(args.file)

    if args.list_vaults:
        run_list_vaults(path)
        code = 0
    else:
        code = run_create(path, args.name.strip(), args.expires_in, args.dry_run, args.yes, args.op_debug)
        print(f"\n  {DIM}Logs in {nice_path(_logs_dir)}{RESET}")
    with _errors_path.open("a", encoding="utf-8") as f:
        f.write(f"\nFinished   {_error_count} problem(s)\n" if _error_count else "\nNo errors.\n")
    print()
    sys.exit(code)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print(f"\n{YELLOW}Stopped.{RESET}")
        sys.exit(130)
