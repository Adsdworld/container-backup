#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

image=${IMAGE:-container-backup:test}
docker build -q -t "$image" . > /dev/null
work=$(mktemp -d)
failures=0

cleanup() {
    docker ps -aq --filter label=backup-test | xargs -r docker rm -f > /dev/null 2>&1
    rm -rf "$work"
}
trap cleanup EXIT

check() {
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected [$3] got [$2]"
        failures=$((failures + 1))
    fi
}

wait_for() {
    for _ in $(seq 1 40); do
        if eval "$1" > /dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

remote() {
    git -C "$work/remote.git" "$@"
}

start_backup() {
    local name=$1 instance=$2
    shift 2
    docker run -d --name "$name" --label backup-test \
        -e BACKUP_INTERVAL=2 -e "BACKUP_INSTANCE=$instance" -e BACKUP_REMOTE_URL=/remote.git \
        -v "$work/$name-data:/data" -v "$work/$name-src:/source:ro" -v "$work/remote.git:/remote.git" \
        "$@" "$image" > /dev/null
}

git init -q --bare "$work/remote.git"
mkdir -p "$work/a1-src" "$work/a1-data" "$work/a2-src" "$work/a2-data"
echo hello > "$work/a1-src/f.txt"
echo world > "$work/a2-src/g.txt"

start_backup a1 a-1
wait_for "remote rev-parse refs/heads/a-1"
check "first instance is pushed to its own branch" "$(remote show a-1:f.txt)" "hello"
check "commit message starts with the instance" "$(remote log -1 --format=%s a-1 | cut -d' ' -f1)" "a-1"

start_backup a2 a-2
wait_for "remote rev-parse refs/heads/a-2"
check "second instance has its own branch" "$(remote show a-2:g.txt)" "world"
check "first branch does not hold the second instance" "$(remote ls-tree --name-only a-1 | tr '\n' ' ')" "f.txt "

mkdir -p "$work/r-src"
docker run --rm --label backup-test -e MODE=restore -e BACKUP_INSTANCE=a-1 -e BACKUP_REMOTE_URL=/remote.git \
    -v "$work/r-data:/data" -v "$work/r-src:/source" -v "$work/remote.git:/remote.git" "$image" > /dev/null
check "restore brings the files back" "$(cat "$work/r-src/f.txt")" "hello"

echo changed > "$work/r-src/f.txt"
docker run --rm --label backup-test -e MODE=restore -e BACKUP_INSTANCE=a-1 -e BACKUP_REMOTE_URL=/remote.git \
    -v "$work/r-data:/data" -v "$work/r-src:/source" -v "$work/remote.git:/remote.git" "$image" > /dev/null
check "restore leaves a folder that has files alone" "$(cat "$work/r-src/f.txt")" "changed"

mkdir -p "$work/n-src"
docker run --rm --label backup-test -e MODE=restore -e BACKUP_INSTANCE=nobody -e BACKUP_REMOTE_URL=/remote.git \
    -v "$work/n-data:/data" -v "$work/n-src:/source" -v "$work/remote.git:/remote.git" "$image" > /dev/null
check "restore of an unknown instance does nothing" "$(ls -A "$work/n-src" | wc -l)" "0"

if docker run --rm --label backup-test -e MODE=restore -e BACKUP_INSTANCE=a-1 -e BACKUP_REMOTE_URL=/missing.git \
    -v "$work/m-data:/data" -v "$work/m-src:/source" "$image" > /dev/null 2>&1; then
    check "restore fails when the remote cannot be read" "succeeded" "failed"
else
    check "restore fails when the remote cannot be read" "failed" "failed"
fi

rm -f "$work/a1-src/f.txt"
sleep 6
check "an emptied source is reported" "$(docker exec a1 backup-health | grep -c 'is empty')" "1"
check "an emptied source is not recorded as deleted" "$(remote show a-1:f.txt)" "hello"

git clone -q "$work/remote.git" "$work/other" 2> /dev/null
git -C "$work/other" checkout -q a-2
git -C "$work/other" -c user.name=x -c user.email=x@x commit -q --allow-empty -m foreign
git -C "$work/other" push -q origin a-2
echo more > "$work/a2-src/h.txt"
if ! wait_for "remote rev-parse refs/heads/a-2-conflict-1"; then
    docker logs a2 2>&1 | tail -n 12
fi
check "a diverged push goes to a conflict branch" "$(remote show a-2-conflict-1:h.txt 2> /dev/null)" "more"
check "the diverged push never forces the original branch" "$(remote log -1 --format=%s a-2)" "foreign"
check "the conflict branch keeps the earlier history" "$(remote show a-2-conflict-1:g.txt 2> /dev/null)" "world"
check "a conflict is reported by the health check" "$(docker exec a2 backup-health | grep -c 'a-2-conflict-1')" "1"
echo more2 > "$work/a2-src/h.txt"
wait_for "[ \"\$(remote show a-2-conflict-1:h.txt)\" = more2 ]"
check "later copies continue on the conflict branch" "$(remote show a-2-conflict-1:h.txt)" "more2"
check "the original branch stays untouched" "$(remote log -1 --format=%s a-2)" "foreign"

git clone -q "$work/remote.git" "$work/other2" 2> /dev/null
git -C "$work/other2" checkout -q a-1
git -C "$work/other2" -c user.name=x -c user.email=x@x commit -q --allow-empty -m foreign1
git -C "$work/other2" push -q origin a-1
git -C "$work/other2" push -q origin HEAD:refs/heads/a-1-conflict-1
echo again > "$work/a1-src/k.txt"
wait_for "remote rev-parse refs/heads/a-1-conflict-2"
check "the first free conflict number is used" "$(remote show a-1-conflict-2:k.txt 2> /dev/null)" "again"

git init -q --bare "$work/closed.git"
printf '#!/bin/sh\necho denied >&2\nexit 1\n' > "$work/closed.git/hooks/pre-receive"
chmod +x "$work/closed.git/hooks/pre-receive"
mkdir -p "$work/a3-src" "$work/a3-data"
echo shut > "$work/a3-src/s.txt"
docker run -d --name a3 --label backup-test -e BACKUP_INTERVAL=2 -e BACKUP_INSTANCE=a-3 -e BACKUP_REMOTE_URL=/closed.git \
    -v "$work/a3-data:/data" -v "$work/a3-src:/source:ro" -v "$work/closed.git:/closed.git" "$image" > /dev/null
if ! wait_for "[ \"\$(docker exec a3 backup-health | grep -c 'push failed')\" = 1 ]"; then
    docker logs a3 2>&1 | tail -n 8
fi
check "a push refused for another reason fails the health check" "$(docker exec a3 backup-health | grep -c 'push failed')" "1"
check "the refused push keeps the data in the local history" "$(git -C "$work/a3-data" show HEAD:s.txt)" "shut"

mkdir -p "$work/s1-src" "$work/s1-second" "$work/s1-data"
echo memory > "$work/s1-src/m.txt"
echo cookie > "$work/s1-second/c.txt"
start_backup s1 s-1 -v "$work/s1-second:/second:ro" -e "BACKUP_SOURCES=agent/data=/source browser=/second"
wait_for "remote rev-parse refs/heads/s-1"
check "each folder has its place in one history" "$(remote ls-tree -r --name-only s-1 | tr '\n' ' ')" "agent/data/m.txt browser/c.txt "

restore_both() {
    docker run --rm --label backup-test -e MODE=restore -e BACKUP_INSTANCE=s-1 -e BACKUP_REMOTE_URL=/remote.git \
        -e "BACKUP_SOURCES=agent/data=/one browser=/two" \
        -v "$work/x-data:/data" -v "$work/x-one:/one" -v "$work/x-two:/two" -v "$work/remote.git:/remote.git" "$image" > /dev/null
}
mkdir -p "$work/x-one/empty/folder" "$work/x-two"
restore_both
check "a folder which only has empty directories is restored" "$(cat "$work/x-one/m.txt")" "memory"
check "the second folder is restored" "$(cat "$work/x-two/c.txt")" "cookie"
check "the restore mark is removed" "$(ls -A "$work/x-one" | grep -c restoring || true)" "0"

docker run --rm --label backup-test --entrypoint sh -v "$work/x-one:/one" "$image" \
    -c 'rm /one/m.txt && echo partial > /one/p.txt && mkdir /one/.restoring && : > /one/.restoring/.git'
restore_both
check "an interrupted restore is done again" "$(cat "$work/x-one/m.txt")" "memory"

if docker run --rm --label backup-test -e BACKUP_SOURCES="a=/source a/b=/source" "$image" > /dev/null 2>&1; then
    check "overlapping folders are refused" "accepted" "refused"
else
    check "overlapping folders are refused" "refused" "refused"
fi

if [ "$failures" -ne 0 ]; then
    echo "$failures failed"
    exit 1
fi
echo "all passed"
