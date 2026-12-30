#!/usr/bin/env bash
# Behaviour of wrappers and PATH shims against the real Bellwether in a pseudo-terminal
# (script(1)) so "stdout is a TTY" is genuinely true. OSC 7501 reports are read back out of the
# pty log. Covers: TTY gating, BELLWETHER=0 opt-out, exit codes, fatal signals, the subcommand
# allowlist, nesting ids (BELLWETHER_PARENT_ID), and install.sh not touching rc files.
# bash always; fish and zsh when installed (mise provides both).
# Requires bellwether, python3 and util-linux script(1).
#
#   tests/shell.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RUN=${REX_STATUS_RUN_DIR:-$HOME/.cache/rex-status/golden-run}/shell
export TMPDIR=${TMPDIR:-$HOME/.cache/rex-status/tmp}
rm -rf "$RUN"; mkdir -p "$RUN"
# Missing tools exit 2 before any test runs. zsh and fish are optional and print SKIP, unless
# REX_STATUS_REQUIRE_SHELLS names them (CI: REX_STATUS_REQUIRE_SHELLS="zsh fish").
missing=
for tool in bellwether python3 script ${REX_STATUS_REQUIRE_SHELLS-}; do
  command -v "$tool" >/dev/null || missing="$missing $tool"
done
[ -z "$missing" ] || { echo "tests/shell.sh: missing required tools:$missing" >&2; exit 2; }
bellwether --version >/dev/null 2>&1 || { echo "tests/shell.sh: bellwether is on PATH but does not run" >&2; exit 2; }
script --version 2>/dev/null | grep -q util-linux || { echo "tests/shell.sh: needs script(1) from util-linux" >&2; exit 2; }
export PATH="$ROOT/tests/fake-bin:$PATH"
unset BELLWETHER BELLWETHER_PARENT_ID REX_STATUS REX_STATUS_COMMANDS BASH_ENV ENV

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "PASS $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

# osc LOG -> one "state[ id=..]" per OSC 7501 report found in the pty log
osc() { python3 -I -c '
import re, sys
data = open(sys.argv[1], "rb").read()
for m in re.finditer(rb"\x1b\]7501;([^\x1b\x07]*)", data):
    kv = dict(p.split(b"=", 1) for p in m.group(1).split(b":") if b"=" in p)
    out = kv.get(b"state", b"?").decode()
    if b"id" in kv:
        out += " id=" + kv[b"id"].decode()
    print(out)' "$1"; }

# run_in KIND "command line" -> sets RC and LOG (command line runs in a fresh shell of KIND, in a pty)
n=0
run_in() {
  local kind=$1 cmd=$2 inner
  n=$((n + 1)); LOG=$RUN/$n.log
  case $kind in
    bash) inner=$(printf 'bash --noprofile --norc -c %q' ". '$ROOT/shell/rex-status.bash'; $cmd") ;;
    shim) inner=$(printf '/bin/bash -p -c %q' "$cmd") ;;
    fish) inner=$(printf 'fish --no-config -c %q' "source '$ROOT/shell/rex-status.fish'; $cmd") ;;
    zsh) inner=$(printf 'zsh -f -c %q' "source '$ROOT/shell/rex-status.zsh'; $cmd") ;;
  esac
  # %q writes multi-line commands as $'...', which script(1) cannot pass to dash (/bin/sh on Ubuntu).
  SHELL=/bin/bash PATH="${EXTRA_PATH:+$EXTRA_PATH:}$PATH" script -qefc "$inner" "$LOG" </dev/null >/dev/null 2>&1
  RC=$?
}

check() { # name kind cmd want_rc want_osc(newline-joined, or NONE)
  local name=$1 kind=$2 cmd=$3 want_rc=$4 want_osc=$5 got
  run_in "$kind" "$cmd"
  got=$(osc "$LOG" | uniq)
  [ "$want_osc" = NONE ] && want_osc=''
  if [ "$RC" = "$want_rc" ] && [ "$got" = "$want_osc" ]; then ok "$kind: $name"
  else bad "$kind: $name" "rc=$RC (want $want_rc)" "reports: $(echo "$got" | tr '\n' ',') (want: $(echo "$want_osc" | tr '\n' ','))"; fi
}

shells=(bash)
command -v fish >/dev/null && shells+=(fish) || echo "SKIP fish: not installed (mise install)"
command -v zsh >/dev/null && shells+=(zsh) || echo "SKIP zsh: not installed (mise install); the zsh snippet is then UNTESTED"

# A mise-shim-like bellwether: found on PATH, but exits 1 without running anything.
STUB=$RUN/broken-bellwether; mkdir -p "$STUB"
printf '#!/bin/sh\necho "mise ERROR No version is set for shim: bellwether" >&2\nexit 1\n' >"$STUB/bellwether"
chmod +x "$STUB/bellwether"

for k in "${shells[@]}"; do
  S='working
done'
  check "tty: wrapped make reports working then done (rc 0)" "$k" 'make ok' 0 "$S"
  check "tty: failure keeps the exit code and reports error" "$k" 'make fail' 2 "working
error"
  check "stderr redirected: plain command (fd 2 would otherwise become a pty)" "$k" 'make ok 2>/dev/null' 0 NONE
  check "stdin redirected: plain command (fd 0 would otherwise become a pty)" "$k" 'make ok </dev/null' 0 NONE
  EXTRA_PATH=$STUB check "broken bellwether (shim, no version): command still runs, rc kept" "$k" 'make ok' 0 NONE
  EXTRA_PATH=$STUB check "broken bellwether: failing command keeps its exit code" "$k" 'make fail' 2 NONE
  check "stdout piped: plain command, no reports" "$k" 'make ok | cat' 0 NONE
  check "stdout redirected: plain command, no reports" "$k" 'make ok > /dev/null' 0 NONE
  check "BELLWETHER=0: no reports, same exit code" "$k" 'BELLWETHER=0 make fail' 2 NONE
  check "REX_STATUS=0: no reports, same exit code" "$k" 'REX_STATUS=0 make fail' 2 NONE
  check "fatal signal: SIGTERM reaches the shell as 143, tab goes idle" "$k" 'make selfterm' 143 "working
idle"
  check "same fatal signal unwrapped gives the same status" "$k" 'BELLWETHER=0 make selfterm' 143 NONE
  check "non-allowlisted subcommand is untouched (npm config)" "$k" 'npm config get x' 0 NONE
  check "allowlisted subcommand is wrapped and keeps rc (npm install -> 7)" "$k" 'FAKE_NPM_RC=7 npm install' 7 "working
error"
  check "npm run build is wrapped, npm run dev is not" "$k" 'npm run build; npm run dev' 0 "working
done"
  check "nesting: BELLWETHER_PARENT_ID puts the record under the parent" "$k" 'BELLWETHER_PARENT_ID=build make ok' 0 "working id=build/make
done id=build/make"
done

# definition safety, no pty needed: an alias for a wrapped name must not break sourcing, an existing
# function (lazy-loader) must survive, and a hostile REX_STATUS_COMMANDS entry must not execute
for k in "${shells[@]}"; do
  S=$ROOT/shell/rex-status.$k
  case $k in
    bash) cmd="shopt -s expand_aliases; alias make='make -j4'; npm() { echo lazy; }; REX_STATUS_COMMANDS='make npm foo;echo PWNED'; . '$S'; declare -F make; npm"; sh=(bash --noprofile --norc -c "$cmd") ;;
    zsh) cmd="alias make='make -j4'; npm() { echo lazy; }; REX_STATUS_COMMANDS='make npm foo;echo PWNED'; source '$S'; (( \$+functions[make] )) && echo make; npm"; sh=(zsh -f -c "$cmd") ;;
    fish) cmd="function npm; echo lazy; end; set -g REX_STATUS_COMMANDS make npm 'foo;echo PWNED'; source '$S'; functions -q make; and echo make; npm"; sh=(fish --no-config -c "$cmd") ;;
  esac
  out=$("${sh[@]}" 2>"$RUN/defs.err"); err=$(cat "$RUN/defs.err")
  if [ "$out" = "make
lazy" ]; then ok "$k: alias does not break sourcing, existing function kept, no code from a bad name"
  else bad "$k: definition safety" "stdout: $out" "stderr: $err"; fi
  case $err in *"invalid command name"*) ok "$k: invalid command name is reported" ;; *) bad "$k: invalid name not reported" "stderr: $err" ;; esac
  case $err in *"syntax error"*) bad "$k: alias caused a syntax error" "$err" ;; esac
done

# REX_STATUS_COMMANDS inherited from the environment is one space-separated string in every
# shell (fish sees a single list element), and `.` / `..` are never defined as functions.
for k in "${shells[@]}"; do
  S=$ROOT/shell/rex-status.$k
  case $k in
    bash) cmd=". '$S'; for n in make pytest . ..; do declare -F -- \"\$n\" >/dev/null && printf 1 || printf 0; done"; sh=(bash --noprofile --norc -c "$cmd") ;;
    zsh) cmd="source '$S'; for n in make pytest . ..; do printf %s \${+functions[\$n]}; done"; sh=(zsh -f -c "$cmd") ;;
    fish) cmd="source '$S'; for n in make pytest . ..; functions -q -- \$n; and printf 1; or printf 0; end"; sh=(fish --no-config -c "$cmd") ;;
  esac
  out=$(REX_STATUS_COMMANDS='. .. make pytest' "${sh[@]}" 2>"$RUN/env.err"); err=$(cat "$RUN/env.err")
  if [ "$out" = 1100 ] && [ "$(grep -c 'invalid command name' <<<"$err")" = 2 ]; then
    ok "$k: inherited REX_STATUS_COMMANDS is split on spaces; . and .. are rejected"
  else bad "$k: inherited REX_STATUS_COMMANDS" "stdout: $out" "stderr: $err"; fi
done

# Tabs and newlines separate names too, and an empty variable means the default list.
for k in "${shells[@]}"; do
  S=$ROOT/shell/rex-status.$k
  case $k in
    bash) cmd=". '$S'; for n in make pytest git; do declare -F -- \"\$n\" >/dev/null && printf 1 || printf 0; done"; sh=(bash --noprofile --norc -c "$cmd") ;;
    zsh) cmd="source '$S'; for n in make pytest git; do printf %s \${+functions[\$n]}; done"; sh=(zsh -f -c "$cmd") ;;
    fish) cmd="source '$S'; for n in make pytest git; functions -q -- \$n; and printf 1; or printf 0; end"; sh=(fish --no-config -c "$cmd") ;;
  esac
  out=$(REX_STATUS_COMMANDS=$'make\n\tpytest\n' "${sh[@]}" 2>&1)
  if [ "$out" = 110 ]; then ok "$k: REX_STATUS_COMMANDS is split on tabs and newlines"
  else bad "$k: tab/newline-separated REX_STATUS_COMMANDS" "$out"; fi
  out=$(REX_STATUS_COMMANDS='' "${sh[@]}" 2>&1)
  if [ "$out" = 111 ]; then ok "$k: empty REX_STATUS_COMMANDS uses the default list"
  else bad "$k: empty REX_STATUS_COMMANDS" "$out"; fi
  out=$(REX_STATUS_COMMANDS='   ' "${sh[@]}" 2>&1)
  if [ "$out" = 000 ]; then ok "$k: whitespace-only REX_STATUS_COMMANDS defines no wrappers"
  else bad "$k: whitespace-only REX_STATUS_COMMANDS" "$out"; fi
done

if "$ROOT/shell/install.sh" --unknown >"$RUN/install.out" 2>"$RUN/install.err"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ ! -s "$RUN/install.out" ] && grep -Fq "no snippet for '--unknown'" "$RUN/install.err"; then
  ok "install.sh: unknown shell exits 2"
else
  bad "install.sh: unknown shell" "rc=$rc" "$(cat "$RUN/install.err")"
fi

if command -v zsh >/dev/null; then
  check "ksharrays: wrapped command still reports" zsh 'setopt ksharrays; make ok' 0 "working
done"
  if grep -q 'bad output format' "$LOG"; then bad "zsh: ksharrays prints an error on every wrapped command"
  else ok "zsh: ksharrays stays quiet"; fi
fi

# the allowlist table itself, no pty needed
want() { # kind expect(0|1) cmd args...
  local kind=$1 exp=$2 got
  shift 2
  case $kind in
    bash) bash --noprofile --norc -c ". '$ROOT/shell/rex-status.bash'; _rex_status_wants \"\$@\"" _ "$@"; got=$? ;;
    fish) fish --no-config -c "source '$ROOT/shell/rex-status.fish'; _rex_status_wants \$argv" "$@" 2>/dev/null; got=$? ;;
    zsh) zsh -f -c "source '$ROOT/shell/rex-status.zsh'; _rex_status_wants \"\$@\"" _ "$@"; got=$? ;;
  esac
  if [ "$got" = "$exp" ]; then ok "$kind allowlist: $* -> $exp"; else bad "$kind allowlist: $*" "got $got want $exp"; fi
}
for k in "${shells[@]}"; do
  for row in \
    "0 make" "0 make test" "0 pytest -v" "0 npm install" "0 npm i" "0 npm run build" "1 npm run dev" "1 npm config get x" \
    "0 pnpm add left-pad" "0 bun test" "0 docker build ." "0 docker buildx build ." "1 docker ps" "1 docker buildx ls" \
    "0 docker -H tcp://x build ." "0 terraform apply" "1 terraform fmt" "0 nix build .#x" "1 nix eval x" \
    "0 git push" "0 git -C /repo push origin main" "1 git log" "1 git status" "0 cargo test" "1 cargo new x" \
    "0 pnpm --filter web build" "0 pnpm -F web run build" "1 pnpm --filter build dev" \
    "0 npm --workspace web run build" "1 npm --prefix build run dev" "0 bun --cwd app test" \
    "0 git --git-dir .git push" "1 git --work-tree push log" "0 cargo +nightly build" "1 cargo +nightly new x" \
    "0 tofu plan" "1 tofu fmt" "0 terraform -chdir=infra plan" "1 terraform -chdir=plan fmt" \
    "0 git --config-env http.extraHeader=H push" "0 git --attr-source HEAD fetch" "1 git --config-env push log" \
    "0 docker --tlscacert ca.pem --tlscert cert.pem --tlskey key.pem build ." "1 docker --tlskey build ps" \
    "0 docker buildx --builder ci build ." "1 docker buildx --builder build ls" \
    "0 cargo --color never build" "0 cargo --config net.offline=true test" "0 cargo -Z unstable-options -C dir build" \
    "1 cargo --color build tree" \
    "0 npm -C web install" "0 npm --registry http://x ci" "0 npm --loglevel error run build" "1 npm -C build run dev" \
    "0 pnpm --filter-prod web build" "0 pnpm --reporter append-only install" "0 pnpm --store-dir s install" \
    "1 pnpm --reporter build dev" "0 bun -F web build" "1 bun -F build dev" \
    "0 nix --extra-experimental-features nix-command build .#x" "0 nix --option cores 2 build .#x" \
    "0 nix -j 4 --log-format raw build" "1 nix --option build flake eval x" \
    "0 cargo --manifest-path Cargo.toml nextest run" "0 cargo fetch" "0 docker compose build" "1 docker compose ps" \
    "0 git submodule update --init" "1 git submodule status" "0 pnpm run e2e" "0 bun publish" \
    "0 go -C sub test ./..." "0 go mod tidy" "1 go version" "0 uv --directory app sync" "1 uv version" \
    "0 ninja -C build" \
    "1 git -- push" "1 npm -- install" "1 git -C /repo -- push"; do
    exp=${row%% *}; rest=${row#* }
    # shellcheck disable=SC2086
    want "$k" "$exp" $rest
  done
done

# install.sh must print, never edit
fakehome=$RUN/home; mkdir -p "$fakehome/.config/fish"
for f in .bashrc .zshrc .config/fish/config.fish; do echo "# mine" > "$fakehome/$f"; done
before=$(cd "$fakehome" && find . -type f -exec sha256sum {} + | sort)
out=$(HOME=$fakehome XDG_CONFIG_HOME= SHELL=/usr/bin/bash "$ROOT/shell/install.sh"; for s in zsh fish; do HOME=$fakehome XDG_CONFIG_HOME= "$ROOT/shell/install.sh" $s; done)
after=$(cd "$fakehome" && find . -type f -exec sha256sum {} + | sort)
if [ "$before" = "$after" ]; then ok "install.sh leaves rc files and config untouched"; else bad "install.sh modified files"; fi
case $out in *"source '"*"/shell/rex-status.bash'"*"rex-status.zsh"*"rex-status.fish"*) ok "install.sh prints a source line for each shell" ;; *) bad "install.sh output missing source lines" "$out" ;; esac
if HOME=$fakehome "$ROOT/shell/install.sh" tcsh >/dev/null 2>&1; then bad "install.sh accepted an unknown shell"; else ok "install.sh rejects an unknown shell"; fi
if HOME=$fakehome "$ROOT/shell/install.sh" bash extra >/dev/null 2>&1; then bad "install.sh accepted extra argument"; else ok "install.sh rejects extra argument"; fi
if HOME=$fakehome "$ROOT/shell/install.sh" "" >/dev/null 2>&1; then bad "install.sh accepted empty shell"; else ok "install.sh rejects empty shell"; fi
if command -v zsh >/dev/null; then
  if zsh -f -c "IFS=:; REX_STATUS_COMMANDS='make git'; source '$ROOT/shell/rex-status.zsh'; (( \${+functions[make]} && \${+functions[git]} )) && [[ \$IFS == : ]]"; then
    ok "zsh: custom IFS does not break REX_STATUS_COMMANDS splitting"
  else
    bad "zsh: custom IFS broke REX_STATUS_COMMANDS splitting"
  fi
fi

# The printed lines must work as pasted, whatever the checkout path contains.
odd="$RUN/a b\$HOME\`echo x\`\"q'r\\\\s\\t!u"
mkdir -p "$odd" "$RUN/cdpath/shell"
cp -R "$ROOT/shell" "$ROOT/presets" "$odd/"
for k in "${shells[@]}"; do
  case $k in
    bash) sh=(bash --noprofile --norc -c); probe='declare -F make >/dev/null && echo defined' ;;
    zsh) sh=(zsh -f -c); probe='(( ${+functions[make]} )) && echo defined' ;;
    fish) sh=(fish --no-config -c); probe='functions -q make; and echo defined' ;;
  esac
  HOME=$fakehome XDG_CONFIG_HOME="$odd/$k-config" "$odd/shell/install.sh" "$k" >"$RUN/odd.$k"
  out=$("${sh[@]}" "$(grep '^    source ' "$RUN/odd.$k")
$probe" 2>&1)
  if [ "$out" = defined ]; then ok "$k: install.sh source line survives special characters in the path"
  else bad "$k: install.sh source line with special characters" "$out"; fi
  out=$("${sh[@]}" "$(grep -E '^    (mkdir|cp) ' "$RUN/odd.$k")" 2>&1)
  if cmp -s "$ROOT/presets/presets.toml" "$odd/$k-config/bellwether/presets.toml"; then
    ok "$k: install.sh preset commands survive special characters in the path"
  else bad "$k: install.sh preset commands with special characters" "$out"; fi
done
out=$(cd "$ROOT" && CDPATH="$RUN/cdpath" HOME=$fakehome sh shell/install.sh bash)
case $out in *"source '$ROOT/shell/rex-status.bash'"*) ok "install.sh ignores an exported CDPATH" ;; *) bad "install.sh with CDPATH" "$out" ;; esac
if "$ROOT/shell/install.sh" --help >"$RUN/install.help" 2>"$RUN/install.help.err" &&
  grep -Fq 'shell/install.sh [bash|zsh|fish]' "$RUN/install.help" && [ ! -s "$RUN/install.help.err" ]; then
  ok "install.sh --help prints usage and exits 0"
else
  bad "install.sh --help" "$(cat "$RUN/install.help" "$RUN/install.help.err")"
fi

# A checkout below /home/user must not hide a leaked home path (/home/user is the placeholder).
mkdir -p "$RUN/home/user/repo/tests/golden" "$RUN/home/user/repo/tests/fixtures"
printf 'ok /home/user/x\n' >"$RUN/home/user/repo/tests/golden/a"
if "$ROOT/tests/hygiene.sh" "$RUN/home/user/repo" >/dev/null; then ok "hygiene: placeholder home is accepted"; else bad "hygiene: placeholder home rejected"; fi
printf '/home/user/x /home/someone/y\n' >"$RUN/home/user/repo/tests/golden/a"
if "$ROOT/tests/hygiene.sh" "$RUN/home/user/repo" >/dev/null; then bad "hygiene: leaked home path was missed"; else ok "hygiene: leaked home path is found"; fi

# Guard 2: shipped scripts must guard array expansions for bash < 4.4 under set -u.
for where in bin shell; do
  bare=$RUN/hygiene-bare-$where
  mkdir -p "$bare/$where"
  printf '#!/usr/bin/env bash\nset -u\narr=()\nprintf "%%s\\n" "${arr[@]}"\n' >"$bare/$where/example.bash"
done
if "$ROOT/tests/hygiene.sh" "$RUN/hygiene-bare-bin" >/dev/null &&
  "$ROOT/tests/hygiene.sh" "$RUN/hygiene-bare-shell" >/dev/null; then
  bad "hygiene: bare array expansion in bin/ or shell/ was missed"
else ok "hygiene: bare array expansion in bin/ or shell/ is rejected"; fi
guarded=$RUN/hygiene-guarded
mkdir -p "$guarded/bin" "$guarded/shell"
for where in bin shell; do
  printf '#!/usr/bin/env bash\nset -u\narr=()\nprintf "%%s\\n" ${arr[@]+"${arr[@]}"}\n' >"$guarded/$where/example.bash"
done
if "$ROOT/tests/hygiene.sh" "$guarded" >/dev/null; then
  ok "hygiene: guarded array expansion in bin/ and shell/ is accepted"
else bad "hygiene: guarded array expansion rejected"; fi

if python3 -I "$ROOT/tests/zsh-pty.py" "$RUN"; then
  if command -v zsh >/dev/null; then ok "interactive Zsh completion"; fi
else
  bad "interactive Zsh completion"
fi

# Install outside the repo and exercise the PATH entry from a startup-free
# non-interactive Bash. The target and version manager are synthetic.
INSTALL=$ROOT/shell/install-shims.sh
export SHIMS=$RUN/'first install'/bin
export OTHER=$RUN/other/bin
export PROBE_LOG=$RUN/probe.log
export TEST_RUN=$RUN
long_command='Very.Long+Shim.Name_With_More_Than_Thirty_Two_Bytes'
selected="make make npm readlink bellwether shim-probe absent denied $long_command"
mkdir -p "$RUN/version manager" "$RUN/fallback" "$RUN/no-exec"
cat > "$RUN/version manager/driver" <<'PROBE'
#!/bin/sh
printf 'path=<%s>\ncwd=<%s>\nargc=<%s>\n' "$0" "$PWD" "$#" >>"$PROBE_LOG"
for arg do printf 'arg=<%s>\n' "$arg" >>"$PROBE_LOG"; done
printf 'probe stdout\n'
printf 'probe stderr\n' >&2
exit "${PROBE_RC:-0}"
PROBE
printf '#!/bin/sh\nexit 93\n' >"$RUN/fallback/shim-probe"
printf 'no execute permission\n' >"$RUN/no-exec/denied"
chmod +x "$RUN/version manager/driver" "$RUN/fallback/shim-probe"
ln -s driver "$RUN/version manager/shim-probe"
ln -s driver "$RUN/version manager/$long_command"
ln -s 'first install/bin' "$RUN/alias"

if [ "$(HOME=$fakehome XDG_DATA_HOME="$RUN/data" "$INSTALL")" = "$RUN/data/rex-status-shims/bin" ] &&
  [ -L "$RUN/data/rex-status-shims/bin/git" ] &&
  [ "$(cd "$RUN" && REX_STATUS_COMMANDS=$selected "$INSTALL" 'first install//')" = "$SHIMS" ] &&
  [ "$(REX_STATUS_COMMANDS="$selected bash" "$INSTALL" "$RUN/other")" = "$OTHER" ] &&
  [ -L "$SHIMS/shim-probe" ] && [ ! -e "$SHIMS/git" ] &&
  [ "$(find "$SHIMS" -type l | wc -l)" -eq 8 ]; then
  ok "shims: explicit opt-in, default location, custom and deduplicated links"
else
  bad "shims: installation layout"
fi

if (cd "$RUN" && REX_STATUS_COMMANDS=make "$INSTALL" --help) >"$RUN/help.log" 2>&1 &&
  grep -q '^usage:' "$RUN/help.log" && [ ! -e "$RUN/--help" ] &&
  ! (cd "$RUN" && REX_STATUS_COMMANDS=make "$INSTALL" --prefix) >"$RUN/option.log" 2>&1 &&
  [ ! -e "$RUN/--prefix" ] && grep -q "unknown option" "$RUN/option.log"; then
  ok "shims: --help prints usage and an option is never taken as the destination"
else
  bad "shims: option handling" "$(cat "$RUN/help.log" "$RUN/option.log" 2>/dev/null)"
fi

for invalid in '.' '..' 'make tool/path' 'make *'; do
  if REX_STATUS_COMMANDS=$invalid "$INSTALL" "$RUN/rejected" >"$RUN/reject.log" 2>&1 ||
    [ -e "$RUN/rejected" ]; then
    bad "shims: invalid allowlist '$invalid' claimed the destination"
  else
    ok "shims: invalid allowlist '$invalid' rejected before claiming"
  fi
done

if REX_STATUS_COMMANDS=make "$INSTALL" "$RUN/co:lon" >"$RUN/colon.log" 2>&1 || [ -e "$RUN/co:lon" ]; then
  bad "shims: installed below a path that PATH cannot hold" "$(cat "$RUN/colon.log")"
else
  ok "shims: a destination containing ':' is rejected"
fi

# A filename longer than the filesystem permits fails after staging make.
printf -v overlong '%0256d' 0
if REX_STATUS_COMMANDS="make $overlong" "$INSTALL" "$RUN/incomplete" >"$RUN/incomplete.log" 2>&1 ||
  [ -e "$RUN/incomplete" ]; then
  bad "shims: an incomplete installation survived"
else
  ok "shims: a staging failure removed the claimed destination"
fi

mkdir "$RUN/existing"
printf 'keep me\n' >"$RUN/existing/keep"
ln -s existing "$RUN/existing-link"
if REX_STATUS_COMMANDS=make "$INSTALL" "$RUN/existing" >"$RUN/existing.log" 2>&1 ||
  REX_STATUS_COMMANDS=make "$INSTALL" "$RUN/existing-link" >"$RUN/link.log" 2>&1 ||
  [ "$(cat "$RUN/existing/keep")" != 'keep me' ] || [ -e "$RUN/existing/bin" ]; then
  bad "shims: data in an occupied destination was changed"
else
  ok "shims: directory and symlink destinations kept intact"
fi

REX_STATUS_COMMANDS='make npm' "$INSTALL" "$RUN/race" >"$RUN/race-a.log" 2>&1 &
first=$!
REX_STATUS_COMMANDS='make npm' "$INSTALL" "$RUN/race" >"$RUN/race-b.log" 2>&1 &
second=$!
wait "$first"; first_rc=$?
wait "$second"; second_rc=$?
if [ "$(( (first_rc == 0) + (second_rc == 0) ))" -eq 1 ] &&
  [ -x "$RUN/race/bin/make" ] && [ -x "$RUN/race/bin/npm" ] &&
  [ ! -e "$RUN/race/.bin-staging" ]; then
  ok "shims: one concurrent installer published a complete bin"
else
  bad "shims: concurrent installers" "exit codes $first_rc and $second_rc"
fi

check "default PATH invokes plain make" shim 'make ok' 0 NONE
EXTRA_PATH=$SHIMS
shim_make=$'working id=shim-make\ndone id=shim-make'
check "startup-free terminal reports using an opt-in PATH" shim 'make ok' 0 "$shim_make"
check "skipped npm subcommand" shim 'npm config get x' 0 NONE
check "explicit empty runtime list leaves the installed commands enabled" shim 'REX_STATUS_COMMANDS= make ok' 0 "$shim_make"
check "nonempty runtime list further filters and treats glob characters literally" shim 'REX_STATUS_COMMANDS="ma* npm" make ok' 0 NONE
check "runtime list accepts a literal installed name" shim 'REX_STATUS_COMMANDS="npm make" make ok' 0 "$shim_make"
check "BELLWETHER opt-out keeps the exit code" shim 'BELLWETHER=0 make fail' 2 NONE
check "REX_STATUS opt-out keeps the exit code" shim 'REX_STATUS=0 make fail' 2 NONE
check "redirected stdin bypasses reporting" shim 'make ok </dev/null' 0 NONE
check "redirected stderr bypasses reporting" shim 'make ok 2>/dev/null' 0 NONE
check "piped stdout bypasses reporting" shim 'make ok | cat' 0 NONE
check "nonzero exit reports on the child" shim 'make fail' 2 $'working id=shim-make\nerror id=shim-make'
check "fatal signal reaches the caller" shim 'make selfterm' 143 $'working id=shim-make\nidle id=shim-make'
check "fatal signal also reaches the caller through plain exec" shim 'REX_STATUS=0 make selfterm' 143 NONE
check "valid deepest parent keeps all seven segments" shim 'BELLWETHER_PARENT_ID=a.b/c+d/e/f/g/h/i make ok' 0 \
  $'working id=a.b/c+d/e/f/g/h/i/shim-make\ndone id=a.b/c+d/e/f/g/h/i/shim-make'
for parent in 'a//b' 'invalid parent' 'a/b/c/d/e/f/g/h' '123456789012345678901234567890123' 'a/'; do
  check "invalid or full-depth parent '$parent' bypasses reporting" shim "BELLWETHER_PARENT_ID='$parent' make ok" 0 NONE
done
check "missing target returns 127" shim 'PATH="$SHIMS:$OTHER" absent' 127 NONE
check "unusable target returns 126" shim 'PATH="$SHIMS:$TEST_RUN/no-exec" denied' 126 NONE

printf 'exit 91\n' >"$RUN/startup-hook"
check "dispatcher ignores BASH_ENV when resolving a shimmed readlink" shim \
  'BASH_ENV="$TEST_RUN/startup-hook" readlink "$SHIMS/make"' 0 $'working id=shim-readlink\ndone id=shim-readlink'
check "shimmed bash uses the system dispatcher and then the requested bash" shim \
  'PATH="$OTHER:$PATH" BASH_ENV="$TEST_RUN/startup-hook" bash -p -c "exit 17"' 17 $'working id=shim-bash\nerror id=shim-bash'
check "shimmed bellwether runs directly" shim 'bellwether --version' 0 NONE
: >"$PROBE_LOG"
check "broken reporting dependency is skipped without re-entry" shim \
  "PATH=\"\$SHIMS:\$OTHER:$STUB:\$TEST_RUN/version manager:\$PATH\" PROBE_RC=37 shim-probe fallback" 37 NONE
if [ "$(grep -c '^arg=<fallback>$' "$PROBE_LOG")" -eq 1 ]; then
  ok "shims: broken reporting dependency runs the target once"
else
  bad "shims: broken reporting dependency changed the invocation count" "$(cat "$PROBE_LOG")"
fi

: >"$PROBE_LOG"
check "repeat, symlinked and other shim directories precede the relative version manager" shim \
  'cd "$TEST_RUN" && PATH="alias:first install/bin:first install/bin:other/bin:version manager:fallback:$PATH" shim-probe "" "two words" "*"' \
  0 $'working id=shim-shim-probe\ndone id=shim-shim-probe'
expected=$(printf 'path=<version manager/shim-probe>\ncwd=<%s>\nargc=<3>\narg=<>\narg=<two words>\narg=<*>\n' "$RUN")
if [ "$(cat "$PROBE_LOG")" = "$expected" ]; then
  ok "shims: selected pathname, cwd, and argument boundaries preserved in one invocation"
else
  bad "shims: version manager pathname, cwd, or arguments differed" "$(cat "$PROBE_LOG")"
fi

: >"$PROBE_LOG"
check "trailing empty PATH entry searches cwd with reporting dependency absent" shim \
  'cd "$TEST_RUN/version manager" && PATH="$SHIMS:$OTHER:" PROBE_RC=37 shim-probe ""' 37 NONE
check "leading empty PATH entry searches cwd first" shim \
  'cd "$TEST_RUN/version manager" && PATH=":$SHIMS:$TEST_RUN/fallback" "$SHIMS/shim-probe" ""' 0 NONE
expected=$(printf 'path=<./shim-probe>\ncwd=<%s/version manager>\nargc=<1>\narg=<>\n' "$RUN")
# Bash versions may prefix a dot-relative exec path with the working directory.
logged=$(sed "s|^path=<$RUN/version manager/|path=<./|" "$PROBE_LOG")
if [ "$logged" = "$expected"$'\n'"$expected" ]; then
  ok "shims: each missing-dependency invocation reached the cwd target once"
else
  bad "shims: empty PATH entry behavior" "$(cat "$PROBE_LOG")"
fi

: >"$PROBE_LOG"
check "redirected descriptors preserve output, error, and status" shim \
  'PATH="$SHIMS:$TEST_RUN/version manager:$PATH" PROBE_RC=29 shim-probe "" >"$TEST_RUN/stdout" 2>"$TEST_RUN/stderr"' 29 NONE
if [ "$(cat "$RUN/stdout")" = 'probe stdout' ] && [ "$(cat "$RUN/stderr")" = 'probe stderr' ] &&
  [ "$(grep -c '^argc=' "$PROBE_LOG")" -eq 1 ]; then
  ok "shims: separate streams and one target invocation"
else
  bad "shims: redirected streams or invocation count"
fi

checksum=$(printf '%s' "$long_command" | cksum)
long_id="shim-Very-Long-Shim-N-${checksum%% *}"
for attempt in 1 2; do
  check "normalized child ID is stable on invocation $attempt" shim \
    "PATH=\"\$SHIMS:\$TEST_RUN/version manager:\$PATH\" $long_command" 0 \
    "working id=$long_id
done id=$long_id"
done
unset EXTRA_PATH

# Interrupt after the target starts writing to the terminal in both modes.
for mode in 0 1; do
  LOG=$RUN/interrupt-$mode.log
  SHELL=/bin/sh PATH="$SHIMS:$PATH" python3 -I - "$mode" "$LOG" <<'PY'
import os
import select
import subprocess
import sys
import time

command = '/bin/bash -p -c "exec make slow"'
env = dict(os.environ, REX_STATUS=sys.argv[1])
with subprocess.Popen(
    ["script", "-qefc", command, sys.argv[2]], env=env,
    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
) as terminal:
    deadline = time.monotonic() + 10
    output = bytearray()
    try:
        while b"[ 25%] Building" not in output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([terminal.stdout], [], [], remaining)[0]:
                raise TimeoutError("target did not start in the PTY")
            chunk = os.read(terminal.stdout.fileno(), 65536)
            if not chunk:
                raise RuntimeError("PTY exited before the target started")
            output.extend(chunk)
        os.write(terminal.stdin.fileno(), b"\x03")
        terminal.communicate(timeout=10)
        sys.exit(terminal.returncode)
    finally:
        if terminal.poll() is None:
            terminal.terminate()
            try:
                terminal.wait(timeout=3)
            except subprocess.TimeoutExpired:
                terminal.kill()
                terminal.wait()
PY
  RC=$?
  expected=''
  if [ "$mode" = 1 ]; then expected=$'working id=shim-make\nidle id=shim-make'; fi
  got=$(osc "$LOG" | uniq)
  if [ "$RC" -eq 130 ] && [ "$got" = "$expected" ]; then
    ok "shims: terminal Ctrl-C returns 130 with REX_STATUS=$mode"
  else
    bad "shims: terminal Ctrl-C with REX_STATUS=$mode" "rc=$RC" "$got"
  fi
done

# Both targets must reach the barrier before either can finish.
mkdir -p "$RUN/counting targets" "$RUN/individual"
export CALL_LOG=$RUN/calls.log
cat >"$RUN/counting targets/make" <<'MAKE'
#!/bin/sh
printf '%s\n' "$1" >>"$CALL_LOG"
case $1 in
  fail) exit 2 ;;
  left | right)
    : >"$TEST_RUN/$1.started"
    attempts=0
    until [ -f "$TEST_RUN/left.started" ] && [ -f "$TEST_RUN/right.started" ]; do
      [ "$attempts" -lt 200 ] || exit 98
      attempts=$((attempts + 1))
      sleep 0.05
    done
    ;;
esac
MAKE
chmod +x "$RUN/counting targets/make"
ln -s ../alias/make "$RUN/individual/make"

: >"$CALL_LOG"
EXTRA_PATH="$SHIMS:$RUN/counting targets" run_in shim '
  export BELLWETHER_PARENT_ID=build
  exec 3<&0
  make left <&3 & left=$!
  make right <&3 & right=$!
  wait "$left"; left_rc=$?
  wait "$right"; right_rc=$?
  (( left_rc == 0 && right_rc == 0 ))
'
events=$(osc "$LOG")
if [ "$RC" -eq 0 ] && [ "$(sort "$CALL_LOG")" = $'left\nright' ] &&
  [ "$(printf '%s\n' "$events" | sort -u)" = $'done id=build/shim-make\nworking id=build/shim-make' ] &&
  [ "$(printf '%s\n' "$events" | grep -cx 'done id=build/shim-make')" -eq 2 ]; then
  ok "shims: overlapping siblings under one parent share one child slot"
else
  bad "shims: overlapping siblings under one parent" "rc=$RC" "$events"
fi

# Wrappers should delegate a managed link selected through a directory or individual alias.
mkdir -p "$RUN/wrapper targets"
printf '#!/bin/sh\nexit 38\n' >"$RUN/wrapper targets/ordinary-make"
ln -s ordinary-make "$RUN/wrapper targets/make"
cat >"$RUN/wrapper targets/npm" <<'NPM'
#!/bin/sh
[ -z "${_REX_STATUS_SHIM_POLICY+x}" ] || exit 39
exec make ok
NPM
chmod +x "$RUN/wrapper targets/ordinary-make" "$RUN/wrapper targets/npm"

ordinary_error=$'working\nerror'
shim_error=$'working id=shim-make\nerror id=shim-make'
for k in "${shells[@]}"; do
  case $k in
    fish)
      set_local='set -gu'
      path_change='set -gx PATH "$SHIMS" $PATH'
      ;;
    bash)
      set_local='export -n'
      path_change='PATH="$SHIMS:$PATH"'
      alias_make='shopt -s expand_aliases; alias make="make fail"; eval "make"'
      ;;
    zsh)
      set_local='typeset +x'
      path_change='PATH="$SHIMS:$PATH"'
      alias_make='alias make="make fail"; eval "make"'
      ;;
  esac
  EXTRA_PATH=$RUN/alias check "wrapper delegates through a symlinked managed bin" "$k" 'make fail' 2 "$shim_error"
  : >"$CALL_LOG"
  EXTRA_PATH="$RUN/individual:$RUN/counting targets" \
    check "wrapper delegates through an individual managed link" "$k" 'make fail' 2 "$shim_error"
  if [ "$(cat "$CALL_LOG")" = fail ]; then ok "$k: individual managed link invokes the target once"
  else bad "$k: individual managed link changed the invocation count" "$(cat "$CALL_LOG")"; fi
  EXTRA_PATH=$RUN/alias check "wrapper delegates with inherited parent" "$k" 'BELLWETHER_PARENT_ID=build make ok' 0 \
    $'working id=build/shim-make\ndone id=build/shim-make'
  for flag in BELLWETHER REX_STATUS; do
    case $k in
      fish) opt_out="$set_local $flag 0" ;;
      *) opt_out="$flag=0; $set_local $flag" ;;
    esac
    EXTRA_PATH=$SHIMS check "unexported $flag is visible to the shim handoff" "$k" "$opt_out; make fail" 2 NONE
  done
  EXTRA_PATH=$SHIMS check "redirected wrapper call keeps the shim's plain execution path" "$k" 'make fail 2>/dev/null' 2 NONE
  EXTRA_PATH="$SHIMS:$RUN/wrapper targets" check "skipped npm leaves a nested shim eligible" "$k" \
    'npm config get x' 38 "$shim_error"
  EXTRA_PATH="$RUN/wrapper targets" check "PATH reassignment after lookup selects the managed bin" "$k" \
    "command make; $path_change; make" 38 "$shim_error"
  if [ "$k" != fish ]; then
    EXTRA_PATH=$SHIMS check "alias still supplies arguments to a managed command" "$k" "$alias_make" 2 "$shim_error"
  else
    EXTRA_PATH=$SHIMS check "existing fish alias survives sourcing with managed PATH" "$k" \
      "functions -e make; alias make 'make fail'; source '$ROOT/shell/rex-status.fish'; make" 2 "$shim_error"
  fi
done

# A user's own cd function or alias must not break the wrapper's shim detection.
EXTRA_PATH=$SHIMS check "cd function does not defeat the shim handoff opt-out" bash \
  'cd() { builtin cd "$@" && ls; }; REX_STATUS=0; make ok' 0 NONE
EXTRA_PATH=$SHIMS check "cd function does not double-wrap a managed command" bash \
  'cd() { builtin cd "$@" && ls; }; make ok' 0 "$shim_make"

EXTRA_PATH="$RUN/wrapper targets" check "cached managed link wins over a plain PATH entry" bash \
  'hash -p "$SHIMS/make" make; make' 38 "$shim_error"
EXTRA_PATH="$SHIMS:$RUN/wrapper targets" check "cached ordinary link wins over the managed PATH entry" bash \
  'hash -p "$TEST_RUN/wrapper targets/make" make; make' 38 "$ordinary_error"
EXTRA_PATH=$SHIMS check "checkhash retries a stale entry and delegates to the managed link" bash \
  'hash -p "$TEST_RUN/missing" make; shopt -s checkhash; make ok' 0 "$shim_make"
if command -v zsh >/dev/null; then
  EXTRA_PATH="$RUN/wrapper targets" check "cached managed link wins over a plain PATH entry" zsh \
    'hash make="$SHIMS/make"; make' 38 "$shim_error"
  EXTRA_PATH="$SHIMS:$RUN/wrapper targets" check "cached ordinary link wins over the managed PATH entry" zsh \
    'hash make="$TEST_RUN/wrapper targets/make"; make' 38 "$ordinary_error"
fi

# Even if bellwether is in REX_STATUS_COMMANDS, the wrapper must not recursively wrap it.
for k in "${shells[@]}"; do
  case $k in
    fish) cmd="set -gx REX_STATUS_COMMANDS bellwether; source '$ROOT/shell/rex-status.fish'; bellwether --version >/dev/null" ;;
    zsh) cmd="REX_STATUS_COMMANDS=bellwether source '$ROOT/shell/rex-status.zsh'; bellwether --version >/dev/null" ;;
    bash) cmd="REX_STATUS_COMMANDS=bellwether . '$ROOT/shell/rex-status.bash'; bellwether --version >/dev/null" ;;
  esac
  run_in "$k" "$cmd"
  if [ "$RC" = 0 ] && [ -z "$(osc "$LOG")" ]; then ok "$k: bellwether in REX_STATUS_COMMANDS is not recursively wrapped"
  else bad "$k: bellwether in REX_STATUS_COMMANDS" "rc=$RC" "osc=$(osc "$LOG")"; fi
done

# Non-shim bellwether availability is probed once per binary path in a shell session, while
# changing PATH to a broken bellwether re-probes immediately and falls back cleanly.
BW_COUNT_DIR=$RUN/counting-bw; mkdir -p "$BW_COUNT_DIR"
BW_COUNT_FILE=$RUN/bw-version-count
REAL_BW=$(command -v bellwether)
cat >"$BW_COUNT_DIR/bellwether" <<EOF
#!/bin/sh
if [ "\${1-}" = --version ]; then
  printf '1\n' >>"$BW_COUNT_FILE"
fi
exec "$REAL_BW" "\$@"
EOF
chmod +x "$BW_COUNT_DIR/bellwether"
for k in "${shells[@]}"; do
  : >"$BW_COUNT_FILE"
  case $k in
    fish) cmd="make ok; make ok; set -gx PATH '$STUB' \$PATH; make ok" ;;
    *) cmd="make ok; make ok; PATH='$STUB':\"\$PATH\"; make ok" ;;
  esac
  EXTRA_PATH=$BW_COUNT_DIR run_in "$k" "$cmd"
  probes=$(wc -l <"$BW_COUNT_FILE" | tr -d ' ')
  if [ "$RC" = 0 ] && [ "$probes" = 1 ]; then
    ok "$k: non-shim bellwether --version probed once across repeated commands and invalidated on PATH change"
  else
    bad "$k: bellwether --version probe caching" "rc=$RC" "probes=$probes (want 1)"
  fi
done

# Fast-bypass and wrapper-handoff shim calls must not re-source rex-status-policy.bash,
# whereas standalone TTY shim calls still load policy as expected.
REX_STATUS_COMMANDS='make npm' "$INSTALL" "$RUN/fastpath-shims" >/dev/null
printf 'exit 97\n' >"$RUN/fastpath-shims/libexec/rex-status-policy.bash"
EXTRA_PATH="$RUN/fastpath-shims/bin"
check "shim fastpath skips policy file when stdin redirected" shim 'make ok </dev/null' 0 NONE
check "shim fastpath skips policy file when REX_STATUS=0" shim 'REX_STATUS=0 make ok' 0 NONE
check "shim fastpath skips policy file when BELLWETHER=0" shim 'BELLWETHER=0 make ok' 0 NONE
check "shim fastpath skips policy file when filtered by REX_STATUS_COMMANDS" shim 'REX_STATUS_COMMANDS=npm make ok' 0 NONE
check "shim fastpath skips duplicate policy load on wrapper skip handoff" bash 'npm config get x' 0 NONE
check "shim fastpath skips duplicate policy load on wrapper allow handoff" bash 'make ok' 0 "$shim_make"
check "standalone TTY shim still loads policy file when needed" shim 'make ok' 97 NONE
unset EXTRA_PATH

# Non-TTY calls return immediately before path lookup or policy checks, and always-wrapped commands
# short-circuit _rex_status_wants without scanning arguments.
for k in "${shells[@]}"; do
  S=$ROOT/shell/rex-status.$k
  case $k in
    bash)
      cmd=". '$S'; _rex_status_command_path() { echo LOOKUP_CALLED >&2; return 1; }; _rex_status_wants() { echo WANTS_CALLED >&2; return 1; }; make ok </dev/null"
      sh=(bash --noprofile --norc -c "$cmd")
      wcmd=". '$S'; _rex_status_takes_value() { echo TAKES_CALLED >&2; return 1; }; _rex_status_wants make -C dir --flag ok && _rex_status_wants custom -x y"
      wsh=(bash --noprofile --norc -c "$wcmd")
      ;;
    zsh)
      cmd="source '$S'; _rex_status_wants() { echo WANTS_CALLED >&2; return 1; }; _rex_status_has_bellwether() { echo BW_CALLED >&2; return 1; }; make ok </dev/null"
      sh=(zsh -f -c "$cmd")
      wcmd="source '$S'; _rex_status_takes_value() { echo TAKES_CALLED >&2; return 1; }; _rex_status_wants make -C dir --flag ok && _rex_status_wants custom -x y"
      wsh=(zsh -f -c "$wcmd")
      ;;
    fish)
      cmd="source '$S'; function _rex_status_wants; echo WANTS_CALLED >&2; return 1; end; function _rex_status_has_bellwether; echo BW_CALLED >&2; return 1; end; make ok </dev/null"
      sh=(fish --no-config -c "$cmd")
      wcmd="source '$S'; function _rex_status_takes_value; echo TAKES_CALLED >&2; return 1; end; _rex_status_wants make -C dir --flag ok; and _rex_status_wants custom -x y"
      wsh=(fish --no-config -c "$wcmd")
      ;;
  esac
  if "${sh[@]}" >/dev/null 2>"$RUN/fast.err" && [ ! -s "$RUN/fast.err" ]; then
    ok "$k: non-TTY fast path bypasses path lookup and policy checks"
  else
    bad "$k: non-TTY fast path" "$(cat "$RUN/fast.err")"
  fi
  if "${wsh[@]}" >/dev/null 2>"$RUN/wants.err" && [ ! -s "$RUN/wants.err" ]; then
    ok "$k: _rex_status_wants short-circuits always-wrapped commands without scanning flags"
  else
    bad "$k: _rex_status_wants early exit" "$(cat "$RUN/wants.err")"
  fi
done

# Steady-state wrapped commands in bash reuse the PATH-keyed bellwether verification cache without
# calling _rex_status_command_path again.
if bash --noprofile --norc -c "
  . '$ROOT/shell/rex-status.bash'
  PATH='$BW_COUNT_DIR':\"\$PATH\"
  _rex_status_has_bellwether || exit 11
  _rex_status_command_path() { echo LOOKUP_CALLED >&2; return 1; }
  _rex_status_has_bellwether || exit 12
" >"$RUN/bw-fast.out" 2>&1 && [ ! -s "$RUN/bw-fast.out" ]; then
  ok "bash: steady-state _rex_status_has_bellwether skips _rex_status_command_path when PATH is unchanged"
else
  bad "bash: steady-state _rex_status_has_bellwether fast path" "$(cat "$RUN/bw-fast.out")"
fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
