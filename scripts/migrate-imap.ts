#!/usr/bin/env -S deno run --allow-read --allow-write --allow-env --allow-run --allow-net

import { parse, stringify } from "jsr:@std/toml@^1";

// IMAP migration via imapsync.
//
// Accounts are declared by name only; passwords are asked for once and
// written back into the same file, so a second pass — and there is always a
// second pass, to sweep up mail that arrived during the first — prompts for
// nothing.
//
// The file is written by this tool rather than by hand precisely because
// passwords contain characters a hand-quoted format gets wrong. Escaping is
// the TOML library's job, not this script's.
//
//   [[account]]
//   user = "info@example.com"
//
//   [[account]]
//   user = "old@example.com"
//   dest = "new@example.com"      # optional, defaults to user
//
// Usage:
//   SRC_HOST=imap.old.example DST_HOST=mail.example.com \
//     ./scripts/migrate-imap.ts accounts.toml [--dry-run]
//
// With --dav, the same accounts and credentials migrate calendars and
// contacts instead of mail: vdirsyncer discovers every CalDAV/CardDAV
// collection on the source and mirrors it to the destination. Re-running is
// incremental — sync state lives under .cache/vdirsyncer/.
//
// The DAV endpoints default to https://<host>, but either side can live
// somewhere else than the IMAP host — a private hostname, a subpath:
//
//   SRC_DAV_URL=https://webmail.intranet.example/SOGo/dav/ … --dav
//
// The destination password is an app password from the mail self-service
// page, not the account's own password: IMAP cannot perform an interactive
// OIDC sign-in, which is what app passwords exist for.
//
// This file ends up holding plaintext credentials for both ends. It is
// gitignored; delete it once the migration is done.
//
// Rewriting the file replaces it wholesale, so comments in it are not
// preserved.

interface Account {
  user: string;
  dest?: string;
  sourcePassword?: string;
  destPassword?: string;
}

interface Config {
  account: Account[];
}

// ─── Hidden input ───────────────────────────────────────────────────────────

async function promptHidden(label: string): Promise<string> {
  await Deno.stdout.write(new TextEncoder().encode(`${label}: `));

  if (!Deno.stdin.isTerminal()) {
    throw new Error("Passwords are missing and stdin is not a terminal, so they cannot be asked for.");
  }

  Deno.stdin.setRaw(true);
  const bytes: number[] = [];
  const buffer = new Uint8Array(1);

  try {
    while (true) {
      const read = await Deno.stdin.read(buffer);
      if (read === null) break;
      const byte = buffer[0];

      if (byte === 0x0d || byte === 0x0a) break;                     // enter
      if (byte === 0x03) throw new Error("Interrupted");             // ctrl-c
      if (byte === 0x7f || byte === 0x08) { bytes.pop(); continue; } // backspace
      bytes.push(byte);
    }
  } finally {
    Deno.stdin.setRaw(false);
    await Deno.stdout.write(new TextEncoder().encode("\n"));
  }

  return new TextDecoder().decode(new Uint8Array(bytes));
}

// ─── imapsync ───────────────────────────────────────────────────────────────

async function sync(
  account: Required<Pick<Account, "user" | "dest" | "sourcePassword" | "destPassword">>,
  srcHost: string,
  dstHost: string,
  dryRun: boolean,
): Promise<boolean> {
  // Passwords go in files, not arguments: anything on the box can read a
  // process's argv, and these are live credentials for two servers.
  const dir = await Deno.makeTempDir({ prefix: "migrate-imap-" });
  await Deno.chmod(dir, 0o700);
  const srcFile = `${dir}/src`;
  const dstFile = `${dir}/dst`;

  try {
    await Deno.writeTextFile(srcFile, account.sourcePassword, { mode: 0o600 });
    await Deno.writeTextFile(dstFile, account.destPassword, { mode: 0o600 });

    const command = new Deno.Command("imapsync", {
      args: [
        "--host1", srcHost, "--port1", "993", "--ssl1",
        // For a source addressed by bare IP, whose certificate names a
        // hostname, verification can only fail. Encrypted, unverified —
        // acceptable for a one-time pull from an IP pinned deliberately.
        ...(Deno.env.get("SRC_TLS_NOVERIFY") === "1" ? ["--sslargs1", "SSL_verify_mode=0"] : []),
        "--user1", account.user, "--passfile1", srcFile,
        "--host2", dstHost, "--port2", "993", "--ssl2",
        "--user2", account.dest, "--passfile2", dstFile,
        "--automap", "--syncinternaldates",
        "--exclude", "(?i)spam|junk|trash",
        "--nofoldersizes",
        // No log files: imapsync would write transcripts of mail metadata
        // into LOG_imapsync/ under the current directory. Everything worth
        // seeing is on stdout; a file holding message subjects and addresses
        // must not appear wherever this happens to be run from.
        "--nolog",
        ...(dryRun ? ["--dry"] : []),
      ],
      stdout: "inherit",
      stderr: "inherit",
    });

    const { success } = await command.output();
    return success;
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
}

// ─── vdirsyncer (calendars and contacts) ────────────────────────────────────

async function davSync(
  account: Required<Pick<Account, "user" | "dest" | "sourcePassword" | "destPassword">>,
  srcUrl: string,
  dstUrl: string,
): Promise<boolean> {
  // Same reasoning as the imapsync passfiles: credentials never in argv, and
  // never in the config file either — vdirsyncer fetches them by command.
  const dir = await Deno.makeTempDir({ prefix: "migrate-dav-" });
  await Deno.chmod(dir, 0o700);
  const srcFile = `${dir}/src`;
  const dstFile = `${dir}/dst`;
  const configFile = `${dir}/config`;

  // Persistent, so a re-run syncs deltas instead of comparing every item
  // again. Keyed by account: two accounts must never share pair status.
  const statusDir = `.cache/vdirsyncer/${account.user.replace(/[^A-Za-z0-9@.-]/g, "_")}`;
  await Deno.mkdir(statusDir, { recursive: true });

  // vdirsyncer config values are JSON, which is what JSON.stringify speaks.
  const storage = (name: string, type: string, url: string, user: string, passFile: string) => `
[storage ${name}]
type = ${JSON.stringify(type)}
url = ${JSON.stringify(url)}
username = ${JSON.stringify(user)}
password.fetch = ${JSON.stringify(["command", "cat", passFile])}
`;

  const pair = (name: string, metadata: string[]) => `
[pair ${name}]
a = ${JSON.stringify(`${name}_src`)}
b = ${JSON.stringify(`${name}_dst`)}
collections = ["from a"]
conflict_resolution = "a wins"
metadata = ${JSON.stringify(metadata)}
`;

  try {
    await Deno.writeTextFile(srcFile, account.sourcePassword, { mode: 0o600 });
    await Deno.writeTextFile(dstFile, account.destPassword, { mode: 0o600 });
    await Deno.writeTextFile(
      configFile,
      [
        `[general]\nstatus_path = ${JSON.stringify(statusDir)}\n`,
        pair("cal", ["displayname", "color"]),
        storage("cal_src", "caldav", srcUrl, account.user, srcFile),
        storage("cal_dst", "caldav", dstUrl, account.dest, dstFile),
        pair("card", ["displayname"]),
        storage("card_src", "carddav", srcUrl, account.user, srcFile),
        storage("card_dst", "carddav", dstUrl, account.dest, dstFile),
      ].join(""),
      { mode: 0o600 },
    );

    // Discovery asks per collection whether to create it on the destination;
    // creating it is the entire point, so the answer is always yes.
    for (const args of [["discover"], ["sync"]] as string[][]) {
      const command = new Deno.Command("vdirsyncer", {
        args: ["-c", configFile, ...args],
        stdin: "piped",
        stdout: "inherit",
        stderr: "inherit",
      });
      const child = command.spawn();
      const writer = child.stdin.getWriter();
      await writer.write(new TextEncoder().encode("y\n".repeat(200)));
      await writer.close().catch(() => {});
      const { success } = await child.status;
      if (!success) return false;
    }
    return true;
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
}

// ─── Main ───────────────────────────────────────────────────────────────────

const configPath = Deno.args.find((a) => !a.startsWith("--"));
const dryRun = Deno.args.includes("--dry-run");
const davMode = Deno.args.includes("--dav");

if (davMode && dryRun) {
  // vdirsyncer has no dry run; pretending otherwise would write for real.
  console.error("--dav has no dry run.");
  Deno.exit(1);
}

if (!configPath) {
  console.error("Usage: SRC_HOST=… DST_HOST=… migrate-imap.ts <accounts.toml> [--dry-run | --dav]");
  console.error("");
  console.error("  [[account]]");
  console.error('  user = "info@example.com"');
  console.error('  dest = "other@example.com"   # optional, defaults to user');
  console.error("");
  console.error("Passwords are asked for once and written back into that file.");
  Deno.exit(1);
}

const srcHost = Deno.env.get("SRC_HOST");
const dstHost = Deno.env.get("DST_HOST");
if (!srcHost || !dstHost) {
  // No defaults on purpose: a wrong host here syncs live mailboxes to the
  // wrong server, and a dry run would not catch it.
  console.error("SRC_HOST and DST_HOST are both required.");
  Deno.exit(1);
}

const config = parse(await Deno.readTextFile(configPath)) as unknown as Config;
const accounts = config.account ?? [];

if (accounts.length === 0) {
  console.error(`No [[account]] entries in ${configPath}`);
  Deno.exit(1);
}

for (const account of accounts) {
  if (!account.user) {
    console.error("Every [[account]] needs a user.");
    Deno.exit(1);
  }
  account.dest ??= account.user;
}

const srcDavUrl = Deno.env.get("SRC_DAV_URL") ?? `https://${srcHost}`;
const dstDavUrl = Deno.env.get("DST_DAV_URL") ?? `https://${dstHost}`;

if (davMode) {
  console.log(`Source:      ${srcDavUrl}`);
  console.log(`Destination: ${dstDavUrl}`);
  console.log("DAV mode — migrating calendars and contacts, not mail.");
} else {
  console.log(`Source:      ${srcHost}`);
  console.log(`Destination: ${dstHost}`);
  if (dryRun) console.log("Dry run — imapsync will not write.");
}
console.log("");

// Ask for everything missing up front, before any syncing: being asked for a
// password twenty minutes into a transfer is worse than being asked now.
async function save(): Promise<void> {
  await Deno.writeTextFile(configPath!, stringify({ account: accounts }), { mode: 0o600 });
}

let asked = 0;

try {
  for (const account of accounts) {
    // Saved after each one rather than in a batch at the end, so stopping
    // part-way through twenty passwords keeps the ones already typed.
    if (account.sourcePassword === undefined) {
      account.sourcePassword = await promptHidden(`Source password for ${account.user} (on ${srcHost})`);
      await save();
      asked++;
    }
    if (account.destPassword === undefined) {
      account.destPassword = await promptHidden(`App password for ${account.dest} (on ${dstHost})`);
      await save();
      asked++;
    }
  }
} catch (error) {
  // Raw mode means ctrl-c arrives as a byte rather than a signal, so it is
  // handled here instead of killing the process mid-write.
  if (error instanceof Error && error.message === "Interrupted") {
    console.log(`Stopped. ${asked} password(s) saved to ${configPath} — re-run to carry on.`);
    Deno.exit(130);
  }
  throw error;
}

if (asked > 0) console.log(`\nSaved ${asked} password(s) to ${configPath}\n`);

let succeeded = 0;
let failed = 0;

for (const account of accounts) {
  const label = account.user === account.dest ? account.user : `${account.user} → ${account.dest}`;
  console.log(`━━━ Migrating${davMode ? " DAV" : ""}: ${label} ━━━`);

  const ok = davMode
    ? await davSync(account as Parameters<typeof davSync>[0], srcDavUrl, dstDavUrl)
    : await sync(account as Parameters<typeof sync>[0], srcHost, dstHost, dryRun);
  if (ok) {
    console.log(`OK: ${label}\n`);
    succeeded++;
  } else {
    console.log(`FAIL: ${label}\n`);
    failed++;
  }
}

console.log("━━━ Summary ━━━");
console.log(`  Succeeded: ${succeeded}`);
console.log(`  Failed:    ${failed}`);

if (failed > 0) Deno.exit(1);
