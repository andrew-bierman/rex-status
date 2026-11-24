#!/usr/bin/env bash
# Re-captures tests/fixtures/*.raw from the REAL tools, in a pseudo-terminal via script(1).
# Needs network (npm registry) for the npm/pnpm/bun/npx captures. Scratch lives under
# ~/.cache/rex-status, never /tmp. Run it through mise so the pinned tools are on PATH:
#
#   mise exec -- tests/capture-fixtures.sh
#
# Not part of `mise run test`: it needs the network and its output (ids, timings) is not
# stable, so the captured files are committed instead and treated as read-only fixtures.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
export TMPDIR=${TMPDIR:-$HOME/.cache/rex-status/tmp}
W=$HOME/.cache/rex-status/capture/work
FX=$HERE/fixtures
rm -rf "$W"; mkdir -p "$W/out" "$TMPDIR"
cd "$W" || exit 1

# ONLY="bun-install pnpm-install" re-captures just those; the rest of tests/fixtures is left alone.
cap() { # NAME COMMAND...   (stdin from the shell snippet in $STDIN_FEED, if set, else /dev/null)
  local name=$1; shift
  if [ -n "${ONLY:-}" ] && [[ " $ONLY " != *" $name "* ]]; then return 0; fi
  if [ -n "${STDIN_FEED:-}" ]; then
    (eval "$STDIN_FEED") 2>/dev/null | script -qefc "stty cols 100 rows 30; $*" "$W/out/$name.raw" >/dev/null 2>&1
  else
    script -qefc "stty cols 100 rows 30; $*" "$W/out/$name.raw" </dev/null >/dev/null 2>&1
  fi
  echo "captured $name"
}

mkdir -p py && cat > py/test_slow.py <<'PY'
import time, pytest
@pytest.mark.parametrize("n", range(12))
def test_item(n):
    time.sleep(0.25)
PY
cat > py/test_fail.py <<'PY'
def test_boom():
    assert False
PY
(cd py && cap pytest-v "pytest -v -p no:cacheprovider test_slow.py")
(cd py && cap pytest-count "pytest -v -o console_output_style=count -p no:cacheprovider test_slow.py")
(cd py && STDIN_FEED='sleep 2; echo c; sleep 1'; cap pytest-pdb "pytest --pdb -p no:cacheprovider test_fail.py")

mkdir -p cm && (cd cm
  cat > CMakeLists.txt <<'CM'
cmake_minimum_required(VERSION 3.10)
project(demo C)
add_executable(a a.c)
add_executable(b b.c)
add_executable(c c.c)
add_executable(d d.c)
CM
  for f in a b c d; do echo "int main(void){return 0;}" > $f.c; done
  cmake -S . -B build >/dev/null 2>&1
  cap make-cmake "make -C build")

mkdir -p tf && (cd tf
  cat > main.tf <<'TF'
resource "terraform_data" "a" { input = "a" }
resource "terraform_data" "b" { input = terraform_data.a.output }
resource "terraform_data" "c" { input = terraform_data.b.output }
TF
  terraform init -no-color >/dev/null 2>&1
  STDIN_FEED='sleep 2; echo yes; sleep 3'; cap terraform-apply "terraform apply")

git init -q --bare remote.git
mkdir -p wc && (cd wc
  git init -q -b main
  git config user.email t@example.invalid; git config user.name t
  for i in $(seq 1 40); do head -c 4000 /dev/urandom | base64 > f$i.txt; done
  git add . && git commit -qm init && git remote add origin ../remote.git
  cap git-push "git push --progress origin main")

mkdir -p np && (cd np
  cat > package.json <<'J'
{"name":"demo","version":"1.0.0","dependencies":{"left-pad":"1.3.0","is-odd":"3.0.1"}}
J
  cap npm-install "npm install --no-audit --no-fund"
  STDIN_FEED='sleep 3; echo y; sleep 3'; cap npx-prompt "npm_config_cache=$W/npm-cache npx cowsay hello")
mkdir -p pn && (cd pn && cp ../np/package.json . && cap pnpm-install "pnpm install")
mkdir -p bn && (cd bn && cp ../np/package.json . && cap bun-install "BUN_INSTALL_CACHE_DIR=$W/bun-cache bun install")

# Clean: drop script(1)'s header/footer and personal paths; split the terraform capture at the prompt.
python3 -I - "$W/out" "$FX" <<'PY'
import os, re, sys
src, dst = sys.argv[1:3]
home = os.path.expanduser("~").encode()
for name in sorted(os.listdir(src)):
    data = open(os.path.join(src, name), "rb").read()
    lines = data.split(b"\n")
    assert lines[0].startswith(b"Script started"), name
    lines = lines[1:]
    while lines and (lines[-1] == b"" or lines[-1].startswith(b"Script done")):
        lines.pop()
    data = b"\n".join(lines) + b"\n"
    data = data.replace(home, b"/home/user")
    data = re.sub(rb"/home/user/\.cache/rex-status/capture/work", b"/work", data)
    # prompts: cut the capture where the user's answer starts, so the first file ends on the
    # unfinished prompt line (what bellwether sees while the tool waits) and the second holds the rest.
    for src_name, marker, answer, a, b in [
        ("terraform-apply.raw", b"Enter a value:", b"yes", "terraform-apply-1-prompt.raw", "terraform-apply-2-approved.raw"),
        ("pytest-pdb.raw", b"(Pdb) ", b"c\r", "pytest-pdb-1-prompt.raw", "pytest-pdb-2-continued.raw"),
        ("npx-prompt.raw", b"Ok to proceed? (y) ", b"\x1b[20Gy", "npx-prompt-1-prompt.raw", "npx-prompt-2-answered.raw"),
    ]:
        if name == src_name:
            i = data.index(marker) + (len(marker) if marker.endswith(b" ") else 0)
            j = data.index(answer, i)
            open(os.path.join(dst, a), "wb").write(data[:j])
            open(os.path.join(dst, b), "wb").write(data[j:])
            break
    else:
        open(os.path.join(dst, name), "wb").write(data)
    continue
PY
ls -la "$FX"
