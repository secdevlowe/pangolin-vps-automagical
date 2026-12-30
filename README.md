# Pangolin VPS Deploy

A Bash automation toolkit for deploying and maintaining Pangolin Community Edition on a Linux VPS using Pangolin's **official installer**. Supports Basic and Pangolin+ (CrowdSec) profiles, version-aware updates, backups, restore, and shell tests.

> This project deliberately wraps the official interactive installer. It does not maintain a forked Pangolin Compose stack or assume undocumented installer environment variables. The installer prompts for edition, domains, email, tunneling, SMTP, and optional CrowdSec. Review each prompt before accepting it.

## Target Environment

- Cheap & Tiny VPS running Linux server with root access and public IP address. Ubuntu 26.02 (2 vCPU, 2 GB RAM, 20 GB SSD, 5 TB Bandwidth, public IPv4/IPv6 adddress, ~$4.80 monthly)
- Domain name and DNS record pointing to your server's IP address for the dashboard. ({0123456}.xyz are cheap and readily avaliable). You'll need to create A (or AAAA for IPv6) records pointing to your VPS IP address - see pangolin docs for help https://docs.pangolin.net/self-host/dns-and-networking#basic-dns-records.
- Email address for Let's Encrypt SSL certificates and admin log i. (email is free lul)
- Open ports on firewall for 80 (TCP), 443 (TCP), 51820 (UDP), and 21820 (UDP for clients). I suggest using ufw - if your VPS provider gives you a firewall within their web-gui for your configuration that as well. 


## Quick start

```bash
git clone https://forgejo.3311972.xyz/secdevlowe/pangolin-vps-birth-n-nurture.git
cd pangolin-vps-birth-n-nurture
cp .env.pangolin.example .env
chmod 600 .env
nano .env
sudo ./scripts/install.sh
```

Select `basic` or `plus` when prompted (or set `PROFILE=basic` / `PROFILE=plus` in `.env`). `plus` passes `--crowdsec` to the official installer. The official installer remains interactive; complete its prompts. For the first deployment, choose Community Edition if that is your intended license tier.

The official installer command is downloaded from `https://static.pangolin.net/get-installer.sh`; the script does not pipe remote content directly into a privileged shell. The downloaded installer is stored under `/var/tmp/pangolin-vps-birth-n-nurture/` and executed after a confirmation.

## Configuration

See `.env.pangolin.example`. Important values:

- `DOMAIN`: base domain (e.g. `0123456.xyz`), used for validation and displayed as a reminder. Enter it in the official installer when prompted.
- `EMAIL`: Let's Encrypt / admin email reminder.
- `PROFILE`: `basic` or `plus`.
- `ENABLE_CROWDSEC`: optional explicit override (`true`/`false`).
- `INSTALL_DIR`: official installer target, normally `/opt/pangolin`.
- `BACKUP_DIR`: local backup destination, defaults to `/opt/pangolin-backups`.

The official installer's prompt interface is not treated as a stable machine API. This project intentionally does not try to inject `DOMAIN`, `EMAIL`, admin credentials, or CrowdSec enrollment keys into undocumented installer variables. Pangolin's first administrator is created through `/auth/initial-setup` using the one-time setup token.

## Commands

```bash
sudo ./scripts/install.sh                 # guided install
sudo ./scripts/update.sh                  # interactive, backup then update
sudo ./scripts/update.sh --yes            # non-interactive confirmation (still uses official image tags already in Compose)
sudo ./scripts/backup.sh                  # consistent full-directory backup
sudo ./scripts/restore.sh                 # choose a backup and restore (destructive)
sudo ./scripts/uninstall.sh               # guarded; does not delete data unless explicitly requested
```

`update.sh` follows Pangolin's documented safe pattern: stop Compose, copy the complete installation directory, pull the image versions already specified by the Compose file, and start the stack. It does **not** silently change image tags to `latest`. To upgrade versions, use Pangolin's documented version-update procedure or update tags in the Compose/config files deliberately before running this script. Pangolin runs migrations at startup; downgrade is not guaranteed safe.

## CrowdSec

The `plus` profile invokes the official installer with `--crowdsec`. CrowdSec Console enrollment is a separate step. After deployment, follow [CrowdSec documentation](https://docs.crowdsec.net/) and the Pangolin CrowdSec guidance. Do not paste enrollment keys into shell history or commit them to Git. `CROWDSEC_ENROLLMENT_KEY` is retained as a secure operator reminder in `.env`, but is not automatically injected into an undocumented installer interface.

## Backups and restore

Backups are taken with the Pangolin Compose stack stopped and include the complete installation directory (configuration, SQLite DB, keys, certificates, Compose file, and any optional data under that directory). A SHA-256 manifest is generated. Backups are stored with restrictive permissions. Restore stops the stack, preserves a pre-restore safety copy, then replaces the installation directory from the selected backup. Restore is destructive and requires confirmation.

For disaster recovery, copy backups off-host and encrypt them. A local backup on the same VPS is not sufficient protection against host loss.

## Security notes

- Keep `.env` out of Git; use `chmod 600 .env`.
- Do not put passwords, API tokens, or CrowdSec enrollment keys on command lines.
- Keep SSH access available while changing firewall rules.
- Required inbound ports commonly include TCP 80/443 and UDP 51820/21820. Verify current Pangolin docs and your VPS firewall.
- Avoid unreviewed image-tag changes. Pangolin migrations can make downgrades impossible.
- Run scripts as root via `sudo`; scripts refuse unsafe paths and unexpected install directories.

## Tests

```bash
./tests/run.sh
```

Tests use Bash and do not contact the network or modify a real Pangolin deployment. Run ShellCheck if installed:

```bash
shellcheck scripts/*.sh tests/*.sh
```

## Official references

- [Pangolin quick install](https://docs.pangolin.net/self-host/quick-install)
- [Pangolin update guide](https://docs.pangolin.net/self-host/how-to-update)
- [Pangolin manual install / layout](https://docs.pangolin.net/self-host/manual/manual-install)
- [CrowdSec documentation](https://docs.crowdsec.net/)
