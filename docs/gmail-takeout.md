# Gmail takeout

Copies Gmail mailboxes into the Drive **Takeout** folder every night at 02:37 IST, one subfolder per account:

```
Takeout/
  first.person@example.com/
    settings.zip          filters, signatures, vacation, forwarding, labels
    mail-2026-12.zip      that month's mails as .eml, plus index.csv
  second.person@example.com/
    ...
```

- Google Takeout has no API to start an export, so this reads the mailbox through the Gmail API instead.
- A zip is replaced in place only when something changed. The replaced version is deleted from Drive for good once
  the new upload's checksum matches; otherwise every version would count against storage for 30 days.
- A month is final 3 days after it ends, and is not read again.
- Mails deleted from Gmail stay in the backup if a run already saved them. For the open month this relies on
  `gmail-takeout-data/`; if that folder is lost, the open month is rebuilt from what is still in Gmail.
- A run stops before an upload that would leave less than `min_free_gb` free in Drive.
- If one account fails, the others still run, and the job is marked failed.

## Setup (once)

1. Google Cloud: enable the **Gmail API** and **Google Drive API**, and create a service account with a JSON key.
2. Google Workspace Admin console → Security → API controls → Domain-wide delegation: add the service account's
   client ID with these scopes (a super admin has to do this):
   `https://www.googleapis.com/auth/gmail.readonly,https://www.googleapis.com/auth/drive`
3. On the server, in `gmail-takeout/config/` (git-ignored):
   - `service-account.json`: the key from step 1
   - `accounts.json`: copy of `gmail-takeout/accounts.example.json`, filled in
4. `docker compose build gmail-takeout`
5. `docker compose run --rm gmail-takeout --check` tests access and counts mails; it saves nothing.
6. `docker compose up -d gmail-takeout` does the first run. Then `docker compose restart ofelia` for the schedule.

**The key can read every mailbox in the Workspace domain and all Drive files.** Keep it only on the server, never in git.

## Accounts

Add an entry to `accounts` in `accounts.json`; no rebuild is needed.

| Field | Meaning |
|---|---|
| `email` | Mailbox to copy. It must be in the Workspace domain; a personal @gmail.com account will not work. |
| `since` | First month to copy, `"YYYY-MM"`. An earlier month fetches older mail: check Drive space first. |
| `include_spam_trash` | Also copy Spam and Trash. Default `false`. |
| `enabled` | `false` pauses the account; its files stay. |

`drive.owner` is the user whose Drive holds the folder, and whose storage is used.

One account only: `docker compose run --rm gmail-takeout --account first.person@example.com`

Logs: `docker logs gmail-takeout`
