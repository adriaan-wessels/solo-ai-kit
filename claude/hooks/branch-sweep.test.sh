#!/usr/bin/env bash
# Replay harness for branch-sweep.sh.
#
# That hook deletes local branches, and nobody watches it do so. When it is
# unsure it must leave the branch in place.
#
# What this asserts, on every run:
#   1. A squash-merged branch is deleted only when its newest commit is part
#      of the merged PR. A commit made after the merge keeps the branch.
#   2. A failed lookup keeps the branch, whether GitHub or git failed. An empty
#      answer or an error code is not evidence.
#   3. A branch that moves while the hook checks it is kept, and so is its
#      worktree.
#   4. A worktree goes only when git status ran and listed nothing. A locked
#      worktree stays. So does the one the hook runs in, and any folder that
#      git does not know as a worktree.
#   5. The default branch stays. So do the review refs of open PRs.
#   6. The report deletes nothing. Neither does an unknown mode. A run without
#      a mode is a report.
#   7. Auto mode exits 0. The ledger gets one line per deletion, with what went,
#      and none for a deletion that git refused.
#   8. Names are exact. A tag with the branch's own name changes nothing. Nor
#      does a look-alike, or a local branch that is called origin/main.
#
# Deliberately included: CONTROL cases, where the hook must delete. A suite
# that only looks for survivors passes when the hook does nothing at all.
#
# Not covered: the --jq expressions, because the stub gh cannot run them.
# After a change to one, try it against GitHub. Also not covered: a folder that
# Windows will not delete, because a program has a file in it open.
#
# Every repo here is a throwaway, and a stub stands in for gh. No case
# touches the network or the repo you run this from.
#
# Run: bash claude/hooks/branch-sweep.test.sh [--prove]
# The --prove pass puts defects back one at a time. The suite must go red for
# each one.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$HERE/$(basename "${BASH_SOURCE[0]}")"
HOOK="${BRANCH_SWEEP_PATH:-$HERE/branch-sweep.sh}"
# Independent parts, run side by side. Starting a process is slow on Windows,
# and this suite starts hundreds.
PARTS="merged unsure worktrees budget gap offline"
FIRST=0
NL=$'\n'

good() { echo "PASS  $1"; }
bad() {
    echo "FAIL  $1${2:+  -- $2}"
    if [ "$FIRST" = 1 ]; then exit 1; fi
}
# A broken sandbox is not a caught defect, so it gets a word of its own.
die() { echo "BROKEN  $1"; exit 1; }

# This suite runs a script that deletes branches, so it must never reach a
# real repo. Variables inherited from a caller would point it at one.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX CLAUDE_PROJECT_DIR
TMP="$(mktemp -d)" || die "no temp dir"
# A path such as C:/tmp would break the stub's PATH entry at the colon.
TMP="$(cd "$TMP" && pwd)" || die "no temp dir"
trap 'cd / && rm -rf "$TMP"' EXIT
: > "$TMP/gitconfig"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES="$TMP"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# ---- sandbox ---------------------------------------------------------------
# A commit that GitHub knows and this clone does not.
ABSENT=1111111111111111111111111111111111111111

# One repo, copied for each part. BASE is on main. ONE and TWO come after it.
build_seed() {
    mkdir -p "$TMP/seed/stub" "$TMP/seed/bin"
    git init -q --template= -b main "$TMP/seed/work" && cd "$TMP/seed/work" || die "cannot build a sandbox"
    [ "$(git rev-parse --show-toplevel)" -ef "$TMP/seed/work" ] || die "git is not looking at the sandbox"
    # The hook keeps its state in .claude, and a real project ignores that.
    mkdir -p .git/info
    echo .claude/ > .git/info/exclude
    echo base > notes.txt
    git add notes.txt && tree="$(git write-tree)" || die "cannot build a tree"
    BASE="$(git commit-tree "$tree" -m base)"
    ONE="$(git commit-tree "$tree" -p "$BASE" -m one)"
    TWO="$(git commit-tree "$tree" -p "$ONE" -m two)"
    [ -n "$TWO" ] || die "cannot build commits"
    printf 'create refs/heads/main %s\ncreate refs/heads/pushed %s\n' "$BASE" "$ONE" | git update-ref --stdin
    git clone -q --bare --template= . "$TMP/origin.git" || die "cannot build a remote"
    git update-ref -d refs/heads/pushed
    printf '[remote "origin"]\n\turl = %s\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n' "$TMP/origin.git" >> .git/config
    cat > "$TMP/seed/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Each lookup is answered from a file named after it. FAIL in the file makes
# the lookup fail. No file means GitHub found nothing.
lookup="$2"
number="$3"
state=""
while [ $# -gt 0 ]; do
    case "$1" in
        --state) state="$2" ;;
        --head) head="$2"; file="${2//\//_}" ;; # a slash would mean a folder
        --json) fields="$2" ;;
    esac
    shift
done
# The answers fit these requests only, so any other request fails.
case "$lookup $state $fields" in
    "list merged number,headRefOid,commits") answer="$STUB/merged.$file" ;;
    "list open number") answer="$STUB/open.$file" ;;
    "view  state") answer="$STUB/state.$number" ;;
    *) exit 1 ;;
esac
# Another agent commits to the branch while the hook is still looking.
if [ "$state" = open ] && [ -f "$STUB/race.$file" ]; then
    read -r new < "$STUB/race.$file"
    git update-ref "refs/heads/$head" "$new"
fi
[ -f "$answer" ] || exit 0
while read -r line; do
    [ "$line" = FAIL ] && exit 1
    echo "$line"
done < "$answer"
STUB
    chmod +x "$TMP/seed/bin/gh"
}

new_box() { # name
    box="$TMP/$1"
    stub="$box/stub"
    refs=""
    cp -r "$TMP/seed" "$box" && cd "$box/work" || die "cannot copy the sandbox"
    [ "$(git rev-parse --show-toplevel)" -ef "$box/work" ] || die "git is not looking at the sandbox"
}
local_ref() { refs="${refs}create $1 $2$NL"; } # full-ref-name sha
track() { # name [name-on-the-remote]
    printf '[branch "%s"]\n\tremote = origin\n\tmerge = refs/heads/%s\n' "$1" "${2:-$1}" >> "$box/work/.git/config"
}
# A branch whose copy on the remote is gone, as a merge on GitHub leaves it.
gone() { local_ref "refs/heads/$1" "$2"; track "$1" "${3:-$1}"; } # name sha [name-on-the-remote]
merged_pr() { echo "$2 $3 ${4:-$3}" > "$stub/merged.${1//\//_}"; } # name pr head-sha [its-commits]
write_refs() { printf '%s' "$refs" | git update-ref --stdin || die "cannot build branches"; refs=""; }
branches() { git for-each-ref --format='%(refname:lstrip=2)' refs/heads refs/remotes/pr; }

sweep() { # [mode]
    out="$(PATH="$box/bin:$PATH" STUB="$stub" bash "$HOOK" "$@" 2>&1)"
    rc=$?
}

# Each part has a table with one line per branch. The columns are its name,
# its fate, then the class and reason the report must give, then a label. A
# line with no class is for a branch that the report leaves out.
check_report() {
    before="$(branches)"
    sweep report
    if [ "$(branches)" = "$before" ]; then good "$part: the report deletes nothing"; else bad "$part: the report deletes nothing"; fi
    report="$NL"
    while IFS=$'\t' read -r class name sha reason; do
        report="$report$class $name $reason$NL"
    done <<< "$out"
    while IFS='|' read -r name fate class reason label; do
        [ -n "$class" ] || continue
        case "$report" in
            *"$NL$class $name $reason$NL"*) good "$label: reported as $class $reason" ;;
            *) bad "$label: reported as $class $reason" ;;
        esac
    done <<< "$table"
}
check_fates() {
    left="$NL$(branches)$NL"
    while IFS='|' read -r name fate class reason label; do
        case "$left" in
            *"$NL$name$NL"*) got=kept ;;
            *) got=deleted ;;
        esac
        if [ "$got" = "$fate" ]; then good "$label: $fate"; else bad "$label: $fate" "it was $got"; fi
    done <<< "$table"
}
check_ledger() { # lines-wanted name sha type
    lines=0
    logged=""
    went=""
    while IFS=$'\t' read -r when type name sha reason; do
        lines=$((lines + 1))
        if [ "$name" = "$2" ]; then logged="$sha"; went="$type"; fi
    done < .claude/state/branch-sweep.log
    if [ "$lines" = "$1" ]; then good "$part: one ledger line per deletion"; else bad "$part: one ledger line per deletion" "$lines, wanted $1"; fi
    if [ -n "$logged" ] && [ "$(git rev-parse --verify --quiet "$logged")" = "$3" ]; then
        good "$part: the logged SHA restores the branch"
    else
        bad "$part: the logged SHA restores the branch" "logged '$logged'"
    fi
    if [ "$went" = "$4" ]; then good "$part: the ledger says what went"; else bad "$part: the ledger says what went" "'$went', wanted '$4'"; fi
}

# ---- the parts -------------------------------------------------------------
part_merged() {
    # Nearly every real branch name has a slash in it.
    gone feat/exact "$ONE"
    merged_pr feat/exact 1 "$ONE"
    # The hook's own fetch has to notice that this one is gone.
    local_ref refs/remotes/origin/feat/exact "$ONE"
    gone older "$ONE"
    merged_pr older 2 "$TWO"
    gone elsewhere "$ONE"
    merged_pr elsewhere 3 "$ABSENT" "$ONE $ABSENT"
    gone renamed "$ONE" other-name
    merged_pr other-name 4 "$ONE"
    gone tagged "$ONE"
    merged_pr tagged 5 "$ONE"
    local_ref refs/tags/tagged "$BASE"
    local_ref refs/heads/contained "$BASE"
    local_ref refs/heads/pushed "$ONE"
    track pushed
    # Merged, but the remote still has the branch, one commit behind.
    local_ref refs/heads/ahead "$TWO"
    track ahead pushed
    merged_pr pushed 6 "$TWO"
    local_ref refs/remotes/pr/31 "$ONE"
    echo MERGED > "$stub/state.31"
    local_ref refs/remotes/pr/32 "$ONE"
    echo OPEN > "$stub/state.32"
    local_ref refs/remotes/pr/33 "$ONE"
    echo FAIL > "$stub/state.33"
    # A normal clone records the remote's default branch. The other parts do
    # without it.
    git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    local_ref refs/heads/origin/main "$ONE"
    write_refs
    table='feat/exact|deleted|SAFE|squash-merged-pr-1|CONTROL, tip is the merged head
older|deleted|SAFE|squash-merged-pr-2|CONTROL, tip is an earlier commit of the PR
elsewhere|deleted|SAFE|squash-merged-pr-3|CONTROL, merged head was pushed from another clone
renamed|deleted|SAFE|squash-merged-pr-4|CONTROL, the remote branch had another name
tagged|deleted|SAFE|squash-merged-pr-5|CONTROL, a tag has the same name
contained|deleted|SAFE|contained-in-main|CONTROL, tip is already in main
pr/31|deleted|SAFE|review-ref-pr-merged|CONTROL, review ref of a merged PR
pr/32|kept|FLAGGED|review-ref-pr-OPEN|review ref of an open PR
pr/33|kept|FLAGGED|review-ref-pr-|review ref, and its lookup failed
pushed|kept|FLAGGED|remote-branch-still-exists|still on the remote
ahead|kept|FLAGGED|remote-branch-still-exists|merged, and still on the remote
origin/main|kept|FLAGGED|local-only-no-pr|local branch that is called origin/main'
    check_report
    sweep apply
    check_fates
    check_ledger 7 feat/exact "$ONE" branch
}

part_unsure() {
    gone late "$TWO"
    merged_pr late 4 "$ONE"
    # Here git cannot compare the two commits, and it ends with an error.
    gone absent "$TWO"
    merged_pr absent 5 "$ABSENT" "$ONE $ABSENT"
    gone taglate "$TWO"
    merged_pr taglate 7 "$ONE"
    local_ref refs/tags/taglate "$BASE"
    gone listfail "$ONE"
    echo FAIL > "$stub/merged.listfail"
    gone openfail "$ONE"
    merged_pr openfail 6 "$ONE"
    echo FAIL > "$stub/open.openfail"
    gone reused "$ONE" reused-there
    merged_pr reused-there 9 "$ONE"
    echo 99 > "$stub/open.reused-there"
    gone raced "$ONE"
    merged_pr raced 8 "$ONE"
    local_ref refs/heads/origin/main "$ONE"
    # The local main has a commit that was never pushed.
    git update-ref refs/heads/main "$ONE"
    local_ref refs/heads/unpushed "$ONE"
    write_refs
    table='late|kept|FLAGGED|tip-not-confirmed-in-merged-pr-4|commit made after the merge
absent|kept|FLAGGED|tip-not-confirmed-in-merged-pr-5|commit made after the merge, and the merged head is not in this clone
taglate|kept|FLAGGED|tip-not-confirmed-in-merged-pr-7|commit made after the merge, and an older tag has the same name
listfail|kept|FLAGGED|upstream-gone-lookup-failed|merged-PR lookup failed
openfail|kept|FLAGGED|upstream-gone-lookup-failed|open-PR lookup failed
reused|kept|FLAGGED|upstream-gone-no-merged-pr|open PR reuses the name
raced|kept|SAFE|squash-merged-pr-8|branch moved during the check
origin/main|kept|FLAGGED|local-only-no-pr|local branch that is called origin/main
unpushed|kept|FLAGGED|local-only-no-pr|commit that only the local main has'
    check_report
    echo "$TWO" > "$stub/race.raced"
    sweep apply
    check_fates
    if [ "$(git rev-parse --verify --quiet refs/heads/raced)" = "$TWO" ]; then
        good "branch moved during the check: the new commit is still on it"
    else
        bad "branch moved during the check: the new commit is still on it"
    fi
}

part_worktrees() {
    for name in wtclean wtnew w.new wtedited wtbroken wtlocked wtraced wtrebase here mainwork; do
        gone "$name" "$ONE"
        merged_pr "$name" 11 "$ONE"
    done
    gone wtclean-next "$ONE"
    local_ref refs/heads/master "$BASE"
    local_ref refs/heads/wt "$BASE"
    # A normal clone knows the remote's default branch before the hook fetches.
    local_ref refs/remotes/origin/main "$BASE"
    write_refs
    # The main checkout is on a merged branch too, so main is checked out
    # nowhere.
    git symbolic-ref HEAD refs/heads/mainwork
    for name in wtclean wtclean-next wtnew wtedited wtbroken wtlocked wtraced wtrebase here; do
        git worktree add -q "$box/$name" "$name" || die "cannot build a worktree"
    done
    # This setting hides new files from git status.
    printf '[status]\n\tshowUntrackedFiles = no\n' >> .git/config
    echo work > "$box/wtnew/unsaved.txt"
    echo work >> "$box/wtedited/notes.txt"
    echo broken > .git/worktrees/wtbroken/index
    git worktree lock "$box/wtlocked" || die "cannot lock a worktree"
    # Halfway through a rebase, git lists no branch for this worktree. It still
    # refuses to delete the branch.
    ( cd "$box/wtrebase" && GIT_SEQUENCE_EDITOR='echo break >' git rebase -q -i "$BASE" ) >/dev/null 2>&1
    [ -d .git/worktrees/wtrebase/rebase-merge ] || die "cannot stop halfway through a rebase"
    # A folder that git does not know as a worktree can hold work too.
    mkdir -p .claude/worktrees/unknown
    echo work > .claude/worktrees/unknown/unsaved.txt
    # An agent's hook runs in the agent's own worktree.
    cd "$box/here" || die "cannot enter a worktree"
    table='wtclean|deleted|SAFE|squash-merged-pr-11+clean-worktree|CONTROL, clean worktree
wt|deleted|SAFE|contained-in-main|CONTROL, no commits of its own, and other names contain this one
w.new|deleted|SAFE|squash-merged-pr-11|CONTROL, name matches wtnew when read as a pattern
wtnew|kept|FLAGGED|safe-but-worktree-dirty-or-main|worktree with a new file that a setting hides
wtedited|kept|FLAGGED|safe-but-worktree-dirty-or-main|worktree with an edited file
wtbroken|kept|FLAGGED|safe-but-worktree-dirty-or-main|worktree git cannot read
wtlocked|kept|SAFE|squash-merged-pr-11+clean-worktree|locked worktree
wtraced|kept|SAFE|squash-merged-pr-11+clean-worktree|commit made in a worktree during the check
wtrebase|kept|SAFE|squash-merged-pr-11|branch halfway through a rebase
here|kept|FLAGGED|safe-but-worktree-dirty-or-main|worktree the hook runs in
mainwork|kept|SAFE|squash-merged-pr-11+clean-worktree|main checkout on a merged branch
wtclean-next|kept|FLAGGED|upstream-gone-no-merged-pr|no PR at all, and a clean worktree
master|kept|||the other usual name for a default branch
main|kept|||default branch, checked out nowhere'
    check_report

    : > .claude/state/branch-sweep.lock
    sweep auto
    label="auto, while another run holds the lock: exits 0 and does nothing"
    if [ "$rc" = 0 ] && [ "$(branches)" = "$before" ]; then good "$label"; else bad "$label" "rc=$rc"; fi

    # A lock this old is from a run that died.
    touch -t 200001010000 .claude/state/branch-sweep.lock
    echo "$TWO" > "$stub/race.wtraced"
    sweep auto
    label="auto, with a stale lock: exits 0 and leaves no lock behind"
    if [ "$rc" = 0 ] && [ ! -e .claude/state/branch-sweep.lock ]; then good "$label"; else bad "$label" "rc=$rc"; fi
    check_fates
    if [ ! -e "$box/wtclean" ]; then good "CONTROL, clean worktree: its folder is gone"; else bad "CONTROL, clean worktree: its folder is gone"; fi
    for path in wtclean-next/notes.txt wtnew/unsaved.txt wtedited/notes.txt wtbroken/notes.txt wtlocked/notes.txt \
        wtraced/notes.txt here/notes.txt work/notes.txt work/.claude/worktrees/unknown/unsaved.txt; do
        if [ -f "$box/$path" ]; then good "$path is still on disk"; else bad "$path is still on disk"; fi
    done
    check_ledger 3 wtclean "$ONE" branch+worktree

    gone soon "$ONE"
    merged_pr soon 12 "$ONE"
    write_refs
    sweep auto
    label="auto, again within the hour: exits 0 and does nothing"
    case "$rc $NL$(branches)$NL" in
        "0 "*"${NL}soon$NL"*) good "$label" ;;
        *) bad "$label" "rc=$rc" ;;
    esac
    touch -t 200001010000 .claude/state/branch-sweep.last
    sweep auto
    label="CONTROL, auto, more than an hour later: runs again"
    case "$NL$(branches)$NL" in
        *"${NL}soon$NL"*) bad "$label" ;;
        *) good "$label" ;;
    esac
}

part_budget() {
    # A copy of the hook that may look up two branches and no more.
    small="$box/two-lookups.sh"
    while IFS= read -r line; do
        case "$line" in MAXGH=*) line="MAXGH=2" ;; esac
        printf '%s\n' "$line"
    done < "$HOOK" > "$small"
    grep -q '^MAXGH=2$' "$small" || die "the hook no longer sets MAXGH"
    HOOK="$small"
    gone early "$TWO"
    merged_pr early 20 "$ONE"
    for name in first second; do
        gone "$name" "$ONE"
        merged_pr "$name" 21 "$ONE"
    done
    local_ref refs/remotes/pr/41 "$ONE"
    echo MERGED > "$stub/state.41"
    write_refs
    table='early|kept|FLAGGED|tip-not-confirmed-in-merged-pr-20|unconfirmed branch, which costs one lookup
first|deleted|SAFE|squash-merged-pr-21|CONTROL, inside the budget
second|kept|FLAGGED|upstream-gone-unverified|budget spent
pr/41|kept|FLAGGED|review-ref-unverified|review ref of a merged PR, budget spent'
    check_report
    sweep
    label="no mode: exits 0 and deletes nothing"
    if [ "$rc" = 0 ] && [ "$(branches)" = "$before" ]; then good "$label"; else bad "$label" "rc=$rc"; fi
    # Not exit code 2, because that would keep a subagent from stopping.
    sweep --dry-run
    label="unknown mode: exits 1 and deletes nothing"
    if [ "$rc" = 1 ] && [ "$(branches)" = "$before" ]; then good "$label"; else bad "$label" "rc=$rc"; fi
    sweep apply
    check_fates
}

# An agent commits or writes a file after the last check, just before its folder
# goes.
part_gap() {
    for name in gap refused typed unlisted; do
        gone "$name" "$ONE"
        merged_pr "$name" 9 "$ONE"
    done
    write_refs
    for name in gap refused typed unlisted; do
        git worktree add -q "$box/$name" "$name" || die "cannot build a worktree"
    done
    cat > "$box/bin/git" <<WRAP
#!/usr/bin/env bash
if [ "\$1 \$2" = "worktree remove" ]; then
    case "\${!#}" in
        */gap) "$(command -v git)" update-ref refs/heads/gap $TWO ;;
        */typed) echo work > "\${!#}/unsaved.txt" ;;
        # Git refuses, and then it cannot list the worktrees either.
        */unlisted) echo > "$box/nolist"; exit 1 ;;
    esac
fi
if [ "\$1 \$3" = "branch refused" ]; then exit 1; fi
if [ "\$1 \$2" = "worktree list" ] && [ -f "$box/nolist" ]; then rm "$box/nolist"; exit 1; fi
exec "$(command -v git)" "\$@"
WRAP
    chmod +x "$box/bin/git"
    sweep apply
    if [ "$(git rev-parse --verify --quiet refs/heads/gap)" = "$TWO" ]; then
        good "commit made just before the folder goes: still on the branch"
    else
        bad "commit made just before the folder goes: still on the branch"
    fi
    if [ -f "$box/typed/unsaved.txt" ]; then
        good "file written just before the folder goes: still on disk"
    else
        bad "file written just before the folder goes: still on disk"
    fi
    if [ -f "$box/unlisted/notes.txt" ]; then
        good "worktree that git cannot list: still on disk"
    else
        bad "worktree that git cannot list: still on disk"
    fi
    # The folder of gap went, and so did the folder of a branch that git refused
    # to delete.
    check_ledger 2 gap "$ONE" worktree
    check_ledger 2 refused "$ONE" worktree
    case "$out" in
        *"removed 2 "*) good "a folder that goes without its branch is reported" ;;
        *) bad "a folder that goes without its branch is reported" "$out" ;;
    esac
}

# The remote cannot be reached, and this clone does not know its default branch.
part_offline() {
    git config remote.origin.url "$box/nowhere.git"
    local_ref refs/heads/unpushed "$ONE"
    write_refs
    table='unpushed|kept|FLAGGED|local-only-no-pr|branch that was never pushed, with origin/main unknown'
    check_report
    sweep apply
    check_fates
}

run_part() { # name
    part="$1"
    new_box "$1"
    "part_$1"
    echo "END $1"
}

# ---- --prove ---------------------------------------------------------------
mutants=0
mutant() { # part  label  text-in-the-hook  text-that-puts-the-defect-back
    mutants=$((mutants + 1))
    m="$TMP/m$mutants"
    echo "$2" > "$m.label"
    # Exactly one match, or the defect may land somewhere else and be caught
    # for the wrong reason.
    rest=${src#*"$3"}
    if [ "$rest" = "$src" ]; then echo "the text to replace is not in the hook" > "$m.void"; return; fi
    case "$rest" in *"$3"*) echo "the text to replace is in the hook twice" > "$m.void"; return ;; esac
    changed=${src/"$3"/$4}
    printf '%s\n' "$changed" > "$m.sh"
    bash -n "$m.sh" 2>/dev/null || { echo "the changed hook does not parse" > "$m.void"; return; }
    BRANCH_SWEEP_PATH="$m.sh" bash "$SELF" --part "$1" > "$m.out" 2>&1 &
    # A few at a time, so that a laptop stays usable.
    if [ $((mutants % 6)) = 0 ]; then wait; fi
}

prove() {
    # From bash 5.2 an ampersand in a replacement means "the matched text".
    shopt -u patsub_replacement 2>/dev/null
    src="$(tr -d '\r' < "$HOOK")"
    bash "$SELF" > "$TMP/intact.out" 2>&1
    mutant worktrees "a worktree whose branch moved during the check is removed" \
        'unmoved "$b" "$tip" || continue' ':'
    mutant worktrees "new files that a setting hides are not seen" \
        ' --untracked-files=normal' ''
    mutant worktrees "a failed git status reads as clean" \
        '2>/dev/null)" && [ -z "$out" ]' '2>/dev/null)"; [ -z "$out" ]'
    mutant worktrees "the hook may remove the worktree it runs in" \
        '[ "$wt" != "$ROOT" ] && ' ''
    mutant worktrees "the default branch is not protected" \
        'master|main) continue;; esac' 'master|main) ;; esac'
    mutant unsure "an open PR that reuses the name is ignored" \
        '[ -z "$merged" ] || [ -n "$open" ]' '[ -z "$merged" ]'
    mutant worktrees "a held lock is ignored" \
        '[ -n "$(find "$LOCK" -mmin +10 2>/dev/null)" ]' 'true'
    mutant worktrees "a branch deleted with its worktree is not logged" \
        'log_del "$1" "$2" "$4" "$5"' '[ "$1" = branch ] && log_del "$1" "$2" "$4" "$5"'
    mutant worktrees "the folder is looked up by the start of the branch name" \
        'substr($0,8)==b' 'index(substr($0,8),b)==1'
    mutant worktrees "a branch name is read as a pattern" \
        'grep -qxF -- "$1"' 'grep -qx -- "$1"'
    mutant worktrees "a deletion that git refused is logged" \
        'git branch -D "$2" >/dev/null 2>&1 || return 1' 'git branch -D "$2" >/dev/null 2>&1'
    mutant unsure "the open PR is looked up by the local branch name" \
        '--state open --head "$head"' '--state open --head "$b"'
    mutant unsure "a merged head that is not in this clone reads as a yes" \
        '--is-ancestor "$1" "$2" 2>/dev/null && return 0' '--is-ancestor "$1" "$2" 2>/dev/null; [ $? = 1 ] || return 0'
    mutant offline "an unknown default branch reads as a yes" \
        'if git merge-base --is-ancestor "$tip"' 'yes() { git merge-base --is-ancestor "$@"; [ $? != 1 ]; }; if yes "$tip"'
    mutant unsure "a commit made after the merge is ignored" \
        'elif in_merged_pr "$tip" "$pr_head" "$pr_commits"; then' 'elif true; then'
    mutant unsure "the branch is compared by its short name" \
        'elif in_merged_pr "$tip" "$pr_head"' 'elif in_merged_pr "$b" "$pr_head" "" || in_merged_pr "$tip" "$pr_head"'
    mutant unsure "the PR's commit list is fetched and not read" \
        'case " $3 " in *" $1 "*) return 0 ;; esac' '[ -n "$3" ] && return 0'
    mutant unsure "a failed open-PR lookup reads as no open PR" \
        "'.[0].number // empty' 2>/dev/null)\"; then" "'.[0].number // empty' 2>/dev/null; true)\"; then"
    mutant unsure "a branch that moved during the check is deleted" \
        'unmoved "$2" "$3" || return 1' ':'
    mutant unsure "the default branch is looked up by its short name" \
        '"$tip" "refs/remotes/origin/' '"$tip" "origin/'
    mutant unsure "merged work is measured against the local default branch" \
        '"$tip" "refs/remotes/origin/' '"$tip" "refs/heads/'
    mutant gap "a folder that goes without its branch is not logged" \
        'log_del worktree "$b" "$sha" "$reason"' ':'
    mutant gap "a folder that goes without its branch is logged as both" \
        'log_del worktree "$b"' 'log_del branch+worktree "$b"'
    mutant gap "a folder is removed by force" \
        'git worktree remove "$wt"' 'git worktree remove --force "$wt"'
    mutant merged "the PR is looked up by the last part of the name" \
        'head="${up#origin/}"' 'head="${up##*/}"'
    mutant merged "a branch that is still on the remote is looked up" \
        '[ "$track" = "[gone]" ]' '[ -n "$track" ]'
    mutant merged "a failed review-ref lookup reads as merged" \
        '--json state --jq .state 2>/dev/null)"' '--json state --jq .state 2>/dev/null || echo MERGED)"'
    mutant merged "the PR is looked up by the local branch name" \
        'head="${up#origin/}"' 'head="$b"'
    mutant merged "a branch that shares its name with a tag is skipped" \
        '%(refname:lstrip=2)' '%(refname:short)'
    mutant merged "review refs of open PRs are deleted" \
        '[ "$state" = "MERGED" ]' '[ -n "$state" ]'
    mutant budget "the lookups are not counted" \
        'GH_USED=$((GH_USED+1))'"$NL"'        head=' 'head='
    mutant budget "the report deletes" \
        'MODE="${1:-report}"' 'MODE="${1:-report}"; [ "$MODE" = report ] && MODE=apply'
    mutant budget "an unconfirmed branch costs two lookups" \
        'emit FLAGGED "$b" "$sha" "tip-not-confirmed' 'GH_USED=$((GH_USED+1)); emit FLAGGED "$b" "$sha" "tip-not-confirmed'
    mutant budget "no mode means apply" \
        'MODE="${1:-report}"' 'MODE="${1:-apply}"'
    mutant budget "an unknown mode exits 2" \
        '[auto|apply|report]" >&2; exit 1' '[auto|apply|report]" >&2; exit 2'
    mutant budget "an unknown mode deletes" \
        'auto|apply|report) ;;' '*) ;;'
    mutant budget "the hook deletes nothing" \
        'git branch -D "$2" >/dev/null 2>&1 || return 1' 'return 1'
    wait
    missed=0
    if grep -q '^ALL PASS' "$TMP/intact.out"; then
        echo "PASS  the intact hook is green"
    else
        echo "FAIL  the suite is red on the intact hook: $(grep -m1 -E '^(FAIL|BROKEN)' "$TMP/intact.out")"
        missed=1
    fi
    i=0
    while [ "$i" -lt "$mutants" ]; do
        i=$((i + 1))
        m="$TMP/m$i"
        label="$(cat "$m.label")"
        if [ -f "$m.void" ]; then
            echo "FAIL  $label  -- $(cat "$m.void")"
            missed=$((missed + 1))
        elif caught="$(grep -m1 '^FAIL' "$m.out")"; then
            echo "PASS  caught: $label  (${caught#FAIL  })"
        else
            echo "FAIL  NOT caught: $label"
            missed=$((missed + 1))
        fi
    done
    echo
    [ "$missed" = 0 ] || { echo "missed $missed"; exit 1; }
    echo "ALL $mutants DEFECTS CAUGHT"
}

# ---- run -------------------------------------------------------------------
case "${1:-}" in
    --prove)
        prove
        exit 0
        ;;
    --part)
        FIRST=1
        build_seed
        run_part "$2"
        exit 0
        ;;
esac

build_seed
for part in $PARTS; do
    ( run_part "$part" ) > "$TMP/$part.out" 2>&1 &
done
wait
pass=0
fail=0
for part in $PARTS; do
    ended=0
    echo "--- $part"
    while IFS= read -r line; do
        case "$line" in
            "END $part") ended=1; continue ;;
            PASS*) pass=$((pass + 1)) ;;
            FAIL* | BROKEN*) fail=$((fail + 1)) ;;
        esac
        echo "$line"
    done < "$TMP/$part.out"
    if [ "$ended" = 0 ]; then echo "FAIL  $part did not finish"; fail=$((fail + 1)); fi
done

echo
echo "passed $pass, failed $fail"
[ "$fail" = 0 ] || exit 1
echo "ALL PASS"
