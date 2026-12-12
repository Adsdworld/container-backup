#!/bin/bash
set -uo pipefail

DATA=/data
EMPTY_TREE=4b825dc642cb6eb9a060e54bf8d69288fbee4904
PUSH_FAILED=/tmp/push-failed
SOURCE_EMPTY=/tmp/source-empty
RESTORING=.restoring
PUSH_ERROR=/tmp/push-error
PUSH_TARGET=$DATA/.git/push-target
BRANCH=${BACKUP_BRANCH:-${BACKUP_INSTANCE:-main}}

export GIT_ALLOW_PROTOCOL=https:file

log() {
    echo "$(date -Is) $*"
}

git_data() {
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$DATA" \
        -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.autocrlf=false \
        -c core.excludesFile=/dev/null -c "attr.tree=$EMPTY_TREE" \
        -c user.name=backup -c user.email=backup@localhost "$@"
}

remote_enabled() {
    [ -n "${BACKUP_REMOTE_URL:-}" ]
}

with_auth() {
    local token header
    if [ -z "${BACKUP_TOKEN_FILE:-}" ]; then
        "$@"
        return
    fi
    token=$(tr -d '\r\n' < "$BACKUP_TOKEN_FILE") || return 1
    [ -n "$token" ] || return 1
    header="Authorization: Basic $(printf '%s:%s' "${BACKUP_REMOTE_USER:-oauth2}" "$token" | base64 -w0)"
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader GIT_CONFIG_VALUE_0=$header "$@"
}

remote_branch_state() {
    with_auth git_data ls-remote --exit-code --heads "$BACKUP_REMOTE_URL" "refs/heads/$BRANCH" > /dev/null 2>&1
    case $? in
        0) echo present ;;
        2) echo absent ;;
        *) echo error ;;
    esac
}

pull_branch() {
    [ -d "$DATA/.git" ] || git_data init -q -b "$BRANCH"
    with_auth git_data fetch -q "$BACKUP_REMOTE_URL" "refs/heads/$BRANCH" || return 1
    git_data checkout -q -f -B "$BRANCH" FETCH_HEAD
}

has_no_file() {
    [ -z "$(find "$1/" -mindepth 1 ! -type d ! -path "$1/$RESTORING/*" -print -quit 2> /dev/null)" ]
}

history_has_files() {
    [ -n "$(git_data ls-files -- "$1" | head -n 1)" ]
}

push_to() {
    with_auth git_data push -q "$BACKUP_REMOTE_URL" "refs/heads/$BRANCH:refs/heads/$1" 2> "$PUSH_ERROR"
}

was_diverged() {
    grep -qE 'rejected' "$PUSH_ERROR" && grep -qE 'non-fast-forward|fetch first' "$PUSH_ERROR"
}

push_branch() {
    remote_enabled || return 0
    git_data rev-parse -q --verify HEAD > /dev/null || return 0
    local target n
    target=$(cat "$PUSH_TARGET" 2> /dev/null || echo "$BRANCH")
    if push_to "$target"; then
        rm -f "$PUSH_FAILED"
    elif was_diverged; then
        n=1
        while [ "$n" -le 100 ]; do
            if push_to "$BRANCH-conflict-$n"; then
                echo "$BRANCH-conflict-$n" > "$PUSH_TARGET"
                rm -f "$PUSH_FAILED"
                log "$target was changed elsewhere: the history now continues on $BRANCH-conflict-$n"
                return
            fi
            was_diverged || break
            n=$((n + 1))
        done
        tr '\n' ' ' < "$PUSH_ERROR" > "$PUSH_FAILED"
        log "the push failed: $(cat "$PUSH_FAILED")"
    else
        tr '\n' ' ' < "$PUSH_ERROR" > "$PUSH_FAILED"
        log "the push failed: $(cat "$PUSH_FAILED")"
    fi
}

copy_source() {
    local folder=$1 path=$2
    if [ -e "$path/$RESTORING" ]; then
        log "$path is being restored: nothing copied"
        return
    fi
    if has_no_file "$path" && history_has_files "$folder" && [ "${BACKUP_ALLOW_EMPTY:-0}" != 1 ]; then
        echo "$path is empty while the history holds files" >> "$SOURCE_EMPTY"
        log "$path is empty while the history holds files: nothing copied, restore it or set BACKUP_ALLOW_EMPTY=1"
        return
    fi
    mkdir -p "$DATA/$folder"
    if ! rsync -rlpt --delete --no-specials --no-devices --exclude .git "$path/" "$DATA/$folder/"; then
        log "the copy of $path is incomplete"
    fi
}

copy_once() {
    local i
    rm -f "$SOURCE_EMPTY"
    for i in "${!PATHS[@]}"; do
        copy_source "${FOLDERS[$i]}" "${PATHS[$i]}"
    done
    git_data add --all --force .
    if git_data diff --cached --quiet; then
        log "nothing changed"
    else
        git_data commit -q -m "${BACKUP_INSTANCE:+$BACKUP_INSTANCE }$(date -Is)"
        log "copied:$(git_data show --shortstat --format= HEAD)"
    fi
}

run_backup() {
    if ! [[ "${BACKUP_INTERVAL:-300}" =~ ^[1-9][0-9]*$ ]]; then
        log "BACKUP_INTERVAL=${BACKUP_INTERVAL:-} is not a positive number of seconds"
        exit 1
    fi
    if [ ! -d "$DATA/.git" ]; then
        if remote_enabled; then
            case $(remote_branch_state) in
                present) pull_branch || { log "the branch $BRANCH could not be fetched"; exit 1; } ;;
                absent) git_data init -q -b "$BRANCH" ;;
                *) log "the remote cannot be read"; exit 1 ;;
            esac
        else
            git_data init -q -b "$BRANCH"
        fi
    fi
    log "container started, image ${IMAGE_VERSION:-unknown}, branch $BRANCH, a copy of ${PATHS[*]} every ${BACKUP_INTERVAL:-300} s${BACKUP_REMOTE_URL:+, pushed to $BACKUP_REMOTE_URL}"

    while true; do
        start=$(date +%s)
        copy_once
        push_branch
        next=$((start + BACKUP_INTERVAL))
        now=$(date +%s)
        [ "$next" -gt "$now" ] && sleep $((next - now))
    done
}

restore_source() {
    local folder=$1 path=$2
    if [ ! -d "$DATA/$folder" ]; then
        log "$BRANCH holds nothing for $path"
        return
    fi
    mkdir -p "$path/$RESTORING" && : > "$path/$RESTORING/.git" || exit 1
    rsync -rlpt --no-specials --no-devices --exclude .git "$DATA/$folder/" "$path/" || exit 1
    if [ -n "${RESTORE_OWNER:-}" ]; then
        chown -R "$RESTORE_OWNER" "$path" || exit 1
    fi
    rm -rf "${path:?}/$RESTORING" || exit 1
    log "restored $BRANCH into $path"
}

run_restore() {
    local i pending=()
    if ! remote_enabled; then
        log "BACKUP_REMOTE_URL is required to restore"
        exit 1
    fi
    case $(remote_branch_state) in
        absent) log "no branch $BRANCH on the remote: nothing to restore"; exit 0 ;;
        present) ;;
        *) log "the remote cannot be read"; exit 1 ;;
    esac
    for i in "${!PATHS[@]}"; do
        if [ -e "${PATHS[$i]}/$RESTORING" ] || has_no_file "${PATHS[$i]}"; then
            pending+=("$i")
        else
            log "${PATHS[$i]} is not empty: nothing restored"
        fi
    done
    [ "${#pending[@]}" -gt 0 ] || exit 0
    pull_branch || { log "the branch $BRANCH could not be fetched"; exit 1; }
    for i in "${pending[@]}"; do
        restore_source "${FOLDERS[$i]}" "${PATHS[$i]}"
    done
}

read_sources() {
    local item folder path other
    FOLDERS=()
    PATHS=()
    if [ -z "${BACKUP_SOURCES:-}" ]; then
        FOLDERS=(.)
        PATHS=("$SOURCE_FOLDER")
        return
    fi
    for item in $BACKUP_SOURCES; do
        folder=${item%%=*}
        path=${item#*=}
        if [[ "$item" != *=/* ]] || ! [[ "$folder" =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$ ]]; then
            log "BACKUP_SOURCES: $item is not folder=/path"
            exit 1
        fi
        for other in "${FOLDERS[@]}"; do
            if [[ "$folder/" == "$other/"* || "$other/" == "$folder/"* ]]; then
                log "BACKUP_SOURCES: the folders $other and $folder overlap"
                exit 1
            fi
        done
        FOLDERS+=("$folder")
        PATHS+=("$path")
    done
}

if [ "$BRANCH" != "${BRANCH#-}" ] || ! git check-ref-format --branch "$BRANCH" > /dev/null 2>&1; then
    log "$BRANCH is not a valid branch name"
    exit 1
fi

read_sources

case "${MODE:-backup}" in
    backup) run_backup ;;
    restore) run_restore ;;
    *) log "MODE=${MODE:-} is neither backup nor restore"; exit 1 ;;
esac
