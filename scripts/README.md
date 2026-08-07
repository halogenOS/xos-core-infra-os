# Scripts

Both scripts are packaged as flake apps, so their dependencies come with
them — nothing needs installing on the machine that runs them:

```sh
nix run .#setup-dns -- <args>
nix run .#migrate-imap -- <args>
```

(Use `path:.` instead of `.` to include uncommitted changes.)

## setup-dns

Generates, checks, and applies DNS records for the mail setup (Stalwart +
SSO). `scripts/dns.toml` is a template: copy it somewhere untracked, fill
in the real domains and addresses, and pass it with `--config <path>` —
the filled-in file stays out of the repo. Secrets come from the
environment (or optional `.env` / `.env.local` files, gitignored).

```sh
# Print all required records
nix run .#setup-dns -- print --domain all

# Check which ones resolve correctly
nix run .#setup-dns -- check --domain all

# Apply via Cloudflare + set Hetzner PTR — always dry-run first
nix run .#setup-dns -- apply --domain all --dry-run
nix run .#setup-dns -- apply --domain all
```

Environment:

| Variable | Purpose |
|---|---|
| `CF_API_TOKEN` | Cloudflare, zone edit — required for apply |
| `HCLOUD_TOKEN` | Hetzner Cloud — enables PTR handling |
| `STALWART_URL` | Stalwart API for DKIM fetch (`http://127.0.0.1:8443` over an SSH tunnel bypasses the OIDC proxy) |
| `STALWART_ADMIN_PASSWORD` | fallback-admin credential for that fetch |

Useful selectors: `--infra-only` (reachability records only), `--dkim-only`
(just the DKIM TXTs), `--no-mta-sts` (everything except the `_mta-sts` TXT —
use during a cutover; publish that record only once the new server has been
quiet for a few days, senders cache the policy for its max_age).

With `STALWART_URL` set, DKIM records are fetched from the live server —
without it, apply silently falls back to a record set WITHOUT DKIM, so give
it the URL whenever the server exists.

## migrate-imap

Migrates mailboxes from another IMAP server (and, with `--dav`, calendars
and contacts from a CalDAV/CardDAV source) using imapsync / vdirsyncer.

```sh
SRC_HOST=<old server> DST_HOST=<new server> \
  nix run .#migrate-imap -- accounts.toml --dry-run
```

Accounts file — passwords are prompted (hidden) on first run and written
back, so re-runs for delta syncs prompt for nothing:

```toml
[[account]]
user = "info@example.com"

[[account]]
user = "old@example.com"
dest = "new@example.com"   # optional, defaults to user
```

The destination password is an app password from the mail self-service
page, never the account's SSO password. The file ends up holding plaintext
credentials for both ends: keep it out of the repo, delete it when done.

`SRC_TLS_NOVERIFY=1` relaxes certificate verification on the source side
only — for pulling from a server addressed by bare IP, whose certificate
cannot match. Spam/junk/trash folders are excluded; `--automap` matches
folder names; `--syncinternaldates` preserves message timestamps. Re-run
until a pass copies zero messages.
