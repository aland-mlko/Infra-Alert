# infra-alert

A single-file Bash script that emails you when a Linux server is running hot.
No agent, no daemon, no database: just cron, `curl` and an SMTP relay.

## What it checks

| Check | How |
|---|---|
| CPU | busy % sampled from `/proc/stat` over a few seconds |
| Load average | 5-min load vs. `cores * THRESHOLD%` |
| RAM | `(MemTotal - MemAvailable) / MemTotal` (page cache not counted) |
| Swap | used % of swap, plus top swap users |
| Disk space | every mounted filesystem, with the biggest directories |
| Inodes | every mounted filesystem, with the directories holding the most files |
| GitLab (optional) | `gitlab-ctl status` and `gitlab-redis-cli ping` on Omnibus installs |

All checks share one `THRESHOLD` (default 70%). Each alert mail includes the
context you would otherwise gather by hand: top processes, `free -h`, recent
OOM kills, largest directories.

## Features

- Alert deduplication: the same alert is not resent within `COOLDOWN_MIN` minutes.
  A changed set of problems is sent immediately.
- `[RESOLVED]` mail once everything is back under the threshold.
- Sends through any SMTP server (STARTTLS, implicit TLS, or plain) using `curl`.
- Lock file prevents overlapping runs.
- Failed sends are logged to syslog and `errors.log` and retried on the next run.

## Requirements

- Linux with `/proc` (any mainstream distro)
- `bash` 4+, `curl`, `awk`, `ps`, `df`, `du` (coreutils/procps)
- `flock` (util-linux) recommended
- Root, if you want the OOM log and GitLab checks

## Install

```bash
git clone https://github.com/aland-mlko/infra-alert.git
cd infra-alert

sudo install -m 750 -o root -g root infra-alert.sh /usr/local/bin/infra-alert.sh
sudo install -m 600 -o root -g root infra-alert.conf.example /etc/infra-alert.conf
sudoedit /etc/infra-alert.conf
```

Verify mail delivery:

```bash
sudo /usr/local/bin/infra-alert.sh --test
```

Schedule it (`/etc/cron.d/infra-alert`):

```
*/5 * * * * root /usr/local/bin/infra-alert.sh >/dev/null 2>&1
```

## Configuration

Set these in `/etc/infra-alert.conf` (or edit the defaults in the script).
The config file path can be changed with the `INFRA_ALERT_CONF` environment variable.

| Variable | Default | Description |
|---|---|---|
| `THRESHOLD` | `70` | Alert at or above this percent |
| `COOLDOWN_MIN` | `50` | Minutes before an identical alert is resent |
| `CPU_SAMPLE_SECONDS` | `5` | CPU sampling window |
| `SMTP_URL` | `smtp://smtp.example.com:587` | `smtp://` or `smtps://` URL |
| `SMTP_STARTTLS` | `true` | Require STARTTLS (use with port 587) |
| `SMTP_USER` / `SMTP_PASS` | empty | Leave empty for unauthenticated relays |
| `SMTP_INSECURE` | `false` | Skip certificate verification (self-signed only) |
| `MAIL_FROM` | required | Envelope and header sender |
| `MAIL_TO` | required | Space-separated recipients |
| `STATE_DIR` | `/var/tmp/infra-alert` | Dedup state and error log |
| `CHECK_GITLAB` | `true` | Run GitLab checks if `gitlab-ctl` exists |
| `DF_EXCLUDES` | tmpfs, overlay, ... | Filesystem types ignored by disk/inode checks |

### Port / TLS cheat sheet

| Setup | `SMTP_URL` | `SMTP_STARTTLS` |
|---|---|---|
| Submission with STARTTLS | `smtp://host:587` | `true` |
| Implicit TLS | `smtps://host:465` | `false` |
| Internal relay, no TLS | `smtp://host:25` | `false` |

## Testing

Force an alert without waiting for real load:

```bash
sudo THRESHOLD=1 COOLDOWN_MIN=0 /usr/local/bin/infra-alert.sh
```

Note that values in `/etc/infra-alert.conf` override environment variables, so
comment out `THRESHOLD` / `COOLDOWN_MIN` there while testing, or point
`INFRA_ALERT_CONF` at a scratch file.

## Security notes

- The config file holds the SMTP password: keep it `chmod 600`, owned by root.
  It is sourced as shell code, so only root should be able to write it.
- Never commit your real `infra-alert.conf`. Add it to `.gitignore`.
- Prefer a dedicated SMTP account with send-only permissions.
- `SMTP_INSECURE=true` disables certificate checks; avoid it where possible.

## Troubleshooting

- **No mail, no errors**: run without redirecting output, or check
  `/var/tmp/infra-alert/errors.log` and `journalctl -t infra-alert`.
- **`MAIL_FROM and MAIL_TO must be set`**: the config file was not found or is empty.
- **Alert repeats every run**: state directory is not writable, or `COOLDOWN_MIN=0`.
- **No OOM or GitLab info**: run as root.

## Contributing

Issues and pull requests are welcome. Please run
[ShellCheck](https://www.shellcheck.net/) (`shellcheck infra-alert.sh`) before
submitting, and keep the script dependency-free. Ideas: Slack/webhook
transports, per-check thresholds, systemd timer unit, service-specific checks.

## License

MIT, see [LICENSE](LICENSE).
