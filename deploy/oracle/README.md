# Phoenixx OS on an Oracle Always Free VM

Free forever, real disk, no cold starts, and **no code changes** — the app keeps
its SQLite database and its local file storage exactly as they are.

The trade is that you are the sysadmin. This directory automates almost all of
it; what is left is roughly an hour the first time, then a few minutes a month.

| | |
|---|---|
| **Cost** | Nothing. A credit card is required for identity verification and is not charged while you stay on Always Free resources. |
| **You get** | Your subdomain on HTTPS, auto-renewing certificate, service that survives reboots, nightly verified backups. |
| **You own** | OS patches, and getting backups off the box. |

---

## Before you start

Have these ready:

- An Oracle Cloud account (**Always Free** — do not upgrade to Pay As You Go).
- A domain you control DNS for.
- An SSH key pair. If you do not have one: `ssh-keygen -t ed25519`.

---

## 1. Create the instance

Oracle Cloud console → **Compute** → **Instances** → **Create instance**.

**Image:** Canonical **Ubuntu 22.04** or **24.04**. Not Oracle Linux — the
setup script uses `apt` and Ubuntu's firewall layout.

**Shape:** click *Change shape* and pick one of:

| Shape | RAM | Reality |
|---|---|---|
| `VM.Standard.A1.Flex` (Ampere ARM) | up to 24 GB | What you want. Frequently **"out of capacity"** in busy regions — retry over a few days, or pick a quieter region. Oracle can reclaim these if left idle. |
| `VM.Standard.E2.1.Micro` (AMD) | 1 GB | Always available, never reclaimed. Tight but sufficient — the setup script adds swap so the web build does not get OOM-killed. |

Take the AMD micro if Ampere will not provision. The app runs fine on it; only
the build is slow.

**SSH keys:** paste your public key (`~/.ssh/id_ed25519.pub`).

Create it, then note the **public IP** on the instance page.

### Open the ports in the VCN

This is separate from the instance and easy to miss.

Instance page → **Virtual cloud network** → **Security Lists** → the default
list → **Add Ingress Rules**. Add two:

| Source CIDR | Protocol | Destination port |
|---|---|---|
| `0.0.0.0/0` | TCP | `80` |
| `0.0.0.0/0` | TCP | `443` |

> Oracle has **two** firewalls. This one, and iptables rules inside the Ubuntu
> image that reject everything but SSH. `setup.sh` handles the second. If you
> skip this first one, connections hang with no error.

---

## 2. Point the subdomain at it

At your DNS provider, add an **A record**:

```
app.yourdomain.com    A    <the instance public IP>
```

Wait until it resolves before the next step — the certificate depends on it:

```bash
dig +short app.yourdomain.com
```

---

## 3. Run the setup script

SSH in and get the code onto the box:

```bash
ssh ubuntu@<public-ip>
```

Then, if the repository is reachable from the VM:

```bash
git clone <your-repo-url> src && cd src
```

If it is private and you would rather not put credentials on the VM, copy the
checkout up from your machine instead:

```bash
rsync -av --exclude node_modules --exclude dist ./ ubuntu@<public-ip>:~/src/
```

Now run it:

```bash
sudo bash deploy/oracle/setup.sh --domain app.yourdomain.com --email you@yourdomain.com
```

It installs Node 22, nginx, sqlite3 and certbot; creates an unprivileged
`phoenixx` service account; adds swap on a small instance; builds the web app;
generates the JWT secrets; installs the systemd service, the nginx site and the
TLS certificate; opens the instance firewall; seeds the demo workspace; and
enables the nightly backup timer.

Ten to twenty minutes on the micro shape. At the end it prints your URL and
runs a health check.

> **If DNS has not propagated yet**, add `--skip-tls` to get everything up on
> HTTP, then re-run without the flag once `dig` resolves. Re-running is safe:
> it never overwrites your secrets and never re-seeds an existing database.

Sign in with the demo accounts in [`phoenixx-os/README.md`](../../phoenixx-os/README.md).

---

## 4. Point the mobile app at it

The APK does not get hosted anywhere — it is a native binary that talks to your
server. It only needs to know the address.

In `phoenixx-os-mobile/.env`:

```
VITE_API_URL=https://app.yourdomain.com
```

Then rebuild:

```bash
npm --prefix phoenixx-os-mobile run sync
```

`https` is not optional here — Android and iOS release builds refuse cleartext,
so an APK built against `http://` installs and then fails every request.

The API already allows the Capacitor origins (`capacitor://localhost` and
`http://localhost`), so there is no CORS change to make.

### Also set it for CI

[`.github/workflows/mobile.yml`](../../.github/workflows/mobile.yml) builds the
APK and the iOS archive, and it needs the same origin. GitHub → **Settings** →
**Secrets and variables** → **Actions** → **Variables** → **New repository
variable**:

```
VITE_API_URL = https://app.yourdomain.com
```

The workflow has no default and fails immediately without it — on purpose. The
origin is baked into the bundle at build time, so a wrong one produces an APK
that installs, opens, and fails every request with nothing on screen to say why.

> The previously built APK in this repo was compiled against the old Render demo
> and points at nothing. Rebuild before distributing anything.

---

## Day-to-day

```bash
journalctl -u phoenixx-os -f              # follow the logs
sudo systemctl restart phoenixx-os        # restart
sudo bash /opt/phoenixx/deploy/oracle/deploy.sh   # ship new code
sudo phoenixx-backup                      # back up right now
systemctl list-timers phoenixx-backup.timer
```

**Where things live**

| Path | What |
|---|---|
| `/opt/phoenixx` | The code. A deploy replaces this wholesale. |
| `/var/lib/phoenixx/data/phoenixx.db` | The database. |
| `/var/lib/phoenixx/storage` | Generated PDFs and uploaded attachments. |
| `/var/lib/phoenixx/backups` | Nightly snapshots. |
| `/etc/phoenixx/phoenixx.env` | Secrets and configuration. Not in the repo, not touched by a deploy. |

**Changing configuration** — edit `/etc/phoenixx/phoenixx.env`, then
`sudo systemctl restart phoenixx-os`. That is where you put real SMTP or
WhatsApp credentials when you have them, replacing `log`.

**Deploying** — `deploy.sh` snapshots the database, pulls, installs, builds,
and only then restarts. A failed build leaves the running version untouched.

---

## Getting backups off the box

`phoenixx-backup` writes a verified, compressed snapshot nightly and prunes to
14 days. That protects you from a bad migration or a wrong `DELETE`.

**It does not protect you from losing the instance** — and Oracle does reclaim
idle Always Free Ampere instances. Before there is real data in there, push the
backups somewhere else. Oracle's own Object Storage has a 20 GB Always Free
allowance, so this costs nothing:

```bash
sudo apt install rclone
rclone config        # create a remote named `oci`
```

Then add one line to `/etc/phoenixx/phoenixx.env`:

```
BACKUP_RCLONE_REMOTE=oci:phoenixx-backups
```

The nightly job picks it up automatically.

**Restoring:**

```bash
sudo systemctl stop phoenixx-os
sudo gunzip -c /var/lib/phoenixx/backups/phoenixx-<stamp>.db.gz \
  > /var/lib/phoenixx/data/phoenixx.db
sudo chown phoenixx:phoenixx /var/lib/phoenixx/data/phoenixx.db
sudo systemctl start phoenixx-os
```

Do a restore drill once, deliberately, before you need one.

---

## When something is wrong

**The site hangs, no error, no timeout page.**
The VCN ingress rules from step 1 are missing. Check from your machine with
`curl -v http://app.yourdomain.com` — a hang rather than a refusal is the
signature. Verify the instance side is open with `sudo iptables -L INPUT -n --line-numbers`;
the `ACCEPT` rules for 80 and 443 must appear *above* the final `REJECT`.

**certbot failed.**
DNS is not pointing at this VM yet, or port 80 is not reachable. Fix, then:
`sudo certbot --nginx -d app.yourdomain.com --redirect`

**The build was "Killed".**
Out of memory on the micro shape. `free -m` should show ~2 GB of swap; re-run
`setup.sh` if it does not.

**The service will not start.**
`journalctl -u phoenixx-os -n 50`. A start-up refusal naming
`JWT_ACCESS_SECRET` means the environment file is missing or unreadable — check
it is `0640 root:phoenixx`.

**Chat updates arrive late or in bursts.**
Something is buffering the SSE stream. `curl -N https://app.yourdomain.com/api/v1/chat/stream`
should sit open. Confirm the `location = /api/v1/chat/stream` block is present
in `/etc/nginx/sites-available/phoenixx` — certbot rewrites that file and a
hand-edit can lose it.

**502 Bad Gateway.**
nginx is up but the app is not. `systemctl status phoenixx-os`.

---

## What this does not solve

One instance, one SQLite writer, one in-process event bus. That is the correct
shape for this app today and it holds comfortably into the hundreds of users,
but it means a few seconds of downtime on every deploy and no redundancy. The
migration path — and its honest cost — is in
[`phoenixx-os/docs/DEPLOY.md`](../../phoenixx-os/docs/DEPLOY.md) under *Growing
out of this*.
