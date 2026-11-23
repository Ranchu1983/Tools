# ssh_lock — hold a Linux PC so only chosen SSH keys can log in

`ssh_lock.sh` puts a PC into "SSH lock": sshd refuses every **new** login
(passwords included) except the keys you allow, and shows a banner with the
reason and expiry. Generic version of
`polaris_automated_testing/scripts/rig_lock.sh` + `amon-gui-testing-framework/ssh_hold.py`.

- Sessions already open stay open. The local console is never locked.
- The lock lives in `/run/ssh-lock/` → a reboot clears it.
- It releases itself at its expiry, even if whoever took it disappears.

## Quick start

1. Copy the script to the target PC and install once (needs root):
   ```bash
   scp ssh_lock.sh mypc:/tmp/
   ssh -t mypc 'sudo bash /tmp/ssh_lock.sh install $USER'
   ```
   Keep that session open and check a fresh `ssh mypc` still works.
2. Lock it for 60 minutes from your PC (your agent's keys stay allowed):
   ```bash
   ssh-add -L                      # must list the key you log in with
   ./ssh_lock.sh remote mypc on 60 "nightly test run"
   ```
3. Release:
   ```bash
   ./ssh_lock.sh remote mypc off
   ```

## Commands

| Command | Runs on | What it does |
|---|---|---|
| `sudo ./ssh_lock.sh install [user]` | target | one-time setup for `user` (default `$SUDO_USER`) |
| `sudo ./ssh_lock.sh uninstall` | target | removes all installed files, reloads sshd |
| `./ssh_lock.sh on [min] [reason] [extra keys]` | target | lock now (default 120 min); allowed = agent keys + extra keys |
| `./ssh_lock.sh off` | target | release (safe to run when not locked) |
| `./ssh_lock.sh status` | target | `installed=`, `held=`, `expires=`, `passwords=` |
| `./ssh_lock.sh remote h1,h2 on\|off\|status [min] [reason]` | controller | pipes the script to each host over `ssh -A` |
| `./ssh_lock.sh hold h1,h2 -- <cmd...>` | controller | lock for as long as `<cmd>` runs, then release |

Exit code 0 = success. Output ends in `SSH_LOCK_OK` or `SSH_LOCK_FAILED: <reason>`
so other scripts can parse it.

### Controller environment variables

| Variable | Default | Used by |
|---|---|---|
| `SSH_LOCK_USER` | ssh config / current user | `remote`, `hold` |
| `SSH_LOCK_LEASE` | `30` (minutes) | `hold` |
| `SSH_LOCK_REASON` | `a run by user@host` | `remote on`, `hold` |
| `SSH_LOCK_EXTRA_KEYS` | none | file of break-glass `authorized_keys` lines |

## `hold`: lock for the length of a job

```bash
SSH_LOCK_EXTRA_KEYS=~/break_glass_keys \
  ./ssh_lock.sh hold cart,cockpit -- python run_tests.py
```

- Takes a short lease (`SSH_LOCK_LEASE`, 30 min) and renews every lease/3 (10 min).
- Releases on exit, Ctrl-C or kill. If the controller dies hard, the lock
  lapses within one lease.
- A renewal also re-takes a lock a reboot cleared.
- A host that fails to lock gives a warning; the command still runs.
- Exit code = the command's exit code.

## What `install` puts on the target

| File | Content |
|---|---|
| `/etc/ssh/sshd_config.d/99-ssh-lock.conf` | `Include /run/ssh-lock/*.conf` (does nothing while empty) |
| `/etc/tmpfiles.d/ssh-lock.conf` | creates `/run/ssh-lock` owned by `user` at every boot |
| `/etc/sudoers.d/ssh-lock` | `user` may run `sshd -t`, `sshd -T` and `systemctl reload ssh/sshd` with no password |

`install` runs `visudo -c` and `sshd -t` before it reloads anything.

## What `on` writes (in `/run/ssh-lock/`)

- `lock.conf`: `AuthorizedKeysFile`, `PasswordAuthentication no`,
  `KbdInteractiveAuthentication no`, `Banner`
- `authorized_keys`: agent keys + extra keys
- `banner`: reason + expiry text
- `expiry.pid`: detached timer that removes the lock at expiry

After each lock, the script reads sshd's effective config (`sshd -T`). If
`AuthorizedKeysFile` is not the lock's file, or passwords are still on, it
**removes the lock** and reports `SSH_LOCK_FAILED`: a lock never stays
half-working. All writes are atomic and checked. Control characters in the
reason become spaces.

## Requirements

- systemd, OpenSSH ≥ 8.2 with `Include /etc/ssh/sshd_config.d/*.conf` at the
  top of `/etc/ssh/sshd_config` (default on Ubuntu 20.04+/Debian 11+)
- `sudo`, `ssh-add`, an SSH agent holding your key
- Service named `ssh` (Debian/Ubuntu) or `sshd` (RHEL/Fedora); both are tried

## Gotchas

- **Only the install user can log in while locked.** The lock's
  `authorized_keys` file is owned by that user, so sshd's StrictModes refuses
  it for any other account.
- **No agent = refused.** `on` fails if `ssh-add -L` is empty, so you cannot
  lock yourself out. A shell without a forwarded agent (e.g. tmux started over
  plain `ssh`) cannot take a lock.
- **Your agent key must already be accepted by the target**, or you lock
  yourself out until expiry.
- **sshd keeps the first value it reads.** A drop-in sorting before
  `99-ssh-lock.conf` that sets `PasswordAuthentication` or `AuthorizedKeysFile`
  beats the lock; `on` detects this and refuses to lock. `Match` blocks are not
  checked (`sshd -T` without `-C` ignores them).
- **Upgraded from an earlier install?** Re-run `sudo ./ssh_lock.sh install` to
  get the `sshd -T` sudoers rule.
- **Break-glass keys get in while locked even if not in the user's normal
  `authorized_keys`.** That access ends when the lock is released.

## Locked out — recovery, in order

1. Local console (never locked).
2. Wait for the expiry.
3. Reboot (clears `/run/ssh-lock`).

## Tested

Ubuntu 24.04 container (systemctl shimmed): install → lock → agent key allowed,
other key refused with banner → extra key allowed → off → `remote status` →
`hold` (locked during command, released after) → expiry after 1 min → uninstall.
