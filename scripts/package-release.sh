#!/usr/bin/env bash
# Run from a clean native checkout of the release tag, inside nix develop.
set -euo pipefail

tag=${1:?usage: package-release.sh vX.Y.Z}
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
[[ $(git rev-parse HEAD) == "$(git rev-parse "refs/tags/$tag^{commit}")" ]] || exit 1
[[ -z $(git status --porcelain -- . ':(exclude)dist') ]] || { echo 'Release checkout must be clean' >&2; exit 1; }
case $(uname -sm) in
  'Darwin arm64') platform=macos-arm64 ;;
  'Linux x86_64') platform=linux-x86_64 ;;
  *) echo 'Expected native macOS arm64 or Linux x86_64' >&2; exit 1 ;;
esac

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
name=yam-$tag-$platform
mkdir -p "$stage/$name"/{assets,docs,completions} "$stage/smoke"
python3 - "$tag" "$stage/RELEASE_NOTES.md" <<'PY'
from pathlib import Path
import re, sys
version = sys.argv[1][1:]
if not re.search(r'\.version\s*=\s*"' + re.escape(version) + '"', Path('build.zig.zon').read_text()):
    raise SystemExit('Tag does not match build.zig.zon')
lines = Path('CHANGELOG.md').read_text().splitlines()
start = next(i for i, line in enumerate(lines) if line.startswith(f'## [{version}] - '))
end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith('## ')), len(lines))
Path(sys.argv[2]).write_text('\n'.join(lines[start:end]).strip() + '\n')
PY
zig fmt --check build.zig build.zig.zon src
zig build test test-crash --summary all
zig build -Doptimize=ReleaseSafe --prefix "$stage/prefix"
# Keep the original executable for debugging; only ship the stripped copy.
cp "$stage/prefix/bin/yam" "$stage/$name/yam"
case $platform in
  macos-arm64) xcrun strip -x "$stage/$name/yam" ;;
  linux-x86_64) strip --strip-unneeded "$stage/$name/yam" ;;
esac
cp README.md CONTRIBUTING.md ARCHITECTURE.md CHANGELOG.md LICENSE "$stage/$name/"
cp assets/yam-logo.png "$stage/$name/assets/"
cp docs/usage.md "$stage/$name/docs/"
cp completions/yam.bash "$stage/$name/completions/"
COPYFILE_DISABLE=1 tar -C "$stage" -czf "$stage/$name.tar.gz" "$name"
tar -C "$stage/smoke" -xzf "$stage/$name.tar.gz"
bin=$stage/smoke/$name/yam
if [[ $platform == macos-arm64 ]]; then [[ $(lipo -archs "$bin") == arm64 ]]; fi
"$bin" --help >/dev/null
[[ $("$bin" --version) == "yam ${tag#v}" ]]
export XDG_CONFIG_HOME=$stage/config
mkdir -p "$XDG_CONFIG_HOME"
"$bin" config init
"$bin" config list >/dev/null
mkdir -p dist
mv "$stage/$name.tar.gz" "$stage/RELEASE_NOTES.md" dist/
mv "$stage/prefix/bin/yam" "dist/$name.unstripped"
echo "Verified dist/$name.tar.gz from $(git rev-parse HEAD)"
echo "Unstripped executable: dist/$name.unstripped"
