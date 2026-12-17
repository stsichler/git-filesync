#!/bin/bash
# =============================================================================
# Regression test for git-filesync (Linux, macOS, Git Bash on Windows)
# =============================================================================
#
# Usage:  test/regress.sh [path/to/git-filesync.py] </dev/null
#         (PYTHON=python test/regress.sh … to use another interpreter, e.g.
#         in Git Bash on Windows)
#
# The script builds throwaway "upstream" and "downstream" repositories in a temp
# directory ($T, removed on exit) and runs git-filesync against them. Each
# check prints "ok   <name>" or "FAIL <name>: got [...] expected [...]";
# the exit code is 1 if any check failed. The Git LFS section is skipped
# when git-lfs is not installed.
#
# With the oldest supported Python and Git (see test/minver.Containerfile):
#   podman build -t filesync-minver -f test/minver.Containerfile test
#   podman run --rm -v "$PWD":/src:ro,Z -w /src filesync-minver test/regress.sh </dev/null
#
# Naming in the scenarios:
#   upstream, m, m3 ...  upstream repositories (where "upstream" commits are made)
#   *.git                bare copies of them, standing in for the server
#   co*                  local checkouts of an upstream (for 'git filesync source map')
#   downstream, s, sA .. repositories that link files from an upstream
#   file:///nowhere/...  URL of a server that does not exist; such sources
#                        only work through a mapping to a local checkout
#
# Sections:
#    1. Basic workflow: add, status, pull, merge, conflict, hooks
#    2. Line endings: CRLF upstream, repositories with different normalization
#    3. Branch name as --commit
#    4. source map: mappings to local checkouts of an upstream
#    5. Offline operation
#    6. diff / difftool / files that are not adaptable
#    7. .git-filesync registry: sources, rm, unlink, mv, commit consistency
#    8. Colors
#    9. status like 'git status', pull like 'git pull'
#   10. Robustness: unsafe registry paths, special file names, odd entries
#   11. Recorded commit: the one that produced the synced version
#   12. Git LFS: upstream / downstream / both / neither, via mapping and via cache
#   13. Tags: files pinned to a tag
#   14. source: list, rename and change sources
#   15. Files renamed or deleted upstream
#   16. Dry runs: pull --dry-run, add / unlink / mv -n
#   17. add DIR --per-file: each file of an upstream directory, --include / --exclude
#   18. pull -b / --tag: another branch or tag, once; newer tags
#   19. set: change source, tag, upstream path or adaptable of linked files
#   20. cache: show, list and clean up the cache of upstream clones
#   21. Performance: git processes don't grow with the number of files
#   22. Closed output pipe; discarded content kept
#   23. A cache that lacks a branch; symlinks in this repository; parallel clones
#   24. New links written by hand: pull does the first sync, as add would
#   25. Something in the way of a linked file; rewritten upstream history
#   26. Current directory reached through a link: junction, subst drive, symlink
#   27. [dir] entries: a directory synced as a whole, files of its own
#   28. pull --overwrite of uncommitted changes; pull -W; registry changes not staged
#   29. Relative URLs: resolved like in .gitmodules
#   30. versions: the upstream versions an entry can take
#   31. pull names the versions: synced-tag
#   32. git worktree: this repository a worktree; mappings to a worktree
#
# Adding a test: put it into the section it belongs to, or add a new
# section at the end that starts with 'section' and 'cd "$T"'.

# --- setup -------------------------------------------------------------------

# The script under test (absolute path): the argument, or the one in the
# directory above this test.
S=${1:-$(dirname "$0")/../git-filesync.py}
S=$(cd "$(dirname "$S")" && pwd)/$(basename "$S")
command -v cygpath >/dev/null && S=$(cygpath -m "$S")    # Git Bash: C:/... for Python

# Scratch directory for all repositories; removed on exit. In Git Bash on
# Windows as a Windows path (C:/...), which native git and Python understand.
T=$(cd "$(mktemp -d)" && pwd -P)       # physical path (macOS: /var -> /private/var)
# a subst drive of section 26 left by an abort
trap '[ -n "$D26" ] && cmd //c subst "$D26:" //d >/dev/null 2>&1; rm -rf "$T"' EXIT
command -v cygpath >/dev/null && T=$(cygpath -m "$T")
cd "$T" || exit 2

# TURL - file:// URL of $T (file:///C:/... on Windows)
case $T in ?:*) TURL=file:///$T ;; *) TURL=file://$T ;; esac

PYTHON=${PYTHON:-python3}

# Isolate from the user's setup: own HOME (global git config) and own
# cache directory (git-filesync keeps its clones of upstream repos there).
export HOME=$T/home FILESYNC_CACHE=$T/cache
mkdir -p "$HOME"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
export GIT_EDITOR=true                 # accept commit messages unchanged
export GIT_PAGER=cat                   # never start a pager
git config --global init.defaultBranch main
git config --global core.autocrlf false    # Git for Windows: true by default

# Upstream repositories are read-only for git-filesync: every run goes
# through guard.sh, which logs any path written outside the repository it
# runs in, its cache and $HOME (a mapped checkout, a server copy, another
# repository ...) to $T/foreign-writes; the summary fails if there are any.
# Not counted: files directly in $T (output the tests redirect there) and
# $T itself.
# Checking timestamps instead of making the upstreams read-only also catches
# writes git only does if it may (index refresh) and works as root and on
# Windows.
mkdir -p "$T/stamps"
REAL_GIT=$(command -v git)
cat > "$T/guard.sh" <<EOF
stamp=\$(mktemp "$T/stamps/XXXXXX")
"$PYTHON" "$S" "\$@"
rc=\$?
top=\$("$REAL_GIT" rev-parse --show-toplevel 2>/dev/null)
gd=\$("$REAL_GIT" rev-parse --absolute-git-dir 2>/dev/null)
common=\${gd%/worktrees/*}      # a linked worktree: the git dir of its repository
find "$T" \\( -path "$T/stamps" -o -path "$T/cache*" -o -path "$T/home" \\
    \${top:+-o -path "\$top"} \${common:+-o -path "\$common"} \\
    -o -type f -path "$T/*" ! -path "$T/*/*" \\) -prune -o \\
    -newer "\$stamp" ! -path "$T" -print > "\$stamp.new"
while read -r f; do echo "filesync \$*: \$f"; done < "\$stamp.new" >> "$T/foreign-writes"
rm -f "\$stamp" "\$stamp.new"
exit \$rc
EOF
git config --global alias.filesync "!bash $T/guard.sh"

# --- helpers -----------------------------------------------------------------

TAB=$(printf '\t')     # for grep -E patterns (portable, unlike Perl regexes)

PASSED=0 FAILED=0

# check NAME ACTUAL EXPECTED - compare two strings and report the result
check() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $1: got [$2] expected [$3]"; FAILED=$((FAILED + 1))
  fi
}

# section TITLE - print a heading between the check results
section() { printf '\n=== %s\n' "$1"; }

# st [ARGS...] - 'status -s' code of the first file listed ("" = nothing to
# report). Three columns: upstream (P pending, O older, R renamed ...), committed
# (A adapted), worktree (M modified, D deleted ...); trailing blanks removed.
st() { git filesync status -s "$@" 2>/dev/null | head -1 | cut -c1-3 | sed 's/ *$//'; }

# stn [ARGS...] - as st, with the note after the path, if any: 'P   (adapted)'
stn() { git filesync status -s "$@" 2>/dev/null | head -1 |
  sed -E 's/^(...) .*  \((.*)\)$/\1 (\2)/; t
          s/^(...).*/\1/; s/ *$//'; }

# quiet CMD... - run a command with all output discarded
quiet() { "$@" >/dev/null 2>&1; }

# rc CMD... - run a command quietly and print its exit code
rc() { "$@" >/dev/null 2>&1; echo $?; }

# addc ARGS... - 'git filesync add' (which only stages, like git add), then
# commit with the proposed message, as 'git commit --no-edit' offers it
addc() { git filesync add "$@" >/dev/null 2>&1 && git commit -q --no-edit >/dev/null 2>&1; }

# pullc ARGS... - 'git filesync pull' (which only stages, like git merge
# --squash), then commit what it staged with the proposed message; the exit
# code and output are pull's
pullc() { git filesync pull "$@"; local rc=$?; [ $rc = 0 ] && git commit -q --no-edit >/dev/null 2>&1; return $rc; }

# fsd ARGS... - git-filesync run directly, not through the git alias. On
# Windows git runs aliases through its MSYS shell, which expands wildcard
# characters in arguments if a file matches ('f[1].txt' -> f1.txt) and
# turns arguments starting with '/' into Windows paths ('/x.md' ->
# 'C:/Program Files/Git/x.md'); the latter is avoided here with
# MSYS_NO_PATHCONV (which can't be set for the alias: it breaks how git
# passes the arguments to it). No effect elsewhere.
fsd() { MSYS_NO_PATHCONV=1 bash "$T/guard.sh" "$@"; }

# sedi SCRIPT FILE... - edit each FILE in place with sed; works with GNU and
# BSD sed and keeps CRLF (GNU sed in Git Bash only does with -b)
SED_B=; sed --version >/dev/null 2>&1 && SED_B=-b
sedi() {
  local script=$1 f; shift
  for f; do sed $SED_B "$script" "$f" > "$f.sedi" && cat "$f.sedi" > "$f" && rm -f "$f.sedi" || return; done
}

# lines - number of lines on stdin, without the blanks BSD wc puts in front
lines() { wc -l | tr -d ' '; }

# oneline - join the lines of stdin with blanks ("a\nb\n" -> "a b ")
oneline() { tr '\n' ' '; }
hx() { sed -E 's/[0-9a-f]{7,40}/X/g'; }      # commit ids -> X

# changes - only the changed lines of a diff on stdin, joined ("-b +B ")
changes() { grep -E '^[-+][^-+]' | oneline; }

# new_repo DIR - create a repository with an empty initial commit, cd into it
new_repo() { git init -q "$1" && cd "$1" && git commit -q --allow-empty -m init; }


# =============================================================================
section "1. Basic workflow: add, status, pull, merge, conflict, hooks"
# =============================================================================

# upstream: lib.c with lines a..g; upstream.git: the "server"
git init -q upstream
(cd upstream && printf 'a\nb\nc\nd\ne\nf\ng\n' > lib.c && git add . && git commit -qm "initial lib")
git clone -q --bare upstream upstream.git
git -C upstream.git config uploadpack.allowFilter true    # allow blobless clones
git -C upstream remote add origin "$T/upstream.git"
git -C upstream fetch -q
URL=$TURL/upstream.git

# up SED-EXPR MESSAGE - change lib.c upstream, commit and push
up() { (cd "$T/upstream" && sedi "$1" lib.c && git commit -qam "$2" && git push -q origin main); }

# downstream: links upstream's lib.c as src/lib.c
new_repo downstream
# like cp: the directory of FILE must exist (pull and restore create it)
check "add: a missing directory is refused" \
  "$(git filesync add "$URL" src/lib.c -p lib.c 2>&1 | grep -c "^error: directory 'src' does not exist$")" "1"
mkdir src
OUT=$(git filesync add "$URL" src/lib.c -p lib.c 2>&1)
check "--help: basic and advanced commands" \
  "$(git filesync -h | grep -E '^(basic commands|advanced commands):$|^  (status|mv|set|hooks?) ' | cut -c1-8 | oneline)" \
  "basic co   status   mv     advanced   set      hooks  "
check "command help repeats the summary" "$(git filesync add -h | grep -c '^Link a file (or a directory) to the upstream repository\.$')" "1"
check "add stages, like git add" "$(git status --porcelain | oneline)" "A  .git-filesync A  src/lib.c "
check "add: says how to commit" "$(echo "$OUT" | grep -cxE '    git commit|\(it offers the proposed commit message; a copy stays in \.git/FILESYNC_MSG\)')" "2"
check "add: copy of the proposed message" "$(cat .git/FILESYNC_MSG)" "$(cat .git/SQUASH_MSG)"
git commit -q --no-edit
check "add + commit: status clean" "$(st)" ""
check "add + commit: file and entry" "$(git show --name-only --format= HEAD | sort | oneline)" ".git-filesync src/lib.c "
check "registry header: [file] and [dir] bases" \
  "$(sed -n 3p .git-filesync)" "# commit/blob and [dir] commit/tree record the upstream version."
check "add: proposed commit message, with the commit's date" \
  "$(git log -1 --format=%B | sed '/^$/d' | oneline)" \
  "[filesync] Add src/lib.c from $(basename "$T")/upstream@$(git -C "$T/upstream" log -1 --format='%h (%cs)') Upstream: $URL (main:lib.c) "

# the blobless cache fetches missing file contents lazily, which needs
# protocol v2 - git-filesync asks for it even if v0 is configured
git config --global protocol.version 0
check "protocol.version=0 configured: add works" \
  "$( (new_repo "$T/sv0" && FILESYNC_CACHE=$T/cache-v0 git filesync add "$URL" x.c -p lib.c >/dev/null 2>&1; echo $?) )" "0"
git config --global --unset protocol.version

# two upstream commits -> pending; pull lists them in the commit message
up 's/^b$/B/' "Change B"
up 's/^c$/C/' "Change C"
check "pending count, relative path (from subdir)" \
  "$(cd src && git filesync status | grep -cE "^${TAB}pending:[[:space:]]+lib\.c  \(2 commits\)")" "1"
pullc src/lib.c >/dev/null
check "commit msg lists commits" "$(git log -1 --format=%B | grep -c '^- Change')" "2"
check "after pull" "$(st)" ""

# by default a linked file must stay an exact copy: an adaptation is a
# violation, and pull refuses it
sedi 's/^g$/G-local/' src/lib.c
git commit -qam tweak
up 's/^a$/A/' "Change A"
check "not adaptable: an adaptation is not allowed" "$(git filesync status -s)" "P   src/lib.c  (adapted, not adaptable!)"
check "not adaptable: the status names the way out" \
  "$(git filesync status | grep -c 'git filesync set --adaptable <file>...')" "1"
check "not adaptable: pull refuses" "$(rc git filesync pull src/lib.c)" "2"
# adaptable: a committed local adaptation is kept by the next pull (3-way merge)
quiet git filesync set src/lib.c --adaptable && git commit -qm adaptable
check "pending + adapted" "$(stn)" "P   (adapted)"
pullc src/lib.c >/dev/null
check "clean merge result" "$(oneline < src/lib.c)" "A B C d e f G-local "

# local and upstream change of the same line -> conflict
sedi 's/^e$/E-local/' src/lib.c
git commit -qam "local e"
up 's/^e$/E-up/' "Change E"
check "conflict rc" "$(rc git filesync pull src/lib.c)" "1"
check "conflict markers" "$(grep -c '^<<<<<<<' src/lib.c)" "1"
check "conflict: message prepared for git commit" \
  "$(head -1 "$(git rev-parse --git-dir)/SQUASH_MSG" | grep -c '^\[filesync\] Sync src/lib.c from')" "1"
git checkout -q src/lib.c 2>/dev/null
git reset -q --hard
check "git reset drops the prepared message" "$(ls "$(git rev-parse --git-dir)/SQUASH_MSG" 2>/dev/null)" ""
check "... but the copy stays" "$(head -1 .git/FILESYNC_MSG | cut -d' ' -f1-3)" "[filesync] Sync src/lib.c"

# mapped to the local checkout, unpushed upstream commits are seen and warned
git filesync source map "$URL" "$T/upstream" >/dev/null
(cd "$T/upstream" && sedi 's/^f$/F/' lib.c && git commit -qam "unpushed F")
check "local checkout warns unpushed" "$(git filesync status 2>/dev/null | grep -c 'not pushed')" "1"
check "--remote: the server, this once" "$(git filesync status --remote 2>/dev/null | grep -c 'not pushed')" "0"
check "--remote --no-fetch: the cache" "$(git filesync status --remote --no-fetch -s 2>&1 | grep -c 'not pushed')" "0"
check "--remote: the mapping stays" "$(git filesync status 2>/dev/null | grep -c 'not pushed')" "1"
git filesync source map "$URL" --unset >/dev/null
check "unmapped ignores unpushed" "$(git filesync status 2>/dev/null | grep -c 'not pushed')" "0"
(cd "$T/upstream" && git push -q origin main)

# --commit with an older upstream commit syncs backwards (revert)
OLD=$(git -C "$T/upstream" rev-parse HEAD~3)
git reset -q --hard
quiet pullc --commit "$OLD" src/lib.c
check "revert message" "$(git log -1 --format=%B | grep -c 'Reverts upstream')" "1"

# a deleted linked file is missing - never allowed, also for an adaptable
# file; pull refuses it, pull --all leaves it alone
quiet pullc src/lib.c
rm src/lib.c
check "deleted file is missing (a pull with conflicts staged)" "$(git filesync status -s src/lib.c)" " UD src/lib.c  (missing!)"
check "missing: long format" \
  "$(git filesync status src/lib.c | grep -cE "^${TAB}missing:[[:space:]]+src/lib\.c  \(NOT ALLOWED: still linked\)$")" "1"
check "missing: hints" "$(git filesync status src/lib.c | grep -c 'git filesync restore <file>...')" "1"
check "missing: exit code" "$(rc git filesync status --exit-code src/lib.c)" "1"
check "missing in the working tree only: the hooks leave it to status" \
  "$(git filesync hook pre-commit 2>&1)$(git filesync hook pre-push </dev/null 2>&1)" ""
check "pull refuses a missing file" "$(git filesync pull src/lib.c 2>&1)" \
  "error: src/lib.c: missing - bring it back with 'git filesync restore src/lib.c', or remove the link with 'git filesync unlink src/lib.c'"
quiet pullc --all
check "pull --all leaves a missing file alone" \
  "$([ -e src/lib.c ] && echo restored || echo missing)" "missing"
git restore src/lib.c

# hooks: install and remove our own hook files; 'hooks' shows their state
check "hooks: none yet" "$(git filesync hooks | cut -d' ' -f1-3 | oneline)" "pre-commit: not installed pre-push: not installed "
git filesync hooks install >/dev/null
check "hooks installed: pre-commit, pre-push" \
  "$(ls .git/hooks/pre-commit .git/hooks/pre-push .git/hooks/post-merge 2>/dev/null | lines)" "2"
check "hooks: installed" "$(git filesync hooks | oneline)" "pre-commit: installed pre-push: installed "
git filesync hooks uninstall >/dev/null
check "own hooks removed" "$(ls .git/hooks/pre-commit .git/hooks/pre-push .git/hooks/post-merge 2>/dev/null | lines)" "0"
check "install-hooks is 'hooks install' now" "$(rc git filesync install-hooks)" "2"

# foreign hooks: hooks install leaves them alone and prints the lines to add.
# pre-push gets these lines added by hand, a foreign post-merge is none of
# our business; hooks uninstall must remove only our lines.
printf '#!/bin/sh\necho mine\n' > .git/hooks/pre-push
chmod +x .git/hooks/pre-push
check "hooks: a foreign hook" "$(git filesync hooks | grep -c "^pre-push: hook of another tool, without our lines (add them with 'git filesync hooks install --force')$")" "1"
OUT=$(git filesync hooks install 2>/dev/null)
check "foreign pre-push: put our lines before git lfs" \
  "$(echo "$OUT" | grep -c '^pre-push: hook exists, add these lines to .*, before commands that read the pushed refs from stdin (e.g. git lfs pre-push):$')" "1"
echo "$OUT" | sed -n '/^# git-filesync/,/^git_filesync_refs_end$/p' >> .git/hooks/pre-push
printf '#!/bin/sh\necho other\n' > .git/hooks/post-merge
check "foreign post-merge: not shown" "$(git filesync hooks | grep -c post-merge)" "0"
check "foreign post-merge: not mentioned by uninstall" "$(git filesync hooks uninstall | grep -c post-merge)" "0"
check "foreign hook: own lines removed" "$(cat .git/hooks/pre-push)" "$(printf '#!/bin/sh\necho mine')"
check "foreign hook: still executable" "$([ -x .git/hooks/pre-push ] && echo yes)" "yes"
check "foreign hook without snippet untouched" "$(cat .git/hooks/post-merge)" "$(printf '#!/bin/sh\necho other')"
rm -f .git/hooks/pre-push .git/hooks/post-merge

# hooks install --force adds our lines to a foreign hook, right after the #!
# line (before git lfs pre-push, which reads the refs from stdin)
printf '#!/bin/sh\ngit lfs pre-push "$@"\n' > .git/hooks/pre-push
chmod +x .git/hooks/pre-push
check "foreign hook: --force suggested" \
  "$(git filesync hooks install 2>/dev/null | grep -c "^(or run 'git filesync hooks install --force' to add them)$")" "1"
OUT=$(git filesync hooks install --force 2>/dev/null)
check "hooks install --force: lines added" "$(echo "$OUT" | grep -c '^pre-push: lines added to the existing hook$')" "1"
check "hooks install --force: our block first, the rest kept" \
  "$(head -2 .git/hooks/pre-push | cut -c1-14 | oneline)| $(tail -1 .git/hooks/pre-push)" "#!/bin/sh # git-filesync | git lfs pre-push \"\$@\""
check "hooks install --force again: nothing to do" "$(git filesync hooks install --force 2>/dev/null | grep -c 'already installed')" "2"
git filesync hooks uninstall >/dev/null
check "uninstall after --force: foreign lines kept" "$(cat .git/hooks/pre-push)" "$(printf '#!/bin/sh\ngit lfs pre-push "$@"')"
rm -f .git/hooks/pre-push

# hooks of an older version are updated in place, other lines kept
printf '#!/bin/sh\necho mine\n# git-filesync: old\ngit filesync hook pre-push "$@" || [ $? -ne 3 ] || exit 1\nexit 0\n' \
  > .git/hooks/pre-push
check "hooks: an old hook of ours is outdated" "$(git filesync hooks | grep -c '^pre-push: outdated')" "1"
check "hooks install: old hook updated" "$(git filesync hooks install 2>/dev/null | grep -c '^pre-push: updated')" "1"
check "updated hook: new lines, rest kept" "$(sed -n '2,3p;9p' .git/hooks/pre-push | cut -c1-30 | oneline)" \
  "echo mine # git-filesync: checks that th exit 0 "
check "hooks install again: nothing to do" "$(git filesync hooks install 2>/dev/null | grep -c 'already installed')" "2"
git filesync hooks uninstall >/dev/null
rm -f .git/hooks/pre-push

# the post-merge hook of older versions (until 0.27): 'hooks' shows it as
# outdated, hooks install and uninstall remove it - the whole file if it is
# only ours; until then it does nothing
printf '#!/bin/sh\n# git-filesync: old\ngit filesync hook post-merge "$@" </dev/null || true\n' \
  > .git/hooks/post-merge
check "old post-merge: outdated" \
  "$(git filesync hooks | grep -c "^post-merge: outdated (remove with 'git filesync hooks install')$")" "1"
check "old post-merge: does nothing" "$(git filesync hook post-merge 0 2>&1; echo "rc=$?")" "rc=0"
check "old post-merge: hooks install removes it" \
  "$(git filesync hooks install | grep -c '^post-merge: removed (no longer used)$') $(ls .git/hooks/post-merge 2>/dev/null | lines)" "1 0"
check "old post-merge: gone from hooks" "$(git filesync hooks | grep -c post-merge)" "0"
git filesync hooks uninstall >/dev/null
printf '#!/bin/sh\necho other\n# git-filesync: old\ngit filesync hook post-merge "$@" </dev/null || true\n' \
  > .git/hooks/post-merge
check "old post-merge with foreign lines: hooks uninstall keeps them" \
  "$(git filesync hooks uninstall | grep -c '^post-merge: git-filesync lines removed (no longer used), rest of hook kept$') $(cat .git/hooks/post-merge | oneline)" \
  "1 #!/bin/sh echo other "
printf '# git-filesync: old\ngit filesync hook post-merge "$@" </dev/null || true\n' >> .git/hooks/post-merge
check "... and so does hooks install" \
  "$(git filesync hooks install | grep -c '^post-merge: git-filesync lines removed (no longer used), rest of hook kept$') $(cat .git/hooks/post-merge | oneline)" \
  "1 #!/bin/sh echo other "
git filesync hooks uninstall >/dev/null
rm -f .git/hooks/post-merge

# a hook file we wrote (before 0.9.1: ending in exit 0) is rewritten without
# exit 0, so lines appended later (git lfs install's) run
printf '#!/bin/sh\n# git-filesync: old\ngit filesync hook pre-push "$@" || [ $? -ne 3 ] || exit 1\nexit 0\n' \
  > .git/hooks/pre-push
quiet git filesync hooks install
check "own old hook: exit 0 dropped" "$(head -1 .git/hooks/pre-push) $(grep -c '^exit 0' .git/hooks/pre-push)" "#!/bin/sh 0"
check "own old hook: refs block" "$(grep -c git_filesync_refs .git/hooks/pre-push)" "5"
git filesync hooks uninstall >/dev/null

# pre-push: a pushed file synced to an upstream commit that isn't on the
# server (pulled from an unpushed commit of the mapped checkout)
git filesync source map "$URL" "$T/upstream" >/dev/null
(cd "$T/upstream" && echo unpushed >> lib.c && git commit -qam "unpushed line")
check "pull from an unpushed upstream commit" "$(rc pullc --overwrite src/lib.c)" "0"
UNPUSHED=$(git -C "$T/upstream" rev-parse --short=12 HEAD)
PUSH="refs/heads/main $(git rev-parse HEAD) refs/heads/main 0000000000000000000000000000000000000000"
check "pre-push: unpushed upstream commit reported" "$(echo "$PUSH" | git filesync hook pre-push origin x 2>&1 \
  | grep -c "^filesync: src/lib.c: synced from upstream commit $UNPUSHED, which is not on the server")" "1"
check "pre-push: only a warning by default" "$(echo "$PUSH" | rc git filesync hook pre-push origin x)" "0"
check "pre-push: nothing pushed, nothing checked" \
  "$(git filesync hook pre-push origin x </dev/null 2>&1 | grep -c 'not on the server')" "0"
check "pre-push by hand (no arguments): checks HEAD" \
  "$(git filesync hook pre-push </dev/null 2>&1 | grep -c 'not on the server')" "1"
git config filesync.pushCheck off
check "pushCheck=off: no check" "$(echo "$PUSH" | git filesync hook pre-push origin x 2>&1 | grep -c 'not on the server')" "0"
git config filesync.pushCheck error
check "pushCheck=error: refused" "$(echo "$PUSH" | rc git filesync hook pre-push origin x)" "3"

# entries the remote already has are not checked again: those in the
# commit the push replaces ...
KNOWN=$(git rev-parse HEAD)
git commit -q --allow-empty -m "on top"
check "pre-push: entries of the replaced commit skipped" \
  "$(echo "refs/heads/main $(git rev-parse HEAD) refs/heads/main $KNOWN" | rc git filesync hook pre-push origin x)" "0"

# the installed hook: refuses with pushCheck=error, otherwise never blocks
git init -q --bare "$T/downstream-remote.git"
git remote add origin "$T/downstream-remote.git"
git filesync hooks install >/dev/null
check "new hook: no exit 0" "$(grep -c '^exit 0' .git/hooks/pre-push)" "0"
check "installed hook refuses the push" "$(rc git push -q origin HEAD:main)" "1"
check "push --no-verify skips the hook" "$(rc git push -q --no-verify origin HEAD:main)" "0"
# ... and those on the remote's remote-tracking branches (origin/main now)
check "pre-push: entries on the remote's branches skipped" "$(echo "$PUSH" | rc git filesync hook pre-push origin x)" "0"
check "pre-push: ... but checked for another remote" "$(echo "$PUSH" | rc git filesync hook pre-push other x)" "3"
git commit -q --allow-empty -m "after no-verify"
check "failing git-filesync doesn't block a push" "$(rc git -c alias.filesync='!exit 1' push -q origin HEAD:main)" "0"
git commit -q --allow-empty -m "once more"
(cd "$T/upstream" && git push -q origin main)
check "upstream pushed: not reported" "$(echo "$PUSH" | git filesync hook pre-push other x 2>&1 | grep -c 'not on the server')" "0"
check "upstream pushed: push goes through" "$(rc git push -q origin HEAD:main)" "0"
git config --unset filesync.pushCheck
# commands after our block (e.g. git lfs pre-push) still get the pushed refs;
# with nothing on stdin, they get nothing (not a blank line)
printf 'cat > "%s/after-refs"\n' "$T" >> .git/hooks/pre-push
git commit -q --allow-empty -m "for the stdin test"
quiet git push -q origin HEAD:main
check "pre-push: commands after our block get the refs" \
  "$(lines < "$T/after-refs") $(cut -d' ' -f2-3 "$T/after-refs")" "1 $(git rev-parse HEAD) refs/heads/main"
quiet .git/hooks/pre-push origin x </dev/null
check "pre-push: nothing in, nothing restored" "$(wc -c < "$T/after-refs" | tr -d ' ')" "0"
git filesync hooks uninstall >/dev/null
git remote remove origin
git filesync source map "$URL" --unset >/dev/null

# output into a pipe that is closed early
check "broken pipe no traceback" "$(git filesync status 2>&1 | head -1 | grep -c Traceback)" "0"


# =============================================================================
section "2. Line endings: CRLF upstream, repositories with different normalization"
# =============================================================================
cd "$T"

# upstream m has w.c committed with CRLF line endings
git init -q m
(cd m && printf 'a\r\nb\r\nc\r\nd\r\n' > w.c && git add . && git commit -qm init)
git clone -q --bare m m.git
git -C m remote add origin "$T/m.git"
git -C m fetch -q
URL2=$TURL/m.git

# The same scenario for a repository with core.autocrlf=true, one with
# '* text=auto' and one without any normalization: neither add nor pull
# nor a merge may produce eol warnings or spurious changes.
for mode in autocrlf textauto plain; do
  rm -rf s; git init -q s; cd s
  case $mode in
    autocrlf) git config core.autocrlf true ;;
    textauto) echo '* text=auto' > .gitattributes; git add .gitattributes ;;
  esac
  git commit -q --allow-empty -m i
  addc --adaptable "$URL2" w.c
  check "$mode: clean after add" "$(st)" ""

  # upstream change; git's "CRLF will be replaced by LF" must not appear
  (cd ../m && printf 'a\r\nB\r\nc\r\nd\r\n' > w.c && git commit -qam B && git push -q origin main)
  W=$(pullc w.c 2>&1 >/dev/null | grep -c 'will be replaced')
  check "$mode: no eol warnings" "$W" "0"
  check "$mode: clean after pull" "$(st)" ""

  # local adaptation + upstream change -> merge
  sedi 's/^d/D-local/' w.c
  git commit -qam loc
  (cd ../m && printf 'A\r\nB\r\nc\r\nd\r\n' > w.c && git commit -qam A && git push -q origin main)
  check "$mode: merge rc" "$(rc pullc w.c)" "0"
  check "$mode: merged content" "$(git show HEAD:w.c | tr -d '\r' | oneline)" "A B c D-local "
  check "$mode: worktree clean" "$(git status --porcelain)" ""

  # status, diff and the hooks only read: they leave .git/objects alone, also
  # where they compare in this repository's form - checked in a fresh clone,
  # which lacks that form of the synced version (merged above)
  git clone -q --no-local . ../s2 && cd ../s2
  OBJ=$(git count-objects | cut -d' ' -f1)
  quiet git filesync status; quiet git filesync diff; quiet git filesync hook pre-push </dev/null
  check "$mode: status, diff, hook write no objects" "$(git count-objects | cut -d' ' -f1)" "$OBJ"
  cd ../s; rm -rf ../s2

  # reset the upstream for the next mode
  cd ..
  git -C m reset -q --hard HEAD~2
  git -C m push -qf origin main
done


# =============================================================================
section "3. Branch name as --commit"
# =============================================================================
# --commit <branch> must use the branch's current head, not a stale ref
# remembered in the cache clone.

(cd m && git checkout -q -b develop && printf 'x\r\n' > w.c && git commit -qam d1 && git push -q origin develop)
rm -rf s
new_repo s
addc --adaptable "$URL2" w.c
(cd ../m && printf 'y\r\n' > w.c && git commit -qam d2 && git push -q origin develop && git checkout -q main)
quiet pullc --commit develop w.c
check "--commit <branch> gets current head" "$(tr -d '\r' < w.c)" "y"


# =============================================================================
section "4. source map: mappings to local checkouts of an upstream"
# =============================================================================
cd "$T"
check "map is 'source map' now" "$(rc git filesync map)" "2"

# upstream m3 with x.c = v1; checkout coA has an unpushed v2, coB is at v1
git init -q m3
(cd m3 && echo v1 > x.c && git add . && git commit -qm v1)
git clone -q --bare m3 m3.git
URL3=$TURL/m3.git
git clone -q m3.git coA
(cd coA && echo v2 > x.c && git commit -qam v2)
git clone -q m3.git coB

# three repositories linking x.c
for s in sA sB sC; do
  (new_repo $s && addc "$URL3" x.c)
done

# sA -> coA (given as relative path from a subdirectory), sB -> coB
(cd sA && mkdir -p sub && cd sub && git filesync source map "$URL3" ../../coA >/dev/null)
(cd sB && git filesync source map "$URL3" "$T/coB" >/dev/null)
check "map default scope is repo-local" "$(git -C sA config --local --get-regexp '^filesync\.' | lines)" "1"
check "nothing written globally" "$(git config --global --get-regexp '^filesync\.' | lines)" "0"
check "repo A uses checkout A" "$(cd sA && st)" "P"
check "repo B uses checkout B" "$(cd sB && st)" ""
(cd sA && quiet pullc x.c)
check "repo A synced from checkout A" "$(cat sA/x.c)" "v2"

# global mapping (set from sC) -> coA; local mappings take precedence
(cd sC && git filesync source map --global "$URL3" "$T/coA" >/dev/null)
check "global mapping used without local one" \
  "$(cd sC && git filesync status -v | grep -c "via local checkout .*coA)")" "1"
check "local mapping overrides global" "$(cd sB && st)" ""
check "list marks overridden global" \
  "$(cd sB && git filesync source map | grep '^\[global\]' | grep -c overridden)" "1"
(cd sB && git filesync source map "$URL3" --unset >/dev/null)
check "after local unset, global applies" "$(cd sB && st)" "P"
check "local map outside repo fails" "$(rc git filesync source map "$URL3" "$T/coA")" "2"

# the name of a [source] instead of the URL: the mapping belongs to the URL
SRC3=$(git -C sB config -f .git-filesync file.x.c.source)
(cd sB && git filesync source map "$SRC3" "$T/coB" >/dev/null)
check "map SOURCE: mapping for its URL" \
  "$(cd sB && git filesync source map "$URL3" | grep -c "^\[local\] $URL3 -> .*coB$")" "1"
check "map SOURCE: listing by name" "$(cd sB && git filesync source map "$SRC3" | grep -c '^\[local\]')" "1"
(cd sB && git filesync source map "$SRC3" --unset >/dev/null)
check "map SOURCE --unset" "$(git -C sB config --local --get-regexp '^filesync\.' | lines)" "0"
check "map: mistyped source name refused" "$(cd sB && rc git filesync source map no-such-source "$T/coB")" "2"
check "map: nothing written for it" "$(git -C sB config --local --get-regexp '^filesync\.' | lines)" "0"
# the same for add and set --source: a name that is no [source] (e.g. removed
# with its last file) is not taken for a URL
check "add: mistyped source name refused" \
  "$(cd sB && git filesync add no-such-source y.c 2>&1)" \
  "error: 'no-such-source' is neither a URL nor a [source] in .git-filesync"
check "set --source: mistyped source name refused" \
  "$(cd sB && git filesync set x.c --source no-such-source -b main 2>&1 | grep -c "neither a URL nor a \[source\]")" "1"

# a link on the way stays in the mapping, absolute or relative (junction on
# Windows, symlink elsewhere): the path as given, not resolved
LNB=
if command -v cygpath >/dev/null; then
  cmd //c mklink //J "$(cygpath -w "$T/lnB")" "$(cygpath -w "$T/coB")" >/dev/null && LNB=1
elif ln -s "$T/coB" "$T/lnB" 2>/dev/null; then
  LNB=1
fi
if [ -n "$LNB" ]; then
  check "map: a link in the path kept" \
    "$(cd sB && git filesync source map "$URL3" "$T/lnB" | grep -c 'lnB$')" "1"
  check "map: through the link, the checkout used" "$(cd sB && st)" ""
  check "map: a link in a relative path kept" \
    "$(cd sB && git filesync source map "$URL3" ../x/../lnB/. | grep -c '[/\\]lnB$')" "1"
  (cd sB && git filesync source map "$URL3" --unset >/dev/null)
  if command -v cygpath >/dev/null; then cmd //c rmdir "$(cygpath -w "$T/lnB")"; else rm "$T/lnB"; fi
else
  echo "skipped: no symlinks here"
fi

# A mapped repository follows the link's branch in the checkout (refs/heads/main),
# not whatever is checked out there.
(cd sB && git filesync source map "$URL3" "$T/coB" >/dev/null)
(cd coB && git tag v1 && echo v1b > x.c && git commit -qam v1b)         # local, unpushed
check "mapped: local branch commit pending" "$(cd sB && st)" "P"
(cd sB && quiet pullc x.c)
check "mapped: pulled local branch state" "$(cat sB/x.c)" "v1b"

(cd coB && git checkout -q -b feature && echo feat > x.c && git commit -qam feat)
check "mapped: other checked-out branch ignored" "$(cd sB && st)" ""
check "mapped: other checked-out branch warned" \
  "$(cd sB && git filesync status | grep -c "has feature checked out")" "1"
(cd sB && quiet pullc x.c)
check "mapped: pull does not take other branch" "$(cat sB/x.c)" "v1b"

(cd coB && git checkout -q main && git reset -q --hard v1)              # branch moved back
check "mapped: older branch state detected" "$(cd sB && st)" "O"
check "mapped: pull --all leaves an older version out" \
  "$(cd sB && git filesync pull --all 2>&1 | grep -c 'x.c: older than last sync - left out')-$(cat sB/x.c)" "1-v1b"
(cd sB && quiet pullc x.c)
check "mapped: synced back to older state" "$(cat sB/x.c)" "v1"
check "mapped: revert listed in message" "$(git -C sB log -1 --format=%B | grep -c '^- v1b')" "1"

# uncommitted changes in the checkout are warned about, never synced
echo dirty > coB/x.c
check "mapped: uncommitted upstream change warned" \
  "$(cd sB && git filesync status | grep -c 'uncommitted changes')" "1"
check "mapped: uncommitted change not synced" "$(cd sB && st)" ""
(cd coB && git checkout -q -- x.c)

# the checkout is only read: a file whose timestamp changed doesn't make
# git-filesync refresh (rewrite) the checkout's index, as `git diff` would
(cd coB && git update-index -q --refresh; touch -t 202001010000 x.c)
IDX=$(cksum < coB/.git/index)
check "mapped: timestamp change is no uncommitted change" \
  "$(cd sB && git filesync status | grep -c 'uncommitted changes')" "0"
check "mapped: checkout's index not rewritten" "$(cksum < coB/.git/index)" "$IDX"

# branch 'rel' only known as origin/rel in the checkout -> fallback
(cd coA && git push -q origin HEAD:rel)
(cd coB && git fetch -q)
git init -q sD
(cd sD && git commit -q --allow-empty -m i \
  && git filesync source map "$URL3" "$T/coB" >/dev/null \
  && addc -b rel "$URL3" x.c)
check "mapped: falls back to origin/<branch>" "$(cat sD/x.c)" "v2"
check "mapped: fallback noted" "$(cd sD && git filesync status | grep -c 'using origin/rel')" "1"
git filesync source map --global "$URL3" --unset >/dev/null


# =============================================================================
section "5. Offline operation"
# =============================================================================
cd "$T"

# add via a mapping to a server that cannot be reached; without -b the
# branch is taken from the checkout's origin/HEAD
OFF=https://unreachable.invalid/owner/m3.git
(cd coA && git remote set-head origin main >/dev/null 2>&1)
new_repo sOff
git filesync source map "$OFF" "$T/coA" >/dev/null
check "offline add via mapping (no -b)" "$(rc git filesync add "$OFF" x.c)" "0"
check "offline add: branch from checkout" \
  "$(git config -f .git-filesync --get-regexp "^source\..*\.branch" | cut -d" " -f2)" "main"
check "offline add: content from checkout" "$(cat x.c)" "v2"
git commit -q --no-edit

# All commands, including the pre-push hook, with network access forbidden
# (GIT_ALLOW_PROTOCOL=file: any http/https/ssh access fails loudly). Allowed
# on stderr are only the 'not pushed' warning and the hook's 'filesync: ...'
# lines - the push check asks the upstream server, which fails here and is
# reported ("Cloning" its cache first).
(cd "$T/coA" && echo v3 > x.c && git commit -qam v3)
git init -q --bare "$T/sOff-remote.git"
git remote add origin "$T/sOff-remote.git"
git filesync hooks install >/dev/null
ERR=$(
  export GIT_ALLOW_PROTOCOL=file
  {
    git filesync status
    git filesync status --no-fetch
    pullc x.c
    git filesync status
    pullc --all
    git commit -q --allow-empty -m p
    git push -q origin HEAD:main
    git filesync source map
  } 2>&1 >/dev/null | grep -vE 'not pushed|^filesync: |^Cloning '
)
check "offline: no errors/warnings in any command" "$ERR" ""
check "offline: pull got v3 from checkout" "$(cat x.c)" "v3"

# known URL, server gone, but a cache clone exists: add still works
cd "$T"
mv m3.git m3-away.git
new_repo sOff2
check "offline add via cache (no -b)" "$(rc git filesync add "$URL3" x.c)" "0"
check "offline add via cache: content" "$(cat x.c)" "v1"
cd "$T"
mv m3-away.git m3.git


# =============================================================================
section "6. diff / difftool / files that are not adaptable"
# =============================================================================
cd "$T"

# Fake difftool: prints "TOOL <dir of LOCAL> <REMOTE>", so the checks see
# which files would be compared (LOCAL lives in a temp dir named after the
# synced version, REMOTE is the working file or a temp copy).
git config --global difftool.fake.cmd 'echo "TOOL $(basename "$(dirname "$LOCAL")") $REMOTE"'
git config --global diff.tool fake

# upstream m4 (only reachable via mapping) with lib/foo.c and lib/bar.h;
# s4 links them as src/foo.c (adaptable) and src/bar.h
git init -q m4
(cd m4 && mkdir lib && printf 'a\nb\nc\nd\ne\n' > lib/foo.c && printf 'x\n' > lib/bar.h \
  && git add . && git commit -qm init)
new_repo s4
git filesync source map file:///nowhere/m4.git "$T/m4" >/dev/null
mkdir src
addc --adaptable file:///nowhere/m4.git src/foo.c -p lib/foo.c
addc file:///nowhere/m4.git src/bar.h -p lib/bar.h

# diff: synced version <-> local file
check "diff: nothing when clean" "$(git filesync diff)" ""
sedi 's/^b$/B-local/' src/foo.c
git commit -qm 'adapt foo' src/foo.c
check "diff: shows local change" "$(git filesync diff | changes)" "-b +B-local "
check "diff: labels" "$(git filesync diff | grep -E '^(---|\+\+\+)' | oneline)" "--- synced/src/foo.c +++ local/src/foo.c "
check "diff: options after --" "$(git filesync diff -- --stat | head -1 | tr -s ' ')" " src/foo.c | 2 +-"

# --for-upstream: a patch that applies upstream, also after it moved on
git filesync diff --for-upstream > ../p4.patch
check "diff --for-upstream applies upstream" "$(cd ../m4 && git apply --check ../p4.patch && echo ok)" "ok"
check "diff --for-upstream: upstream paths, a/ b/" \
  "$(git filesync diff --committed --for-upstream | grep -E '^(---|\+\+\+)' | oneline)" "--- a/lib/foo.c +++ b/lib/foo.c "
check "diff --for-upstream not with --upstream" "$(rc git filesync diff --upstream --for-upstream)" "2"
(cd ../m4 && sedi 's/^e$/E-up/' lib/foo.c && git commit -qam "Change E")
check "diff --upstream" "$(git filesync diff --upstream | changes)" "-e +E-up "
check "apply -3 after upstream moved" \
  "$(cd ../m4 && git apply -3 ../p4.patch >/dev/null 2>&1 && sed -n 2p lib/foo.c; git reset -q --hard)" "B-local"

# difftool: the working file itself is passed, --upstream uses temp copies
check "difftool: real working file" "$(git filesync difftool -y src/foo.c | tr '\\' / \
  | grep -cE "^TOOL synced-$(git -C ../m4 rev-parse --short HEAD~1) .*/s4/src/foo\.c$")" "1"
check "difftool --upstream: temp copy" "$(git filesync difftool -y --upstream | grep -c "upstream-")" "1"

# difftool asks per file like 'git difftool' (bar.h comes before foo.c)
echo z >> src/bar.h
OUT=$(printf 'y\nn\n' | git filesync difftool)
check "difftool prompt: y then n" "$(echo "$OUT" | grep -c 'TOOL ') $(echo "$OUT" | grep -c 'TOOL.*bar.h')" "1 1"
check "difftool prompt text" "$(echo "$OUT" | grep -c "Viewing (2/2): 'src/foo.c'")" "1"
check "difftool prompt: Enter = yes" "$(printf '\n\n' | git filesync difftool | grep -c 'TOOL ')" "2"
check "difftool prompt: q quits" "$(printf 'q\n' | git filesync difftool | grep -c 'TOOL ')" "0"
check "difftool prompt: EOF quits" "$(git filesync difftool </dev/null | grep -c 'TOOL ')" "0"
check "difftool -y: no prompt" "$(git filesync difftool -y </dev/null | grep -c 'TOOL ')" "2"
check "difftool with file: asks too, like git difftool" "$(printf 'n\n' | git filesync difftool src/foo.c | grep -c 'TOOL ')" "0"
check "difftool -y --prompt: the last counts" "$(printf 'n\n' | git filesync difftool -y --prompt src/foo.c | grep -c 'TOOL ')" "0"
git config difftool.prompt false
check "difftool.prompt=false respected" "$(git filesync difftool </dev/null | grep -c 'TOOL ')" "2"
check "difftool --prompt beats difftool.prompt=false" "$(printf 'n\n' | git filesync difftool --prompt src/foo.c | grep -c 'TOOL ')" "0"
git config --unset difftool.prompt
check "difftool prompt names tool" "$(printf 'q\n' | git filesync difftool | grep -c "Launch 'fake'")" "1"
git checkout -q -- src/bar.h

# src/bar.h is not adaptable: any change of it is a violation
check "not adaptable, clean: no violation" "$(st src/bar.h)" ""
echo y >> src/bar.h
check "violation reported (uncommitted)" "$(git filesync status -s src/bar.h)" "  M src/bar.h  (not adaptable!)"
check "violation in long format" \
  "$(git filesync status src/bar.h | grep -cE "^${TAB}modified:[[:space:]]+src/bar\.h  \(NOT ALLOWED: not adaptable\)")" "1"
check "violation exit code" "$(rc git filesync status --exit-code src/bar.h)" "1"
check "pull refuses to merge into a file not adaptable" "$(rc pullc src/bar.h)" "2"
check "refusal: how to go on (uncommitted: pull --overwrite or git restore)" \
  "$(pullc src/bar.h 2>&1 | grep -c "discard them with 'git filesync restore -SW src/bar.h', or sync anyway with 'git filesync pull --overwrite src/bar.h'; only the uncommitted ones: 'git restore -SW src/bar.h'$")" "1"
check "pull --all continues after the refusal" "$(pullc --all 2>&1 | grep -c '^error:')" "0"
check "adaptable file merged by --all" "$(sed -n 2p src/foo.c; sed -n 5p src/foo.c)" "$(printf 'B-local\nE-up')"
git commit -qm "adapt bar" src/bar.h
check "violation (committed)" "$(git filesync status -s src/bar.h)" "    src/bar.h  (adapted, not adaptable!)"
check "refusal (committed): pull --overwrite or set --adaptable" \
  "$(pullc src/bar.h 2>&1 | grep -c "discard them with 'git filesync restore -SW src/bar.h', or sync anyway with 'git filesync pull --overwrite src/bar.h'; or allow them with 'git filesync set --adaptable src/bar.h'$")" "1"
check "status: restore hint for a file not adaptable" \
  "$(git filesync status src/bar.h | grep -c 'use "git filesync restore -SW <file>..." to discard them')" "1"

# restore: back to the synced upstream version, like git restore (default:
# working tree; -S: the index; -S -W: both); nothing committed
OUT=$(git filesync restore src/bar.h)
check "restore: said so" "$(echo "$OUT" | grep -c '^src/bar.h: restored (nowhere/m4@')" "1"
check "restore: working tree is the base" "$(git filesync diff src/bar.h)" ""
check "restore: index untouched" "$(git status --porcelain src/bar.h)" " M src/bar.h"
check "restore again: nothing to do" "$(git filesync restore src/bar.h)" "src/bar.h: nothing to restore"
git checkout -q -- src/bar.h
quiet git filesync restore -S src/bar.h
check "restore -S: only the index" "$(git status --porcelain src/bar.h)" "MM src/bar.h"
check "restore -S: staged is the base" "$(git diff --cached HEAD~1 -- src/bar.h)" ""
git reset -q --hard
quiet git filesync restore -SW src/bar.h
check "restore -SW: both" "$(git status --porcelain src/bar.h)" "M  src/bar.h"
check "restore -SW again: nothing to do" "$(git filesync restore -SW src/bar.h)" "src/bar.h: nothing to restore"
git reset -q --hard
rm src/bar.h
quiet git filesync restore src
check "restore DIR: deleted file back" "$(git filesync diff src/bar.h) $(ls src/bar.h)" " src/bar.h"
git reset -q --hard
check "restore: not linked" "$(rc git filesync restore README)" "2"

# pull --overwrite restores the upstream version, in files adaptable or not
quiet pullc --overwrite src/bar.h
check "pull --overwrite restores" "$(cat src/bar.h)" "x"
check "overwrite commit message" "$(git log -1 --format=%s)" \
  "[filesync] Restore src/bar.h from nowhere/m4@$(git -C ../m4 log -1 --format='%h (%cs)' -- lib/bar.h)"
check "after overwrite clean" "$(st src/bar.h)" ""
sedi 's/^a$/A-local/' src/foo.c
git commit -qm 'adapt a' src/foo.c
quiet pullc --overwrite src/foo.c
check "--overwrite discards in an adaptable file" "$(git filesync diff)" ""
sedi 's/^a$/A-local/' src/foo.c
git commit -qm 'adapt a again' src/foo.c
check "pull --all --overwrite: an up-to-date file too" "$(rc pullc --all --overwrite)-$(git filesync diff)" "0-"


# =============================================================================
section "7. .git-filesync registry: sources, rm, unlink, mv, commit consistency"
# =============================================================================
# (continues in s4)

# files from one upstream share one [source]; add accepts the source name
check "one [source] for files of one upstream" \
  "$(git config -f .git-filesync --get-regexp '^source\..*\.url' | lines)" "1"
SRC=$(git config -f .git-filesync --get-regexp '^source\..*\.url' | sed 's/^source\.\(.*\)\.url .*/\1/')
(cd ../m4 && printf 'n\n' > lib/new.h && sedi 's/^d$/D-up/' lib/foo.c && git add . && git commit -qm "add new.h")
# add only stages; the proposed message is prepared for a plain git commit
mkdir include
OUT=$(git filesync add "$SRC" include/new.h -p lib/new.h 2>&1)
check "add by source name" "$?" "0"
check "add by source name: same source" "$(git config -f .git-filesync file.include/new.h.source)" "$SRC"
check "add: staged, not committed" "$(git status --porcelain | oneline)" "M  .git-filesync A  include/new.h "
check "add: message prepared for git commit" \
  "$(head -1 "$(git rev-parse --git-dir)/SQUASH_MSG" | grep -c "^\[filesync\] Add include/new.h from $SRC@")" "1"

git commit -q
check "add: plain git commit takes the message" "$(git log -1 --format=%s | grep -c '^\[filesync\] Add include/new.h from')" "1"
check "commit drops the prepared message" "$(ls "$(git rev-parse --git-dir)/SQUASH_MSG" 2>/dev/null)" ""
check "registry committed with link" "$(git show --name-only --format= HEAD | sort | oneline)" ".git-filesync include/new.h "

# mv: moves file and entry
check "mv rc" "$(rc git filesync mv include/new.h include/renamed.h)" "0"
check "mv: file moved" "$(ls include)" "renamed.h"
check "mv: link moved (staged, not yet committed)" "$(git filesync status -s include/renamed.h)" " A  include/renamed.h"
check "mv: old entry gone" "$(git config -f .git-filesync --get-regexp '^file\.include/new\.h\.' | lines)" "0"
git commit -qm mv

# directories: add and mv put files into existing ones only, like cp and
# git mv; add DIR may create DIR itself; pull and restore recreate them
check "mv: a missing directory is refused, like git mv" \
  "$(git filesync mv include/renamed.h nope/r.h 2>&1)-$(git status --porcelain)" \
  "error: destination directory does not exist, source=include/renamed.h, destination=nope/r.h-"
printf '*.gen\n' > .git/info/exclude
echo own > own.gen
check "add: an ignored file is linked and staged like any other" \
  "$(rc git filesync add --adaptable "$SRC" own.gen -p lib/foo.c) $(git status --porcelain own.gen)" "0 A  own.gen"
git reset -q --hard && rm -f own.gen .git/info/exclude
check "mv: NEW/ must be an existing directory, like git mv" \
  "$(git filesync mv include/renamed.h r.h/ 2>&1)-$([ -e r.h ] && echo created)" \
  "error: destination directory does not exist, source=include/renamed.h, destination=r.h/-"
check "mv: NEW/ an existing directory" "$(git filesync mv -n include/renamed.h src/)" \
  "would move include/renamed.h -> src/renamed.h"
check "add: FILE/ for an upstream file must be an existing directory, like cp" \
  "$(git filesync add "$SRC" newdir/ -p lib/foo.c 2>&1)-$([ -e newdir ] && echo created)" \
  "error: directory 'newdir' does not exist-"
check "add: FILE/ an existing directory" "$(git filesync add -n "$SRC" include/ -p lib/foo.c | grep -c '^would link include/foo.c ')" "1"
check "add: a file where the directory should be" \
  "$(git filesync add -n "$SRC" include/renamed.h/x.h -p lib/foo.c 2>&1 | grep -c "^error: cannot add 'include/renamed.h/x.h': 'include/renamed.h' is not a directory$")" "1"
check "add DIR: a missing parent directory is refused" \
  "$(git filesync add -n "$SRC" nope/lib -p lib 2>&1 | grep -c "^error: directory 'nope' does not exist$")" "1"
check "add DIR: DIR itself may be new" "$(git filesync add -n "$SRC" newdir -p lib | grep -c '^would link newdir/ -> .*, 3 files: 3 fetched')" "1"
check "add DIR --per-file: DIR itself may be new" "$(git filesync add -n --per-file "$SRC" newdir -p lib | grep -c '^would link newdir/')" "3"
rm -r include
check "restore: recreates a missing directory" "$(rc git filesync restore include/renamed.h) $(cat include/renamed.h)" "0 n"
git rm -q -r include && git commit -qm "include gone, its entry kept"
check "deletion committed: still missing" "$(git filesync status -s include/renamed.h)" "  D include/renamed.h  (missing!)"
check "deletion committed: pull refuses" "$(rc git filesync pull include/renamed.h)-$([ -e include ] && echo created)" "2-"
check "deletion committed: restore brings it back" \
  "$(rc git filesync restore include/renamed.h) $(cat include/renamed.h) $(git filesync status -s include/renamed.h)" "0 n   A include/renamed.h"
git reset -q --hard HEAD~1

# unlink: removes the entry, keeps the file; the last unlink removes the registry
{ printf '# my own note\n\n'; cat .git-filesync; } > "$T/reg" && cp "$T/reg" .git-filesync
git commit -qam "own comment"
check "unlink rc" "$(rc git filesync unlink include/renamed.h)" "0"
check "unlink: own comment and layout kept" "$(head -2 .git-filesync | oneline)" "# my own note  "
check "unlink: file kept" "$(cat include/renamed.h)" "n"
check "unlink: entry removed" "$(git filesync status include/renamed.h 2>&1 | grep -c 'not linked')" "1"
check "unlink: source kept while used" "$(git config -f .git-filesync --get-regexp '^source\.' | lines)" "2"
git commit -qm unlink
git filesync unlink src/foo.c src/bar.h >/dev/null
check "unlink all: registry removed" "$([ -e .git-filesync ] && echo exists || echo gone)" "gone"
check "unlink all: removal staged" "$(git status --porcelain .git-filesync)" "D  .git-filesync"
git reset -q --hard

# rm: removes file and entry, both staged, like git rm; refused (for all
# files) with uncommitted changes unless -f
echo more >> src/foo.c
check "rm: refused with uncommitted changes" "$(git filesync rm src 2>&1)" \
  "error: src/foo.c: has uncommitted changes - use -f to remove it anyway"
check "rm: refused, nothing removed" "$(ls src | oneline) $(git status --porcelain | oneline)" "bar.h foo.c   M src/foo.c "
check "rm -n" "$(git filesync rm -n -f src | sort | oneline)" "would remove src/bar.h would remove src/foo.c "
quiet git filesync rm -f src/foo.c
check "rm -f: file and entry removed, staged" "$(git status --porcelain | oneline)" "M  .git-filesync D  src/foo.c "
check "rm: entry gone" "$(git config -f .git-filesync --get-regexp '^file\.src/foo\.c\.' | lines)" "0"
rm src/bar.h
check "rm: file gone already" "$(git filesync rm src/bar.h)" "removed src/bar.h"
check "rm: last one removes the registry" "$(git status --porcelain | oneline)" "D  .git-filesync D  src/bar.h D  src/foo.c "
git reset -q --hard

# a new [source] is keyed 'owner/repo' after its URL; another URL with the
# same key gets a number appended instead of reusing the existing source
check "source key from URL" "$SRC" "nowhere/m4"
git filesync source map file:///other/nowhere/m4.git "$T/m4" >/dev/null
check "add: output shows the new key" \
  "$(git filesync add file:///other/nowhere/m4.git include/other.h -p lib/bar.h 2>&1 | grep -c '^linked include/other.h -> nowhere/m4-2:lib/bar.h (main)')" "1"
check "same key, other URL: own source" \
  "$(git config -f .git-filesync source.nowhere/m4-2.url)" "file:///other/nowhere/m4.git"
check "same key, other URL: existing source unchanged" \
  "$(git config -f .git-filesync source.nowhere/m4.url)" "file:///nowhere/m4.git"
check "same key, other URL: file uses the new source" \
  "$(git config -f .git-filesync file.include/other.h.source)" "nowhere/m4-2"
git reset -q --hard

# the source is found by URL, whatever its key; status and pull show the key
BASE=$(git rev-parse HEAD)
git config -f .git-filesync --rename-section source.nowhere/m4 source.mylib
git config -f .git-filesync file.src/foo.c.source mylib
git config -f .git-filesync file.src/bar.h.source mylib
git commit -qam "rename source"
check "status -v: source key as label" \
  "$(git filesync status -v | grep -c 'src/foo.c *(from mylib:lib/foo.c (main, adaptable)')" "1"
quiet pullc src/foo.c
check "pull: source key in commit message" \
  "$(git log -1 --format=%s)" "[filesync] Sync src/foo.c from mylib@$(git -C ../m4 log -1 --format='%h (%cs)' -- lib/foo.c)"
addc file:///nowhere/m4.git include/x.h -p lib/bar.h
check "add finds the source by URL, not by key" \
  "$(git config -f .git-filesync file.include/x.h.source)" "mylib"
check "add by URL: no new source" "$(git config -f .git-filesync --get-regexp '^source\..*\.url' | lines)" "1"

# add over an existing, different file: refused by default; --adaptable
# links it as it is, the differences count as adaptations
echo mine > include/y.h
check "add existing, different file: refused" \
  "$(git filesync add mylib include/y.h -p lib/bar.h 2>&1 | grep -c '^error: include/y.h: differs from upstream .* - use --adaptable to keep it')" "1"
check "add refused: not linked" "$(git config -f .git-filesync file.include/y.h.path)" ""
addc --adaptable mylib include/y.h -p lib/bar.h
check "add existing file: subject" "$(git log -1 --format=%s | sed 's/@[0-9a-f]* ([0-9-]*)$//')" "[filesync] Link include/y.h to mylib"
check "add existing file: notes" \
  "$(git log -1 --format=%B | grep -cE '^(Contains local modifications|Adaptable: local adaptations allowed)')" "2"
check "add existing file: committed as is" "$(git show HEAD:include/y.h)" "mine"
check "add existing file: warned" \
  "$(git filesync add -n --force --adaptable mylib include/y.h -p lib/bar.h 2>&1 | grep -c '^warning: include/y.h differs from upstream .*local adaptations')" "1"
# --overwrite replaces it with the upstream version; --force: it is linked already
check "add --overwrite of a linked file needs --force" "$(rc git filesync add --overwrite mylib include/y.h -p lib/bar.h)" "2"
quiet git filesync add --force --overwrite mylib include/y.h -p lib/bar.h
git commit -q --no-edit
check "add --overwrite: upstream content" "$(cat include/y.h)" "$(git -C ../m4 show main:lib/bar.h)"
check "add --overwrite: unmodified" "$(st include/y.h)" ""
check "add --overwrite: message" \
  "$(git log -1 --format=%B | sed 's/@[0-9a-f]* ([0-9-]*)$//' | grep -cE '^(\[filesync\] Relink include/y.h to mylib|The existing file was replaced by the upstream version\.)$')" "2"

# pull never commits, so never starts an editor
(cd ../m4 && sedi 's/^D-up$/D-up2/' lib/foo.c && git commit -qam "foo up2")
check "pull: no editor, exit 0" "$(GIT_EDITOR=false rc git filesync pull src/foo.c)" "0"
git reset -q --hard "$BASE"
check "pull: each file synced, then once staged (like add)" \
  "$(git filesync pull src/foo.c | grep '^src/foo.c: ' | hx | oneline)" "src/foo.c: synced (X -> X, 2 commits) src/foo.c: staged. Commit with: "
check "pull: staged" "$(git status --porcelain | oneline)" "M  .git-filesync M  src/foo.c "
git reset -q --hard "$BASE"


# =============================================================================
section "8. Colors"
# =============================================================================
# (continues in s4)

ESC=$(printf '\033')
check "no color when piped" "$(git filesync status | grep -c "$ESC")" "0"
check "--color=always" "$(git filesync status --color=always | grep -q "$ESC" && echo yes)" "yes"
check "--color alone: always, like git" "$(git filesync status --color | grep -q "$ESC" && echo yes)" "yes"
check "--color takes no path as its value" "$(rc git filesync status --color src/foo.c)" "0"
check "-h: --color[=WHEN], as it is taken" "$(git filesync status -h | grep -c -- '--color\[=WHEN\]')" "2"
check "color.ui=always via git -c" "$(git -c color.ui=always filesync status | grep -q "$ESC" && echo yes)" "yes"
check "color.filesync=never beats color.ui" \
  "$(git -c color.ui=always -c color.filesync=never filesync status | grep -c "$ESC")" "0"
check "NO_COLOR" "$(NO_COLOR=1 git -c color.ui=always filesync status | grep -c "$ESC")" "0"
check "colored error on stderr" "$(git filesync pull nothere --color=always 2>&1 | grep -c "${ESC}\[1;31merror:")" "1"
check "--color before the action: kept" \
  "$(git filesync hooks --color=always uninstall | grep -c "$ESC")" "2"
# argparse colors the help from Python 3.14 on - then as --color says, also piped
if "$PYTHON" -c 'import argparse, inspect, sys; sys.exit("color" not in inspect.signature(argparse.ArgumentParser).parameters)'; then
  check "-h --color=always: colored, also piped" "$(git filesync status -h --color=always | grep -c "$ESC" | grep -vc '^0$')" "1"
  check "-h piped: no colors" "$(git filesync status -h | grep -c "$ESC")" "0"
fi


# =============================================================================
section "9. status like 'git status', pull like 'git pull'"
# =============================================================================
cd "$T"

# upstream m5 with a.c .. e.c (lines 1..5), all linked in s5; e.c is not
# adaptable, the others are
git init -q m5
(cd m5 && for f in a b c d e; do printf '1\n2\n3\n4\n5\n' > $f.c; done && git add . && git commit -qm i)
new_repo s5
git filesync source map file:///nowhere/m5.git "$T/m5" >/dev/null
for f in a b c d; do
  quiet git filesync add --adaptable file:///nowhere/m5.git $f.c
done
quiet git filesync add file:///nowhere/m5.git e.c
git commit -qm link
check "status: clean summary" "$(git filesync status)" "nothing to sync, all 5 linked files unmodified"
check "status -s: nothing when clean" "$(git filesync status -s)" ""

# one file per combination of the three status columns:
#   a.c  pending                 d.c  pending + uncommitted change
#   b.c  pending + adapted       e.c  adapted (not adaptable -> violation)
#   c.c  adapted + uncommitted change
(cd ../m5 && sedi 's/^5$/5-up/' a.c b.c d.c && git commit -qam up)
sedi 's/^1$/1-adapt/' b.c c.c e.c; git commit -qam adapt          # committed adaptations
sedi 's/^3$/3-wip/' c.c d.c                                          # uncommitted changes
check "status -s: three columns" "$(git filesync status -s | tr '\n' '|')" \
  "P   a.c|P   b.c  (adapted)|  M c.c  (adapted)|P M d.c|    e.c  (adapted, not adaptable!)|"

# long format: sections like git status
OUT=$(git filesync status)
check "status: upstream section" "$(echo "$OUT" | grep -A5 '^Upstream changes to sync:' | grep -cE "^${TAB}pending:")" "3"
check "status: upstream hints, diff first" "$(echo "$OUT" | grep -A2 '^Upstream changes to sync:' | sed 1d | oneline)" \
  '  (use "git filesync diff --upstream <file>..." to see what pull would bring)   (use "git filesync pull <file>..." to sync) '
check "status: commit count" "$(echo "$OUT" | grep -cE "^${TAB}pending:[[:space:]]+b\.c  \(1 commit\)")" "1"
check "status: adapted section" "$(echo "$OUT" | grep -A6 '^Locally adapted files:' | grep -cE "^${TAB}adapted:")" "3"
check "status: not-allowed note on adapted" "$(echo "$OUT" | grep -cE "^${TAB}adapted:[[:space:]]+e\.c  \(NOT ALLOWED: not adaptable\)")" "1"
check "status: not staged section" "$(echo "$OUT" | grep -A5 '^Changes not staged for commit:' | grep -cE "^${TAB}modified:")" "2"
check "status: no 'nothing to sync' when pending" "$(echo "$OUT" | grep -c 'nothing to sync')" "0"
check "status: exit code 0 like git" "$(rc git filesync status)" "0"
check "status --exit-code" "$(rc git filesync status --exit-code)" "1"
check "status: advice.statusHints=false" "$(git -c advice.statusHints=false filesync status | grep -c '(use ')" "0"
check "status -v: all files listed" \
  "$(git filesync status -v | grep -A6 '^Linked files:' | grep -cE "^${TAB}(unmodified|adapted):")" "5"

# pull refuses to overwrite uncommitted changes (like git pull)
check "pull refuses uncommitted changes" "$(rc pullc d.c)" "2"
check "pull refusal message" "$(pullc d.c 2>&1 | grep -c "would be overwritten by pull - commit or stash them first ('git stash'")" "1"
check "refused pull leaves file alone" "$(oneline < d.c)" "1 2 3-wip 4 5 "
check "--autostash is gone" "$(rc pullc --autostash d.c)" "2"
check "--remote is gone" "$(rc git filesync status --remote)" "2"
quiet pullc b.c
check "pull merges committed adaptation" "$(oneline < b.c)" "1-adapt 2 3 4 5-up "

# pull only stages, like git merge --squash; a plain git commit takes the
# proposed message
OUT=$(git filesync pull a.c)
check "pull: staged, not committed" "$(git status --porcelain a.c .git-filesync | oneline)" "M  .git-filesync M  a.c "
check "pull: says how to commit" "$(echo "$OUT" | grep -cx '    git commit')" "1"
check "--no-commit and --no-edit are gone" "$(rc git filesync pull --no-commit a.c)|$(rc git filesync pull --no-edit a.c)" "2|2"
git commit -q
check "pull: plain git commit takes the message" \
  "$(git log -1 --format=%B | grep -cE '^(\[filesync\] Sync a\.c from |- up \()')" "2"

# diff --committed: without uncommitted changes; diff exit code passed on
check "diff --committed: adaptations only" \
  "$(git filesync diff --committed -- --stat | tail -1 | grep -o '[0-9]* files changed')" "3 files changed"
check "diff --committed: no wip" "$(git filesync diff --committed c.c | grep -c 3-wip)" "0"
check "diff: includes wip" "$(git filesync diff c.c | grep -c 3-wip)" "1"
check "diff -- --exit-code: no difference" "$(rc git filesync diff a.c -- --exit-code)" "0"
check "diff -- --exit-code: difference" "$(rc git filesync diff c.c -- --exit-code)" "1"

# one pull, one commit: the files share it, each with a section of its own
(cd ../m5 && sedi 's/^4$/4-up/' a.c b.c && git commit -qam up4)
N=$(git rev-list --count HEAD)
quiet pullc a.c b.c
check "pull of two files: one commit" "$(( $(git rev-list --count HEAD) - N ))" "1"
check "pull of two files: subject" "$(git log -1 --format=%s | sed 's/ from .*//')" "[filesync] Sync 2 files"
check "pull of two files: a section each" "$(git log -1 --format=%B | grep -cE '^Sync (a|b)\.c from ')" "2"
check "pull of two files: both in the commit" "$(git show --name-only --format= HEAD | LC_ALL=C sort | oneline)" ".git-filesync a.c b.c "
# a merge conflict in one of them: nothing committed, the others stay staged
(cd ../m5 && sedi 's/^1$/1-up/' a.c b.c && git commit -qam up3)
N=$(git rev-list --count HEAD)
OUT=$(pullc a.c b.c); RC=$?
check "conflict: nothing committed, exit 1" "$(( $(git rev-list --count HEAD) - N ))-$RC" "0-1"
check "conflict: the others staged" "$(git status --porcelain a.c b.c .git-filesync | oneline)" "M  .git-filesync M  a.c  M b.c "
check "conflict: how to go on" "$(echo "$OUT" | grep -cE '^    (git add b\.c|git commit)$')" "2"
printf '1-both\n2\n3\n4-up\n5-up\n' > b.c
git add b.c && git commit -q --no-edit
check "conflict resolved: one commit for both" "$(git log -1 --format=%B | grep -cE '^Sync (a|b)\.c from ')" "2"


# =============================================================================
section "10. Robustness: unsafe registry paths, special file names, odd entries"
# =============================================================================
cd "$T"

# upstream m6: a.txt, sub/s.txt and a file name with glob characters
git init -q m6
(cd m6 && mkdir sub && echo a > a.txt && echo s > sub/s.txt && echo f > 'f[1].txt' \
  && git add . && git commit -qm i)
M6=$(git -C m6 rev-parse HEAD)
B6=$(git -C m6 rev-parse HEAD:a.txt)
new_repo s6
git filesync source map file:///nowhere/m6.git "$T/m6" >/dev/null

# hand-written registry with entries pointing outside the work tree or into .git
printf '[source "m6"]\n\turl = file:///nowhere/m6.git\n\tbranch = main\n' > .git-filesync
for f in ../outside.txt "$T/abs.txt" .git/hooks/post-commit; do
  printf '[file "%s"]\n\tsource = m6\n\tpath = a.txt\n\tcommit = %s\n\tblob = %s\n' "$f" "$M6" "$B6" >> .git-filesync
done
git add .git-filesync
git commit -qm "unsafe entries"
check "unsafe paths: pull fails" "$(rc pullc --all)" "2"
check "unsafe paths: nothing written" "$(ls ../outside.txt "$T/abs.txt" .git/hooks/post-commit 2>/dev/null | lines)" "0"
check "unsafe paths: status errors" "$(git filesync status -s 2>/dev/null | grep -c '^E')" "3"
check "unsafe paths: removal hint" "$(git filesync status 2>&1 | grep -c 'remove-section')" "3"
git rm -q .git-filesync
git commit -qm "drop unsafe entries"

# the same paths given on the command line
check "add into .git refused" "$(rc git filesync add file:///nowhere/m6.git .git/x -p a.txt)" "2"
check "add outside refused" "$(rc git filesync add file:///nowhere/m6.git ../x -p a.txt)" "2"
# an upstream file added to an existing directory goes into it, like cp
mkdir d
quiet git filesync add file:///nowhere/m6.git d -p a.txt
check "add FILE into existing directory" "$(git config -f .git-filesync file.d/a.txt.path)" "a.txt"
git reset -q --hard
# an upstream directory links the files below it
check "upstream path is a directory" "$(git filesync add -n --per-file file:///nowhere/m6.git x.txt -p sub | cut -d' ' -f1-5)" \
  "would link x.txt/s.txt -> nowhere/m6:sub/s.txt"
check "upstream path with backslashes (copied on Windows)" \
  "$(git filesync add -n file:///nowhere/m6.git x.txt -p '.\sub\s.txt' | cut -d' ' -f1-5)" \
  "would link x.txt -> nowhere/m6:sub/s.txt"
addc file:///nowhere/m6.git a.txt
check "mv outside refused" "$(rc git filesync mv a.txt ../moved.txt)" "2"
check "mv outside: file stays" "$(ls a.txt ../moved.txt 2>/dev/null)" "a.txt"
check "map --unset without URL" "$(rc git filesync source map --unset)" "2"

# wildcard characters in a file name are taken literally: 'f[1].txt' must
# not match the unrelated file f1.txt
echo other > f1.txt
git add f1.txt
quiet fsd add file:///nowhere/m6.git 'f[1].txt'
git commit -qm link
echo changed > f1.txt
check "glob chars: other file's change not attributed" "$(fsd status -s 'f[1].txt' | cut -c1-3)" ""
(cd ../m6 && echo f2 > 'f[1].txt' && git commit -qam f2)
quiet fsd pull 'f[1].txt'; quiet git commit --no-edit
check "glob chars: pull commits only the file" \
  "$(git show --name-only --format= HEAD | LC_ALL=C sort | oneline)" ".git-filesync f[1].txt "
check "glob chars: other file stays uncommitted" "$(git status --porcelain f1.txt)" " M f1.txt"
git checkout -q -- f1.txt

# 'adaptable' without a value is true, as everywhere in git config
echo local >> a.txt
git commit -qam adapt
check "adapted, not adaptable" "$(git filesync status -s a.txt)" "    a.txt  (adapted, not adaptable!)"
sedi '/^\[file "a.txt"\]/a\
adaptable' .git-filesync
check "bare 'adaptable' means true" "$(git filesync status -s a.txt)" "    a.txt  (adapted)"
git checkout -q -- .git-filesync

# synced version not readable -> warning, not a silent 'adapted'; --overwrite recovers
git config -f .git-filesync 'file.f[1].txt.blob' 0123456789abcdef0123456789abcdef01234567
check "base unavailable: warned" \
  "$(git filesync status 2>&1 | grep -c 'synced version 0123456789ab not available')" "1"
quiet fsd pull --overwrite 'f[1].txt'; quiet git commit --no-edit
check "base unavailable: --overwrite recovers" "$(fsd status -s 'f[1].txt' | cut -c1-3)" ""

# mapped checkout with a remote but no origin/HEAD: the default branch is a
# guess (the checked-out branch), and add says so
cd "$T"
git clone -q m6 co6
(cd co6 && git remote set-head origin -d && git checkout -q -b feature)
new_repo s7
git filesync source map file:///nowhere/m6.git "$T/co6" >/dev/null
check "default branch guessed: warned" \
  "$(git filesync add file:///nowhere/m6.git a.txt 2>&1 | grep -c "using its checked-out branch 'feature'")" "1"


# =============================================================================
section "11. Recorded commit: the one that produced the synced version"
# =============================================================================
# The registry records the upstream commit that last changed the file, not
# the branch tip; commits not touching the file are ignored everywhere.
cd "$T"

# m7.git (bare) and checkout co7: "f v1" changes f.txt, "other 1" only o.txt
git init -q --bare m7.git
git -C m7.git config uploadpack.allowFilter true
git clone -q m7.git co7 2>/dev/null
(cd co7 && echo v1 > f.txt && echo o1 > o.txt && git add . && git commit -qm "f v1" \
  && echo o2 > o.txt && git commit -qam "other 1" && git push -q origin main)
URL7=$TURL/m7.git

# rec - the commit recorded for f.txt
rec() { git config -f .git-filesync file.f.txt.commit; }

new_repo s8
addc "$URL7" f.txt
check "add (new file): commit that changed the file" "$(rec)" "$(git -C ../co7 rev-parse HEAD~1)"
quiet git filesync add --force "$URL7" f.txt
check "relink unchanged file: registry unchanged" "$(git status --porcelain)" ""
quiet git filesync add --force --commit "$(git -C ../co7 rev-parse HEAD)" "$URL7" f.txt
check "add --commit tip: commit that changed the file" "$(rec)" "$(git -C ../co7 rev-parse HEAD~1)"

# "f v2" changes f.txt, "other 2" does not
(cd ../co7 && echo v2 > f.txt && git commit -qam "f v2" && echo o3 > o.txt && git commit -qam "other 2" \
  && git push -q origin main)
check "status counts only commits changing the file" "$(git filesync status | grep -c '(1 commit)')" "1"
quiet pullc f.txt
check "pull: commit that changed the file" "$(rec)" "$(git -C ../co7 rev-parse HEAD~1)"
check "pull message: names that commit" \
  "$(git log -1 --format=%s | grep -c "@$(git -C ../co7 log -1 --format='%h (%cs)' HEAD~1)$")" "1"
check "pull message: only commits changing the file" \
  "$(git log -1 --format=%B | grep '^- ' | tr '\n' '|')" "- f v2 ($(git -C ../co7 log -1 --format='%h, %cs' HEAD~1))|"
check "pull message: a date next to every commit id, the subject's too" \
  "$(git log -1 --format=%B | grep -cE '@[0-9a-f]+ \([0-9]{4}-[0-9]{2}-[0-9]{2}\)$|^Upstream changes since [0-9a-f]+ \([0-9]{4}-[0-9]{2}-[0-9]{2}\):$')" "2"

# mapped: unpushed commits matter only if they change the file
git filesync source map "$URL7" "$T/co7" >/dev/null
(cd ../co7 && echo o4 > o.txt && git commit -qam "other unpushed")
check "unpushed commit not touching the file: no warning" "$(git filesync status 2>&1 | grep -c 'not pushed')" "0"
check "unpushed other commit: still up to date" "$(st)" ""
(cd ../co7 && echo v3 > f.txt && git commit -qam "f unpushed")
check "unpushed change of the file: warned" "$(git filesync status 2>&1 | grep -c 'not pushed')" "1"
git filesync source map "$URL7" --unset >/dev/null


# =============================================================================
section "12. Git LFS: upstream / downstream / both / neither, via mapping and via cache"
# =============================================================================
cd "$T"

if git lfs version >/dev/null 2>&1; then
  git lfs install --skip-repo >/dev/null

  # Every combination of: d.txt in LFS upstream (ulfs), in LFS downstream
  # (dlfs), upstream accessed via mapping or via cache clone (via).
  # Content must always be the real file, storage must follow the repository's
  # .gitattributes, diff and merge must work on the resolved content.
  for ulfs in yes no; do
    # upstream ml (checkout) / ml.git (bare): d.txt with lines l1..l5
    rm -rf ml ml.git
    git init -q --bare ml.git
    git clone -q ml.git ml 2>/dev/null
    (cd ml && { [ $ulfs = yes ] && git lfs track d.txt >/dev/null; true; } \
       && printf 'l1\nl2\nl3\nl4\nl5\n' > d.txt && git add . && git commit -qm v1 && git push -q origin main 2>/dev/null)

    for dlfs in yes no; do
      for via in map cache; do
        tag="lfs upstream=$ulfs downstream=$dlfs via=$via"
        lfs_count=$([ $dlfs = yes ] && echo 1 || echo 0)   # expected LFS pointers downstream

        # fresh repository (and fresh cache) linking d.txt
        rm -rf sl "$T/cache"; git init -q sl; cd sl
        [ $dlfs = yes ] && git lfs track d.txt >/dev/null && git add .gitattributes
        git commit -q --allow-empty -m i
        [ $via = map ] && git filesync source map "$TURL/ml.git" "$T/ml" >/dev/null
        addc --adaptable "$TURL/ml.git" d.txt
        check "$tag: content after add" "$(head -1 d.txt)" "l1"
        check "$tag: downstream storage" "$(git cat-file -p HEAD:d.txt | head -1 | grep -c git-lfs)" "$lfs_count"
        check "$tag: clean" "$(st)" ""

        # upstream change of l5, local change of l1 -> diff and merge
        (cd "$T/ml" && sedi 's/^l5$/L5-up/' d.txt && git commit -qam l5 && git push -q origin main 2>/dev/null)
        sedi 's/^l1$/L1-local/' d.txt
        git commit -qam loc
        check "$tag: diff" "$(git filesync diff | changes)" "-l1 +L1-local "
        check "$tag: diff --upstream" "$(git filesync diff --upstream | changes)" "-l5 +L5-up "
        quiet pullc d.txt
        check "$tag: merged" "$(oneline < d.txt)" "L1-local l2 l3 l4 L5-up "
        check "$tag: committed storage" "$(git cat-file -p HEAD:d.txt | head -1 | grep -c git-lfs)" "$lfs_count"
        check "$tag: after merge (adapted, clean worktree)" "$(stn) $(git status --porcelain)" "    (adapted) "

        # add over an existing file: an older upstream version differs from
        # the base (the head), the same content doesn't (LFS or not);
        # --overwrite takes the upstream version, stored as configured here
        cd ..; rm -rf sl2; git init -q sl2; cd sl2
        [ $dlfs = yes ] && git lfs track d.txt >/dev/null && git add .gitattributes
        printf 'l1\nl2\nl3\nl4\nl5\n' > d.txt
        git add .
        git commit -qm i
        [ $via = map ] && git filesync source map "$TURL/ml.git" "$T/ml" >/dev/null
        check "$tag: add over an older version: differs from the head" \
          "$(git filesync add "$TURL/ml.git" d.txt 2>&1 | grep -c '^error: d.txt: differs from upstream')" "1"
        git reset -q --hard
        quiet git filesync add --overwrite "$TURL/ml.git" d.txt
        git commit -q --no-edit
        check "$tag: add --overwrite: upstream content" "$(oneline < d.txt)" "l1 l2 l3 l4 L5-up "
        check "$tag: add --overwrite: storage" "$(git cat-file -p HEAD:d.txt | head -1 | grep -c git-lfs)" "$lfs_count"
        check "$tag: add --overwrite: clean" "$(st)" ""
        quiet git filesync unlink d.txt; git commit -qam unlink
        check "$tag: add over the same content: no warning" \
          "$(git filesync add "$TURL/ml.git" d.txt 2>&1 | grep -c 'differs')" "0"
        cd ..

        # reset the upstream for the next combination
        (cd ml && git reset -q --hard HEAD~1 && git push -qf origin main 2>/dev/null)
      done
    done
  done

  # LFS content unavailable -> clear error instead of a pointer file
  rm -rf sl "$T/cache"
  new_repo sl
  (cd ../ml && git lfs track d.txt >/dev/null && git add . && git commit -qm lfs && git push -q origin main 2>/dev/null)
  ERR=$(GIT_LFS_SKIP_SMUDGE=1 git filesync add "$TURL/ml.git" d.txt 2>&1)
  check "lfs unavailable: add fails" "$(echo "$ERR" | grep -c 'stored in Git LFS')" "1"
  check "lfs unavailable: no pointer file written" "$([ -e d.txt ] && echo written || echo none)" "none"

  # a mapped checkout without the LFS object: fetched into a temporary
  # store, nothing written into the checkout's .git/lfs
  git clone -q "$TURL/ml.git" "$T/mlfull" 2>/dev/null
  GIT_LFS_SKIP_SMUDGE=1 git clone -q "$TURL/ml.git" "$T/mlnolfs" 2>/dev/null
  rm -rf "$T/mlnolfs/.git/lfs"
  cd "$T" && new_repo slmap
  git filesync source map "$TURL/ml.git" "$T/mlnolfs" >/dev/null
  addc "$TURL/ml.git" d.txt
  check "lfs via mapping, object missing there: content" "$(cat d.txt)" "$(cat "$T/mlfull/d.txt")"
  check "lfs via mapping, object missing there: checkout untouched" \
    "$([ -e "$T/mlnolfs/.git/lfs" ] && echo written || echo none)" "none"
  cd "$T/sl"

  # pre-push hook shared with git lfs: our block first (as hooks install
  # says) - LFS must still get the pushed refs and upload its objects
  cd "$T"
  git init -q --bare lfsremote.git
  new_repo slh
  git lfs install --local >/dev/null 2>&1
  git lfs track '*.bin' >/dev/null
  head -c 2000 /dev/urandom > a.bin
  git add . && git commit -qm lfs
  git remote add origin "$T/lfsremote.git"
  { echo '#!/bin/sh'
    git filesync hooks install 2>/dev/null | sed -n '/^# git-filesync/,/^git_filesync_refs_end$/p'
    tail -n +2 .git/hooks/pre-push; } > hook.new
  mv hook.new .git/hooks/pre-push && chmod +x .git/hooks/pre-push
  quiet git push origin main
  N=$(find "$T/lfsremote.git/lfs/objects" -type f 2>/dev/null | lines)
  if [ "$N" = 0 ] && ! grep -q 'git lfs pre-push' .git/hooks/pre-push; then
    echo "skip: git lfs install wrote no pre-push hook"
  else
    check "hook with git lfs: our block first, LFS objects uploaded" "$N" "1"
  fi
else
  echo "skip Git LFS tests (git-lfs not installed)"
fi


# =============================================================================
section "13. Tags: files pinned to a tag"
# =============================================================================
cd "$T"

# m9.git (bare, the server) and checkout co9: t.c with lines 1..3, tag v1
git init -q --bare m9.git
git -C m9.git config uploadpack.allowFilter true
git clone -q m9.git co9 2>/dev/null
(cd co9 && printf '1\n2\n3\n' > t.c && git add . && git commit -qm v1 && git tag v1 \
  && git push -q origin main v1)
URL9=$TURL/m9.git

new_repo s9
addc --tag v1 "$URL9" t.c
SRC9=$(git config -f .git-filesync --get-regexp '^source\..*\.url' | sed 's/^source\.\(.*\)\.url .*/\1/')
check "add --tag: the source has the branch, the file the tag" \
  "$(git config -f .git-filesync --get-regexp '^source\.' | cut -d' ' -f1 | sed 's/.*\.//' | sort | oneline)$(git config -f .git-filesync file.t.c.tag)" "branch url v1"
check "add --tag: message names the tag" "$(git log -1 --format=%B | grep -c "^Upstream: $URL9 (v1:t.c)$")" "1"
check "status -v shows the tag" "$(git filesync status -v | grep -c '(tag v1 on main)')" "1"

# a newer commit on the branch doesn't concern the pinned file
(cd ../co9 && sedi 's/^3$/3b/' t.c && git commit -qam "on main" && git push -q origin main)
check "tag: branch commits ignored" "$(st)" ""

# the tag is in the cache: nothing is fetched, works without the server
mv ../m9.git ../m9-away.git
check "tag: no fetch needed (server gone)" "$(git filesync status 2>&1)" "nothing to sync, 1 linked file unmodified"
mv ../m9-away.git ../m9.git

# new tag v2: set --tag stages the change, the missing tag is fetched
(cd ../co9 && git tag v2 && git push -q origin v2)
git filesync set t.c --tag v2 >/dev/null
check "set --tag: tag replaced" "$(git config -f .git-filesync file.t.c.tag)" "v2"
check "set --tag: registry staged" "$(git status --porcelain .git-filesync)" "M  .git-filesync"
git commit -qm "pin v2"
check "new tag: pending" "$(st)" "P"
quiet pullc t.c
check "pull to the new tag" "$(oneline < t.c)" "1 2 3b "

# with a mapped checkout the tag is taken from there, its branch ignored
git filesync source map "$URL9" "$T/co9" >/dev/null
(cd ../co9 && sedi 's/^1$/1c/' t.c && git commit -qam "after v2")
check "mapped: branch ignored" "$(st)" ""
check "mapped: no checked-out warning for a tag" "$(git filesync status 2>&1 | grep -c 'checked out')" "0"
(cd ../co9 && git tag v3)
git filesync set t.c --tag v3 >/dev/null
check "mapped: tag from the checkout" "$(st)" "P"
git filesync source map "$URL9" --unset >/dev/null
check "tag unknown on the server: error" "$(st)" "E"

# back to following the branch: set --no-tag; a tag not upstream is refused
check "set --tag: a missing tag is refused" "$(rc git filesync set t.c --tag v9)" "2"
check "set: --tag and --no-tag exclude each other" "$(rc git filesync set t.c --tag v2 --no-tag)" "2"
git filesync set t.c --no-tag >/dev/null
check "set --no-tag: follows the branch again" "$(git config -f .git-filesync file.t.c.tag)|$(st)" "|"
check "source set -b needs the branch" "$(rc git filesync source set "$SRC9" -b)" "2"
check "source set-tag is gone" "$(rc git filesync source set-tag "$SRC9" v2)" "2"
check "source set-url / set-branch are gone" "$(rc git filesync source set-url "$SRC9" x)$(rc git filesync source set-branch "$SRC9" main)" "22"
git commit -qm "follow main"

# a tag in a [source] (before 0.14) is an error, with a hint
git config -f .git-filesync "source.$SRC9.tag" v1
check "tag in a source: error" "$(st)|$(git filesync status 2>&1 | grep -c "tag in \[source \"$SRC9\"\] is no longer supported")" "E|1"
git checkout -q .git-filesync


# =============================================================================
section "14. source: list, rename and change sources"
# =============================================================================
# (continues in s9)

check "source: lists the keys" "$(git filesync source)" "$SRC9"
check "source -v" "$(git filesync source -v)" "$(printf '%s\t%s (main, 1 file)' "$SRC9" "$URL9")"
check "source: unknown name" "$(rc git filesync source set nope --url file:///x)" "2"

git filesync source rename "$SRC9" lib9 >/dev/null
check "rename: section renamed" "$(git config -f .git-filesync source.lib9.url)" "$URL9"
check "rename: files follow" "$(git config -f .git-filesync file.t.c.source)" "lib9"
check "rename: old section gone" "$(git config -f .git-filesync --get-regexp "^source\.$SRC9\." | lines)" "0"
check "rename: status works" "$(st)" ""
git commit -qm "rename source"

git filesync source set lib9 --url "$URL9/" >/dev/null
check "source set --url" "$(git config -f .git-filesync source.lib9.url)" "$URL9/"
check "source set --url: status works" "$(st)" ""
check "source set NAME: shows it" "$(git filesync source set lib9)" "git filesync source set lib9 --url $URL9/ -b main"
check "source set: the command again changes nothing" "$(eval "$(git filesync source set lib9)")" "nothing to change"
check "source set --list" "$(git filesync source set --list | cut -d' ' -f5 | oneline)" "lib9 "
check "source set: no name" "$(rc git filesync source set)" "2"
check "source set -n" "$(git filesync source set -n lib9 --url "$URL9")-$(git config -f .git-filesync source.lib9.url)" \
  "would: source lib9: url $URL9/ -> $URL9-$URL9/"
check "source rename -n" "$(git filesync source rename -n lib9 x)-$(git config -f .git-filesync source.lib9.url)" \
  "would rename lib9 -> x-$URL9/"

# set -b: another branch of the same upstream for some files - they move to
# the source for URL and branch (created); a source left without files is
# removed; one that would duplicate another is refused
(cd ../co9 && git push -q origin main:dev)
quiet git filesync add lib9 u.c -p t.c
git commit -qm "u.c"
quiet git filesync set u.c -b dev
SRCD=$(git config -f .git-filesync file.u.c.source)
check "set -b: a new source for the branch" \
  "$(git config -f .git-filesync source.$SRCD.branch) $(git config -f .git-filesync source.$SRCD.url) $(git config -f .git-filesync file.t.c.source)" "dev $URL9/ lib9"
check "set -b: a missing branch is refused" "$(rc git filesync set u.c -b nope)" "2"
check "source set -b: duplicate refused" "$(rc git filesync source set "$SRCD" -b main)" "2"
check "rename: existing name refused" "$(rc git filesync source rename "$SRCD" lib9)" "2"
check "set -b back: joins the source again, the empty one goes" \
  "$(git filesync set u.c -b main -n)" "would: u.c: source $SRCD -> lib9"
git commit -qm "u.c on dev"

# add by name: exactly that source; -b may only repeat its branch. A tag
# pins the file, the source stays as it is.
quiet git filesync add "$SRCD" w.c -p t.c
check "add by name: that source" "$(git config -f .git-filesync file.w.c.source)" "$SRCD"
check "add by name, other branch: refused" "$(rc git filesync add -b main "$SRCD" x.c -p t.c)" "2"
check "add by name, same branch repeated" "$(rc git filesync add -b dev "$SRCD" y.c -p t.c)" "0"
quiet git filesync add --tag v1 lib9 v1.c -p t.c
check "add by name with a tag: the file pinned" \
  "$(git config -f .git-filesync file.v1.c.source) $(git config -f .git-filesync file.v1.c.tag)" "lib9 v1"
check "add by name with a tag: content at the tag" "$(oneline < v1.c)" "1 2 3 "
quiet git filesync add --force --overwrite --tag v2 lib9 v1.c -p t.c
check "relink with another tag" "$(git config -f .git-filesync file.v1.c.tag)" "v2"
printf '[source "dup"]\n\turl = %s\n\tbranch = main\n' "$URL9" >> .git-filesync
quiet git filesync add dup v.c -p t.c
check "add by name: that source, not an equal one" "$(git config -f .git-filesync file.v.c.source)" "dup"

# add by URL: the source with that URL and branch (default: remote HEAD)
quiet git filesync add "$URL9" a.c -p t.c
check "add by URL, default branch: source reused" "$(git config -f .git-filesync file.a.c.source)" "lib9"
quiet git filesync add "$URL9" b.c -p t.c --tag v1
check "add by URL + tag: the branch's source, the file pinned" \
  "$(git config -f .git-filesync file.b.c.source) $(git config -f .git-filesync file.b.c.tag)" "lib9 v1"
check "two adds: both messages prepared" \
  "$(grep -cE '^\[filesync\] Add (a|b)\.c from' "$(git rev-parse --git-dir)/SQUASH_MSG")" "2"
quiet git filesync add "$URL9/" c.c -p t.c -b dev
check "add by URL + branch: that source" "$(git config -f .git-filesync file.c.c.source)" "$SRCD"
check "add -b: a missing branch is an error" "$(rc git filesync add "$URL9" e.c -p t.c -b nope)" "2"
git reset -q --hard

# a SQUASH_MSG of git's own (e.g. merge --squash) gets the proposal too;
# the copy in .git/FILESYNC_MSG is rewritten each time, the path shown
# relative to the current directory
echo "squashed" > "$(git rev-parse --git-dir)/SQUASH_MSG"
quiet git filesync add "$URL9" f.c -p t.c
check "foreign SQUASH_MSG: proposal added" \
  "$(head -1 .git/SQUASH_MSG) $(grep -c '^\[filesync\] Add f\.c from' .git/SQUASH_MSG)" "squashed 1"
mkdir sub
check "subdirectory: copy shown relative to it" \
  "$(cd sub && git filesync add "$URL9" g.c -p t.c | grep -c 'a copy stays in \.\./\.git/FILESYNC_MSG)$')" "1"
git commit -q
check "commit takes all proposals" "$(git log -1 --format=%B | grep -cE '^squashed$|^\[filesync\] Add (f|sub/g)\.c ')" "3"
check "the copy stays, rewritten" "$(head -1 .git/FILESYNC_MSG) $(ls .git/FILESYNC_* | oneline)" "squashed .git/FILESYNC_MSG "
git reset -q --hard HEAD~1

# adds and a pull go into one commit, with all their proposals
cd "$T"
new_repo s9c
addc "$URL9" t.c --commit v1
check "linked at v1: pending" "$(st)" "P"
quiet git filesync add "$URL9" u.c -p t.c
check "pull despite another uncommitted entry" "$(rc git filesync pull t.c)" "0"
git commit -q
check "one commit: files of add and pull" "$(git show --name-only --format= HEAD | sort | oneline)" ".git-filesync t.c u.c "
check "one commit: both proposals" "$(git log -1 --format=%B | grep -cE '^\[filesync\] (Add u\.c|Sync t\.c) from')" "2"


# =============================================================================
section "15. Files renamed or deleted upstream"
# =============================================================================
cd "$T"

# m10.git (bare, via the blobless cache) and checkout co10:
# lib/r.c (lines a..i) and lib/gone.c
git init -q --bare m10.git
git -C m10.git config uploadpack.allowFilter true
git clone -q m10.git co10 2>/dev/null
(cd co10 && mkdir lib && printf 'a\nb\nc\nd\ne\nf\ng\nh\ni\n' > lib/r.c && echo x > lib/gone.c \
  && git add . && git commit -qm init && git push -q origin main)
URL10=$TURL/m10.git

new_repo s10
addc --adaptable "$URL10" r.c -p lib/r.c
addc "$URL10" gone.c -p lib/gone.c
SRC10=$(git config -f .git-filesync file.r.c.source)

# r.c: renamed with a change, then changed again; gone.c: deleted
(cd ../co10 && git mv lib/r.c lib/renamed.c && sedi 's/^b$/B/' lib/renamed.c \
  && git commit -qm "rename r" && sedi 's/^i$/I/' lib/renamed.c && git commit -qam "change I" \
  && git rm -q lib/gone.c && git commit -qm "drop gone" && git push -q origin main)
check "renamed upstream: short code" "$(st r.c)" "R"
check "renamed upstream: long format" \
  "$(git filesync status r.c | grep -cE "^${TAB}renamed:[[:space:]]+r\.c  \(lib/r\.c -> lib/renamed\.c, 2 commits\)")" "1"
check "deleted upstream: short code" "$(st gone.c)" "X"
check "deleted upstream: unlink hint" "$(git filesync status | grep -c 'git filesync unlink <file>')" "1"
# a patch for upstream applies to its current path, also after a rename there
sedi 's/^e$/E-local/' r.c
git filesync diff --for-upstream r.c > "$T/r.patch"
check "diff --for-upstream: the upstream path after a rename" \
  "$(grep -c '^+++ b/lib/renamed.c$' "$T/r.patch") $(cd ../co10 && git apply -3 "$T/r.patch" >/dev/null 2>&1 && grep -c E-local lib/renamed.c)" "1 1"
(cd ../co10 && git reset -q --hard)
git checkout -q r.c
check "deleted upstream: status rc 0" "$(rc git filesync status)" "0"
check "deleted upstream: --exit-code" "$(rc git filesync status --exit-code gone.c)" "1"

# pull follows the rename; a committed adaptation is merged across it
sedi 's/^e$/e-local/' r.c
git commit -qam adapt
quiet pullc r.c
check "pull follows rename: path updated" "$(git config -f .git-filesync file.r.c.path)" "lib/renamed.c"
check "pull follows rename: merged" "$(oneline < r.c)" "a B c d e-local f g h I "
check "pull follows rename: message" \
  "$(git log -1 --format=%B | grep -cE '^(Upstream: .*\(main:lib/renamed.c\)|Renamed upstream: lib/r.c -> lib/renamed.c|- rename r .*|- change I .*)$')" "4"
check "after rename: only adapted" "$(stn r.c)" "    (adapted)"

# pull refuses a deleted file and says how to proceed
check "pull refuses deleted file" "$(rc pullc gone.c)" "2"
check "deleted: hint" "$(git filesync pull gone.c 2>&1 | grep -c "keep the file with 'git filesync unlink gone.c'")" "1"
check "deleted: file untouched" "$(cat gone.c)" "x"
check "deleted: --commit with an older revision" \
  "$(rc pullc --commit "$(git -C ../co10 rev-parse HEAD~1)" gone.c)" "0"

# renamed twice; a pure rename commits only the registry
(cd ../co10 && git mv lib/renamed.c lib/again.c && git commit -qm "rename again" \
  && git mv lib/again.c lib/final.c && git commit -qm "and again" && git push -q origin main)
check "chained rename" "$(git filesync status r.c | grep -c 'lib/renamed.c -> lib/final.c, 2 commits')" "1"
quiet pullc r.c
check "pure rename: path updated" "$(git config -f .git-filesync file.r.c.path)" "lib/final.c"
check "pure rename: commit has only the registry" "$(git show --name-only --format= HEAD)" ".git-filesync"
check "pure rename: then only adapted" "$(stn r.c)" "    (adapted)"


# =============================================================================
section "16. Dry runs: pull --dry-run, add / unlink / mv -n"
# =============================================================================
# (continues in s10)

(cd ../co10 && sedi 's/^g$/G-up/' lib/final.c && git commit -qam "change G" && git push -q origin main)
BEFORE=$(git rev-parse HEAD)
check "pull --dry-run: reports" "$(git filesync pull --dry-run r.c | hx)" \
  "r.c: would sync (X -> X, 1 commit; adaptations merged cleanly)"
check "pull --dry-run: nothing changed" "$(git rev-parse HEAD) $(git status --porcelain)" "$BEFORE "
sedi 's/^g$/g-local/' r.c
git commit -qam "local g"
check "pull --dry-run: conflict reported" "$(git filesync pull --dry-run r.c | grep -c '1 merge conflict(s)')" "1"
check "pull --dry-run: rc" "$(rc git filesync pull --dry-run r.c)" "0"
check "pull --dry-run: file untouched" "$(grep -c '^<<<<<<<' r.c)" "0"
git reset -q --hard HEAD~1

check "add -n" "$(git filesync add -n "$URL10" new.c -p lib/final.c)" \
  "would link new.c -> $SRC10:lib/final.c (main), fetched, based on $(git -C ../co10 rev-parse --short HEAD)"
check "add -n: nothing written" "$(ls new.c 2>/dev/null; git status --porcelain)" ""
check "unlink -n" "$(git filesync unlink -n r.c)" "would unlink r.c"
check "mv -n" "$(git filesync mv -n r.c moved.c)" "would move r.c -> moved.c"
check "-n: nothing changed" "$(ls r.c) $(git status --porcelain)" "r.c "


# =============================================================================
section "17. add DIR --per-file: each file of an upstream directory, --include / --exclude"
# =============================================================================
cd "$T"

# m11 (only via mapping): api/ with .proto files, tests and a README; docs/
git init -q m11
(cd m11 && mkdir -p api/v1 api/test docs \
  && for f in api/a.proto api/v1/b.proto api/v1/b_test.proto api/test/t.proto api/README.md docs/x.md; do
       echo "$f" > $f; done && git add . && git commit -qm init)
new_repo s11
git filesync source map file:///nowhere/m11.git "$T/m11" >/dev/null

# PROTO - the options linking the .proto files of api/ as proto/
PROTO=(-p api --include '*.proto' --exclude '*_test.proto' --exclude test/)
addc --per-file file:///nowhere/m11.git proto "${PROTO[@]}"
check "add DIR: files linked" \
  "$(git config -f .git-filesync --get-regexp '^file\..*\.path' | LC_ALL=C sort | oneline)" \
  "file.proto/a.proto.path api/a.proto file.proto/v1/b.proto.path api/v1/b.proto "
check "add DIR: content" "$(cat proto/v1/b.proto)" "api/v1/b.proto"
check "add DIR: one commit" "$(git show --name-only --format= HEAD | LC_ALL=C sort | oneline)" \
  ".git-filesync proto/a.proto proto/v1/b.proto "
check "add DIR: message" "$(git log -1 --format=%B | sed '/^$/d; s/@[0-9a-f]* ([0-9-]*)$/@X/' | oneline)" \
  "[filesync] Add 2 files from nowhere/m11@X Upstream: file:///nowhere/m11.git (main:api/) - proto/a.proto - proto/v1/b.proto "
check "add DIR: status clean" "$(st)" ""

# a new upstream file: the same add links only that one
(cd ../m11 && echo c > api/c.proto && git add . && git commit -qm c)
OUT=$(git filesync add --per-file nowhere/m11 proto "${PROTO[@]}" 2>&1)
git commit -q --no-edit
check "add DIR again: linked ones skipped" "$(echo "$OUT" | grep -c '^2 files already linked, skipped')" "1"
check "add DIR again: new file committed" "$(git show --name-only --format= HEAD | LC_ALL=C sort | oneline)" \
  ".git-filesync proto/c.proto "
check "add DIR again: subject" "$(git log -1 --format=%s | sed 's/@.*//')" "[filesync] Add proto/c.proto from nowhere/m11"
check "add DIR: nothing new" "$(git filesync add --per-file nowhere/m11 proto "${PROTO[@]}" 2>&1)" \
  "3 files already linked, skipped (use --force to relink)"

# mv OLD... DIR: several into an existing directory, like git mv; all or none
mkdir -p moved
check "mv several: NEW must be a directory" \
  "$(git filesync mv proto/a.proto proto/c.proto x.proto 2>&1)" "error: destination 'x.proto' is not a directory"
check "mv several: all or none" \
  "$(git filesync mv proto/a.proto nope.proto moved 2>&1)-$(git status --porcelain)" "error: 'nope.proto' is not linked-"
check "mv several: one target twice is refused, like git mv" \
  "$(git filesync mv proto/a.proto proto/v1/../a.proto moved 2>&1)" \
  "error: multiple sources for the same target, source=proto/a.proto, destination=moved/a.proto"
check "mv several -n" "$(git filesync mv -n proto/a.proto proto/v1/b.proto moved | oneline)" \
  "would move proto/a.proto -> moved/a.proto would move proto/v1/b.proto -> moved/b.proto "
quiet git filesync mv proto/a.proto proto/v1/b.proto moved/
check "mv several: moved with their links" \
  "$(git config -f .git-filesync --get-regexp '^file\.moved/.*\.path' | LC_ALL=C sort | oneline)-$(ls moved | oneline)" \
  "file.moved/a.proto.path api/a.proto file.moved/b.proto.path api/v1/b.proto -a.proto b.proto "
git reset -q --hard && rm -rf moved

# an existing, different file: refused, or with --adaptable linked as it
# is; '/x.md' is anchored at the directory
mkdir docs && echo mine > docs/x.md
check "add DIR: an existing, different file is refused" "$(rc fsd add --per-file nowhere/m11 docs --include /x.md)" "2"
quiet fsd add --per-file --adaptable nowhere/m11 docs --include /x.md && git commit -q --no-edit
check "add DIR: existing file kept" "$(cat docs/x.md)" "mine"
check "add DIR: existing file adapted" "$(stn docs)" "    (adapted)"
check "add DIR: subject for an existing file" "$(git log -1 --format=%s | sed 's/@.*//')" "[filesync] Link docs/x.md to nowhere/m11"
check "add DIR --overwrite: existing file replaced" \
  "$(fsd add --per-file -n --force --overwrite nowhere/m11 docs --include /x.md | grep -c 'replacing the existing file')" "1"

# pattern forms
check "pattern '**/v1/*'" "$(git filesync add -n --per-file nowhere/m11 all -p api --include '**/v1/*' | lines)" "2"
check "pattern 'test/' (directory)" "$(git filesync add -n --per-file nowhere/m11 all -p api --include 'test/' | cut -d' ' -f3)" "all/test/t.proto"
check "pattern 'v?/b*.proto'" "$(git filesync add -n --per-file nowhere/m11 all -p api --include 'v?/b[_.]*' | lines)" "2"
check "patterns need an upstream directory" "$(rc git filesync add --per-file nowhere/m11 x -p api/a.proto --include '*')" "2"
check "whole upstream repository (docs/x.md already linked)" \
  "$(fsd add --per-file -n nowhere/m11 . -p / --exclude '*.proto' | grep '^would' | cut -d' ' -f3 | oneline)" "api/README.md "

# the script itself, synced into the repository and run via a repo alias
mkdir tools && cp "$S" tools/git-filesync.py
git config alias.fs "!$PYTHON tools/git-filesync.py"
check "repo alias to a copy of the script, from a subdirectory" "$(cd proto && git fs status -s v1/b.proto; echo $?)" "0"


# =============================================================================
section "18. pull -b / --tag: another branch or tag, once; newer tags"
# =============================================================================
cd "$T"

# m12.git (bare, via the cache) and checkout co12: a.c b.c c.c (lines 1..5).
# v1.0; v1.1 changes line 5 of a.c and b.c; v2.0-rc1 changes a.c
git init -q --bare m12.git
git -C m12.git config uploadpack.allowFilter true
git clone -q m12.git co12 2>/dev/null
(cd co12 && printf '1\n2\n3\n4\n5\n' > a.c && cp a.c b.c && cp a.c c.c && git add . \
  && git commit -qm v1 && git tag v1.0 \
  && sedi 's/^5$/5-v11/' a.c b.c && git commit -qam "v1.1 change" && git tag v1.1 \
  && sedi 's/^5-v11$/5-rc/' a.c && git commit -qam "rc change" && git tag v2.0-rc1 \
  && git push -q origin main --tags)
URL12=$TURL/m12.git

new_repo s12
for f in a b c; do addc --adaptable --tag v1.0 "$URL12" $f.c; done
SRC12=$(git config -f .git-filesync file.a.c.source)

# a pin points at no newer tags (status can't know whether they matter);
# source versions lists them by their place in the commit graph, on the
# source's branch - names are opaque, so a pre-release counts like any tag
check "pinned: no hint at newer tags (status -v, pull)" \
  "$(git filesync status -v | grep -c newest) $(git filesync pull --all 2>&1 | grep -c '^hint: .*pinned')" "0 0"
check "source -v: the branch" "$(git filesync source -v)" "$(printf '%s\t%s (main, 3 files)' "$SRC12" "$URL12")"
check "source versions: by the commit graph" \
  "$(git filesync source versions "$SRC12" | sed 1d | sed -E 's/  .*//' | oneline)" "v2.0-rc1 v1.1 v1.0 "
check "source versions: the pinned entries marked" \
  "$(git filesync source versions "$SRC12" | grep -c '^v1.0 .*(selected by a.c, b.c and c.c)$')" "1"

# a maintenance branch from v1.0 with v1.0.1; a feature branch from v1.1
# with tag f1, merged into main; rel-2 on the same commit as v2.0-rc1; v1.2
# on the v1.1 commit (older than v2.0-rc1 on main, whatever its name)
(cd ../co12 && git checkout -qb maint v1.0 && echo m > m.txt && git add m.txt \
  && git commit -qm maint && git tag -a -m 1.0.1 v1.0.1 \
  && git checkout -qb feature v1.1 && echo f > f.txt && git add f.txt && git commit -qm f \
  && git tag f1 && git checkout -q main && git merge -q --no-ff -m "merge feature" feature \
  && git tag rel-2 HEAD^1 && git tag v1.2 v1.1 && git push -q origin main maint feature --tags)
check "source versions: only its line, merged side branch ignored, tags on one commit" \
  "$(git filesync source versions "$SRC12" | sed 1d | sed -E 's/  .*//' | oneline)" "rel-2 = v2.0-rc1 v1.1 = v1.2 v1.0 "
git filesync source set "$SRC12" -b maint >/dev/null
check "source versions: the source's branch maint" \
  "$(git filesync source versions "$SRC12" | sed 1d | sed -E 's/  .*//' | oneline)" "v1.0.1 v1.0 "
git filesync set a.c --tag v1.0.1 >/dev/null
check "newest tag pinned: no newer" "$(git filesync status -v a.c | grep -c newest)" "0"
git filesync source set "$SRC12" -b main >/dev/null
check "tag not on the branch: warning, naming its branch" \
  "$(git filesync status -v 2>&1 | grep -c "tag v1.0.1 is not on branch 'main' .* (it is on maint; -b selects another branch)")" "1"
check "tag not on the branch: no error" "$(rc git filesync status)" "0"
check "source set -b: a missing branch refused" \
  "$(git filesync source set "$SRC12" -b nope 2>&1 | grep -c "^error: branch 'nope' not found")-$(rc git filesync source set "$SRC12" -b nope)" "1-2"
git config -f .git-filesync "source.$SRC12.branch" nope     # as if edited by hand
check "a missing branch of pinned files: an error" \
  "$(git filesync status 2>&1 | grep -c "^error: .*branch 'nope' not found")-$(rc git filesync status)" "3-2"
git config -f .git-filesync "source.$SRC12.branch" main
git filesync set a.c --tag v1.0 >/dev/null
git commit -qm "pinned to v1.0 on main"

# with a mapped checkout: its branches and tags, unpushed ones included
(cd ../co12 && git tag local-3)
git filesync source map "$URL12" "$T/co12" >/dev/null
check "mapped: source versions from the checkout, unpushed tags too" \
  "$(git filesync source versions "$SRC12" --max-count 1 | sed 1d | sed -E 's/  .*//' | oneline)" "local-3 (3 more: --all lists them) "
git filesync source map "$URL12" --unset >/dev/null
(cd ../co12 && git tag -d local-3 >/dev/null)

# pull -b / --tag sync to another branch or tag once; the links keep their
# own (switching them: set -b/--tag, source set -b)
sedi 's/^1$/1-local/' a.c
git commit -qam adapt
OUT=$(pullc --tag v1.1 a.c 2>&1)
check "pull --tag: merged" "$(oneline < a.c)" "1-local 2 3 4 5-v11 "
check "pull --tag: registry keeps the tag" \
  "$(git config -f .git-filesync file.a.c.tag) $(git config -f .git-filesync file.a.c.source)" "v1.0 $SRC12"
check "pull --tag: message without a note on it" \
  "$(git log -1 --format=%B | grep -cE '^\[filesync\] Sync a.c from |once|follows')" "1"
check "pull --tag: hint how to stay" \
  "$(echo "$OUT" | grep -c "^hint: .*to stay on tag v1.1, use 'git filesync set <file>... --tag v1.1'$")" "1"
check "pull --tag: all committed" "$(git status --porcelain)" ""
check "after pull --tag: the link's tag is older" "$(stn a.c)" "O   (adapted)"
check "pull --tag: the hint says pull FILE goes back" \
  "$(echo "$OUT" | grep -c "so 'git filesync pull <file>...' goes back")" "1"
check "after pull --tag: pull --all doesn't go back" \
  "$(git filesync pull --all 2>&1 | grep -c 'a.c: older than last sync - left out')-$(git status --porcelain)" "1-"
quiet pullc a.c
check "plain pull: back to the link's tag" "$(oneline < a.c)" "1-local 2 3 4 5 "

# --all with --tag / -b: every file, also those up to date with their own tag
quiet pullc --all --tag v1.1
check "pull --all --tag: all files" "$(cat a.c b.c c.c | oneline)" "1-local 2 3 4 5-v11 1 2 3 4 5-v11 1 2 3 4 5 "
check "pull --all --tag: registry unchanged" "$(git config -f .git-filesync file.a.c.tag)" "v1.0"
quiet pullc --all -b main
check "-b: synced to the branch" "$(oneline < a.c)" "1-local 2 3 4 5-rc "
check "-b: registry unchanged" \
  "$(git config -f .git-filesync source.$SRC12.branch) $(git config -f .git-filesync file.a.c.tag)" "main v1.0"
check "pull --all with paths is refused" "$(rc git filesync pull --all a.c)-$(git status --porcelain)" "2-"
quiet pullc --all --commit v1.1
check "pull --all --commit: all files, once" \
  "$(cat a.c b.c c.c | oneline) $(git config -f .git-filesync file.a.c.tag)" \
  "1-local 2 3 4 5-v11 1 2 3 4 5-v11 1 2 3 4 5  v1.0"
quiet pullc --all -b main

# refusals and dry runs change nothing
check "pull -v: where from, synced so far" "$(git filesync pull -v -n a.c | head -1)" \
  "a.c: from $SRC12:a.c (tag v1.0 on main, adaptable), synced at $(git -C ../co12 log -1 --format=%h main -- a.c)"
check "pull -v: syncs too" \
  "$(git filesync pull -v a.c >/dev/null 2>&1; echo $?) $(git diff --cached --name-only | oneline)" \
  "0 .git-filesync a.c "
git reset -q --hard
check "pull --tag: missing tag" "$(rc pullc --tag v9 a.c)" "2"
check "missing tag: nothing changed" "$(git status --porcelain)" ""
check "--commit and --tag exclude each other" "$(rc git filesync pull --commit v1.0 --tag v1.0 a.c)" "2"
check "-b and --tag exclude each other" "$(rc git filesync pull -b main --tag v1.0 a.c)" "2"
check "pull --dry-run --tag" "$(git filesync pull --dry-run --tag v1.0 a.c | grep -c '^a.c: would sync (.* -> v1.0; tag v1.0 once')" "1"
check "pull --dry-run --tag: nothing changed" "$(git status --porcelain)" ""

# diff/difftool --upstream with --commit / -b / --tag: what that pull would
# bring (synced: main = 5-rc); nothing is switched
check "diff --upstream --tag" "$(git filesync diff --upstream --tag v1.0 a.c | changes)" "-5-rc +5 "
check "diff --upstream --tag: only differing files" \
  "$(git filesync diff --upstream --tag v1.1 -- --name-only)" "a.c"
check "diff --upstream -b" "$(git filesync diff --upstream -b maint a.c | changes)" "-5-rc +5 "
check "diff --upstream --commit" "$(git filesync diff --upstream --commit v1.1 a.c | changes)" "-5-rc +5-v11 "
check "difftool --upstream --tag: temp copy of the tag's version" \
  "$(git filesync difftool -y --upstream --tag v1.0 a.c | grep -c "upstream-$(git -C ../co12 rev-parse --short v1.0)")" "1"
check "diff --upstream --tag: nothing changed" "$(git status --porcelain)" ""
check "diff --tag without --upstream" "$(rc git filesync diff --tag v1.0 a.c)" "2"
check "diff --upstream --commit: all files" \
  "$(git filesync diff --upstream --commit v1.1 -- --name-only)" "a.c"
check "diff --upstream: missing tag" "$(rc git filesync diff --upstream --tag v9 a.c)" "2"

# pull --dry-run with a conflict points to both diffs, with the same options
sedi 's/^5-rc$/5-local/' a.c
git commit -qam "adapt 5"
check "pull --dry-run: conflict hint" "$(git filesync pull --dry-run --tag v1.1 a.c | grep -c \
  "^hint: compare the adaptations ('git filesync diff a.c') with the upstream changes \
('git filesync diff --upstream --tag v1.1 a.c')$")" "1"
git reset -q --hard HEAD^

# an uncommitted source rename doesn't block pull; it goes into the sync commit
git filesync source rename "$SRC12" lib12 >/dev/null
(cd ../co12 && sedi 's/^3$/3-up/' a.c && git commit -qam "change 3" && git push -q origin main)
check "pull after uncommitted source rename" "$(rc pullc a.c)" "0"
check "rename went into the sync commit" "$(git status --porcelain) $(git show HEAD:.git-filesync | grep -c 'source = lib12')" " 3"

# a tag pattern: the newest matching tag on the source's branch, by the
# commit graph; the branch is filled in; tags that don't match are ignored
# (main: v1.0 - v1.1 = v1.2 - v2.0-rc1 = rel-2 - merge f1 - change 3)
cd "$T"
new_repo s12p
check "add --tag with a tag not on the branch: warning" \
  "$(git filesync add -n "$URL12" x.c -p a.c --tag v1.0.1 -b main 2>&1 | grep -c "^warning: tag v1.0.1 is not on branch 'main'")" "1"
addc --tag 'v1.*' "$URL12" a.c
SRCP=$(git config -f .git-filesync file.a.c.source)
check "pattern: on the source's (default) branch" \
  "$(git config -f .git-filesync file.a.c.tag) $(git config -f .git-filesync source.$SRCP.branch)" "v1.* main"
check "pattern: newest matching tag on main" "$(oneline < a.c)" "1 2 3 4 5-v11 "
check "pattern: status -v shows the matching tags" "$(git filesync status -v | grep -c '(tag v1\.\* = v1\.1 = v1\.2 on main)')" "1"
check "pattern: no hint at other tags" "$(git filesync pull --all 2>&1 | grep -c hint)" "0"
(cd ../co12 && git tag v1.3 main && git push -q origin v1.3)
check "pattern: a new matching tag is pending" "$(st)" "P"
quiet pullc a.c
check "pattern: pull follows it" "$(oneline < a.c)" "1 2 3-up 4 5-rc "
check "pattern: message names the tag" "$(git log -1 --format=%B | grep -c "^Upstream: $URL12 (v1.3:a.c)$")" "1"
check "pattern: registry unchanged" "$(git status --porcelain) $(git config -f .git-filesync file.a.c.tag)" " v1.*"
check "pull --tag with a pattern, once" \
  "$(git filesync pull --dry-run --tag 'v1.0*' a.c | grep -c "would sync (.* -> v1\.0; tag v1\.0\* once")" "1"
# with a mapped checkout: its tags, unpushed ones included
(cd ../co12 && git tag v1.4 main)
git filesync source map "$URL12" "$T/co12" >/dev/null
check "pattern, mapped: local tags" "$(git filesync status -v | grep -c '= v1\.3 = v1\.4 on main')" "1"
git filesync source map "$URL12" --unset >/dev/null
(cd ../co12 && git tag -d v1.4 >/dev/null)
# no match: an error; a pattern keeps its branch
check "set --tag: a pattern without a match is refused" "$(rc git filesync set a.c --tag 'x*')" "2"
check "a pattern matching on another branch: named" \
  "$(git filesync set a.c --tag 'v1.0.1*' 2>&1 | grep -c "no tag matching 'v1.0.1\*' on branch 'main' .* (matching tags on maint; -b selects another branch)")" "1"
check "set -b with --tag: the pattern on that branch (the only file: its source changes)" \
  "$(git filesync set a.c -b maint --tag 'v1.0.1*' -n | oneline)" "would: source $SRCP: branch main -> maint would: a.c: tag v1.0.1* "
git config -f .git-filesync file.a.c.tag 'x*'
check "pattern without a match: error" \
  "$(git filesync status 2>&1 | grep -c "no tag matching 'x\*' on branch 'main'")-$(rc git filesync status)" "1-2"
git checkout -q .git-filesync


# =============================================================================
section "19. set: change source, tag, upstream path or adaptable of linked files"
# =============================================================================
cd "$T"

# m13.git (bare, the server) with a.c and b.c, tag v1; m13fork.git: a clone
# with one more commit (c.txt only); m13copy.git: the same a.c and b.c with
# a history of its own
git init -q m13
(cd m13 && printf '1\n2\n3\n' > a.c && printf 'x\ny\n' > b.c && git add . && git commit -qm i \
  && git tag v1)
git clone -q --bare m13 m13.git
git clone -q --bare m13 m13fork.git
(git clone -q m13fork.git cofork && cd cofork && echo c > c.txt && git add . && git commit -qm c \
  && git push -q origin main) 2>/dev/null
git init -q m13copy
(cd m13copy && cp ../m13/a.c ../m13/b.c . && git add . && git commit -qm "own history")
git clone -q --bare m13copy m13copy.git
URL13=$TURL/m13.git
for r in m13 m13fork m13copy; do git -C $r.git config uploadpack.allowFilter true; done

new_repo s13
addc "$URL13" a.c
addc "$URL13" b.c
SRC13=$(git config -f .git-filesync file.a.c.source)
COMMIT13=$(git config -f .git-filesync file.a.c.commit)

check "set FILE: shows the command" "$(git filesync set a.c)" \
  "git filesync set a.c --source $URL13 -b main --no-tag -p a.c --no-adaptable"
check "set FILE: the command again changes nothing" "$(eval "$(git filesync set a.c)")" "nothing to change"
check "set --list: all entries" "$(git filesync set --list | cut -d' ' -f4 | oneline)" "a.c b.c "
check "set: changes need paths" "$(rc git filesync set --adaptable)" "2"
check "set: nothing given" "$(rc git filesync set)" "2"
check "set --list with a path: refused" "$(rc git filesync set --list a.c)" "2"
check "set -p, the same path: nothing to change" "$(git filesync set a.c -p a.c)" "nothing to change"
git config -f .git-filesync file.a.c.path ./a.c          # as if written by hand
check "set -p, the same path written differently: nothing to change" "$(git filesync set a.c -p a.c)" \
  "nothing to change"
git checkout -q .git-filesync
check "set --adaptable" "$(git filesync set a.c --adaptable | head -1)" "a.c: adaptable"
check "set --adaptable: entry" "$(git config -f .git-filesync file.a.c.adaptable)" "true"
check "set: only staged" "$(git status --porcelain | oneline) $(git log -1 --format=%s | cut -c1-16)" "M  .git-filesync  [filesync] Add b"
check "set --adaptable again: nothing" "$(git filesync set a.c --adaptable)" "nothing to change"
check "set --no-adaptable" "$(git filesync set a.c --no-adaptable | head -1) $(git config -f .git-filesync file.a.c.adaptable)" "a.c: not adaptable "
echo z >> a.c
git commit -qam "adapt a file that isn't adaptable"
check "refusal names set --adaptable" \
  "$(pullc a.c 2>&1 | grep -c "'git filesync set --adaptable a.c'")" "1"
git reset -q --hard HEAD~1

# another upstream path: the synced version is looked up as for add
check "set -p: one file only" "$(rc git filesync set a.c b.c -p a.c)" "2"
check "set -p" "$(git filesync set b.c -p a.c 2>/dev/null | grep -c '^b.c: path b.c -> a.c, based on .*, with local modifications$')" "1"
check "set -p: entry" "$(git config -f .git-filesync file.b.c.path)" "a.c"
check "set -p: content differs from the new base" "$(stn b.c)" " U  (not adaptable!)"
quiet git filesync set b.c -p b.c
check "set -p back: matching version found" "$(st b.c) $(git config -f .git-filesync file.b.c.path)" " b.c"
check "set -p back: entry as committed" "$(git status --porcelain)" ""

# source set --url looks up the synced versions there, as set --source does
quiet git filesync source set "$SRC13" --url "$TURL/m13copy.git"
check "source set --url: commit of the copy" "$(git config -f .git-filesync file.a.c.commit)" \
  "$(git -C ../m13copy rev-parse HEAD)"
git reset -q --hard

# a fork with the same history: all files of the source move, so the source
# itself gets the new URL; the recorded commit is kept
check "set --source fork" "$(git filesync set a.c b.c --source "$TURL/m13fork.git" 2>/dev/null | head -1)" \
  "source $SRC13: url $URL13 -> $TURL/m13fork.git"
check "set --source fork: URL changed in place" \
  "$(git config -f .git-filesync source.$SRC13.url) $(git config -f .git-filesync file.a.c.source)" "$TURL/m13fork.git $SRC13"
check "set --source fork: commit kept" "$(git config -f .git-filesync file.a.c.commit)" "$COMMIT13"
check "set --source fork: up to date" "$(git filesync status -s)" ""
git commit -qm fork

# a copy with a history of its own: a.c alone moves to a new source; its
# commit is the copy's commit with the same version of a.c
# (also with -p, the same path, as in the template set shows)
quiet git filesync set a.c --source "$TURL/m13copy.git" -b main -p a.c
check "set --source copy: new source" \
  "$(git config -f .git-filesync file.a.c.source | grep -c m13copy) $(git config -f .git-filesync file.b.c.source)" "1 $SRC13"
check "set --source copy: commit of the copy" "$(git config -f .git-filesync file.a.c.commit)" "$(git -C ../m13copy rev-parse HEAD)"
check "set --source copy: the base's commit staged" "$(git filesync status -s)" " U  a.c"
git commit -qm copy

# --tag pins the file, without syncing; the branch stays the source's
quiet git filesync set b.c --tag v1
check "set --tag: pinned, branch kept" \
  "$(git config -f .git-filesync file.b.c.tag) $(git config -f .git-filesync source.$SRC13.branch)" "v1 main"
check "set --tag: file unchanged" "$(oneline < b.c)$(git status --porcelain b.c)" "x y "
check "set -b: an unknown branch is refused" "$(rc git filesync set b.c -b other)" "2"

# dry run changes nothing
git commit -qm tag
check "set -n" "$(git filesync set a.c --adaptable -n)" "would: a.c: adaptable"
check "set -n: nothing changed" "$(git status --porcelain)" ""

# edit: .git-filesync in the editor (here: scripts as GIT_EDITOR), then
# checked and staged
check "edit without changes" "$(git filesync edit)" ".git-filesync: no changes"
check "edit: failing editor" "$(GIT_EDITOR=false git filesync edit 2>&1)" "error: the editor failed; nothing staged"
printf 'git config -f "$1" file.a.c.adaptable true\n' > "$T/ed-adaptable.sh"
OUT=$(GIT_EDITOR="sh $T/ed-adaptable.sh" git filesync edit 2>&1)
check "edit: change staged" "$(git diff --cached --name-only) $(git config -f .git-filesync file.a.c.adaptable)" \
  ".git-filesync true"
check "edit: says so" "$(echo "$OUT" | grep -c '^.git-filesync staged')" "1"
git commit -qm "adaptable by edit"
printf 'git config -f "$1" --unset source.%s.url\n' "$SRC13" > "$T/ed-nourl.sh"
check "edit: gaps are warned about" \
  "$(GIT_EDITOR="sh $T/ed-nourl.sh" git filesync edit 2>&1 | grep -c "warning: .git-filesync: \[source \"$SRC13\"\] has no url")" "1"
git reset -q --hard
printf 'echo "[file" >> "$1"\n' > "$T/ed-broken.sh"
check "edit: unreadable result fails" "$(GIT_EDITOR="sh $T/ed-broken.sh" rc git filesync edit)" "2"
check "edit: ... and stages nothing" "$(git diff --cached --name-only)" ""
git checkout -q .git-filesync
check "edit without .git-filesync" "$( (new_repo "$T/s13e" && rc git filesync edit) )" "2"


# =============================================================================
section "20. cache: show, list and clean up the cache of upstream clones"
# =============================================================================
cd "$T"

# make every clone look unused for a long time (a marker in each clone)
age_clones() { for d in "$T"/cache/*.git; do touch -t 202001010000 "$d/filesync-last-used"; done; }
nclones() { ls -d "$T"/cache/*.git 2>/dev/null | lines; }
N=$(nclones)
check "cache: clones there" "$([ "$N" -gt 2 ] && echo yes)" "yes"
check "cache dir" "$(basename "$(git filesync cache dir)")" "cache"
check "cache: summary" "$(git filesync cache | sed -n 2p)" \
  "cleaned up automatically: clones unused for 90 days (filesync.cacheMaxAge, filesync.cacheMaxSize)"
check "cache list: one line per clone" "$(git filesync cache list | lines)" "$N"
check "cache list: the URL" "$(git filesync cache list | grep -c " $URL12$")" "1"
check "cache prune: recently used ones kept" "$(git filesync cache prune --max-size 1 | tail -1)" \
  "removed 0 clones (0 bytes) from the cache - clones used in the last minutes are kept"
age_clones
check "cache prune -n" "$(git filesync cache prune -n | grep -c '^would remove .* 2020-01-01 ')" "$N"
check "cache prune -n: nothing removed" "$(nclones)" "$N"
check "cache prune --max-size: least recently used" \
  "$(git filesync cache prune --max-age 100000 --max-size 1 -n | grep -c '^would remove .* 2020-01-01 ')" "$N"
check "cache prune: 0 is no limit, as configured" \
  "$(git filesync cache prune --max-age 0 -n | grep -c '^would remove .* 2020-01-01 ')-$(git filesync cache prune --max-age 100000 --max-size 0 -n | grep -c '^would remove .* 2020-01-01 ')" "0-0"

# automatic clean-up after a fetch, at most once a day: here everything
# but the clone just used is old
git config --global filesync.cacheMaxAge 1
rm -f "$T/cache/last-prune"
new_repo s20
addc "$URL12" a.c
check "automatic clean-up keeps the clone in use" "$(nclones)" "1"
age_clones
quiet git filesync status
check "... at most once a day" "$(nclones)" "1"
git config --global filesync.cacheMaxAge off
check "cacheMaxAge off: no limits" "$(git filesync cache prune)" \
  "no limits set (filesync.cacheMaxAge, filesync.cacheMaxSize, --max-age, --max-size) - nothing to do"
git config --global --unset filesync.cacheMaxAge
check "cache clear -n" "$(git filesync cache clear -n | tail -1 | cut -d' ' -f1-4)" "would remove 1 clone"
quiet git filesync cache clear
check "cache clear" "$(nclones) $(git filesync cache list)" "0 the cache is empty ($(git filesync cache dir))"
check "status after clear: cloned again" "$(rc git filesync status)" "0"


# =============================================================================
section "21. Performance: git processes don't grow with the number of files"
# =============================================================================
cd "$T"

# Starting a process is slow on Windows: status asks git per repository and
# per source, not per file. A wrapper named git (first on PATH) counts the
# calls; not on Windows, where Python would still find git.exe first.
# a failing git command is named in the error, not the "-c" option before it
check "error names the git command" \
  "$( (new_repo "$T/s21e" && git filesync add file:///nowhere/none.git x.c -b main 2>&1) | grep -c 'git clone failed')" "1"

if command -v cygpath >/dev/null; then
  echo "skipped on Windows"
else
  REALGIT=$(command -v git)
  mkdir -p "$T/countbin"
  printf '#!/bin/sh\necho x >> "$GITCALLS"\nexec "%s" "$@"\n' "$REALGIT" > "$T/countbin/git"
  chmod +x "$T/countbin/git"
  # calls of 'git filesync ARGS' (run directly, not through the alias)
  calls() { : > "$T/calls"; GITCALLS=$T/calls PATH=$T/countbin:$PATH fsd "$@" >/dev/null 2>&1; lines < "$T/calls"; }
  git init -q m21 && (cd m21 && mkdir lib && for i in $(seq 1 60); do echo "v$i" > lib/f$i.c; done \
    && git add . && git commit -qm init)
  new_repo s21
  git filesync source map file:///nowhere/m21.git "$T/m21" >/dev/null
  addc --per-file file:///nowhere/m21.git src -p lib --include 'f[1-3]?.c'      # 30 files
  C30=$(calls status)
  addc --per-file file:///nowhere/m21.git src -p lib                             # all 60
  C60=$(calls status)
  check "status: git calls independent of the number of files ($C30 / $C60)" \
    "$([ "$C60" -le "$((C30 + 2))" ] && [ "$C60" -lt 30 ] && echo yes)" "yes"
  # adapted files are compared without a git call each
  for i in 1 2 3 4 5 6 7 8 9; do echo local >> src/f$i.c; done
  git commit -qam "adapt 9"
  check "status: adapted files cost no git calls each" "$([ "$(calls status)" -le "$((C60 + 3))" ] && echo yes)" "yes"
  check "status: adapted files reported" "$(git filesync status -s | grep -c '  (adapted')" "9"
  # diff, restore and pull compare, convert and write all files at once:
  # 9 files cost (almost) no more git calls than one
  D1=$(calls diff src/f1.c); D9=$(calls diff src)
  check "diff: no git calls per file ($D1 / $D9)" "$([ "$D9" -le "$((D1 + 2))" ] && echo yes)" "yes"
  R1=$(calls restore -SW src/f1.c); git reset -q --hard
  R9=$(calls restore -SW src); git reset -q --hard
  check "restore: no git calls per file ($R1 / $R9)" "$([ "$R9" -le "$((R1 + 2))" ] && echo yes)" "yes"
  # pull: per file only what its upstream history needs (last change, log)
  git reset -q --hard HEAD~1
  (cd ../m21 && for i in $(seq 1 60); do echo "w$i" >> lib/f$i.c; done && git commit -qam w)
  CP=$(calls pull --all); quiet git commit --no-edit
  check "pull: few git calls per file ($CP for 60)" "$([ "$CP" -le $((60 * 3 + 30)) ] && echo yes)" "yes"
  check "pull: all in one commit" "$(git log -1 --format=%s)" "[filesync] Sync 60 files from nowhere/m21"
  # unlink and rm remove all entries (and files) at once
  U1=$(calls unlink src/f1.c); git reset -q --hard
  U60=$(calls unlink src); git reset -q --hard
  check "unlink: no git calls per file ($U1 / $U60)" "$([ "$U60" -le "$((U1 + 2))" ] && echo yes)" "yes"
  M1=$(calls rm src/f1.c); git reset -q --hard
  M60=$(calls rm src); git reset -q --hard
  check "rm: no git calls per file ($M1 / $M60)" "$([ "$M60" -le "$((M1 + 2))" ] && echo yes)" "yes"
  # new links written by hand (see section 24): status costs no git calls
  # per file, their first syncs compare the existing files at once
  new_repo "$T/s21n"
  git filesync source map file:///nowhere/m21.git "$T/m21" >/dev/null
  printf '[source "m21"]\n\turl = file:///nowhere/m21.git\n\tbranch = main\n' > .git-filesync
  mkdir src
  for i in $(seq 1 30); do printf '[file "src/f%s.c"]\n\tsource = m21\n\tpath = lib/f%s.c\n\tadaptable\n' $i $i >> .git-filesync; done
  for i in $(seq 1 30); do git -C ../m21 show HEAD:lib/f$i.c > src/f$i.c; done
  for i in 1 2 3 4 5; do echo local >> src/f$i.c; done
  mkdir away && mv src/f1[1-9].c src/f2*.c src/f30.c away
  N10=$(calls status)
  mv away/* src && rmdir away
  N30=$(calls status)
  check "status: existing files of new links cost no git calls each ($N10 / $N30)" \
    "$([ "$N30" -le "$((N10 + 2))" ] && echo yes)" "yes"
  check "status: all new, not committed yet" "$(git filesync status -s | grep -c '^N A')" "30"
  NP=$(calls pull --all)
  check "pull: first syncs, one git call per file ($NP for 30)" "$([ "$NP" -le $((30 + 35)) ] && echo yes)" "yes"
  check "pull: first syncs staged" "$(git diff --cached --name-only | lines)" "31"
  # a new link with uncommitted changes doesn't cost the adapted files of its
  # source their comparison at once (here converted: ident)
  new_repo "$T/s21b"
  git filesync source map file:///nowhere/m21.git "$T/m21" >/dev/null
  printf '*.c ident\n' > .gitattributes && git add .gitattributes && git commit -qm attrs
  addc --per-file --adaptable file:///nowhere/m21.git src -p lib --include 'f[1-9].c'
  for i in 1 2 3 4 5 6 7 8 9; do echo local >> src/f$i.c; done
  git commit -qam "adapt 9"
  BA=$(calls status)
  printf '[file "new.c"]\n\tsource = %s\n\tpath = lib/f10.c\n' \
    "$(git config -f .git-filesync file.src/f1.c.source)" >> .git-filesync
  git -C ../m21 show HEAD:lib/f10.c > new.c && git add new.c .git-filesync && git commit -qm new
  echo mine >> new.c
  BN=$(calls status)
  check "status: a new link with uncommitted changes costs no git call per file ($BA / $BN)" \
    "$([ "$BN" -le "$((BA + 8))" ] && echo yes)" "yes"
  check "status: the adapted files still found" "$(git filesync status -s | grep -c '  (adapted')" "9"
fi


# =============================================================================
section "22. Closed output pipe; discarded content kept"
# =============================================================================
cd "$T"

git init -q m22 && (cd m22 && for i in 1 2 3; do echo "v$i" > f$i; done && git add . && git commit -qm init)
new_repo s22
git filesync source map file:///nowhere/m22.git "$T/m22" >/dev/null
fsd add --per-file file:///nowhere/m22.git d -p / >/dev/null 2>&1 && git commit -q --no-edit   # fsd: '/' (Windows)
check "closed pipe: files linked" "$(ls d | oneline)" "f1 f2 f3 "
(cd ../m22 && for i in 1 2 3; do echo "w$i" >> f$i; done && git commit -qam w)

# output into a pipe whose reader is gone (`| head`, a pager quit early):
# a reading command stops, a changing one carries on - never halfway -
# both exit with 141 like git (unbuffered: the first line already fails)
PYTHONUNBUFFERED=1 fsd status | true
check "closed pipe: status exits with 141" "${PIPESTATUS[0]}" "141"
PYTHONUNBUFFERED=1 fsd pull --all | true
check "closed pipe: pull exits with 141" "${PIPESTATUS[0]}" "141"
check "closed pipe: pull staged all" "$(git status --porcelain | oneline)" "M  .git-filesync M  d/f1 M  d/f2 M  d/f3 "
git commit -q --no-edit
check "closed pipe: the proposed message complete" "$(git log -1 --format=%s)" "[filesync] Sync 3 files from nowhere/m22"
check "closed pipe: nothing left to sync" "$(st)" ""
check "closed pipe: an error keeps its exit code" "$(fsd pull nothere 2>/dev/null | true; echo "${PIPESTATUS[0]}")" "2"

# content with uncommitted changes that restore, add --overwrite or rm -f
# discard is kept as a blob, with a hint how to get it back
echo mine >> d/f1
OUT=$(git filesync restore d/f1)
check "restore: discarded content reported" "$(echo "$OUT" | grep -c '^discarded: d/f1 (git show [0-9a-f]\{12\} to get it back)$')" "1"
ID=$(echo "$OUT" | sed -n 's/.*git show \([0-9a-f]*\).*/\1/p')
check "restore: discarded content can be got back" "$(git show "$ID" | tail -1)" "mine"
check "restore: file restored" "$(cat d/f1)" "$(git show HEAD:d/f1)"
echo staged >> d/f2 && git add d/f2
check "restore: staged content (index stays) not reported" "$(git filesync restore d/f2 | grep -c discarded)" "0"
git reset -q --hard
echo adapted >> d/f2 && git commit -qam adapt
check "restore: committed adaptation not reported" "$(git filesync restore d/f2 | grep -c discarded)" "0"
git reset -q --hard
echo mine2 >> d/f2
check "restore -SW: discarded content reported" "$(git filesync restore -SW d/f2 | grep -c '^discarded: d/f2 ')" "1"
git reset -q --hard
echo mine3 >> d/f3
OUT=$(git filesync rm -f d/f3)
check "rm -f: discarded content reported" "$(echo "$OUT" | grep -c '^discarded: d/f3 ')" "1"
check "rm -f: discarded content can be got back" \
  "$(git show "$(echo "$OUT" | sed -n 's/.*git show \([0-9a-f]*\).*/\1/p')" | tail -1)" "mine3"
git reset -q --hard
check "rm: unchanged file not reported" "$(git filesync rm d/f3 | grep -c discarded)" "0"
git reset -q --hard
echo own > x
check "add --overwrite: replaced untracked file reported" \
  "$(git filesync add --overwrite file:///nowhere/m22.git x -p f1 | grep -c '^discarded: x ')" "1"
git reset -q --hard
# a staged version that is overwritten too - staged, then changed again
echo B >> d/f3 && git add d/f3 && echo C >> d/f3
OUT=$(git filesync rm -f d/f3)
check "rm -f: the staged version is kept too" \
  "$(echo "$OUT" | grep -c '^discarded: d/f3\(, as staged\)\? (git show [0-9a-f]\{12\} to get it back)$')" "2"
check "rm -f: the staged version can be got back" \
  "$(git show "$(echo "$OUT" | sed -n 's/.*as staged (git show \([0-9a-f]*\).*/\1/p')" | tail -1)" "B"
git reset -q --hard
echo B >> d/f2 && git add d/f2 && echo C >> d/f2
check "restore -S: the staged version is kept" "$(git filesync restore -S d/f2 | grep -c '^discarded: d/f2, as staged ')" "1"
git reset -q --hard
echo B >> d/f2 && git add d/f2
check "restore -S: a staged version also in the working tree stays there" \
  "$(git filesync restore -S d/f2 | grep -c discarded)-$(tail -1 d/f2)" "0-B"
git reset -q --hard
# --overwrite replaces the index entry even if the file is the upstream version
echo own > y && git add y && git show HEAD:d/f1 > y
check "add --overwrite: a staged version is kept, also of an unchanged file" \
  "$(git filesync add --overwrite file:///nowhere/m22.git y -p f1 | grep -c '^discarded: y, as staged ')" "1"
git reset -q --hard && rm -f y
# ... kept as the working tree file was: git show gives it back exactly
echo 'd/f3 text eol=crlf' > .git/info/attributes
git rm -q --cached d/f3 && git add d/f3 && git commit -qm crlf
echo B >> d/f3 && git add d/f3 && echo C >> d/f3
ID=$(git filesync rm -f d/f3 | sed -n 's/.*as staged (git show \([0-9a-f]*\).*/\1/p')
check "rm -f: the staged version in working tree form (CRLF)" \
  "$(git show "$ID" | tail -1 | od -An -c | tr -d ' ')" 'B\r\n'
rm .git/info/attributes && git reset -q --hard HEAD~1


# =============================================================================
section "23. A cache that lacks a branch; symlinks in this repository; parallel clones"
# =============================================================================
cd "$T"

git init -q m23 && (cd m23 && echo a > a.c && git add . && git commit -qm init)
git clone -q --bare m23 m23.git && git -C m23.git config uploadpack.allowFilter true
new_repo s23
addc "$TURL/m23.git" a.c
# diff of local changes doesn't fetch - unless the cache lacks the branch
# (here: b.c linked to a branch made after our cache was)
(cd ../m23 && git checkout -qb dev && echo b > b.c && git add b.c && git commit -qm b \
  && git push -q ../m23.git dev)
(FILESYNC_CACHE=$T/cache-23 addc -b dev "$TURL/m23.git" b.c)
echo local >> b.c
check "diff: a branch the cache lacks is fetched" "$(git filesync diff b.c 2>&1 | grep -c '^+local$')" "1"
check "restore --no-fetch" "$(git filesync restore --no-fetch b.c 2>&1 | grep -c '^b.c: restored ')-$(cat b.c)" "1-b"
git reset -q --hard

# own comments in .git-filesync: a removed entry takes the comments between
# its keys along, not those after them (one may introduce the next entry)
new_repo "$T/s23c"
for f in x y z; do addc "$TURL/m23.git" $f.c -p a.c; done
awk '/^\[file "y.c"\]/ { print "# group Y" } { print } /^\[file "x.c"\]/ { print "\t# about x" }' \
  .git-filesync > "$T/reg23" && cp "$T/reg23" .git-filesync && echo "# trailing note" >> .git-filesync
git commit -qam comments
quiet git filesync unlink x.c z.c
check "unlink: comments between the keys go along" "$(grep -c '# about x' .git-filesync)" "0"
check "unlink: comments after the keys stay" "$(grep -cE '^# (group Y|trailing note)$' .git-filesync)" "2"
check "unlink: only y.c left" "$(git config -f .git-filesync --get-regexp '^file\.' | cut -d. -f2 | sort -u | oneline)" "y "
# a changed value keeps the spacing and the comment of its line; a renamed
# section keeps the comment of its header
sedi 's/^[[:space:]]*commit = \(.*\)$/    commit   =  \1   ; mine/' .git-filesync
sedi 's/^\(\[source "[^"]*"\]\)$/\1   # our upstream/' .git-filesync
git commit -qam layout
(cd ../m23 && git checkout -q main && echo c >> a.c && git commit -qam c && git push -q ../m23.git main)
quiet git filesync pull y.c
check "pull: a changed value keeps spacing and comment" \
  "$(grep -c '^    commit   =  [0-9a-f]*   ; mine$' .git-filesync) $(git config -f .git-filesync file.y.c.commit)" \
  "1 $(git -C ../m23 rev-parse HEAD)"
git commit -q --no-edit
quiet git filesync source rename "$(git config -f .git-filesync file.y.c.source)" mine23
check "source rename: the header keeps its comment" "$(grep -c '^\[source "mine23"\]   # our upstream$' .git-filesync)" "1"
check "source rename: the entries follow" "$(git config -f .git-filesync file.y.c.source) $(st y.c)" "mine23 "
# ... also when a key is removed in the same run (set -b ... --no-tag)
git commit -qam rename
(cd ../m23 && git tag t23 && git push -q ../m23.git t23)
quiet git filesync set y.c --tag t23
sedi 's/^[[:space:]]*branch = main$/    branch   =  main   ; our line/' .git-filesync
git commit -qam "pinned, own layout"
quiet git filesync set y.c -b dev --no-tag
check "set -b --no-tag: the changed line keeps its layout" \
  "$(grep -c '^    branch   =  dev   ; our line$' .git-filesync) $(git config -f .git-filesync file.y.c.tag)" "1 "
git reset -q --hard
# nocr FILE - its lines without CRLF (counted with tr: awk and grep in Git
# Bash drop the CR when they read)
nocr() { echo $(( $(lines < "$1") - $(tr -cd '\r' < "$1" | wc -c) )); }
# .git-filesync is written with the line ends of a checkout: CRLF by a git
# attribute stays CRLF (only the changed line differs), and with
# core.autocrlf an LF one becomes CRLF, so that git doesn't warn about it
git commit -qam rename
printf '.git-filesync eol=crlf\n' > .gitattributes && git add .gitattributes
awk '{ sub(/\r$/, ""); printf "%s\r\n", $0 }' .git-filesync > "$T/reg23" && cp "$T/reg23" .git-filesync
git commit -qam crlf
quiet git filesync set y.c --adaptable
check "eol=crlf: .git-filesync stays CRLF, only the changed line" \
  "$(nocr .git-filesync) $(git diff --cached --numstat .git-filesync | cut -f1,2 | tr '\t' ' ')" "0 1 0"
git reset -q --hard
new_repo "$T/s23a"
git config core.autocrlf true
addc "$TURL/m23.git" a.c
tr -d '\r' < .git-filesync > "$T/reg23" && cp "$T/reg23" .git-filesync
quiet git filesync set a.c --adaptable
git add .git-filesync 2> "$T/warn23"
check "autocrlf: an LF .git-filesync becomes CRLF, git doesn't warn" \
  "$(nocr .git-filesync) $(grep -c 'will be replaced' "$T/warn23")" "0 0"
cd "$T/s23c"
cd "$T/s23"

if ln -s x "$T/lncheck" 2>/dev/null && [ -L "$T/lncheck" ]; then
  # .git-filesync comes from commits of others: as a symlink it is refused,
  # never written through
  new_repo "$T/s23l"
  printf '[x]\n\ty = 1\n' > "$T/outside23.cfg"
  ln -s "$T/outside23.cfg" .git-filesync && git add .git-filesync && git commit -qm "symlink"
  check "symlinked .git-filesync: refused" "$(rc git filesync add "$TURL/m23.git" c.c -p a.c)" "2"
  check "symlinked .git-filesync: its target untouched" "$(lines < "$T/outside23.cfg")" "2"
  # a linked file that is a symlink: named by its own path (not its
  # target's), and synced as a file - its target stays as it is
  cd "$T/s23"
  rm a.c && echo x > there && ln -s there a.c && git add a.c there && git commit -qm "a.c a symlink"
  (cd ../m23 && git checkout -q main && echo more >> a.c && git commit -qam more && git push -q ../m23.git main)
  check "symlink: named by its own path" "$(stn a.c)" "P   (adapted, not adaptable!)"
  quiet git filesync pull --overwrite a.c
  check "symlink: synced as a file" "$(git ls-files -s a.c | cut -c1-6) $([ -L a.c ] && echo link || echo file)" \
    "100644 file"
  check "symlink: its target untouched" "$(cat there)" "x"
else
  echo "skipped: no symlinks here"
fi

# runs in parallel that clone the same URL into an empty cache (e.g. CI
# jobs sharing it): one clone wins, the others use it (run directly: the
# guard would take the others' writes for its own)
cd "$T"
for i in 1 2 3 4; do new_repo "$T/s23p$i" >/dev/null; cd "$T"; done
for i in 1 2 3 4; do
  (cd "$T/s23p$i" && FILESYNC_CACHE=$T/cache-23p "$PYTHON" "$S" add "$TURL/m23.git" a.c >/dev/null 2>&1; \
   echo $? > "$T/s23p$i.rc") &
done
wait
check "parallel first clones: all succeed" "$(cat "$T"/s23p?.rc | oneline)" "0 0 0 0 "


# =============================================================================
section "24. New links written by hand: pull does the first sync, as add would"
# =============================================================================
cd "$T"

git init -q m24 && (cd m24 && mkdir lib && for f in a b c d e; do echo $f > lib/$f.c; done \
  && git add . && git commit -qm init)
new_repo s24
addc "$TURL/m24" a.c -p lib/a.c
SRC24=$(git config -f .git-filesync file.a.c.source)
# entries without commit and blob: new links; b.c missing (fetched), c.c and
# e.c differ from upstream, d.c is the upstream version already
mkdir sub
for f in sub/b c d e; do
  printf '[file "%s.c"]\n\tsource = %s\n\tpath = lib/%s.c\n' $f "$SRC24" "${f#sub/}" >> .git-filesync
done
echo own > c.c && echo d > d.c && echo own > e.c
check "edit: a new link is no gap" \
  "$(GIT_EDITOR="echo '# more' >>" git filesync edit 2>&1 | grep -c '^warning:.*commit')" "0"
check "edit: only one of commit and blob is a gap" \
  "$(GIT_EDITOR="printf '\\tcommit = 1234\\n' >>" git filesync edit 2>&1 | grep -c '^warning: .*\[file "e.c"\] has only one of commit and blob')" "1"
git config -f .git-filesync --unset file.e.c.commit
git commit -qam "new links by hand" && git add c.c d.c e.c && git commit -qm "files"
# a new link has no base yet: nothing compared until its first sync
check "new link: status -s" "$(git filesync status -s | oneline)" "N   c.c N   d.c N   e.c N   sub/b.c "
check "new link: long format" "$(git filesync status | grep -cE "^${TAB}new:[[:space:]]+sub/b\.c  \(not synced yet\)$")" "1"
check "new link: missing file is no error" "$(git filesync status | grep -c 'Missing files')" "0"
check "new link: to sync (--exit-code)" "$(rc git filesync status --exit-code)" "1"
check "new link: diff of local changes shows nothing" "$(git filesync diff -- --name-only)" ""
check "new link: diff --upstream shows the whole file" \
  "$(git filesync diff --upstream sub/b.c | grep -E '^(new file|\+b)' | oneline)" "new file mode 100644 +b "
check "new link: restore refuses" "$(git filesync restore sub/b.c 2>&1)" \
  "error: sub/b.c: not synced yet, nothing to restore - sync it with 'git filesync pull sub/b.c'"
check "new link: pull -n" "$(git filesync pull -n sub/b.c)" \
  "sub/b.c: would sync ($(git -C m24 rev-parse --short HEAD 2>/dev/null || git -C ../m24 rev-parse --short HEAD); not synced yet; fetched)"
check "new link: pull --all syncs, refuses the differing one(s)" \
  "$(rc git filesync pull --all)-$(cat sub/b.c)-$(git diff --cached --name-only | oneline)" "2-b-.git-filesync sub/b.c "
check "new link: differing file refused like add" \
  "$(git filesync pull c.c 2>&1 | grep -c "^error: c.c: not synced yet, and differs from upstream .* use 'git filesync pull --overwrite c.c' to take the upstream version, or 'git filesync set --adaptable c.c' to keep it")" "1"
check "new link: base recorded" "$(git config -f .git-filesync file.sub/b.c.blob)" "$(git -C ../m24 rev-parse HEAD:lib/b.c)"
check "new link: proposed message like add" \
  "$(grep -cE '^\[filesync\] Sync 2 files|^Add sub/b.c from|^Link d.c to' .git/SQUASH_MSG)" "3"
quiet git filesync set c.c --adaptable
check "new link, adaptable: kept, differences are adaptations" \
  "$(rc git filesync pull c.c)-$(cat c.c)" "0-own"
check "new link: --overwrite takes the upstream version" "$(rc git filesync pull --overwrite e.c)-$(cat e.c)" "0-e"
git commit -q --no-edit
check "new links synced" "$(git filesync status -s | oneline)" "    c.c  (adapted) "
check "new links synced: exit code" "$(rc git filesync status --exit-code)" "0"
check "new link: pull -n --commit names it once" \
  "$(printf '[file "f.c"]\n\tsource = %s\n\tpath = lib/b.c\n' "$SRC24" >> .git-filesync
     git filesync pull -n --commit "$(git -C ../m24 rev-parse HEAD)" f.c | grep -c '; not synced yet; fetched; commit [0-9a-f]* once)$')" "1"
git checkout -q -- .git-filesync
# the first sync is add: uncommitted changes of the file are staged with it
printf '[file "g.c"]\n\tsource = %s\n\tpath = lib/b.c\n\tadaptable\n' "$SRC24" >> .git-filesync
echo b > g.c && git add g.c .git-filesync && git commit -qm "g.c" && echo mine >> g.c
check "new link: first sync stages uncommitted changes, as add does" \
  "$(rc git filesync pull g.c)-$(git show :g.c | oneline)-$(git status --porcelain g.c)" "0-b mine -M  g.c"
git reset -q --hard
# --overwrite replaces only a file that differs (add as well)
printf '[file "h.c"]\n\tsource = %s\n\tpath = lib/b.c\n' "$SRC24" >> .git-filesync
echo b > h.c && git add .git-filesync
check "new link: --overwrite of the same content replaces nothing" \
  "$(git filesync pull --overwrite h.c 2>&1 | hx | oneline)" "h.c: synced (X; first sync; existing file) h.c: staged. Commit with:     git commit (it offers the proposed commit message; a copy stays in .git/FILESYNC_MSG) "
git reset -q --hard && rm -f h.c


# =============================================================================
section "25. Something in the way of a linked file; rewritten upstream history"
# =============================================================================
cd "$T"
export FILESYNC_CACHE=$T/cache-25     # of its own: removed below

git init -q m25 && (cd m25 && for f in a b c; do echo $f > $f.c; done && git add . && git commit -qm init)
new_repo s25
for f in a b; do addc "$TURL/m25" $f.c; done
SRC25=$(git config -f .git-filesync file.a.c.source)
# a directory where a linked file belongs is not 'missing' (restore and
# pull would delete it, with all in it): an error, and nothing is touched
rm a.c && mkdir a.c && echo precious > a.c/keep
check "directory in the way: status error" "$(st a.c)" "E"
check "directory in the way: says so" \
  "$(git filesync status a.c 2>&1 | grep -c "a.c: is a directory, not a file - move it away, or remove the link with 'git filesync unlink a.c'")" "1"
check "directory in the way: restore refuses, keeps it" "$(rc git filesync restore a.c)-$(cat a.c/keep)" "2-precious"
check "directory in the way: restore -SW too" "$(rc git filesync restore -SW a.c)-$(cat a.c/keep)" "2-precious"
check "directory in the way: pull refuses, keeps it" "$(rc git filesync pull --overwrite a.c)-$(cat a.c/keep)" "2-precious"
check "directory in the way: rm refuses, keeps it" "$(rc git filesync rm -f a.c)-$(cat a.c/keep)" "2-precious"
# restore -S doesn't touch the working tree: what is in the way doesn't matter
echo changed > b.c && git add b.c
check "directory in the way elsewhere: restore -S of b.c" "$(rc git filesync restore -S b.c)-$(git show :b.c)" "0-b"
check "directory in the way: restore -S works, keeps it" "$(rc git filesync restore -S a.c)-$(cat a.c/keep)" "0-precious"
git checkout -q -- b.c
# mv OLD... DIR checks every OLD first: nothing moved
mkdir d25
check "directory in the way: mv of several refuses all" \
  "$(rc git filesync mv b.c a.c d25)-$(ls d25 | lines)-$(git status --porcelain b.c .git-filesync)" "2-0-"
rmdir d25
# ... also for a new link (no commit and blob yet), as for add
printf '[file "c.c"]\n\tsource = %s\n\tpath = c.c\n' "$SRC25" >> .git-filesync
mkdir c.c && echo precious > c.c/keep
check "new link, directory in the way: pull --all refuses, keeps it" \
  "$(rc git filesync pull --all)-$(cat c.c/keep)" "2-precious"
rm -rf a.c c.c && git checkout -q -- a.c .git-filesync
# a parent that is a file: git would delete it to make the directory
printf '[file "b.c/x.c"]\n\tsource = %s\n\tpath = c.c\n\tcommit = %s\n\tblob = %s\n' \
  "$SRC25" "$(git -C ../m25 rev-parse HEAD)" "$(git -C ../m25 rev-parse HEAD:c.c)" >> .git-filesync
check "parent is a file: status error" "$(st b.c/x.c)" "E"
check "parent is a file: restore refuses, keeps it" "$(rc git filesync restore b.c/x.c)-$(cat b.c)" "2-b"
git checkout -q -- .git-filesync
if ln -s x "$T/lncheck25" 2>/dev/null && [ -L "$T/lncheck25" ]; then
  # a path through a symbolic link: refused, nothing read or written there
  mkdir "$T/outside25" && echo far > "$T/outside25/x.c"
  ln -s "$T/outside25" ext && git add ext && git commit -qm "symlink ext"
  printf '[file "ext/x.c"]\n\tsource = %s\n\tpath = c.c\n\tcommit = %s\n\tblob = %s\n' \
    "$SRC25" "$(git -C ../m25 rev-parse HEAD)" "$(git -C ../m25 rev-parse HEAD:c.c)" >> .git-filesync
  # (the entry itself: on the command line, ext/x.c is a path outside)
  check "beyond a symlink: status error" \
    "$(git filesync status 2>&1 | grep -c "ext/x.c: beyond a symbolic link 'ext'")" "1"
  check "beyond a symlink: rm refuses (for all), keeps it" \
    "$(rc git filesync rm -f .)-$(cat "$T/outside25/x.c")-$(cat a.c)" "2-far-a"
  check "beyond a symlink: restore refuses, keeps it" \
    "$(rc git filesync restore .)-$(cat "$T/outside25/x.c")" "2-far"
  check "beyond a symlink: add refused" "$(rc git filesync add "$TURL/m25" ext/y.c -p c.c)-$(ls "$T/outside25")" "2-x.c"
  git checkout -q -- .git-filesync
else
  echo "skipped: no symlinks here"
fi

# pull --all: files it leaves out, but that need attention (missing; not
# adaptable, but modified) are named, each with the reason - as in
# git-assetsync; no 'everything up to date'
rm a.c
check "pull --all with a missing file: named, not 'everything up to date'" \
  "$(git filesync pull --all 2>&1 | oneline)" "warning: a.c: missing - left out (see 'git filesync status') "
echo local >> b.c && git commit -qm "b local" b.c
check "pull --all, two need attention: each named" "$(git filesync pull --all 2>&1 | oneline)" \
  "warning: a.c: missing - left out (see 'git filesync status') warning: b.c: modified, but not adaptable - left out (see 'git filesync status') "
git checkout -q -- a.c && git reset -q --hard HEAD~1

# the recorded commit not in the source: it may be behind (a colleague
# synced later), or upstream history was rewritten - not guessed: status
# says so, pull --all leaves the file alone, pull FILE syncs it
(cd ../m25 && git commit -q --amend -m "init again" && git reflog expire --expire=now --all \
  && git gc -q --prune=now)
rm -rf "$T/cache-25"
check "sync point unknown: status" "$(st a.c)" "D"
check "sync point unknown: long format" \
  "$(git filesync status | grep -c 'a.c  (previous sync point unknown)')" "1"
check "sync point unknown: the hint names both causes" \
  "$(git filesync status 2>&1 | grep -c "a.c: previous sync point [0-9a-f]* not found in .* - not on the server (history rewritten there, synced from an unpushed commit or another upstream): 'git filesync pull a.c' syncs to its current version")" "1"
check "sync point unknown: pull --all leaves it out, says so" \
  "$(git filesync pull --all 2>&1 | grep -c ": previous sync point not found - left out (see 'git filesync status')$")-$(git status --porcelain)" \
  "2-"
check "sync point unknown: pull FILE syncs it" "$(rc pullc a.c)-$(git config -f .git-filesync file.a.c.commit)" \
  "0-$(git -C ../m25 rev-parse HEAD)"
check "sync point unknown: then up to date" "$(st a.c)-$(git status --porcelain)" "-"
quiet pullc b.c
# a mapped checkout behind (someone synced later, also to another version
# of the file): the same - pull --all doesn't go back
git clone -q ../m25 "$T/co25b"
(cd ../m25 && echo a2 > a.c && git commit -qam "a2")
git config -f .git-filesync file.a.c.commit "$(git -C ../m25 rev-parse HEAD)"
git config -f .git-filesync file.a.c.blob "$(git -C ../m25 rev-parse HEAD:a.c)"
echo a2 > a.c && git commit -qam "synced later"
git filesync source map "$TURL/m25" "$T/co25b" >/dev/null
check "checkout behind: the hint" \
  "$(git filesync status 2>&1 | grep -c "a.c: previous sync point .* not found in local checkout .* - if the checkout is behind, update it (or use --remote); otherwise 'git filesync pull a.c' syncs")" "1"
check "checkout behind: pull --all doesn't go back" \
  "$(git filesync pull --all >/dev/null 2>&1; cat a.c)-$(git status --porcelain)" "a2-"
check "checkout behind: --remote finds it" "$(git filesync status --remote -s 2>&1)" ""
git filesync source map "$TURL/m25" --unset >/dev/null

# synced from an unpushed commit, which a rebase then replaced: it is still
# in the checkout, but not in the history of the branch - diverged
cd "$T"
git init -q --bare m25r.git && git -C m25r.git symbolic-ref HEAD refs/heads/main
git clone -q m25r.git co25r 2>/dev/null
(cd co25r && git checkout -q -b main && echo o > o.txt && git add . && git commit -qm init \
  && git push -q origin main && echo f > f.txt && git add . && git commit -qm "f, unpushed")
new_repo s25r
git filesync source map "$TURL/m25r.git" "$T/co25r" >/dev/null
addc "$TURL/m25r.git" f.txt
git clone -q ../m25r.git "$T/o25r" && (cd "$T/o25r" && echo p > p.txt && git add . && git commit -qm other \
  && git push -q origin main)
(cd ../co25r && git pull -q --rebase origin main && git push -q origin main)
check "rebased away: diverged" "$(st f.txt)" "D"
check "rebased away: no 'not pushed' warning" "$(git filesync status 2>&1 | grep -c 'not pushed')" "0"
check "rebased away: pull --all leaves it out" \
  "$(git filesync pull --all 2>&1 | grep -c 'f.txt: history diverged - left out')-$(git status --porcelain)" "1-"
check "rebased away: pull FILE takes the new commit" \
  "$(rc pullc f.txt)-$(git config -f .git-filesync file.f.txt.commit)-$(st f.txt)" \
  "0-$(git -C ../co25r rev-parse HEAD)-"

# synced from a branch the followed one doesn't contain (here a local one),
# the same version on main: diverged too, only by name or once to a target
(cd ../co25r && git checkout -q -b wip && echo w > f.txt && git commit -qam wip && git checkout -q main)
git config -f .git-filesync file.f.txt.commit "$(git -C ../co25r rev-parse wip)"
git config -f .git-filesync file.f.txt.blob "$(git -C ../co25r rev-parse wip:f.txt)"
echo w > f.txt && git commit -qam "synced from wip"
(cd ../co25r && echo w > f.txt && git commit -qam "w on main" && git push -q origin main)
check "same version off the branch: diverged" \
  "$(git filesync status 2>&1 | grep -c 'diverged: *f.txt  (history diverged, same version)')-$(st f.txt)" "1-D"
check "same version off the branch: status says pull --all leaves it out" \
  "$(git filesync status 2>&1 | grep -c 'pull --all" leaves out older and diverged ones')" "1"
check "same version off the branch: no 'not pushed' warning" \
  "$(git filesync status 2>&1 | grep -c 'not pushed')" "0"
check "same version off the branch: pull --all leaves it out" \
  "$(git filesync pull --all 2>&1 | grep -c 'f.txt: history diverged - left out')-$(git status --porcelain)" "1-"
check "same version off the branch: pull --all -b once takes it" \
  "$(rc pullc --all -b main)-$(git config -f .git-filesync file.f.txt.commit)-$(st f.txt)" \
  "0-$(git -C ../co25r rev-parse main)-"

# another version on each side
(cd ../co25r && git checkout -q wip && echo w2 > f.txt && git commit -qam w2 && git checkout -q main \
  && echo m > f.txt && git commit -qam m && git push -q origin main)
git config -f .git-filesync file.f.txt.commit "$(git -C ../co25r rev-parse wip)"
git config -f .git-filesync file.f.txt.blob "$(git -C ../co25r rev-parse wip:f.txt)"
echo w2 > f.txt && git commit -qam "synced from wip again"
check "diverged: pull --all leaves it out" \
  "$(git filesync pull --all 2>&1 | grep -c 'f.txt: history diverged - left out')-$(cat f.txt)" "1-w2"
check "diverged: pull FILE syncs it" "$(rc pullc f.txt)-$(cat f.txt)-$(st f.txt)" "0-m-"
cd "$T/s25"

# the first sync of a new link warns as any pull (here: from an unpushed
# commit of a mapped checkout)
git clone -q ../m25 "$T/co25"
git filesync source map "$TURL/m25" "$T/co25" >/dev/null
(cd "$T/co25" && echo d > d.c && git add d.c && git commit -qm "d unpushed")
printf '[file "d.c"]\n\tsource = %s\n\tpath = d.c\n' "$SRC25" >> .git-filesync
check "new link: first sync warns too" \
  "$(git filesync pull d.c 2>&1 | grep -c "^warning: d.c: 'd.c' in .* comes from commit .*, which is not pushed$")" "1"
git reset -q --hard && git filesync source map "$TURL/m25" --unset >/dev/null

# pull --commit REV with the same version of the file: REV's commit is
# recorded (here: the file went back to its earlier content)
cd "$T"
git init -q m25c && (cd m25c && echo a > f.c && git add f.c && git commit -qm c1 \
  && echo b > f.c && git commit -qam c2 && echo a > f.c && git commit -qam c3)
new_repo s25c
addc --commit "$(git -C ../m25c rev-parse HEAD~2)" "$TURL/m25c" f.c
check "pull --commit, same file version: that commit recorded" \
  "$(rc pullc --commit "$(git -C ../m25c rev-parse HEAD)" f.c)-$(git config -f .git-filesync file.f.c.commit)" \
  "0-$(git -C ../m25c rev-parse HEAD)"

# add: an existing file that can't be compared with the upstream version
# (blobless cache, server gone) is an error, not taken for unmodified
cd "$T"
git clone -q --bare m25c srv25.git && git -C srv25.git config uploadpack.allowFilter true
new_repo s25d
addc --commit "$(git -C ../m25c rev-parse HEAD~1)" "$TURL/srv25.git" g.c -p f.c   # another version
mv ../srv25.git ../srv25.gone && echo own > f.c
check "add: upstream version unreadable, existing file: refused" \
  "$(git filesync add "$TURL/srv25.git" f.c 2>&1 | grep -c "^error: f.c: upstream version [0-9a-f]* not available, can't compare the existing file with it$")-$(git config -f .git-filesync file.f.c.blob)" "1-"
mv ../srv25.gone ../srv25.git
cd "$T/s25"

# keys on a section's header line: written by git config, not as a second section
sedi 's/^\[file "a.c"\]$/[file "a.c"] adaptable = false/' .git-filesync
quiet git filesync set a.c --adaptable
check "keys on the header line: one section, one value" \
  "$(grep -c '^\[file "a.c"\]' .git-filesync) $(git config -f .git-filesync --get-all file.a.c.adaptable)" "1 true"
git reset -q --hard
export FILESYNC_CACHE=$T/cache


# =============================================================================
section "26. Current directory reached through a link: junction, subst drive, symlink"
# =============================================================================

# git names the top-level directory by its real path. Run directly (an alias
# runs in that directory), the current directory may be reached through a
# link, and Windows keeps the link's name for it - a subst drive is even
# another drive than the top-level directory. Output and paths given are the
# same as in the real directory. (Git Bash itself resolves a junction, so it
# only shows up from cmd or PowerShell; a subst drive it keeps.)
cd "$T"
git init -q m26 && (cd m26 && mkdir sub && echo a > sub/a.c && git add . && git commit -qm init)
git clone -q --bare m26 m26.git && git -C m26.git config uploadpack.allowFilter true
new_repo s26
mkdir sub && addc "$TURL/m26.git" sub/a.c
echo local >> sub/a.c
EXP26=$(fsd status -s 2>/dev/null)
EXP26S=$(cd sub && fsd status -s 2>/dev/null)
EXP26L=$(cd sub && fsd status 2>&1)
check "real directory: paths relative to it" "$EXP26 | $EXP26S" \
  "  M sub/a.c  (not adaptable!) |   M a.c  (not adaptable!)"

# link26 NAME DIR - the checks, run in DIR, a link to s26
link26() {
  check "$1: status -s" "$(cd "$2" && fsd status -s 2>/dev/null)" "$EXP26"
  check "$1: status -s in a subdirectory" "$(cd "$2/sub" && fsd status -s 2>/dev/null)" "$EXP26S"
  check "$1: status in a subdirectory" "$(cd "$2/sub" && fsd status 2>&1)" "$EXP26L"
  check "$1: add with a path relative to it" \
    "$(cd "$2/sub" && rc fsd add "$TURL/m26.git" b.c -p sub/a.c)-$(git config -f .git-filesync file.sub/b.c.path)" \
    "0-sub/a.c"
  git reset -q -- .git-filesync sub/b.c && git checkout -q -- .git-filesync && rm -f sub/b.c
}

if command -v cygpath >/dev/null; then
  cmd //c mklink //J "$(cygpath -w "$T/j26")" "$(cygpath -w "$T/s26")" >/dev/null
  link26 "junction" "$T/j26"
  cmd //c rmdir "$(cygpath -w "$T/j26")"          # the junction only, not its target
  # a free drive letter for subst (session-wide: removed right away)
  D26=
  for l in Z Y X W V U T S R Q P O N; do
    [ -d "$l:/" ] && continue                    # in use: never subst /d it
    if cmd //c subst "$l:" "$(cygpath -w "$T")" >/dev/null 2>&1; then D26=$l; break; fi
  done
  if [ -n "$D26" ]; then
    link26 "subst drive" "$D26:/s26"
    cmd //c subst "$D26:" //d >/dev/null; D26=
  else
    echo "skipped: no free drive letter for subst"
  fi
elif ln -s "$T/s26" "$T/l26" 2>/dev/null; then
  link26 "symlink" "$T/l26"
else
  echo "skipped: no symlinks here"
fi


# =============================================================================
# summary
# =============================================================================
section "27. [dir] entries: a directory synced as a whole, files of its own"
# =============================================================================
cd "$T"

# m27 (only via mapping): lib/ with sources, a test directory and a README
git init -q m27
(cd m27 && mkdir -p lib/sub lib/t && printf 'a1\na2\na3\n' > lib/a.c && echo b > lib/sub/b.c \
  && echo t > lib/t/x_test.c && echo r > lib/README && echo top > top.txt \
  && git add . && git commit -qm init)
new_repo s27
git filesync source map file:///nowhere/m27.git "$T/m27" >/dev/null
URL27=file:///nowhere/m27.git

# add DIR: one entry for the directory, its files fetched
check "add DIR -n" "$(git filesync add -n $URL27 vendor -p lib --exclude t/ | sed 's/based on .*/based on X/')" \
  "would link vendor/ -> nowhere/m27:lib/ (main), 3 files: 3 fetched, based on X"
addc $URL27 vendor -p lib --exclude t/
check "add DIR: one [dir] entry" \
  "$(git config -f .git-filesync --get-regexp '^dir\.' | cut -d' ' -f1 | oneline)" \
  "dir.vendor.source dir.vendor.path dir.vendor.exclude dir.vendor.commit dir.vendor.tree "
check "add DIR: no [file] entries" "$(git config -f .git-filesync --get-regexp '^file\.' | lines)" "0"
check "add DIR: the upstream tree recorded" "$(git config -f .git-filesync dir.vendor.tree)" \
  "$(git -C ../m27 rev-parse HEAD:lib)"
check "add DIR: files" "$(git ls-files vendor | oneline)" "vendor/README vendor/a.c vendor/sub/b.c "
check "add DIR: message" "$(git log -1 --format=%B | sed '/^$/d; s/@[0-9a-f]* ([0-9-]*)$/@X/' | oneline)" \
  "[filesync] Add vendor/ from nowhere/m27@X Upstream: file:///nowhere/m27.git (main:lib/) - vendor/README - vendor/a.c - vendor/sub/b.c "
check "add DIR: status" "$(git filesync status)" "nothing to sync, all 3 linked files unmodified"
check "add DIR again: already linked" "$(rc git filesync add nowhere/m27 vendor -p lib)" "2"

# files of this repository in the directory: not looked at, never touched
echo mine > vendor/own.txt && mkdir vendor/build && echo o > vendor/build/out.o
git add vendor/own.txt && git commit -qm own
check "own files: status" "$(st)" ""
check "own files: pull" "$(git filesync pull vendor)" "vendor/: up to date"
check "own file: status refuses it, not linked" "$( (git filesync status vendor/own.txt; echo $?) 2>&1 | oneline)" \
  "error: 'vendor/own.txt' is not linked (in the linked directory 'vendor/', but not one of its files) 2 "
check "own file: diff refuses it" "$(rc git filesync diff vendor/own.txt)" "2"

# upstream: a file changed, one new, one deleted - pull follows all three
(cd ../m27 && echo a4 >> lib/a.c && echo n > lib/sub/new.c && git rm -q lib/README \
  && echo t2 >> lib/t/x_test.c && git add . && git commit -qm "a4, new, no README")
check "pending: short" "$(st)" "P"
check "pending: long" "$(git filesync status | grep pending: | sed 's/[[:space:]]*pending:[[:space:]]*//')" \
  "vendor/  (1 commit; files: 1 new, 1 deleted, 1 changed)"
check "diff --upstream: new, deleted and changed files" \
  "$(git filesync diff --upstream -- --name-status | oneline)" "D${TAB}vendor/README M${TAB}vendor/a.c A${TAB}vendor/sub/new.c "
check "pull -n" "$(git filesync pull -n vendor | hx)" \
  "vendor/: would sync (X -> X, 1 commit; 1 new, 1 deleted, 1 changed)"
OUT=$(git filesync pull vendor)
check "pull: summary" "$(echo "$OUT" | head -1 | hx)" "vendor/: synced (X -> X, 1 commit; 1 new, 1 deleted, 1 changed)"
check "pull: staged" "$(git diff --cached --name-status | oneline)" \
  "M${TAB}.git-filesync D${TAB}vendor/README M${TAB}vendor/a.c A${TAB}vendor/sub/new.c "
check "pull: own files stay" "$(cat vendor/own.txt vendor/build/out.o | oneline)" "mine o "
git commit -q --no-edit
check "pull: message" "$(git log -1 --format=%B | sed -n '/^- vendor/p' | oneline)" \
  "- vendor/README (deleted upstream) - vendor/a.c (changed upstream) - vendor/sub/new.c (new upstream) "
check "pull: up to date" "$(st)" ""

# not adaptable (the default): a modification is not allowed
echo local >> vendor/a.c && git commit -qam local
check "not adaptable: status -s" "$(git filesync status -s)" "    vendor/  (adapted, not adaptable!)"
check "not adaptable: long" "$(git filesync status | grep adapted: | sed 's/^[[:space:]]*//')" \
  "adapted:    vendor/  (1 of 3 files, NOT ALLOWED: not adaptable)"
(cd ../m27 && echo b2 >> lib/sub/b.c && git commit -qam b2)
check "not adaptable: pull refused" "$(git filesync pull vendor 2>&1 | grep -c 'NOT ALLOWED (not adaptable)')" "1"

# adaptable: merged; a file adapted here and deleted upstream is refused
quiet git filesync set --adaptable vendor && git commit -qm adaptable
check "adaptable: pull merges" "$(pullc vendor | head -1 | hx)" "vendor/: synced (X -> X, 1 commit; 1 changed)"
check "adaptable: adaptation kept" "$(tail -1 vendor/a.c)" "local"
(cd ../m27 && git rm -q lib/a.c && git commit -qm "no a.c")
check "adapted, deleted upstream: refused" \
  "$(git filesync pull vendor 2>&1 | grep -c '^error: vendor/a.c: deleted upstream, but adapted here')" "1"
check "adapted, deleted upstream: --force keeps it as a file of this repository" \
  "$(pullc --force vendor >/dev/null; git ls-files vendor/a.c; st)" "vendor/a.c"
(cd ../m27 && git revert --no-edit HEAD >/dev/null)
check "back upstream: an existing, different file is refused" \
  "$(git filesync pull vendor 2>&1 | grep -c '^error: vendor/a.c: new upstream, but another file is here')" "1"
check "--force (adaptable): kept as an adaptation" "$(pullc --force vendor >/dev/null; stn)" "    (adapted)"

# a missing file is never allowed - unless upstream deleted it too
git rm -q vendor/sub/b.c && git commit -qm "no b.c"
check "missing: short" "$(git filesync status -s)" "  D vendor/  (missing!)"
check "missing: long" "$(git filesync status | grep missing: | sed 's/^[[:space:]]*//')" \
  "missing:    vendor/  (1 of 3 files, NOT ALLOWED: still linked)"
(cd ../m27 && echo n2 >> lib/sub/new.c && git commit -qam n2)
check "missing: pull refused" "$(git filesync pull vendor 2>&1 | grep -c '1 of 3 files missing (vendor/sub/b.c)')" "1"
check "missing: pull --all leaves it out" "$(git filesync pull --all 2>&1 | grep -c 'missing - left out')" "0"
check "restore FILE of a [dir]" "$(git filesync restore vendor/sub/b.c | sed 's/@.*//')" \
  "vendor/sub/b.c: restored (nowhere/m27"
check "restore: own file refused" "$(rc git filesync restore vendor/own.txt)" "2"
quiet git filesync restore -SW vendor && git commit -qm restored
check "restore DIR: back to the base, own files stay" "$(st)-$(cat vendor/own.txt)" "P-mine"
rm vendor/sub/b.c                     # deleted, not staged
(cd ../m27 && git rm -q lib/sub/b.c && git commit -qm "no b.c")
check "missing, deleted upstream too: pull goes" "$(pullc vendor | head -1 | hx)" "vendor/: synced (X -> X, 2 commits; 1 deleted, 1 changed)"
check "missing, deleted upstream too: no longer the entry's" "$(st)" ""
check "missing, deleted upstream too: the deletion committed" "$(git ls-files vendor/sub/b.c; git status --porcelain vendor/sub)" ""

# a new upstream file where one of this repository is
echo mine > vendor/sub/c.c && git add vendor/sub/c.c && git commit -qm c
(cd ../m27 && echo c > lib/sub/c.c && git add . && git commit -qm c)
check "collision: refused" "$(rc git filesync pull vendor)" "2"
check "collision: --overwrite takes the upstream file" "$(pullc --overwrite vendor >/dev/null; cat vendor/sub/c.c)" "c"

# commands that change an entry take it whole
check "pull FILE of a [dir]: refused" "$(git filesync pull vendor/a.c 2>&1)" \
  "error: 'vendor/a.c' is in the linked directory 'vendor/' - give 'vendor' (the whole entry)"
check "add FILE into a [dir]: refused" "$(rc git filesync add $URL27 vendor/top.txt -p top.txt)" "2"
check "add DIR over linked files: refused" \
  "$(fsd add -n $URL27 . -p / 2>&1 | grep -c 'overlaps with the entry for vendor/')" "1"
check "add --per-file into a [dir]: refused" \
  "$(git filesync add -n --per-file $URL27 vendor -p lib 2>&1)" \
  "error: cannot link 'vendor/a.c': it is in the linked directory vendor/"

# diff: the files of the entry only
echo more >> vendor/sub/new.c && echo x >> vendor/own.txt
check "diff: files of the entry" "$(git filesync diff -- --name-only | oneline)" "vendor/sub/new.c "
check "diff FILE of a [dir]" "$(git filesync diff vendor/sub -- --name-only | oneline)" "vendor/sub/new.c "
git checkout -q vendor/sub/new.c vendor/own.txt

# set shows an entry as the command that sets it; entered again, no change
check "set DIR: shows the command" "$(git filesync set vendor)" \
  "git filesync set vendor/ --source $URL27 -b main --no-tag -p lib --adaptable --no-include --exclude t/"
check "set DIR: the command again changes nothing" "$(eval "$(git filesync set vendor)")" "nothing to change"
check "set -p, the same path: nothing to change" "$(git filesync set vendor -p lib)" "nothing to change"

# set --include / --exclude: only the registry - the files follow at the next
# pull, as for a change upstream; until then the base keeps the old patterns
check "set -n --include" "$(git filesync set -n --include sub/ vendor)" \
  "would: vendor/: include (none) -> sub/ (at the next pull: 0 new, 1 deleted)"
check "set -n: nothing changed" "$(git config -f .git-filesync dir.vendor.include || echo none)" "none"
check "set --no-exclude" "$(git filesync set --no-exclude vendor | head -1)" \
  "vendor/: exclude t/ -> (none) (at the next pull: 1 new, 0 deleted)"
check "set --no-exclude: only the registry staged" "$(git diff --cached --name-only | oneline)" ".git-filesync "
check "set --no-exclude: the old patterns kept" "$(git config -f .git-filesync dir.vendor.exclude || \
  echo none) $(git config -f .git-filesync dir.vendor.synced-exclude)" "none t/"
check "set --no-exclude: pending" "$(git filesync status | grep pending: | sed 's/[[:space:]]*pending:[[:space:]]*//')" \
  "vendor/  (patterns changed; files: 1 new)"
check "set the old patterns again: no synced-exclude" "$(git filesync set --exclude t/ vendor | head -1) \
$(git config -f .git-filesync dir.vendor.synced-exclude || echo none) $(st)" \
  "vendor/: exclude (none) -> t/ (at the next pull: 0 new, 0 deleted) none "
quiet git filesync set --include sub/ vendor
check "set --include, none before: synced-include empty" "$(grep -c '^	synced-include = ""$' .git-filesync)" "1"
check "set --include: pending" "$(git filesync status | grep pending: | sed 's/[[:space:]]*pending:[[:space:]]*//')" \
  "vendor/  (patterns changed; files: 1 deleted)"
quiet git filesync set --no-include vendor
check "set --no-include: back to the synced patterns" "$(grep -c synced- .git-filesync)" "0"
# without the base tree, the old patterns are kept too (files unknown)
git config -f .git-filesync dir.vendor.tree 0123456789012345678901234567890123456789
check "set, base tree unavailable: no counts" "$(git filesync set --include sub/ vendor 2>/dev/null | head -1)" \
  "vendor/: include (none) -> sub/"
check "set, base tree unavailable: synced-include" "$(grep -c '^	synced-include = ""$' .git-filesync)" "1"
git reset -q && git checkout -q .git-filesync

# patterns that only drop a file gone here already: pull stages the deletion
git rm -q vendor/sub/c.c && git commit -qm "no c.c"
quiet git filesync set --exclude t/ --exclude c.c vendor
git commit -qm "exclude c.c"
check "deselected and gone here: pull" "$(pullc vendor | head -1 | hx)" "vendor/: synced (X; 1 deleted)"
check "deselected and gone here: synced-* gone, up to date" "$(grep -c synced- .git-filesync)-$(st)" "0-"
quiet git filesync set --exclude t/ vendor && git commit -qm "c.c again"
quiet pullc vendor
check "selected again: back" "$(cat vendor/sub/c.c)" "c"
quiet git filesync set --no-exclude vendor
git commit -qm "with tests"
check "pull: newly selected files fetched" "$(pullc vendor | head -1 | hx)" "vendor/: synced (X; 1 new)"
check "pull: the old patterns gone, the file there" \
  "$(git config -f .git-filesync dir.vendor.synced-exclude || echo none) $(head -1 vendor/t/x_test.c)" "none t"
check "pull: message" "$(git log -1 --format=%B | grep -c '^- vendor/t/x_test.c (now selected by the patterns)$')" "1"

# files no longer selected: deleted by pull, as if deleted upstream - an
# adapted one is refused, --force keeps it as a file of this repository
echo mine >> vendor/t/x_test.c
git commit -qam "adapt a test"
quiet git filesync set --exclude 'a b' --exclude "it's" --exclude '#x' vendor
check "set --exclude: patterns shell-quoted" "$(git config -f .git-filesync dir.vendor.exclude)" \
  "'a b' 'it'\"'\"'s' '#x'"
check "set --exclude: quoted patterns read back" "$(git filesync set vendor | grep -o -- "--exclude .*")" \
  "--exclude 'a b' --exclude 'it'\"'\"'s' --exclude '#x'"
git reset -q && git checkout -q .git-filesync
quiet git filesync set --exclude 't/' --exclude '*_test.c' vendor
check "set --exclude: patterns in one line" "$(git config -f .git-filesync dir.vendor.exclude)" "t/ '*_test.c'"
git commit -qm "no tests"
check "pull: an adapted file no longer selected is refused" "$(git filesync pull vendor 2>&1 | \
  grep -c '^error: vendor/t/x_test.c: no longer selected by the patterns, but adapted here - use ')" "1"
check "pull --force: kept as a file of this repository" \
  "$(pullc --force vendor | head -1 | hx)-$(tail -1 vendor/t/x_test.c)-$(st)" "vendor/: synced (X; 1 deleted)-mine-"
check "pull --force: the old patterns gone" "$(git config -f .git-filesync dir.vendor.synced-exclude || echo none)" "none"
check "set --list: all entries" "$(git filesync set --list | cut -d' ' -f4)" "vendor/"

# quoted patterns select files as they read: names with a blank, ' and #
cd "$T"
git init -q m27q
(cd m27q && mkdir lib && for f in 'a b' "it's" '#x' keep; do echo 1 > "lib/$f"; done \
  && git add . && git commit -qm init)
new_repo s27q
git filesync source map file:///nowhere/m27q.git "$T/m27q" >/dev/null
addc file:///nowhere/m27q.git q -p lib --exclude 'a b' --exclude "it's" --exclude '#x'
check "quoted patterns: add" "$(git ls-files q | oneline)" "q/keep "
(cd ../m27q && for f in 'a b' "it's" '#x' keep; do echo 2 > "lib/$f"; done && git commit -qam two)
check "quoted patterns: pull, as read from the registry" \
  "$(pullc q | head -1 | hx) $(git ls-files q | oneline)$(cat q/keep)" "q/: synced (X -> X, 1 commit; 1 changed) q/keep 2"
cd "$T/s27"

# mv: the whole directory, own files too; unlink and rm
quiet git filesync mv vendor third && git commit -qm mv
check "mv DIR" "$(git config -f .git-filesync --get-regexp '^dir\..*\.path')-$(cat third/own.txt)" \
  "dir.third.path lib-mine"
check "mv DIR: status" "$(st)" ""
check "rm DIR" "$(git filesync rm third)" "removed third/ (3 files; files of this repository stay)"
check "rm DIR: own files stay" "$(ls third | oneline)" "build own.txt t "
git reset -q --hard && git clean -qfd
check "unlink DIR" "$(git filesync unlink third)" "unlinked third/ (files kept)"
git reset -q --hard

# written by hand: pull does the first sync; the root of the upstream repository
new_repo "$T/s27b"
git filesync source map $URL27 "$T/m27" >/dev/null
printf '[source "m27"]\n\turl = %s\n\tbranch = main\n[dir "up"]\n\tsource = m27\n\tpath = /\n\texclude = lib/\n' \
  $URL27 > .git-filesync
git add .git-filesync && git commit -qm reg
check "new [dir]: status" "$(st)" "N"
check "new [dir]: pull --all" "$(git filesync pull --all | head -1 | hx)" "up/: synced (X; first sync; 1 file: 1 fetched)"
check "new [dir]: the root" "$(git ls-files up | oneline)" "up/top.txt "
git commit -q --no-edit
# the upstream directory deleted: pull refuses, like for a file
addc $URL27 sub -p lib/sub
(cd ../m27 && git rm -rq lib/sub && git commit -qm "no sub")
check "upstream directory deleted: short" "$(st sub)" "X"
check "upstream directory deleted: pull refused" \
  "$(git filesync pull sub 2>&1 | grep -c "^error: sub/: 'lib/sub/' was deleted in")" "1"
check "upstream directory deleted: difftool --upstream" \
  "$(git filesync difftool -y --upstream sub -- -x true 2>&1; echo $?)" "0"
# only files the patterns leave out changed upstream (lib/sub above): the
# synced commit stays, and the tree recorded is the one at that commit
echo mine >> up/top.txt && git commit -qam mine
quiet pullc --overwrite up
check "tree at the synced commit" "$(git config -f .git-filesync dir.up.tree)" \
  "$(git -C ../m27 rev-parse "$(git config -f .git-filesync dir.up.commit)^{tree}")"

# git calls don't grow with the number of files (see section 21)
if ! command -v cygpath >/dev/null; then
  cd "$T"
  git init -q m27p && (cd m27p && mkdir lib && for i in $(seq 1 60); do echo "v$i" > lib/f$i.c; done \
    && git add . && git commit -qm init)
  new_repo "$T/s27p"
  git filesync source map file:///nowhere/m27p.git "$T/m27p" >/dev/null
  addc file:///nowhere/m27p.git src -p lib --include 'f[1-3]?.c'      # 30 files
  C30=$(calls status)
  addc --force file:///nowhere/m27p.git src -p lib                    # all 60
  C60=$(calls status)
  check "[dir] status: git calls independent of the number of files ($C30 / $C60)" \
    "$([ "$C60" -le "$((C30 + 2))" ] && echo yes)" "yes"
  for i in 1 2 3 4 5 6 7 8 9; do echo local >> src/f$i.c; done
  git commit -qam adapt && quiet git filesync set --adaptable src && git commit -qm adaptable
  check "[dir] status: adapted files cost no git calls each" \
    "$([ "$(calls status)" -le "$((C60 + 3))" ] && echo yes)" "yes"
  (cd ../m27p && for i in $(seq 1 60); do echo "w$i" >> lib/f$i.c; done && git commit -qam w)
  CP=$(calls pull src)
  check "[dir] pull: git calls only for the merges ($CP for 60, 9 merged)" \
    "$([ "$CP" -le $((C60 + 3 * 9 + 20)) ] && echo yes)" "yes"
fi


# =============================================================================
section "28. pull --overwrite of uncommitted changes; pull -W; registry changes not staged"
# =============================================================================
cd "$T"
git init -q m28 && (cd m28 && echo a > f && echo x > g && mkdir d && echo 1 > d/one && echo 2 > d/two \
  && git add . && git commit -qm init)
new_repo s28
git filesync source map file:///nowhere/m28.git "$T/m28" >/dev/null
addc file:///nowhere/m28.git f && addc file:///nowhere/m28.git g && addc file:///nowhere/m28.git d
(cd ../m28 && echo b > f && echo y > g && echo 1b > d/one && git rm -q d/two && echo 3 > d/three \
  && git add . && git commit -qm 2)

# pull -W: file and entry in the working tree only - to try a newer version
OUT=$(git filesync pull -W f 2>&1); RC=$?
check "pull -W: written, the entry too, nothing staged" \
  "$RC-$(cat f)-$(git status --porcelain | oneline)$(git config --blob :.git-filesync file.f.blob | cut -c1-7)" \
  "0-b- M .git-filesync  M f $(git -C ../m28 rev-parse --short=7 HEAD~1:f)"
check "pull -W: output" "$(echo "$OUT" | hx)" "f: updated in the working tree only (X -> X, 1 commit)"
check "pull -W: not pending, not staged" "$(st f)" "  U"
check "pull -W: status says so" \
  "$(git filesync status | grep -A3 '^Changes not staged for commit:' | grep -cE "^${TAB}updated:[[:space:]]+f  \([0-9a-f]+ -> [0-9a-f]+\)\$")" "1"
check "pull -W: diff shows no modification" "$(git filesync diff f)" ""
check "pull -W again: up to date" "$(git filesync pull -W f 2>&1)" "f: up to date"
OUT=$(git filesync pull f 2>&1)
check "pull stages it, nothing discarded" "$(echo "$OUT" | grep -c discard)-$(git status --porcelain | oneline)" \
  "0-M  .git-filesync M  f "
check "pull: the message from what is committed" "$(grep -c '^Upstream changes since' .git/FILESYNC_MSG)" "1"
git commit -q --no-edit

# pull --overwrite discards uncommitted changes, kept as a blob
echo mine >> g
OUT=$(git filesync pull --overwrite g 2>&1)
ID=$(echo "$OUT" | sed -n 's/^discarded: g (git show \([0-9a-f]*\) to get it back)$/\1/p')
check "pull --overwrite: uncommitted changes discarded" "$(cat g)-$(git show "$ID" | oneline)" "y-x mine "
git commit -q --no-edit

# a [dir] entry: restore takes back what pull -W wrote, also its new files
check "pull -W [dir]: written, the entry too, nothing staged" \
  "$(rc git filesync pull -W d)-$(git status --porcelain | oneline)$(st d)" \
  "0- M .git-filesync  M d/one  D d/two ?? d/three   U"
check "restore [dir]: back, the new file gone (kept as discarded)" \
  "$(git filesync restore d 2>&1 | grep -c '^discarded: d/three ')-$(git status --porcelain | oneline)" "1-"
quiet git filesync pull -W d
check "pull after pull -W [dir]: the file the new base hasn't goes from the index too" \
  "$(quiet git filesync pull d; git status --porcelain | oneline)" "M  .git-filesync M  d/one A  d/three D  d/two "
git reset -q --hard && rm -f d/three
echo mine >> d/one
check "pull [dir]: refuses uncommitted changes" "$(rc git filesync pull d)" "2"
check "pull --overwrite [dir]: uncommitted changes discarded" \
  "$(git filesync pull --overwrite d 2>&1 | grep -c '^discarded: d/one ')-$(cat d/one)" "1-1b"
git commit -q --no-edit
echo mine >> f
check "pull --all --overwrite: an up-to-date file restored" \
  "$(git filesync pull --all --overwrite 2>&1 | grep -c '^f: restored - the same as committed, nothing to commit$')-$(cat f)" "1-b"

# R2: a command stages what it changes in .git-filesync - changes made by
# hand stay unstaged (no warning needed)
echo "# mine" >> .git-filesync
git config -f .git-filesync source.extra.url https://example.com/extra
check "set: only its change staged" \
  "$(git filesync set --adaptable g 2>&1 | grep -c warning) $(git diff --cached -U0 .git-filesync | grep -E '^[-+][^-+]' | oneline)" \
  "0 +	adaptable = true "
check "... the hand-made ones stay unstaged" "$(git diff -U0 .git-filesync | grep -cE '^\+(# mine|\[source "extra"\])')" "2"
check "set: only adaptable changed: nothing to pull" "$(git filesync set --no-adaptable g 2>&1 | tail -1)" ".git-filesync staged"
check "edit: the sections it changes" \
  "$(GIT_EDITOR='f() { git config -f "$1" file.g.adaptable true; }; f' git filesync edit >/dev/null 2>&1; git diff --cached -U0 .git-filesync | grep -E '^[-+][^-+]' | oneline)" \
  "+	adaptable = true "
printf '#!/bin/sh\necho "# edited" >> "$1"\n' > "$T/ed28.sh"
check "edit: only a comment: nothing staged" "$(GIT_EDITOR="sh '$T/ed28.sh'" git filesync edit 2>&1 | grep -v '^warning')" \
  ".git-filesync: only comments or layout changed - nothing staged"
git commit -q -m registry && git checkout -q -- .git-filesync
: > .git-filesync
check "registry emptied by hand: add stages its entry, the others stay staged" \
  "$(quiet git filesync add file:///nowhere/m28.git h -p f; git show :.git-filesync | grep -E '^\[' | oneline)" \
  '[source "nowhere/m28"] [file "f"] [file "g"] [dir "d"] [file "h"] '
git reset -q --hard && rm -f h
# CRLF already in the index: git leaves it (no change)
sedi 's/$/\r/' .git-filesync && git add .gitattributes .git-filesync 2>/dev/null; git add .git-filesync && git commit -qm crlf
echo '* text=auto' > .gitattributes && git add .gitattributes && git commit -qm attrs
check "registry with CRLF in the index: no warning" \
  "$(git filesync set --adaptable g 2>&1 | grep -c warning)" "0"
git reset -q --hard HEAD~2
# a merge conflict in the registry: refused until resolved
blob=$(git hash-object -w .git-filesync)
git update-index --force-remove .git-filesync
printf '100644 %s 1\t.git-filesync\n100644 %s 2\t.git-filesync\n100644 %s 3\t.git-filesync\n' "$blob" "$blob" "$blob" |
  git update-index --index-info
check "registry with a merge conflict: refused" "$(rc git filesync set --adaptable g) $(git filesync status 2>&1)" \
  "2 error: .git-filesync has a merge conflict - resolve it with 'git filesync edit' (or by hand, then 'git add .git-filesync')"
check "... edit -W resolves it in the working tree only" \
  "$(GIT_EDITOR=true git filesync edit -W 2>&1) $(git ls-files -u .git-filesync | wc -l | tr -d ' ') $(rc git filesync status)" \
  ".git-filesync: conflict resolved in the working tree only - 'git add .git-filesync' stages it 3 2"
check "... edit resolves it" "$(GIT_EDITOR=true git filesync edit 2>&1) $(git ls-files -u .git-filesync | wc -l | tr -d ' ') $(rc git filesync status)" \
  ".git-filesync: conflict resolved and staged 0 0"
git reset -q --hard
git update-index --cacheinfo "100644,$(printf '[broken\n' | git hash-object -w --stdin),.git-filesync"
check "a staged registry that can't be parsed: an error" "$(rc git filesync status) $(rc git filesync restore f) $(cat f)" "2 2 b"
check "... edit -W without a change: says so" "$(GIT_EDITOR=true git filesync edit -W 2>&1)" ".git-filesync: no changes"
git reset -q --hard
# add -W: entry and file in the working tree only; mv, pull, restore of it
check "add -W: in the working tree only" \
  "$(git filesync add -W file:///nowhere/m28.git h -p f 2>&1 | grep -c 'in the working tree only') $(git status --porcelain | oneline)$(st h)" \
  "1  M .git-filesync ?? h   A"
check "... diff --cached: nothing" "$(git filesync diff --cached)" ""
quiet git filesync mv h h2
check "mv of an entry only in the working tree: stays unstaged" \
  "$(git config --blob :.git-filesync --get-regexp '^file[.]h' | wc -l | tr -d ' ') $(st h2)" "0   A"
check "... pull stages it" "$(quiet git filesync pull h2; git status --porcelain | oneline)" "M  .git-filesync A  h2 "
check "... restore -S: out of the index, the working tree keeps it" \
  "$(git filesync restore -S h2) $(git status --porcelain | oneline)" "h2: unstaged (not in HEAD yet)  M .git-filesync ?? h2 "
check "... restore: entry and file gone" \
  "$(git filesync restore h2 | sed -E 's/ \(git show [0-9a-f]+ to get it back\)//' | oneline)$(git status --porcelain | oneline)$(ls h2 2>/dev/null)" \
  "discarded: h2 h2: removed (not in the index yet) "
git reset -q --hard
# set: says whether pull has something to do (advice.statusHints: the hint)
git -C ../m28 tag t28
check "set: something to pull: said, the hint as advice.statusHints says" \
  "$(git -c advice.statusHints=false filesync set g --tag t28 2>&1 | tail -1)" ".git-filesync staged - pending until pull"
git reset -q --hard

# staged changes count as uncommitted: the index differs from HEAD, the working tree not
echo staged >> g && git add g && git show HEAD:g > g
(cd ../m28 && echo y2 > g && git commit -qam 3)
check "pull refuses staged changes" "$(rc git filesync pull g)-$(git show :g | oneline)" "2-y staged "
check "pull --overwrite: staged version kept" \
  "$(git filesync pull --overwrite g 2>&1 | grep -c '^discarded: g, as staged ')-$(cat g)" "1-y2"
git commit -q --no-edit

# status: a staged change is uncommitted too, also with the working tree as in HEAD (git: MM)
echo other >> f && git add f && git show HEAD:f > f
check "status: staged change reported" "$(git filesync status -s f)" " MM f  (not adaptable!)"
check "status --exit-code: staged change" "$(rc git filesync status --exit-code f)" "1"
check "rm refuses a staged change" "$(rc git filesync rm f)" "2"
check "pull -n -W --overwrite: the index stays, nothing lost" \
  "$(git filesync pull -n -W --overwrite f 2>&1 | grep -c discarding)" "0"
check "pull -n --overwrite: the staged change would be discarded" \
  "$(git filesync pull -n --overwrite f 2>&1 | grep -c 'discarding uncommitted changes')" "1"
git reset -q f
check "status: unstaged again, nothing to report" "$(st f)" ""

# --overwrite discards committed adaptations also when the file is up to date
echo adapted > g && git commit -qam adapt && git show HEAD~1:g > g
check "pull -n --overwrite: committed adaptations of an up-to-date file: restore" \
  "$(git filesync pull -n --overwrite g 2>&1 | grep -c '^g: would restore ')" "1"
check "pull --overwrite: committed adaptations of an up-to-date file go" \
  "$(git filesync pull --overwrite g 2>&1 | grep -c 'staged')-$(git status --porcelain g)" "1-M  g"
git commit -q --no-edit

# pull --all --overwrite leaves out a missing file, also one with committed adaptations
quiet git filesync set --adaptable g && git commit -q -m adaptable
echo adapted > g && git commit -qam adapt && rm g
check "pull --all --overwrite: a missing adapted file left out" \
  "$(git filesync pull --all --overwrite 2>&1 | grep -c '^warning: g: missing - left out')-$(rc git filesync pull --all --overwrite)" "1-0"
git checkout -q -- g

# dry run of a [dir] entry names uncommitted changes it would discard
echo mine >> d/one
check "pull -n --overwrite [dir]: names uncommitted changes" \
  "$(git filesync pull -n --overwrite d 2>&1 | grep -c 'discarding uncommitted changes')" "1"
git checkout -q -- d/one

# pull -W of a new link whose file is already the upstream version: nothing written
git config -f .git-filesync file.h.source "$(git config -f .git-filesync file.f.source)"
git config -f .git-filesync file.h.path f && cp f h
check "pull -W, new link already upstream's: only the entry" \
  "$(git filesync pull -W h 2>&1 | hx) $(git status --porcelain h)" "h: updated in the working tree only (X; first sync; existing file) ?? h"
git checkout -q -- .git-filesync && rm -f h


# a pull staged, not committed yet, is no local change: compared with the base in HEAD
cd "$T/s28"
(cd ../m28 && echo c > f && git commit -qam 4 && echo d > f && git commit -qam 5 \
  && echo 1c > d/one && git commit -qam 6)
C4=$(git -C ../m28 rev-parse HEAD~2)
quiet git filesync pull --commit "$C4" f
check "staged pull: no violation" "$(git filesync status -s f)" "PU  f"
check "... status: to be committed" \
  "$(git filesync status f | grep -A3 '^Changes to be committed:' | grep -cE "^${TAB}updated:[[:space:]]+f  \([0-9a-f]+ -> [0-9a-f]+\)\$")" "1"
check "... diff --cached: no modification" "$(git filesync diff --cached f)" ""
check "... pull -W on top: both columns" "$(quiet git filesync pull -W f; st f)" " UU"
check "... restore: back to the staged one" "$(quiet git filesync restore f; cat f) $(st f)" "c PU"
check "pull again without a commit" "$(rc git filesync pull f)-$(git show :f)" "0-d"
check "staged pull: status --exit-code" "$(rc git filesync status --exit-code f)" "0"
check "pull again: both parts in the proposed message" "$(grep -c '^\[filesync\] Sync f ' .git/SQUASH_MSG)" "2"
OUT=$(git filesync pull --overwrite --commit "$C4" f 2>&1)
check "pull --overwrite of a staged pull: nothing discarded" \
  "$(echo "$OUT" | grep -c discarded)-$(grep -c 'were discarded' .git/FILESYNC_MSG)" "0-0"
git commit -q --no-edit
quiet git filesync pull d
check "staged pull [dir]: no violation" "$(git filesync status -s d | grep -c 'not adaptable')" "0"
check "staged pull [dir]: up to date" "$(git filesync pull d 2>&1)" "d/: up to date"
git commit -q --no-edit
(cd ../m28 && echo 1d > d/one && git commit -qam 7 && echo 1e > d/one && git commit -qam 8)
quiet git filesync pull d
check "staged pull [dir], pull --overwrite --commit: no adaptations discarded" \
  "$(rc git filesync pull --overwrite --commit "$(git -C ../m28 rev-parse HEAD~)" d)-$(git show :d/one)-$(grep -c discarded .git/FILESYNC_MSG)" "0-1d-0"
git commit -q --no-edit
echo own > k && git add k && git commit -qm k
quiet git filesync add --overwrite file:///nowhere/m28.git k -p f
check "add --overwrite of a committed file: no violation" "$(rc git filesync status --exit-code k)" "0"
git commit -q --no-edit

# restore takes the synced version (the base of the entry below): committed
# adaptations go from the working tree - said, git restore brings them back
quiet git filesync set --adaptable k && echo adapted > k && git commit -qam "adapt k"
check "restore of an adapted file: the adaptations go, said" \
  "$(git filesync restore k 2>&1 | tail -1) $(cat k) $(stn k)" \
  "k: adaptations removed (still staged: 'git restore <file>...' brings them back) $(git -C ../m28 show HEAD:f)   M (adapted)"
check "... again: nothing to restore, no note" "$(git filesync restore k 2>&1)" "k: nothing to restore"
git restore k
# an adaptation staged: diff --cached shows it against the base of the staged entry
echo staged >> k && git add k
check "diff --cached: the staged adaptation" "$(git filesync diff --cached k -- --name-only) $(st k)" "k  M"
check "... diff --committed: only the committed one" "$(git filesync diff --committed k | grep -c '^+staged')" "0"
check "restore -S: the index from HEAD's base" \
  "$(git filesync restore -S k | oneline)$(git show :k)" "k: restored in the index (nowhere/m28@$(git config -f .git-filesync file.k.commit | cut -c1-7)) k: adaptations removed (still committed: 'git restore -S <file>...' brings them back) $(git -C ../m28 show HEAD:f)"
git reset -q --hard
# pull stages the entry as it used it, also if the index has it: with its
# [source] - changes made by hand to them too; those to others stay unstaged
addc file:///nowhere/m28.git hh -p g
(cd ../m28 && echo z > g && git commit -qam g3)
git config -f .git-filesync source.nowhere/m28.note mine
git config -f .git-filesync file.k.note mine
quiet git filesync pull hh
check "pull: the entry staged as used, with its [source]; other entries not" \
  "$(git config --blob :.git-filesync source.nowhere/m28.note) $(git config --blob :.git-filesync file.k.note) $(git diff --cached .git-filesync | grep -c '^+	blob')" "mine  1"
git reset -q --hard
# a [dir] entry's proposed message names its files from what is committed (R3),
# also after pull -W
(cd ../m28 && echo 4 > d/four && git add d/four && git commit -qm four && echo 1f > d/one && git commit -qam 1f)
quiet git filesync pull -W --commit "$(git -C ../m28 rev-parse HEAD~)" d
quiet git filesync pull d
check "pull [dir] after pull -W: the files named from what is committed" \
  "$(grep -E '^- d/' .git/FILESYNC_MSG | oneline)" "- d/four (new upstream) - d/one (changed upstream) "
git reset -q --hard
# a [dir] after pull -W: a file changed by hand is refused, not staged along
quiet git filesync set --adaptable d && git commit -qm "d adaptable"
(cd ../m28 && echo 1g > d/one && git commit -qam 1g)
quiet git filesync pull -W d
echo hand >> d/three
check "pull [dir] after pull -W: a file changed by hand refused" \
  "$(rc git filesync pull d) $(git diff --cached --name-only | oneline)" "2 "
git reset -q --hard && rm -f d/four
# rm: the files only the staged entry has count too; the summary says what
# the run did (with -W: no proposed message)
(cd ../m28 && echo 5 > d/five && git add d/five && git commit -qm five)
quiet git filesync pull d
check "pull -W --commit back: the summary says what it did" \
  "$(git filesync pull -W --commit "$(git -C ../m28 rev-parse HEAD~)" d 2>&1 | hx)" \
  "d/: updated in the working tree only (X -> X; 1 deleted)"
check "rm [dir]: the file only the staged entry has counts too" \
  "$(rc git filesync rm d) $(git filesync rm -n -f d)" "2 would remove d/ (4 files)"
git reset -q --hard
# git restore --staged after a pull: the index as in HEAD, its entry newer -
# no modification of its own (R3): pull writes it anew
(cd ../m28 && echo g4 > g && git commit -qam g4)
quiet git filesync pull hh && git restore --staged hh
check "git restore --staged after a pull: not adaptable, but not refused" \
  "$(git filesync status -s hh) | $(quiet git filesync pull hh; git status --porcelain hh .git-filesync | oneline)" \
  " UM hh  (not adaptable!) | M  .git-filesync M  hh "
git reset -q --hard
# restore after pull -W of a new link (staged, not synced): back
git config -f .git-filesync file.nl.source nowhere/m28 && git config -f .git-filesync file.nl.path f
git add .git-filesync
quiet git filesync pull -W nl
check "restore after pull -W of a staged new link: back" \
  "$(git filesync restore nl | sed -E 's/ \(git show [0-9a-f]+ to get it back\)//' | oneline)$(git status --porcelain | oneline)$(ls nl 2>/dev/null)" \
  "discarded: nl nl: restored (not synced yet) M  .git-filesync "
git reset -q --hard
# edit of an entry only in the working tree: nothing staged, said
quiet git filesync add -W file:///nowhere/m28.git q -p f
check "edit of an entry only in the working tree: said, nothing staged" \
  "$(GIT_EDITOR='f() { git config -f "$1" file.q.adaptable true; }; f' git filesync edit 2>&1 | tail -1) $(git diff --cached --name-only | oneline)" \
  ".git-filesync changed in the working tree only (use \"git filesync status\" to see what changes, \"git filesync pull -W <file>...\" to sync) "
git reset -q --hard && rm -f q
# restore -S of a [dir] after set --include: the base keeps the patterns it
# was synced with
(cd ../m28 && mkdir e && echo x > e/x.c && echo y > e/y.h && git add e && git commit -qm e)
addc file:///nowhere/m28.git e --include '*.c'
quiet git filesync set --include '*.h' e
check "restore -S [dir] after set --include: synced with the old patterns" \
  "$(quiet git filesync restore -S e; git config --blob :.git-filesync dir.e.synced-include) $(git ls-files e | oneline)" \
  "'*.c' e/x.c "
check "... restore: only the files of that base" "$(quiet git filesync restore e; ls e | oneline)" "x.c "
git reset -q --hard
# pull -W, then git add of the file only: the index has the working tree
# entry's base - nothing lost, pull stages it
(cd ../m28 && echo g5 > g && git commit -qam g5)
quiet git filesync pull -W hh && git add hh
check "pull -W + git add of the file: pull stages it" \
  "$(rc git filesync pull hh) $(git status --porcelain hh .git-filesync | oneline)" "0 M  .git-filesync M  hh "
git reset -q --hard
# pull --all --overwrite: adaptations only in the index go too
addc file:///nowhere/m28.git ka -p f --adaptable
echo staged >> ka && git add ka && git show HEAD:ka > ka
check "pull --all --overwrite: staged adaptations discarded" \
  "$(quiet git filesync pull --all --overwrite; git show :ka)" "$(git show HEAD:ka)"
git reset -q --hard
# restore -S of an entry new in the index and one only in HEAD and the
# working tree: their [source] stays
git init -q ../m28b && (cd ../m28b && echo p > p && git add p && git commit -qm p)
git filesync source map file:///nowhere/m28b.git "$T/m28b" >/dev/null
addc file:///nowhere/m28b.git p
quiet git filesync unlink p && quiet git filesync add -W file:///nowhere/m28b.git p
quiet git filesync add file:///nowhere/m28b.git p2 -p p
check "restore -S of entries of one [source]: it stays" \
  "$(quiet git filesync restore -S p p2; git config --blob :.git-filesync file.p.source) $(git config --blob :.git-filesync source.nowhere/m28b.url)" \
  "nowhere/m28b file:///nowhere/m28b.git"
git reset -q --hard && rm -f p2
# set: the index has the file in this repository's form (here LF, upstream CRLF)
(cd ../m28 && printf 'a\r\nb\r\n' > crlf.txt && git add crlf.txt && git commit -qm crlf)
echo 'cr text' > .gitattributes && git add .gitattributes && git commit -qm attrs
quiet git filesync add -W file:///nowhere/m28.git cr -p crlf.txt && git add cr
check "set: the file staged in this repository's form - the entry staged" \
  "$(git filesync set --adaptable cr 2>&1 | tail -1) $(git config --blob :.git-filesync file.cr.adaptable)" \
  ".git-filesync staged true"
git reset -q --hard && rm -f cr
# source set --url after pull -W: each layer's entry keeps its own base,
# with the commit it has in the other repository
git init -q ../m7 && (cd ../m7 && echo 1 > w && git add w && git commit -qm one)
git init -q ../m7m && (cd ../m7m && echo 1 > w && git add w && git commit -qm "mirror one" \
  && echo 2 > w && git commit -qam "mirror two")
git filesync source map file:///nowhere/m7.git "$T/m7" >/dev/null
git filesync source map file:///nowhere/m7m.git "$T/m7m" >/dev/null
addc file:///nowhere/m7.git w
(cd ../m7 && echo 2 > w && git commit -qam two)
quiet git filesync pull -W w
quiet git filesync source set nowhere/m7 --url file:///nowhere/m7m.git
check "source set --url after pull -W: each layer's base translated" \
  "$(git config --blob :.git-filesync file.w.commit) $(git config -f .git-filesync file.w.commit)" \
  "$(git -C ../m7m rev-parse HEAD~) $(git -C ../m7m rev-parse HEAD)"
git reset -q --hard
# a merge conflict in the registry, deleted on one side
blob=$(git hash-object -w .git-filesync)
git update-index --force-remove .git-filesync && rm .git-filesync
printf '100644 %s 1\t.git-filesync\n100644 %s 2\t.git-filesync\n' "$blob" "$blob" | git update-index --index-info
check "conflict, deleted on one side: how to resolve it" "$(git filesync edit 2>&1)" \
  "error: .git-filesync has a merge conflict, deleted on one side - resolve it with 'git rm .git-filesync', or keep it with 'git checkout --theirs .git-filesync' (or --ours) and 'git filesync edit'"
git checkout -q --ours .git-filesync
check "... deleted in the editor: removed and staged" \
  "$(GIT_EDITOR=rm git filesync edit 2>&1) $(git ls-files -s .git-filesync | wc -l | tr -d ' ')" \
  ".git-filesync: conflict resolved - removed and staged 0"
git reset -q --hard
git update-index --force-remove .git-filesync && rm .git-filesync
printf '100644 %s 1\t.git-filesync\n100644 %s 2\t.git-filesync\n' "$blob" "$blob" | git update-index --index-info
git checkout -q --ours .git-filesync
check "... edit -W: removed in the working tree only" \
  "$(GIT_EDITOR=rm git filesync edit -W 2>&1) $(git ls-files -u .git-filesync | wc -l | tr -d ' ') $(ls .git-filesync 2>/dev/null)" \
  ".git-filesync: conflict resolved - removed in the working tree only - 'git rm .git-filesync' stages it 2 "
git reset -q --hard
# an adaptable file after pull -W: the merge it wrote is nothing of its own -
# pull stages it (also after git add); a change after it is refused
(cd ../m28 && printf '1\n2\n3\n4\n5\n' > ml && mkdir md && printf '1\n2\n3\n4\n5\n' > md/a \
  && echo b > md/b && git add ml md && git commit -qm ml)
addc file:///nowhere/m28.git ml --adaptable && addc file:///nowhere/m28.git md --adaptable
sedi 's/^1$/1 mine/' ml md/a && echo mine >> md/b && git commit -qam "adapt ml md"
(cd ../m28 && sedi 's/^5$/5 up/' ml md/a && git rm -q md/b && git commit -qam "ml md")
quiet git filesync pull -W ml
check "pull -W of an adapted file: status says adapted" \
  "$(git filesync status | grep -cE "^${TAB}updated:[[:space:]]+ml  \([0-9a-f]+ -> [0-9a-f]+, adapted\)\$")" "1"
check "... pull stages it, the adaptation kept" \
  "$(rc git filesync pull ml) $(git status --porcelain ml | oneline)$(git show :ml | head -1)" "0 M  ml 1 mine"
git reset -q --hard
quiet git filesync pull -W ml && git add ml
check "... after git add of the file too" "$(rc git filesync pull ml) $(git status --porcelain ml | oneline)" "0 M  ml "
git reset -q --hard
quiet git filesync pull -W ml && echo more >> ml
check "... changed after it: refused" "$(rc git filesync pull ml)" "2"
git reset -q --hard
quiet git filesync pull ml && quiet git filesync restore -S ml
check "pull, then restore -S of an adapted file: pull again stages the merge" \
  "$(rc git filesync pull ml) $(git status --porcelain ml | oneline)$(git show :ml | head -1)" "0 M  ml 1 mine"
git reset -q --hard
# a new link in the working tree: HEAD's and the index's adaptations against
# their own entries' bases
echo staged >> ml && git add ml
git config -f .git-filesync --unset file.ml.commit && git config -f .git-filesync --unset file.ml.blob
check "new link, synced in the index: the adaptations of HEAD and the index" \
  "$(stn ml) $(git filesync diff --committed ml | grep -c '^+1 mine') $(git filesync diff --cached ml | grep -c '^+staged')" \
  "NMU (adapted) 1 1"
git reset -q --hard
# a [dir]: the same; a file pull -W --force kept as one of this repository stays
quiet git filesync pull -W --force md && echo precious >> md/b
check "pull [dir] after pull -W: merged files staged, the file kept stays" \
  "$(rc git filesync pull md) $(git status --porcelain md | oneline)$(tail -1 md/b)" \
  "0 M  md/a  M md/b precious"
git reset -q --hard
# restore -S of an entry only in the working tree: nothing to restore there
quiet git filesync add -W file:///nowhere/m28.git aw -p f
check "restore -S after add -W: nothing to restore" "$(git filesync restore -S aw 2>&1) $(rc git filesync restore -S aw)" \
  "aw: nothing to restore 0"
git reset -q --hard && rm -f aw
# edit of a registry that couldn't be read: the changes against the index
printf '[broken\n' >> .git-filesync
printf '#!/bin/sh\ngit show :.git-filesync > "$1" && git config -f "$1" --remove-section file.ka\n' > "$T/ed28b.sh"
check "edit of a broken registry: a removed section staged" \
  "$(GIT_EDITOR="sh '$T/ed28b.sh'" git filesync edit >/dev/null 2>&1; git config --blob :.git-filesync file.ka.path)" ""
git reset -q --hard
# git rm of a linked file: the deletion staged, as git shows it
git rm -q k
check "git rm of a linked file: deleted in the index only" "$(stn k)" " D  (missing!)"
git reset -q --hard
# a new link written by hand, then set: staged whole, not just the key set
git config -f .git-filesync file.nh.source nowhere/m28 && git config -f .git-filesync file.nh.path f
quiet git filesync set --adaptable nh
check "set of a new link the index hasn't: staged whole" \
  "$(git config --blob :.git-filesync file.nh.path) $(git config --blob :.git-filesync file.nh.adaptable)" "f true"
git reset -q --hard
# HEAD's entry in another upstream repository: its base looked up there
quiet git filesync pull -W w
quiet git filesync set --source file:///nowhere/m7m.git -b "$(git -C ../m7m branch --show-current)" w
check "HEAD's entry in another upstream: an exact copy there, not adapted" \
  "$(git filesync status -s w | grep -c adapted) $(rc git filesync pull w)" "0 0"
git reset -q --hard
# unlink staged, linked again in the working tree: both shown
quiet git filesync unlink g && quiet git filesync add -W --overwrite file:///nowhere/m28.git g
check "unlink staged: shown in the index" \
  "$(stn g) $(git filesync status | grep -cE "^${TAB}unlinked:[[:space:]]+g\$")" " DA (adapted, not adaptable!) 1"
git reset -q --hard
# pull --all: a stale file is written anew, as by pull FILE
(cd ../m28 && echo g6 > g && git commit -qam g6)
quiet git filesync pull hh && git restore --staged hh
check "pull --all: a stale file synced, not left out" \
  "$(git filesync pull --all 2>&1 | grep -c '^warning: hh:') $(git status --porcelain hh | oneline)" "0 M  hh "
git reset -q --hard
# an entry staged without its [source]: an error for it
git show :.git-filesync > "$T/reg28" && git config -f "$T/reg28" --remove-section source.nowhere/m28
git update-index --cacheinfo "100644,$(git hash-object -w "$T/reg28"),.git-filesync"
check "staged entry without its [source]: an error for it" \
  "$(git filesync status -s hh 2>&1 | head -1) $(rc git filesync restore -S hh)" \
  "error: hh: incomplete entry in .git-filesync as staged (needs a source with url and branch, and path) 2"
git reset -q --hard
# source rename of a source only in the working tree: said
quiet git filesync add -W file:///nowhere/m7m.git w2 -p w
check "source rename only in the working tree: said" \
  "$(git filesync source rename nowhere/m7m mm 2>&1)" "renamed nowhere/m7m -> mm; .git-filesync changed in the working tree only"
git reset -q --hard && rm -f w2
# pull [dir] after pull -W: the summary counts what it stages
(cd ../m28 && echo 1h > d/one && echo 6 > d/six && git add d && git commit -qm "d six")
quiet git filesync pull -W d
check "pull [dir] after pull -W: the summary counts the files staged" \
  "$(git filesync pull d 2>&1 | head -1 | hx) | $(git status --porcelain d | grep -c '^A ') $(git status --porcelain d | grep -c '^M ')" \
  "d/: synced (X; 3 new, 1 changed) | 3 1"
git reset -q --hard && rm -f d/six
# restore of some files of a [dir] synced otherwise below: refused
(cd ../m28 && echo 7 > d/seven && git add d/seven && git commit -qm seven)
quiet git filesync pull -W d
check "restore of a file of a [dir] synced otherwise below: refused" \
  "$(git filesync restore d/seven 2>&1) $(ls d/seven)" \
  "error: d: synced otherwise than in the index - restore d/ as a whole d/seven"
git reset -q --hard && rm -f d/seven d/six
# restore of a new link after pull -W: a file git doesn't track goes, but is kept
git config -f .git-filesync file.nk.source nowhere/m28 && git config -f .git-filesync file.nk.path f
git add .git-filesync && git -C ../m28 show HEAD:f > nk
quiet git filesync pull -W nk
check "restore after pull -W of a new link: the file it found kept as discarded" \
  "$(git filesync restore nk 2>&1 | grep -c '^discarded: nk ') $(ls nk 2>/dev/null)" "1 "
git reset -q --hard
# an unlink staged: shown, also without the entry in the working tree
quiet git filesync unlink g
check "unlink staged: in status" \
  "$(git filesync status -s | grep ' g$') $(git filesync status | grep -cE "^${TAB}unlinked:[[:space:]]+g\$")" " D  g 1"
check "... the hint: git restore of the registry" \
  "$(git filesync status | grep -c 'git filesync restore') $(git filesync status | grep -c '(use "git restore -S .git-filesync" to undo unlinking (all its changes go))')" "0 1"
git reset -q --hard
# set -p after pull -W: refused (the new base would be the working tree's)
(cd ../m28 && echo f3 > f && git commit -qam f3)
quiet git filesync pull -W f
check "set -p after pull -W: refused" "$(git filesync set -p g f 2>&1 | cut -c1-54) $(rc git filesync set -p g f)" \
  "error: f: synced otherwise in the index (e.g. after pu 2"
check "... set -W -p: nothing staged, so not refused" \
  "$(rc git filesync set -W -p g f) $(git diff --cached --name-only | oneline)$(git config -f .git-filesync file.f.path)" "0 g"
git reset -q --hard
# set of an entry only in the working tree: a new [source] for it isn't staged either
git -C ../m28 branch -q dev28
quiet git filesync add -W file:///nowhere/m28.git q2 -p f
check "set -b of an entry only in the working tree: nothing staged, said" \
  "$(git filesync set -b dev28 q2 2>&1 | tail -1) $(git diff --cached --name-only | oneline)" \
  ".git-filesync changed in the working tree only - pending until pull -W (use \"git filesync pull -W <file>...\" to sync) "
git reset -q --hard && rm -f q2
# -W for set, source rename, source set, edit: .git-filesync in the working tree only
check "set -W: nothing staged, said" \
  "$(git filesync set -W --no-adaptable g 2>&1 | tail -1) $(git diff --cached --name-only | oneline)$(git config -f .git-filesync file.g.adaptable)" \
  ".git-filesync changed in the working tree only "
git reset -q --hard
check "set -W of something to pull: pending until pull -W" \
  "$(git filesync set -W -b dev28 f 2>&1 | tail -1 | cut -c1-70) $(git diff --cached --name-only | oneline)" \
  ".git-filesync changed in the working tree only - pending until pull -W "
check "... pull -W then: still nothing staged" \
  "$(quiet git filesync pull -W f; git diff --cached --name-only | oneline)$(st f)" "  U"
git reset -q --hard
check "source rename -W: nothing staged, said" \
  "$(git filesync source rename -W nowhere/m28 r28 2>&1) $(git diff --cached --name-only | oneline)$(git config -f .git-filesync file.f.source)" \
  "renamed nowhere/m28 -> r28; .git-filesync changed in the working tree only r28"
git reset -q --hard
check "source set -W: nothing staged" \
  "$(git filesync source set -W nowhere/m28 -b dev28 2>&1 | tail -1 | cut -c1-70) $(git diff --cached --name-only | oneline)$(git config -f .git-filesync source.nowhere/m28.branch)" \
  ".git-filesync changed in the working tree only - pending until pull -W dev28"
git reset -q --hard
check "edit -W: nothing staged, said" \
  "$(GIT_EDITOR="git config -f .git-filesync file.g.adaptable false; :" git filesync edit -W 2>&1) $(git diff --cached --name-only | oneline)$(git config -f .git-filesync file.g.adaptable)" \
  ".git-filesync changed in the working tree only (use \"git filesync status\" to see what changes, \"git filesync pull -W <file>...\" to sync) false"
git reset -q --hard
# a [source] renamed by hand: pull stages the new name, the old one goes
git config -f .git-filesync --rename-section source.nowhere/m28b source.src28b
git config -f .git-filesync file.p.source src28b
(cd ../m28b && echo p2 > p && git commit -qam p2)
quiet git filesync pull p
check "pull after a [source] renamed by hand: the old one goes from the index" \
  "$(git config --blob :.git-filesync source.nowhere/m28b.url) $(git config --blob :.git-filesync source.src28b.url)" \
  " file:///nowhere/m28b.git"
git reset -q --hard
# pulling again with merged adaptations staged
(cd ../m28 && sedi 's/^3$/3 up/' ml && git commit -qam ml3)
quiet git filesync pull ml
(cd ../m28 && sedi 's/^4$/4 up/' ml && git commit -qam ml4)
check "pull again, merged adaptations staged: merged again" \
  "$(rc git filesync pull ml) $(git show :ml | oneline)" "0 1 mine 2 3 up 4 up 5 up "
git reset -q --hard
# restore: a commit not upstream (history rewritten) is no reason to fail
git config -f .git-filesync file.f.commit 1111111111111111111111111111111111111111 && git commit -qam bogus
echo mine >> f
check "restore with a synced commit not upstream" "$(rc git filesync restore f) $(cat f)" "0 $(git show HEAD:f)"
git reset -q --hard HEAD~1
# HEAD's entry in another upstream, neither cached nor mapped: not cloned
git config -f .git-filesync source.nowhere/m7.url file:///nowhere/old7.git && git commit -qam old7
git config -f .git-filesync source.nowhere/m7.url file:///nowhere/m7.git
check "status: the upstream of HEAD's entry isn't fetched or cloned" "$(git filesync status w 2>&1 | grep -c -e Cloning -e fetching)" "0"
git reset -q --hard HEAD~1
# source rename: staged entries the working tree hasn't follow too
git config -f .git-filesync --remove-section file.p
quiet git filesync source rename nowhere/m28b r28b
check "source rename: a staged entry not in the working tree follows" \
  "$(git config --blob :.git-filesync file.p.source)" "r28b"
git reset -q --hard
# a staged registry that can't be read: an error per entry; edit stages it whole
git update-index --cacheinfo "100644,$(printf '[broken\n' | git hash-object -w --stdin),.git-filesync"
check "a staged registry that can't be read: an error per entry" \
  "$(git filesync status -s 2>/dev/null | grep -c '^E  ') $(rc git filesync status -s)" "$(git config -f .git-filesync --name-only --get-regexp '[.]path$' | wc -l | tr -d ' ') 2"
check "... rm refused before it changes anything" \
  "$(git filesync rm g 2>&1 | grep -c "fix it with 'git filesync edit'") $(rc git filesync rm g) $(git status --porcelain -uno | oneline)" \
  "1 2 MM .git-filesync "
check "... edit stages it whole" \
  "$(GIT_EDITOR=true git filesync edit 2>&1) $(rc git diff --quiet .git-filesync)" \
  ".git-filesync: staged as a whole (the staged one couldn't be read) 0"
git reset -q --hard
# git filesync mv of an adapted file after pull -W: the index has HEAD's file, moved
(cd ../m28 && sedi 's/^3 up$/3 up2/' ml && git commit -qam ml3b)
quiet git filesync pull -W ml && quiet git filesync mv ml ml2
check "mv after pull -W of an adapted file: pull stages it" "$(rc git filesync pull ml2)" "0"
git reset -q --hard && rm -f ml2
# an entry removed in the index only: unlinked, without a note
quiet git filesync unlink d && git show HEAD:.git-filesync > .git-filesync
check "unlinked [dir] in the index: no note" \
  "$(git filesync status | grep -cE "^${TAB}unlinked:[[:space:]]+d/\$")" "1"
git reset -q --hard
# before the first commit: what is staged is all of the index
cd "$T" && git init -q s28n && cd s28n
git filesync source map file:///nowhere/m28.git "$T/m28" >/dev/null
quiet git filesync add file:///nowhere/m28.git f
check "no commit yet: a staged file isn't also unstaged" \
  "$(git filesync status -s) $(git filesync status | grep -c 'new file:')" " A  f 1"
# a lower layer's source with another URL: nothing missing is fetched from its
# cache clone (Git before 2.45 has no GIT_NO_LAZY_FETCH)
cd "$T" && git init -q m28z && (cd m28z && echo 1 > z && git add z && git commit -qm one)
for r in m28z m28zb; do git clone -q --bare m28z $r.git && git -C $r.git config uploadpack.allowFilter true; done
git init -q s28z && cd s28z
addc --adaptable "$TURL/m28z.git" z
(cd ../m28z && echo 2 > z && git commit -qam two && git push -q ../m28z.git HEAD)
git config -f .git-filesync file.z.commit "$(git -C ../m28z rev-parse HEAD)"
git config -f .git-filesync file.z.blob "$(git -C ../m28z rev-parse HEAD:z)"
echo 2 > z && git commit -qam "synced by hand" && echo 3 > z
git config -f .git-filesync "source.$(git config -f .git-filesync file.z.source).url" "$TURL/m28zb.git"
git config -f .git-filesync file.z.commit "$(git -C ../m28z rev-parse HEAD~)"
git config -f .git-filesync file.z.blob "$(git -C ../m28z rev-parse HEAD~:z)"
quiet git filesync pull z
cache28z=$(dirname "$(grep -l "m28z[.]git" "$FILESYNC_CACHE"/*/config)")
check "a lower layer's source: nothing fetched" "$(GIT_NO_LAZY_FETCH=1 git -C "$cache28z" \
  -c protocol.allow=never cat-file -e "$(git -C ../m28z rev-parse HEAD:z)" 2>/dev/null || echo missing)" "missing"

# =============================================================================
section "29. Relative URLs: resolved like in .gitmodules"
# =============================================================================

# without a remote: relative to the repository's root (not the current
# directory); repositories with the same relative URL share no cache clone
cd "$T"
for n in a b; do
  mkdir r29$n && git init -q r29$n/up && (cd r29$n/up && echo "up $n" > f && git add f && git commit -qm "c $n")
  git init -q r29$n/down
done
cd r29a/down && mkdir sub && cd sub && addc ../up f -p f
cd "$T/r29b/down" && addc ../up f
check "relative URL without remote: per repository, from a subdirectory too" \
  "$(cat "$T/r29a/down/sub/f" f)" "up a
up b"
check "relative URL: kept in the registry, source named after it" \
  "$(git config -f .git-filesync source.up.url)" "../up"
# with a remote: relative to the remote's URL (the current branch's, else origin)
cd "$T/r29a" && git clone -q --bare up up29.git && git -C up29.git config uploadpack.allowFilter true
(cd up && echo "server" > f && git commit -qam server && git push -q ../up29.git HEAD:main)
git init -q d29 && cd d29
git remote add origin "$TURL/r29a/app.git"
addc ../up29.git f
check "relative URL with origin: next to the remote's URL" "$(cat f)" "server"
git remote add other "$TURL/nowhere29/app.git" && git config branch.main.remote other
check "relative URL: the remote of the current branch" \
  "$(git filesync pull --all 2>&1 | grep -c "^Cloning .*/nowhere29/up29.git ")" "1"
git config --unset branch.main.remote
# (the mapped directory as the platform writes it: C:\... on Windows)
check "source map: a relative URL is mapped resolved" \
  "$(git filesync source map ../up29.git "$T/r29a/up" | grep -c "^\[local\] $TURL/r29a/up29.git -> ") $(git config "filesync.$TURL/r29a/up29.git.localpath" | grep -c "r29a.up\$")" \
  "1 1"
# URLs in the registry never have backslashes (a path given the Windows way)
cd "$T/r29b" && git init -q d29b && cd d29b
quiet fsd add '..\up' f
check "add: backslashes of a URL written as /" "$(git config -f .git-filesync source.up.url) $(cat f)" "../up up b"
quiet git commit -qm x && quiet fsd source set up --url '..\..\r29b\up'
check "source set --url: backslashes written as /" "$(git config -f .git-filesync source.up.url)" "../../r29b/up"
cd "$T/r29a/d29"
check "source map: a source with a relative URL" \
  "$(git filesync source map up29 | grep -c "^\[local\] $TURL/r29a/up29.git -> ")" "1"

# =============================================================================
section "30. versions: the upstream versions an entry can take"
# =============================================================================

cd "$T" && git init -q m30 && cd m30 && mkdir d
for i in 1 2 3 4; do
  echo $i > f && echo $i > d/x && git add -A && git commit -qm "change $i" -m "body of $i" && git tag v$i
done
git tag -a v4a -m "Release 4" -m "notes for 4"
echo 5 > other && git add other && git commit -qm unrelated && git tag v5
git checkout -q -b side v2 && git commit -q --allow-empty -m side && git tag v9 && git checkout -q main
cd "$T" && git init -q s30 && cd s30
quiet git filesync add ../m30 f
quiet git filesync add ../m30 g -p f --tag 'v*'
quiet git filesync add ../m30 h -p f --tag v2
quiet git filesync add ../m30 d
git commit -qm links
# a merged side branch with a tag, not changing f; a change without a tag
(cd ../m30 && echo 6 > f && git commit -qam "change 6" && git tag v6 \
  && git checkout -q -b feat && echo s > s.txt && git add s.txt && git commit -qm side2 \
  && git tag s1 && git checkout -q main && git merge -q --no-ff -m "merge feat" feat \
  && echo 7 > f && git commit -qam "change 7")
OUT=$(git filesync versions f)
check "versions: commits changing the path and tags along the branch, older ones too" \
  "$(echo "$OUT" | sed -E 's/^[0-9a-f]{7,} /HASH /; s/  +[0-9-]{10}  +/ | /')" "f: branch main of m30
HASH | change 7  (selected by f)
v6 | change 6
v5 | unrelated
v4 = v4a | change 4  (synced by f)
v3 | change 3
v2 | change 2
v1 | change 1"
OUT=$(git filesync versions g)
check "versions: a pattern's tags along the branch, also unchanged ones" \
  "$(echo "$OUT" | sed -E 's/  +[0-9-]{10}  +/ | /')" "g: newest tag matching v* on main of m30
v6 | change 6  (selected by g)
v5 | unrelated  (synced by g)
v4 = v4a | change 4  (synced by g)
v3 | change 3
v2 | change 2
v1 | change 1"
check "versions: a pinned tag only" \
  "$(git filesync versions h | sed -E 's/  +[0-9-]{10}  +/ | /')" "h: tag v2 of m30
v2 | change 2  (selected by h, synced by h)"
check "versions: a file of a [dir] lists the entry" \
  "$(git filesync versions d/x | sed -E 's/  +[0-9-]{10}  +/ | /' | sed -n '1p;/selected/p')" "d/: branch main of m30
v4 = v4a | change 4  (selected by d/, synced by d/)"
OUT=$(git filesync versions g -v --max-count 3)
check "versions -v --max-count: messages, how many more" \
  "$(echo "$OUT" | sed -E 's/  +[0-9-]{10}  +/ | /' | sed -n '/^v4 = v4a/,$p')" "v4 = v4a | change 4  (synced by g)
    Release 4

    notes for 4

    body of 4
(3 more: --all lists them)"
check "versions --all: all" "$(git filesync versions g --max-count 2 --all 2>&1 | grep -c 'not allowed')" "1"
check "versions --max-count 0: none, as git log -n 0" \
  "$(git filesync versions g --max-count 0 | sed 1d)" "(6 more: --all lists them)"
check "versions --max-count -1: refused" "$(rc git filesync versions g --max-count -1)" "2"
# an entry that can't be listed: an error, the others are listed
git config -f .git-filesync file.n.source m30 && git config -f .git-filesync file.n.path nothere
git config -f .git-filesync file.z.source gone && git config -f .git-filesync file.z.path f
check "versions: a path no commit changes: the tags only" \
  "$(git filesync versions n | sed 1d | sed -E 's/  .*//' | oneline)" "v6 v5 v4 = v4a v3 v2 v1 "
OUT=$(git filesync versions 2>&1); RC=$?
check "versions: an entry without source is an error, the rest is listed" \
  "$RC $(echo "$OUT" | grep -c '^error: z: incomplete entry') $(echo "$OUT" | grep -c ': branch main of m30$')" "2 1 3"
git checkout -q .git-filesync
# source versions: the tags along the source's branch, pinned entries marked
check "source versions: tags matching, the pinned entries that take them" \
  "$(git filesync source versions m30 --tag 'v[2-6]*' | sed -E 's/  +[0-9-]{10}  +/ | /')" "m30: tags matching v[2-6]* on main
v6 | change 6  (selected by g)
v5 | unrelated
v4 = v4a | change 4
v3 | change 3
v2 | change 2  (selected by h)"
check "source versions -b: along another branch" \
  "$(git filesync source versions m30 -b side | sed 1d | sed -E 's/  .*//' | oneline)" "v9 v2 v1 "
check "source versions: none matching" "$(git filesync source versions m30 --tag 'x*' | sed 1d)" "no tags matching x* on main"
check "source versions: an unknown name refused" "$(rc git filesync source versions nosuch)" "2"
check "source versions URL: outside a repository too" \
  "$(cd "$T" && git filesync source versions "$T/m30" --max-count 1 | sed -E 's/  .*//' | oneline)" \
  "$T/m30: tags on main v6 (5 more: --all lists them) "
git checkout -q .git-filesync
git filesync source map ../m30 "$T/m30" >/dev/null
check "versions: from a mapped checkout (its path as the platform writes it)" \
  "$(git filesync versions h | head -1 | grep -c '^h: tag v2 of m30 (local checkout .*m30)$')" "1"

# =============================================================================
section "31. pull names the versions: synced-tag"
# =============================================================================

cd "$T" && git init -q m31 && cd m31
echo 1 > f && git add f && git commit -qm "change 1"
echo r > other && git add other && git commit -qm release && git tag v1
cd "$T" && git init -q s31 && cd s31
quiet git filesync add ../m31 f
quiet git filesync add ../m31 g -p f --tag 'v*'
quiet git filesync add ../m31 h -p f --tag v1
git commit -qm links
tags31() { for e in f g h; do printf '%s=%s ' $e "$(git config -f .git-filesync file.$e.synced-tag)"; done; }
check "add: the tag synced through recorded" "$(tags31)" "f= g=v1 h=v1 "
C1=$(git -C ../m31 rev-parse --short HEAD~)
(cd ../m31 && echo 2 > f && git commit -qam "change 2" && echo 3 > f && git commit -qam "change 3" \
  && git tag v2)
C3=$(git -C ../m31 rev-parse --short HEAD)
check "pull -n: from and to, with the commits between" "$(git filesync pull -n f g)" \
  "f: would sync ($C1 -> $C3, 2 commits)
g: would sync (v1 -> v2, 2 commits)"
check "pull -v: synced at the tag" "$(git filesync pull -v g | head -2)" \
  "g: from m31:f (tag v* = v2 on main), synced at v1
g: synced (v1 -> v2, 2 commits)"
quiet git filesync pull f && git commit -qm pulled
check "pull: synced-tag follows; a branch entry has none" "$(tags31)" "f= g=v2 h=v1 "
check "pull --tag once: the tag recorded" "$(git filesync pull f --tag v1 | head -1) | $(tags31)" \
  "f: synced ($C3 -> v1) | f=v1 g=v2 h=v1 "
check "... back to the branch: synced-tag goes" "$(git filesync pull f | head -1) | $(tags31)" \
  "f: synced (v1 -> $C3, 2 commits) | f= g=v2 h=v1 "
git reset -q --hard
quiet git filesync set g --tag v1
check "an older tag: the commits back" "$(git filesync pull g | head -1)" "g: synced (v2 -> v1, 2 commits back)"
git reset -q --hard
git config -f .git-filesync file.g.synced-tag v1 && git commit -qam "a wrong synced-tag"
check "a synced-tag that doesn't give the base (moved): still shown" \
  "$(git filesync pull -v g | head -1)" "g: from m31:f (tag v* = v2 on main), synced at v1"
git reset -q --hard HEAD~

# log.follow (the user's config) changes no count: a.c deleted, then b.c
# renamed to it - following would count b.c's commits too
(cd ../m31 && echo a > a.c && seq 1 20 > b.c && git add . && git commit -qm "a and b")
quiet git filesync add ../m31 a.c && git commit -qm "link a.c"
(cd ../m31 && echo 21 >> b.c && git commit -qam b1 && echo 22 >> b.c && git commit -qam b2 \
  && git rm -q a.c && git commit -qm "drop a" && git mv b.c a.c && git commit -qm "b becomes a")
git config --global log.follow true
check "log.follow: status counts as rev-list" "$(git filesync status a.c | grep -c '(2 commits)')" "1"
check "log.follow: pull and its message too" \
  "$(git filesync pull a.c | head -1 | hx) $(grep -c '^- ' .git/FILESYNC_MSG)" "a.c: synced (X -> X, 2 commits) 2"
git config --global --unset log.follow
git reset -q --hard

# =============================================================================
section "32. git worktree: this repository a worktree; mappings to a worktree"
# =============================================================================

# this repository: s32-wt, a linked worktree of s32
cd "$T" && git init -q m32 && (cd m32 && echo v1 > f && git add f && git commit -qm v1)
new_repo s32 && git worktree add -q ../s32-wt -b work 2>/dev/null && cd ../s32-wt
quiet git filesync add ../m32 f
check "worktree: add stages" "$(git diff --cached --name-only | oneline)" ".git-filesync f "
GD32=$(git rev-parse --absolute-git-dir)
check "worktree: the proposal in its own git dir" \
  "$(ls "$GD32" | grep -E '^(SQUASH|FILESYNC)_MSG$' | oneline)" "FILESYNC_MSG SQUASH_MSG "
git commit -q --no-edit
check "worktree: git commit there takes it" "$(git log -1 --format=%s | cut -c1-11)" "[filesync] "
(cd ../m32 && echo v2 > f && git commit -qam v2)
check "worktree: status" "$(st)" "P"
quiet pullc f
check "worktree: pull" "$(cat f) $(st)" "v2 "
check "the main worktree untouched" "$(git -C ../s32 status --porcelain) $(ls ../s32)" " "
quiet git filesync hooks install
check "worktree: hooks in the repository's hooks dir, for all its worktrees" \
  "$(cd ../s32 && git filesync hooks | grep -c ': installed')" "2"
quiet git filesync source map "$TURL/m32" ../m32
check "worktree: source map in the repository's config" \
  "$(git -C ../s32 config --local --get-regexp '^filesync\.' | lines)" "1"
quiet git filesync source map "$TURL/m32" --unset

# a mapping to u32-wt, a worktree of u32 with branch feature checked out:
# the branch of the entry is synced, from the refs the worktrees share
cd "$T" && git init -q u32 && cd u32
echo main1 > g && git add g && git commit -qm main1
git worktree add -q ../u32-wt -b feature 2>/dev/null
(cd ../u32-wt && echo feat1 > g && git commit -qam feat1)
cd "$T/s32-wt"
quiet git filesync source map file:///nowhere/u32 ../u32-wt
addc -b main file:///nowhere/u32 g
addc -b feature -p g file:///nowhere/u32 g2
check "mapped worktree: each entry its branch" "$(cat g g2 | oneline)" "main1 feat1 "
(cd ../u32 && echo main2 > g && git commit -qam main2)
(cd ../u32-wt && echo feat2 > g && git commit -qam feat2)
check "mapped worktree: status" "$(git filesync status -s | cut -c1 | oneline)" "P P "
check "mapped worktree: another branch checked out there - a warning" \
  "$(git filesync pull g 2>&1 >/dev/null | grep -c 'has feature checked out')" "1"
git commit -q --no-edit
quiet pullc g2
check "mapped worktree: pull" "$(cat g g2 | oneline)" "main2 feat2 "

# Git LFS: the content from the store of the worktree's repository
if git lfs version >/dev/null 2>&1; then
  git lfs install --skip-repo >/dev/null
  cd "$T" && git init -q l32 && cd l32
  git lfs track d.bin >/dev/null && echo lfs1 > d.bin && git add . && git commit -qm lfs
  git worktree add -q ../l32-wt -b other 2>/dev/null
  cd "$T/s32-wt"
  quiet git filesync source map file:///nowhere/l32 ../l32-wt
  addc -b main file:///nowhere/l32 d.bin
  check "mapped worktree: LFS content from its repository's store" "$(cat d.bin)" "lfs1"
fi

# =============================================================================
section "33. PATH patterns; files of [dir] entries as PATH"
# =============================================================================

cd "$T" && git init -q m33
(cd m33 && mkdir -p lib/sub src && echo a > a.c && echo b > b.h && echo x > lib/x.c \
  && echo y > lib/y.h && echo z > lib/sub/z.c && echo q > src/q.c && echo br > 'br[1].c' \
  && git add . && git commit -qm init)
new_repo s33 && mkdir src
for f in a.c b.h src/q.c 'br[1].c'; do quiet git filesync add ../m33 "$f"; done
quiet git filesync add ../m33 lib && git commit -q --no-edit
# set without a change shows the entries a PATH selects - one per entry
ents() { git filesync set "$@" 2>&1 | sed "s/^git filesync set \([^ ]*\) .*/\1/; s/'//g" | oneline; }
check "pattern: as in the shell, in the current directory only" "$(ents '*.c')" "a.c br[1].c "
check "pattern: '**/' at any depth, entries and files of a [dir]" "$(ents '**/*.c')" \
  "a.c br[1].c lib/ src/q.c "
check "pattern: in a directory" "$(ents 'lib/*.c')" "lib/ "
check "pattern: '**/' inside" "$(ents 'lib/**/z.c')" "lib/ "
check "pattern: a matching directory stands for the entries below it" "$(ents 's*')" "src/q.c "
check "pattern: ... also a directory in a [dir]" "$(ents 'lib/s*')" "lib/ "
check "pattern: a [dir] entry matched as a directory" "$(ents 'l*/')" "lib/ "
check "pattern: [...]" "$(ents '[ab].?')" "a.c b.h "
check "pattern: relative to the current directory" "$(cd src && ents '*.c')" "q.c "
check "pattern: '..' before it" "$(cd src && ents '../*.h')" "../b.h "
check "pattern: several, an entry once" "$(ents '*.h' b.h 'lib/*')" "b.h lib/ "
check "a PATH naming an entry is no pattern" "$(ents 'br[1].c')" "br[1].c "
check "pattern matching no entry: error" "$( (git filesync status '*.z'; echo $?) 2>&1 | oneline)" \
  "error: pathspec '*.z' did not match any entry 2 "
check "pattern: not against other files here" \
  "$(echo o > own.c && ents '*.c' && rm own.c)" "a.c br[1].c "

# reading commands: files of a [dir] by pattern (only those)
echo X >> lib/x.c && echo Y >> lib/y.h && echo A >> a.c
check "diff PATTERN: the files it matches" "$(git filesync diff '**/*.c' -- --name-only | oneline)" \
  "a.c lib/x.c "
check "status PATTERN" "$(git filesync status -s 'lib/*.h')" "  M lib/  (not adaptable!)"
check "versions PATTERN" "$(git filesync versions 'lib/*.c' | head -1)" "lib/: branch main of m33"
check "restore PATTERN: only the files it matches" \
  "$(git filesync restore 'lib/*.h' | grep -c restored | oneline; git status --porcelain lib | oneline)" \
  "1  M lib/x.c "
git checkout -q .

# commands that change entries: whole entries only
check "pull PATTERN" "$(git filesync pull '*.h')" "b.h: up to date"
check "pattern matching only files of a [dir]: error" "$( (git filesync pull 'lib/*.c'; echo $?) 2>&1 | oneline)" \
  "error: pathspec 'lib/*.c' did not match any entry (matches files in 'lib/' - give the whole entry) 2 "
check "pattern matching entries: files of a [dir] left out" "$(git filesync unlink -n '**/*.c' 2>/dev/null | oneline)" \
  "would unlink a.c would unlink br[1].c would unlink src/q.c "
check "... with a warning" "$(git filesync unlink -n '**/*.c' 2>&1 >/dev/null)" \
  "warning: pathspec '**/*.c' also matches files in 'lib/' - left out (give the whole entry)"

# files of a [dir] as PATH: also for set and versions, checked
check "set FILE of a [dir]: shows the entry" "$(ents lib/sub/z.c)" "lib/ "
check "set: a file not the entry's" "$(ents lib/own.c)" \
  "error: lib/own.c is not linked (in the linked directory lib/, but not one of its files) "
check "versions: a file not the entry's" "$(rc git filesync versions lib/own.c)" "2"

# as in git, a PATH naming a file of a [dir] entry is no pattern, also if
# the file is missing here; '[[]' matches a '[' (without a Python warning)
(cd ../m33 && echo i > 'lib/[id].c' && git add . && git commit -qm id)
quiet pullc lib
rm 'lib/[id].c'
check "a missing file of a [dir] with [ in its name: no pattern" \
  "$(git filesync status -s 'lib/[id].c' 2>&1)" "  D lib/  (missing!)"
check "... restored by name" "$(git filesync restore 'lib/[id].c' >/dev/null 2>&1; cat 'lib/[id].c')" "i"
check "pattern: '[[]' for a '['" "$(ents 'br[[]1].c')" "br[1].c "

# =============================================================================
section "34. Hooks: pre-commit checks what is committed, pre-push the server"
# =============================================================================

cd "$T" && git init -q m34
(cd m34 && mkdir lib && echo a > a.c && echo b > b.c && echo c > c.c && echo x > lib/x.c \
  && git add . && git commit -qm init)
git clone -q --bare m34 m34.git && git clone -q m34.git co34
URL34="$T/m34.git"
new_repo s34
for f in a.c c.c lib; do quiet git filesync add "$URL34" "$f"; done
quiet git filesync add --adaptable "$URL34" b.c
git commit -q --no-edit
pc() { git filesync hook pre-commit 2>&1; }

check "pre-commit: nothing to say" "$(pc)" ""
echo A >> a.c
check "pre-commit: a change not staged isn't committed" "$(pc)" ""
git add a.c
check "pre-commit: a staged change not allowed" "$(pc | head -1)" \
  "filesync: a.c: modified (NOT ALLOWED: not adaptable)"
check "pre-commit: only a warning by default" "$(pc | tail -1) $(rc git filesync hook pre-commit)" \
  "filesync: committing anyway (refuse such commits: git config filesync.commitCheck error) 0"
git restore -SW a.c
echo B >> b.c && git add b.c
check "pre-commit: an adaptable file may change" "$(pc)" ""
git restore -SW b.c
git rm -q a.c
check "pre-commit: a linked file deleted" "$(pc | head -1)" "filesync: a.c: missing (NOT ALLOWED: still linked)"
git restore -SW a.c
echo X >> lib/x.c && git add lib/x.c
check "pre-commit: a file of a [dir] changed" "$(pc | head -1)" \
  "filesync: lib/x.c: modified (NOT ALLOWED: not adaptable)"
git rm -qf lib/x.c
check "pre-commit: a file of a [dir] deleted" "$(pc | head -1)" \
  "filesync: lib/x.c: missing (NOT ALLOWED: still linked)"
git restore -SW lib

# an error of the staged registry's own: entries overlapping
cp .git-filesync "$T/reg34"
git config -f .git-filesync file.lib/x.c.source "$(git config -f .git-filesync file.a.c.source)"
git config -f .git-filesync file.lib/x.c.path lib/x.c
check "pre-commit: not staged, not committed" "$(pc)" ""
git add .git-filesync
check "pre-commit: an error of the staged registry" "$(pc | grep -c '^filesync: lib/x.c: ERROR: overlaps with the entry for lib/')" "1"
cp "$T/reg34" .git-filesync && git add .git-filesync

# pull -W, then only the registry staged: the file staged doesn't fit its base
(cd "$T/co34" && echo c2 > c.c && git commit -qam c2 && git push -q)
quiet git filesync pull -W c.c
git add .git-filesync
check "pre-commit: registry staged without the file" "$(pc | head -1)" \
  "filesync: c.c: modified (NOT ALLOWED: not adaptable)"
git add c.c
check "pre-commit: ... and with it" "$(pc)" ""
git commit -q -m c2

# filesync.commitCheck: error refuses, off checks nothing; the installed hook
echo A >> a.c && git add a.c
git config filesync.commitCheck off
check "commitCheck=off: no check" "$(pc)" ""
git config filesync.commitCheck error
check "commitCheck=error: refused" "$(rc git filesync hook pre-commit)" "3"
quiet git filesync hooks install
check "installed hook: commit refused" "$(rc git commit -q -m x)" "1"
check "installed hook: also with commit -a" "$(git restore -S a.c; rc git commit -qam x)" "1"
git config --unset filesync.commitCheck
check "installed hook: commit goes through" "$(git add a.c; rc git commit -q -m x)" "0"
git reset -q --hard HEAD^

# pre-push: the branch or tag of an entry not on the server (only in the
# mapped checkout) - asked on the server, never the mapping
git filesync source map "$URL34" "$T/co34" >/dev/null
(cd "$T/co34" && git branch feat && git tag v9)
quiet git filesync set -b feat a.c
quiet git filesync set --tag v9 b.c
quiet git filesync set -b feat --tag v9 c.c
git commit -q -m "feat, v9"
OUT=$(git filesync hook pre-push </dev/null 2>&1)
check "pre-push: branch not on the server" \
  "$(echo "$OUT" | grep -c "^filesync: a.c: branch 'feat' is not on the server ($URL34) - push it there first$")" "1"
check "pre-push: tag not on the server" \
  "$(echo "$OUT" | grep -c "^filesync: b.c: tag 'v9' is not on the server ($URL34) - push it there first$")" "1"
check "pre-push: pinned to a tag, its branch doesn't matter" \
  "$(echo "$OUT" | grep -c "c.c.*branch")-$(echo "$OUT" | grep -c "c.c.*tag 'v9'")" "0-1"
check "pre-push: the commit itself is" "$(echo "$OUT" | grep -c 'synced from upstream commit')" "0"
check "pre-commit: the mapping is fine with them" "$(git commit -q --allow-empty -m e 2>&1)" ""
(cd "$T/co34" && git push -q origin feat v9)
check "pre-push: both pushed" "$(git filesync hook pre-push </dev/null 2>&1)" ""
git filesync hooks uninstall >/dev/null
git filesync source map "$URL34" --unset >/dev/null

# pre-commit without upstream (server gone, no cache): a missing file is
# still found, what needs upstream is left out
mv "$T/m34.git" "$T/m34-away.git"
rm -rf "$(git filesync cache dir)"
git rm -q a.c && echo X >> b.c && git add b.c
OUT=$(pc)
check "pre-commit offline: a missing file found" \
  "$(echo "$OUT" | grep -c '^filesync: a.c: missing (NOT ALLOWED: still linked)$')" "1"
check "pre-commit offline: no modification claimed" "$(echo "$OUT" | grep -c 'NOT ALLOWED: not adaptable')" "0"
git reset -q --hard
mv "$T/m34-away.git" "$T/m34.git"

# =============================================================================
section "Upstream repositories untouched"
check "no writes outside the repository git-filesync runs in" \
  "$(cat "$T/foreign-writes" 2>/dev/null)" ""
echo
if [ $FAILED = 0 ]; then
  echo "ALL PASSED ($PASSED checks)"
  exit 0
else
  echo "SOME FAILED ($FAILED of $((PASSED + FAILED)) checks)"
  exit 1
fi
