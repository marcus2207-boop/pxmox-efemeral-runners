# Proxmox Ephemeral GitHub Actions Runners

## Purpose

This repository contains the shared runner platform extracted from
`ai-tenders/scripts/gha-runners/`. The goal is one reusable mechanism for
multiple repositories, with repository-specific behavior supplied by profile
configuration.

## Model

The platform stays intentionally simple:

1. a systemd timer starts a poller for one profile
2. the poller checks the GitHub queue for that profile's target repository
3. free capacity triggers LXC clone-and-start from one Proxmox template
4. the LXC registers a single ephemeral GitHub Actions runner
5. a watcher copies logs, removes stale registration if needed, and destroys the
   LXC

Run multiple repositories by running multiple profile instances of the same
systemd units.

GitHub access is intended to be organization-level in v1:

- organization self-hosted runners
- organization runner groups
- repository access restricted per runner group
- profile-level labels used for routing jobs to the correct repository-specific
  capacity

## Profile configuration

Create one profile env file per repository:

```bash
install -d -m 0700 /etc/pxmox-ephemeral-runners
cp scripts/gha-runners/profile.env.example /etc/pxmox-ephemeral-runners/user-service.env
scripts/gha-runners/validate-profile.sh --config /etc/pxmox-ephemeral-runners/user-service.env
```

Important profile fields:

- `GITHUB_OWNER` and `GITHUB_REPO`: target repository
- `GITHUB_LABELS`: labels installed on the ephemeral runner
- `JOB_TARGET_LABEL`: label the poller looks for in queued jobs
- `RUNNER_NAME_PREFIX`: unique prefix for LXC names and state files
- `STATE_DIR`, `LOG_DIR`, `LOCK_FILE`: unique per profile to avoid collisions
- `LAST_POLL_EPOCH_FILE`: profile-local poll cadence state
- `WATCHER_LOG_FILE`: profile-local watcher log

Use distinct values for `RUNNER_NAME_PREFIX`, `STATE_DIR`, `LOG_DIR`, and
`LOCK_FILE` for every profile instance.

## Token and host secrets

Store host-side secrets outside the repository:

```bash
install -d -m 0700 /root/.config/pxmox-ephemeral-runners
install -m 0600 /dev/null /root/.config/pxmox-ephemeral-runners/github-token
```

Optional Docker registry auth can live in:

```bash
/root/.config/pxmox-ephemeral-runners/docker/config.json
```

## Host installation

Install the shared host-side structure from the repository checkout:

```bash
cd /opt/pxmox-efemeral-runners
scripts/gha-runners/install-host.sh
systemctl daemon-reload
```

## Systemd installation

Install generic instance units:

```bash
cp scripts/gha-runners/systemd/pxmox-ephemeral-runners@.service /etc/systemd/system/
cp scripts/gha-runners/systemd/pxmox-ephemeral-runners@.timer /etc/systemd/system/
systemctl daemon-reload
```

Enable one repository profile:

```bash
systemctl enable --now pxmox-ephemeral-runners@user-service.timer
```

Enable another repository profile with the same code:

```bash
systemctl enable --now pxmox-ephemeral-runners@ai-tenders.timer
```

The timer acts as a short heartbeat. Effective poll cadence is enforced inside
`poll-and-spawn.sh` via `POLL_INTERVAL_SECONDS`, so systemd and profile config
cannot drift into different effective schedules.

## Template lifecycle

Build the base runner template from the repository checkout copied to the
Proxmox host:

```bash
cd /opt/pxmox-efemeral-runners
scripts/gha-runners/build-template.sh --template-id 9001
```

The template still assumes:

- unprivileged LXC
- `nesting=1`
- Docker inside the LXC
- no GitHub token inside the template
- no repo checkout inside the template
- no persistent workspace inside the template

`PROXMOX_FULL_CLONE` is a profile-level fallback only. Use linked clone by
default whenever the template storage supports clone semantics. Use full clone
only for storage backends that cannot satisfy linked clone requirements.

## Drift audit

Host runtime must remain auditable. Standard drift audit:

```bash
cd /opt/pxmox-efemeral-runners
git status --short
sha256sum scripts/gha-runners/*.sh scripts/gha-runners/lib/common.sh
systemctl status pxmox-ephemeral-runners@<profile>.timer --no-pager
systemctl status pxmox-ephemeral-runners@<profile>.service --no-pager
```

Any host-only edits outside Git should be treated as drift and reconciled back
into this repository instead of accumulating ad hoc `.bak` files or manual
patches.

## Current limitation

This extraction already removes the project hard-coding, but one poller
instance still targets exactly one repository profile at a time. Multi-project
operation is achieved by running multiple profile instances, not by one poller
aggregating multiple repositories in a single process.
