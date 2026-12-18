# container-backup

A container that keeps a versioned copy of another container's folders, out of
that container's reach.

The copy is for traceability: what was copied once can no longer be changed.
The watched container can still write anything in its folders now; it cannot
change what was already recorded.

Built first for [agent](https://github.com/Adsdworld/agent), usable for any
container whose folders it can mount.

## Contract

- It mounts the folder to copy read-only at `SOURCE_FOLDER`, and `/data`
  read-write. The watched container never mounts `/data`.
- It pulls: it receives nothing from the watched container.
- It has no network unless `BACKUP_REMOTE_URL` is set. Without it, run it with
  `network_mode: none`.
- What it copies is data, never instructions: nothing from `SOURCE_FOLDER` is
  run, and the `.gitignore` and `.gitattributes` found there are not honoured,
  so nothing can be hidden from the copy or changed on the way in.
- It records everything it finds, secrets included: nothing is excluded,
  filtered or rewritten, so the history can explain an incident afterwards.

## Run

```yaml
services:
  backup:
    image: ghcr.io/adsdworld/container-backup:latest
    network_mode: none
    cap_drop: [ALL]
    cap_add: [DAC_READ_SEARCH]
    environment:
      BACKUP_INTERVAL: "300"
    volumes:
      - ./backup/data:/data
      - ./agent:/source/agent:ro
      - ./firewall/config:/source/firewall:ro
```

| Variable | Default | Description |
|---|---|---|
| `BACKUP_INTERVAL` | `300` | Seconds between the starts of two copies. |
| `SOURCE_FOLDER` | `/source` | The folder whose content is copied, to the root of the history. |
| `BACKUP_SOURCES` | | Several folders, as `folder=/path` separated by spaces, used instead of `SOURCE_FOLDER`. |

An invalid `BACKUP_INTERVAL` stops the container.

## Several folders

```
BACKUP_SOURCES=agent/data=/agent/data browser=/browser
```

Each path is copied into its folder of `/data`, and one commit holds them all. The folders cannot overlap. The same
variable restores each folder into its path. Without it, `SOURCE_FOLDER` is copied to the root.

## Health check

`backup-health` prints `Ok` when `SOURCE_FOLDER` can be read and `/data` can
be written, and the reason otherwise. The image declares it: ready at the
first `Ok`, not ready at the first failure.

```dockerfile
HEALTHCHECK --interval=10s --timeout=5s --start-period=10s --start-interval=1s --retries=1 \
    CMD backup-health | grep -qx Ok
```

It is a command, not an HTTP endpoint: the container has no network.

## What it does

Every `BACKUP_INTERVAL` seconds:

1. It copies the content of `SOURCE_FOLDER` into `/data`, without the `.git` folders
   it finds there. Symbolic links are copied as links, never followed.
2. It commits `/data` when something changed, with the date and time as the
   message.

```
/source/                /data/
├── file1               ├── .git/
└── dossier1/           ├── file1
    └── repo/.git/      └── dossier1/
                            └── repo/
```

```bash
git -C backup/data log --stat
git -C backup/data show 'HEAD@{yesterday}:agent/data/CLAUDE.md'
```

A file changed and changed back between two copies leaves no trace: the
shorter `BACKUP_INTERVAL`, the smaller this window.

## Instances and the remote

One instance owns one branch of the history: `BACKUP_BRANCH`, or
`BACKUP_INSTANCE` when it is not set, or `main`. Several instances can share
one remote repository because each one writes its own branch only, so their
histories never diverge. The instance name starts each commit message.

With `BACKUP_REMOTE_URL` (`https://`), each copy is followed by a push of the
branch, never forced. An unreachable remote, or a push refused for any reason
other than a divergence (a wrong token, a protected branch), makes the health
check fail with the reason until a push succeeds again; the copies stay in the
local history meanwhile.

When the branch was changed elsewhere (two instances configured with the same
name, a manual commit), the push is rejected as a divergence. Nothing is forced
and nothing is lost: the history is pushed to `<branch>-conflict-N`, with the
first free `N`, and every later copy continues on that branch. The choice is kept in
`/data/.git/push-target`. The health check fails, with the name of the conflict
branch, until someone merges it and removes that file.

| Variable | Default | Description |
|---|---|---|
| `BACKUP_INSTANCE` | | Name of the instance, used as the branch and in the commit messages. |
| `BACKUP_BRANCH` | `BACKUP_INSTANCE`, else `main` | Branch this instance owns. |
| `BACKUP_REMOTE_URL` | | Repository to push to. |
| `BACKUP_TOKEN_FILE` | | File holding the access token, sent as HTTP Basic authentication. Mount it as a secret. |
| `BACKUP_REMOTE_USER` | `oauth2` | User name sent with the token (`x-access-token` for a GitHub App). |
| `BACKUP_ALLOW_EMPTY` | `0` | Copy even when `SOURCE_FOLDER` is empty and the history holds files. |

When `SOURCE_FOLDER` is empty while the history holds files, nothing is copied
and the health check fails: an empty volume most likely means a restore is
missing, and copying it would record the whole data as deleted.

## Restore

`MODE=restore` runs once and exits. It fetches the branch of the instance from
`BACKUP_REMOTE_URL` and copies its files into `SOURCE_FOLDER`, which must then be
mounted read-write and be empty. Run it before the watched container starts, for
example as an init container, with the same instance as the backup:

```yaml
initContainers:
  - name: restore
    image: ghcr.io/adsdworld/container-backup:latest
    env:
      - { name: MODE, value: restore }
      - { name: BACKUP_INSTANCE, value: agent-1 }
      - { name: BACKUP_REMOTE_URL, value: "https://gitlab.example.com/group/agents-data.git" }
      - { name: BACKUP_TOKEN_FILE, value: /secrets/token }
      - { name: RESTORE_OWNER, value: "1000:1000" }
```

It does nothing when the branch does not exist yet (a first start), and leaves alone a folder which already holds
files. Empty directories do not count. While it copies, the folder holds `.restoring/`: an interrupted restore is
done again at the next run, and nothing is backed up from that folder meanwhile. It fails, so that the pod does not start on
empty data, when the remote cannot be read. `RESTORE_OWNER` (`uid:gid`) sets the
owner of the restored files. The `.git` folders of the copied folders are not
part of the history, so they are not restored.

## Ecosystem

Part of a set of containers around [container-agent-claude](https://github.com/Adsdworld/container-agent-claude),
which runs Claude Code as an autonomous agent in a Docker container or on Kubernetes:

- [container-browser](https://github.com/Adsdworld/container-browser): a browser the agent drives, with a profile a person signs in to once
- [container-firewall](https://github.com/Adsdworld/container-firewall): restricts the network of the agent's container
- [container-agent-to-agent](https://github.com/Adsdworld/container-agent-to-agent): lets other agents reach it over the A2A protocol

## License

Apache-2.0
