#!/usr/bin/env bash
# Install the standalone `rex` CLI binary (no services, no server) for CI.
#
#   tests/ci/install-rex.sh [DEST_DIR]
#
# Reads the release manifest at https://blob.superlogical.com/api/releases/rex/<channel>,
# picks the archive for this OS/arch, checks its SHA-256, and puts `rex` in DEST_DIR
# (default: $RUNNER_TEMP/rex-bin or ~/.local/bin). On GitHub Actions it also adds DEST_DIR
# to GITHUB_PATH. Set REX_CHANNEL=stable|preview|snapshot (default: stable).
# On Alpine set REX_LIBC=musl. Other Linux jobs use the default glibc builds.
set -euo pipefail

channel="${REX_CHANNEL:-stable}"
dest="${1:-${RUNNER_TEMP:+$RUNNER_TEMP/rex-bin}}"
dest="${dest:-$HOME/.local/bin}"

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) echo "install-rex: unsupported OS $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=amd64 ;;
  arm64 | aarch64) arch=arm64 ;;
  *) echo "install-rex: unsupported arch $(uname -m)" >&2; exit 1 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl -fsSL --retry 3 "https://blob.superlogical.com/api/releases/rex/${channel}" -o "$work/manifest.json"

# Prints: version<TAB>filename<TAB>sha256<TAB>url
read -r version filename sha url < <(python3 - "$work/manifest.json" "$os" "$arch" "${REX_LIBC:-glibc}" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
os_, arch, libc = sys.argv[2:]
arts = [a for a in m["artifacts"] if a.get("os") == os_ and a.get("arch") == arch]
if os_ == "linux":
    # The release manifest omits libc on the default glibc builds.
    arts = [a for a in arts if a.get("libc", "glibc") == libc]
arts = [a for a in arts if a["filename"].endswith((".tar.gz", ".zip"))]
arts.sort(key=lambda a: 0 if a["filename"].endswith(".tar.gz") else 1)
if not arts:
    target = f"{os_}/{arch}" + (f"/{libc}" if os_ == "linux" else "")
    sys.exit(f"install-rex: no {target} archive in channel manifest")
a = arts[0]
print(m["version"], a["filename"], a["sha256"], a["downloadUrl"], sep="\t")
PY
)

echo "install-rex: rex ${version} (${channel}) ${filename}"
curl -fsSL --retry 3 "$url" -o "$work/$filename"

if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "$work/$filename" | awk '{print $1}')"
else
  actual="$(shasum -a 256 "$work/$filename" | awk '{print $1}')"
fi
if [ "$actual" != "$sha" ]; then
  echo "install-rex: checksum mismatch for $filename: expected $sha, got $actual" >&2
  exit 1
fi

mkdir -p "$work/x"
case "$filename" in
  *.tar.gz) tar -xzf "$work/$filename" -C "$work/x" ;;
  *.zip) unzip -q "$work/$filename" -d "$work/x" ;;
esac

bin="$(find "$work/x" -type f -name rex | head -n 1)"
if [ -z "$bin" ]; then
  echo "install-rex: no rex binary in $filename" >&2
  exit 1
fi
mkdir -p "$dest"
install -m 0755 "$bin" "$dest/rex"
echo "install-rex: installed $dest/rex"

if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$dest" >> "$GITHUB_PATH"
fi
