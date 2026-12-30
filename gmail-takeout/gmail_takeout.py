#!/usr/bin/env python3
"""Keep a zipped copy of one or more Gmail mailboxes in a Google Drive folder.

    <Takeout folder>/<email>/settings.zip       filters, signatures, vacation, forwarding
    <Takeout folder>/<email>/mail-YYYY-MM.zip   that month's mails (.eml) and index.csv

A zip is replaced in place when there is something new. A month is closed a few days
after it ends and is not touched again. Setup and use: docs/gmail-takeout.md
"""
import argparse
import base64
import csv
import hashlib
import io
import json
import os
import random
import re
import shutil
import sys
import threading
import time
import zipfile
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from email import policy
from email.header import decode_header, make_header
from email.parser import BytesHeaderParser
from pathlib import Path

import requests
from google.auth.exceptions import TransportError
from google.auth.transport.requests import AuthorizedSession
from google.oauth2 import service_account

GMAIL = "https://gmail.googleapis.com/gmail/v1/users/me"
DRIVE = "https://www.googleapis.com/drive/v3"
UPLOAD = "https://www.googleapis.com/upload/drive/v3/files"
GMAIL_SCOPE = "https://www.googleapis.com/auth/gmail.readonly"
DRIVE_SCOPE = "https://www.googleapis.com/auth/drive"

IST = timezone(timedelta(hours=5, minutes=30))
CLOSE_AFTER_DAYS = 3  # a month is final this many days after it ends
WORKERS = 8
CHUNK = 32 * 1024 * 1024  # Drive needs a multiple of 256 KiB
RETRIES = 6
NETWORK_ERRORS = (requests.ConnectionError, requests.Timeout, TransportError)


class TakeoutError(Exception):
    pass


def log(message):
    print(f"{datetime.now(IST):%Y-%m-%d %H:%M:%S} {message}", flush=True)


# ---------- Google API ----------

class Google:
    """Calls Google as `user`, through a service account with domain-wide delegation."""

    def __init__(self, key_file, user, scope):
        self.key_file, self.user, self.scope = key_file, user, scope
        self.local = threading.local()

    def session(self):  # requests sessions are not thread-safe: one per thread
        if not hasattr(self.local, "session"):
            creds = service_account.Credentials.from_service_account_file(
                self.key_file, scopes=[self.scope], subject=self.user)
            self.local.session = AuthorizedSession(creds)
        return self.local.session

    @staticmethod
    def retryable(response):
        if response.status_code == 429 or response.status_code >= 500:
            return True
        return response.status_code == 403 and "ratelimitexceeded" in response.text.lower()

    def request(self, method, url, ok=(), **kwargs):
        for attempt in range(RETRIES):
            last = attempt == RETRIES - 1
            try:
                response = self.session().request(method, url, timeout=300, **kwargs)
            except NETWORK_ERRORS:
                if last:
                    raise
            else:
                if response.ok or response.status_code in ok:
                    return response
                if last or not self.retryable(response):
                    raise TakeoutError(
                        f"{method} {url.split('?')[0]} as {self.user}: "
                        f"HTTP {response.status_code} {response.text[:300]}")
            time.sleep(min(60, 2 ** attempt) + random.random())

    def get(self, url, **params):
        return self.request("GET", url, params=params).json()


# ---------- Drive ----------

class Drive:
    def __init__(self, api, root_id, min_free_gb):
        self.api, self.root_id = api, root_id
        self.min_free = int(min_free_gb * 1024 ** 3)

    def check(self):
        info = self.api.get(f"{DRIVE}/files/{self.root_id}", supportsAllDrives="true",
                            fields="name,mimeType,trashed,capabilities(canAddChildren)")
        if (info["mimeType"] != "application/vnd.google-apps.folder" or info.get("trashed")
                or not info["capabilities"]["canAddChildren"]):
            raise TakeoutError(f"Drive folder {self.root_id} is not a folder {self.api.user} can add files to")
        return info["name"]

    def children(self, parent):
        files, token = {}, None
        while True:
            params = {"q": f"'{parent}' in parents and trashed = false", "pageSize": 1000,
                      "fields": "nextPageToken,files(id,name,mimeType,appProperties)",
                      "supportsAllDrives": "true", "includeItemsFromAllDrives": "true"}
            if token:
                params["pageToken"] = token
            page = self.api.get(f"{DRIVE}/files", **params)
            for item in page.get("files", []):
                files.setdefault(item["name"], item)
            token = page.get("nextPageToken")
            if not token:
                return files

    def subfolder(self, name):
        kind = "application/vnd.google-apps.folder"
        found = self.children(self.root_id).get(name)
        if found and found["mimeType"] == kind:
            return found["id"]
        body = {"name": name, "mimeType": kind, "parents": [self.root_id]}
        return self.api.request("POST", f"{DRIVE}/files", json=body,
                                params={"fields": "id", "supportsAllDrives": "true"}).json()["id"]

    def check_space(self, size):
        quota = self.api.get(f"{DRIVE}/about", fields="storageQuota")["storageQuota"]
        if "limit" not in quota:  # unlimited or not reported
            return
        free = int(quota["limit"]) - int(quota["usage"])
        if free - size < self.min_free:
            raise TakeoutError(f"not enough Drive space: {free / 1024 ** 3:.1f} GB free, file is "
                               f"{size / 1024 ** 3:.1f} GB, {self.min_free / 1024 ** 3:.0f} GB must stay free")

    def put(self, path, name, parent, existing, props):
        """Create or replace a file, and drop the replaced copy only once the new one is verified."""
        size = path.stat().st_size
        self.check_space(size)
        body = {"appProperties": props}
        if existing:
            method, url = "PATCH", f"{UPLOAD}/{existing['id']}"
        else:
            method, url = "POST", UPLOAD
            body.update(name=name, parents=[parent])
        start = self.api.request(
            method, url, json=body,
            params={"uploadType": "resumable", "supportsAllDrives": "true",
                    "fields": "id,md5Checksum,headRevisionId"},
            headers={"X-Upload-Content-Type": "application/zip", "X-Upload-Content-Length": str(size)})
        done = self.send(start.headers["Location"], path, size)

        with open(path, "rb") as handle:
            local_md5 = hashlib.file_digest(handle, "md5").hexdigest()
        if done.get("md5Checksum") != local_md5:
            # The recorded fingerprint must not make the next run skip a bad file.
            self.api.request("PATCH", f"{DRIVE}/files/{done['id']}", json={"appProperties": {"fingerprint": None}},
                             params={"supportsAllDrives": "true"})
            raise TakeoutError(f"{name}: checksum mismatch after upload")
        if existing:
            self.drop_old_revisions(done["id"], done["headRevisionId"])

    def send(self, url, path, size):
        offset, failures = 0, 0
        with open(path, "rb") as handle:
            while True:
                handle.seek(offset)
                data = handle.read(CHUNK)
                headers = {"Content-Range": f"bytes {offset}-{offset + len(data) - 1}/{size}"}
                try:
                    response = self.api.session().request("PUT", url, data=data, headers=headers, timeout=600)
                    if response.status_code >= 500 or response.status_code == 429:
                        raise requests.ConnectionError(f"HTTP {response.status_code}")
                except NETWORK_ERRORS as error:
                    failures += 1
                    if failures >= RETRIES:
                        raise TakeoutError(f"upload of {path.name} kept failing: {error}") from error
                    time.sleep(min(60, 2 ** failures) + random.random())
                    # Ask Drive how much it already has.
                    response = self.api.request("PUT", url, ok=(308,), headers={"Content-Range": f"bytes */{size}"})
                else:
                    failures = 0
                if response.status_code in (200, 201):
                    return response.json()
                if response.status_code != 308:
                    raise TakeoutError(f"upload of {path.name}: HTTP {response.status_code} {response.text[:300]}")
                received = response.headers.get("Range")
                offset = int(received.rsplit("-", 1)[1]) + 1 if received else 0

    def drop_old_revisions(self, file_id, head):
        # Drive keeps replaced versions for 30 days and counts them against storage.
        try:
            revisions = self.api.get(f"{DRIVE}/files/{file_id}/revisions", fields="revisions(id)", pageSize=1000)
            for revision in revisions.get("revisions", []):
                if revision["id"] != head:
                    self.api.request("DELETE", f"{DRIVE}/files/{file_id}/revisions/{revision['id']}", ok=(404,))
        except TakeoutError as error:
            log(f"  WARNING: old version not removed, Drive drops it after 30 days: {error}")


# ---------- Gmail ----------

def message_ids(gmail, start, end, spam_trash):
    ids, token = set(), None
    while True:
        params = {"q": f"after:{int(start.timestamp()) - 1} before:{int(end.timestamp())}",
                  "maxResults": 500, "includeSpamTrash": str(spam_trash).lower()}
        if token:
            params["pageToken"] = token
        page = gmail.get(f"{GMAIL}/messages", **params)
        ids.update(m["id"] for m in page.get("messages", []))
        token = page.get("nextPageToken")
        if not token:
            return ids


def download(gmail, message_id, folder):
    response = gmail.request("GET", f"{GMAIL}/messages/{message_id}", ok=(404,),
                             params={"format": "raw", "fields": "raw,labelIds,internalDate"})
    if response.status_code == 404:  # deleted since it was listed
        return
    message = response.json()
    meta = {"labels": message.get("labelIds", []), "date": int(message["internalDate"])}
    (folder / f"{message_id}.json").write_text(json.dumps(meta))
    # The .eml appears last and in one step, so its presence means the message is complete.
    partial = folder / f"{message_id}.part"
    partial.write_bytes(base64.urlsafe_b64decode(message["raw"] + "=="))
    partial.replace(folder / f"{message_id}.eml")


def label_names(gmail):
    return {l["id"]: l["name"] for l in gmail.get(f"{GMAIL}/labels").get("labels", [])}


def fingerprint(parts):
    return hashlib.sha256("\n".join(parts).encode()).hexdigest()


# ---------- One account ----------

def month_starts(since, now):
    """Months from `since` to now, newest first."""
    year, month = map(int, since.split("-"))
    months = []
    while (year, month) <= (now.year, now.month):
        months.append(datetime(year, month, 1, tzinfo=IST))
        year, month = (year + 1, 1) if month == 12 else (year, month + 1)
    return months[::-1]


def next_month(start):
    return (start + timedelta(days=32)).replace(day=1)


def build_month_zip(target, folder, ids, labels):
    index = io.StringIO()
    rows = csv.writer(index)
    rows.writerow(["file", "date", "from", "to", "subject", "labels"])
    parser = BytesHeaderParser(policy=policy.compat32)
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as archive:
        for message_id in ids:
            path = folder / f"{message_id}.eml"
            meta = json.loads((folder / f"{message_id}.json").read_text())
            date = datetime.fromtimestamp(meta["date"] / 1000, IST)
            with open(path, "rb") as handle:
                headers = parser.parse(handle)
            rows.writerow([path.name, f"{date:%Y-%m-%d %H:%M:%S}",
                           *(decode_header_text(headers[h]) for h in ("From", "To", "Subject")),
                           "; ".join(labels.get(l, l) for l in meta["labels"])])
            archive.write(path, path.name)
        archive.writestr("index.csv", "\ufeff" + index.getvalue())  # BOM so Excel reads UTF-8


def decode_header_text(value):
    if value is None:
        return ""
    try:
        text = str(make_header(decode_header(value)))
    except (LookupError, UnicodeError, ValueError):
        text = str(value)
    text = " ".join(text.split())
    # A mail subject must not run as a formula when the CSV is opened in Excel.
    return "'" + text if text[:1] in ("=", "+", "-", "@") else text


def save_settings(gmail, drive, folder_id, existing, work):
    data = {
        "Vacation Responder.json": gmail.get(f"{GMAIL}/settings/vacation"),
        "Forwarding Addresses.json": gmail.get(f"{GMAIL}/settings/forwardingAddresses"),
        "Signatures.json": gmail.get(f"{GMAIL}/settings/sendAs"),
        "Filters.json": gmail.get(f"{GMAIL}/settings/filters"),
        "Labels.json": gmail.get(f"{GMAIL}/labels"),
    }
    texts = {name: json.dumps(value, indent=2, ensure_ascii=False, sort_keys=True) for name, value in data.items()}
    mark = fingerprint(texts[name] for name in sorted(texts))
    if existing and existing.get("appProperties", {}).get("fingerprint") == mark:
        log("  settings: no change")
        return
    path = work / "settings.zip"
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, text in texts.items():
            archive.writestr(name, text)
    drive.put(path, "settings.zip", folder_id, existing, {"fingerprint": mark})
    path.unlink()
    log("  settings: saved")


def save_month(gmail, drive, folder_id, existing, work, start, account, labels, now):
    month = f"{start:%Y-%m}"
    end = next_month(start)
    closed = now >= end + timedelta(days=CLOSE_AFTER_DAYS)
    folder = work / month
    folder.mkdir(exist_ok=True)

    wanted = message_ids(gmail, start, end, account["include_spam_trash"])
    new = sorted(i for i in wanted if not (folder / f"{i}.eml").exists())
    with ThreadPoolExecutor(WORKERS) as pool:
        try:
            for _ in pool.map(lambda i: download(gmail, i, folder), new):
                pass
        except BaseException:
            pool.shutdown(cancel_futures=True)  # do not work through the rest of the list first
            raise

    # Everything on disk goes in, so a mail deleted from Gmail later stays in the backup.
    ids = sorted(p.stem for p in folder.glob("*.eml"))
    mark = fingerprint(ids)
    props = (existing or {}).get("appProperties", {})
    state = {"fingerprint": mark, "closed": str(closed).lower()}
    if not ids and not existing:
        log(f"  {month}: no mails")
    elif props.get("fingerprint") == mark and props.get("closed") == state["closed"]:
        log(f"  {month}: no change ({len(ids)} mails)")
    else:
        path = work / f"mail-{month}.zip"
        try:
            build_month_zip(path, folder, ids, labels)
            drive.put(path, path.name, folder_id, existing, state)
            log(f"  {month}: saved {len(ids)} mails, {len(new)} downloaded, {path.stat().st_size / 1024 ** 2:.1f} MB")
        finally:
            path.unlink(missing_ok=True)
    if closed:
        shutil.rmtree(folder)


def back_up(account, key_file, drive, data_dir, now):
    gmail = Google(key_file, account["email"], GMAIL_SCOPE)
    work = data_dir / account["email"]
    work.mkdir(parents=True, exist_ok=True)
    folder_id = drive.subfolder(account["email"])
    files = drive.children(folder_id)
    save_settings(gmail, drive, folder_id, files.get("settings.zip"), work)
    labels = label_names(gmail)
    for start in month_starts(account["since"], now):
        existing = files.get(f"mail-{start:%Y-%m}.zip")
        if existing and existing.get("appProperties", {}).get("closed") == "true":
            continue
        save_month(gmail, drive, folder_id, existing, work, start, account, labels, now)


# ---------- Config and main ----------

def load_config(path):
    try:
        config = json.loads(Path(path).read_text())
        drive = {"min_free_gb": 50, **config["drive"]}
        accounts = [{"include_spam_trash": False, "enabled": True, **config.get("defaults", {}), **a}
                    for a in config["accounts"]]
        for key in ("owner", "folder_id"):
            if not drive.get(key):
                raise TakeoutError(f"{path}: drive.{key} is missing")
        for account in accounts:
            if not re.fullmatch(r"[\w.+-]+@[\w-]+(\.[\w-]+)+", account["email"]):
                raise TakeoutError(f"{path}: bad email {account['email']!r}")
            if not re.fullmatch(r"\d{4}-(0[1-9]|1[0-2])", account.get("since", "")):
                raise TakeoutError(f"{path}: {account['email']} needs since as \"YYYY-MM\"")
            account["email"] = account["email"].lower()
    except FileNotFoundError:
        raise TakeoutError(f"{path} not found; copy accounts.example.json there and fill it in") from None
    except (KeyError, ValueError) as error:
        raise TakeoutError(f"{path} is not valid: {error!r}") from error
    return drive, accounts


def main():
    parser = argparse.ArgumentParser(description="Back up Gmail mailboxes to a Drive folder.")
    parser.add_argument("--check", action="store_true", help="test access and count mails; saves nothing")
    parser.add_argument("--account", action="append", metavar="EMAIL", help="only this account (repeatable)")
    args = parser.parse_args()

    config_dir = Path(os.environ.get("CONFIG_DIR", "/config"))
    key_file = str(config_dir / "service-account.json")
    now = datetime.now(IST)
    try:
        drive_config, accounts = load_config(config_dir / "accounts.json")
        if not os.path.isfile(key_file):
            raise TakeoutError(f"{key_file} not found; see docs/gmail-takeout.md")
        accounts = [a for a in accounts if a["enabled"]]
        if args.account:
            chosen = {e.lower() for e in args.account}
            unknown = chosen - {a["email"] for a in accounts}
            if unknown:
                raise TakeoutError(f"not in accounts.json, or disabled: {', '.join(sorted(unknown))}")
            accounts = [a for a in accounts if a["email"] in chosen]
        drive = Drive(Google(key_file, drive_config["owner"], DRIVE_SCOPE),
                      drive_config["folder_id"], drive_config["min_free_gb"])
        log(f"Drive folder: {drive.check()}")
    except Exception as error:
        log(f"ERROR: {error}")
        return 1

    failed = []
    for account in accounts:
        log(account["email"])
        try:
            if args.check:
                gmail = Google(key_file, account["email"], GMAIL_SCOPE)
                for start in month_starts(account["since"], now):
                    count = len(message_ids(gmail, start, next_month(start), account["include_spam_trash"]))
                    log(f"  {start:%Y-%m}: {count} mails")
            else:
                back_up(account, key_file, drive, Path(os.environ.get("DATA_DIR", "/data")), now)
        except Exception as error:  # one bad account must not stop the others
            log(f"  ERROR: {error}")
            failed.append(account["email"])

    if failed:
        log(f"FAILED: {', '.join(failed)}")
        return 1
    log("ALL ACCOUNTS DONE")
    return 0


if __name__ == "__main__":
    sys.exit(main())
