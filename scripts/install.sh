#!/bin/sh
set -eu

fail() {
    printf 'yam installer: %s\n' "$*" >&2
    exit 1
}

github() {
    curl --proto '=https' --proto-redir '=https' -fsSL "$@"
}

main() {
    case "$(uname -s):$(uname -m)" in
        Darwin:arm64) platform=macos-arm64 ;;
        Linux:x86_64) platform=linux-x86_64 ;;
        *) fail "no release for $(uname -sm); see CONTRIBUTING.md to build from source" ;;
    esac
    command -v curl >/dev/null 2>&1 || fail 'curl is required'
    releases=https://github.com/cmpadden/yam/releases

    # Resolve the tag once so the URL and archive member refer to the same release.
    latest=$(github -o /dev/null -w '%{url_effective}' "$releases/latest") || fail 'could not find the latest release'
    tag=${latest#"$releases/tag/"}
    case "$tag" in
        *[!A-Za-z0-9.+-]*) fail 'unexpected latest release URL' ;;
        v[0-9]*) ;;
        *) fail 'unexpected latest release tag' ;;
    esac
    archive=yam-$tag-$platform

    install_dir=${YAM_INSTALL_DIR:-${HOME:?set HOME or YAM_INSTALL_DIR}/.local/bin}
    case "$install_dir" in
        /*) ;;
        *) install_dir=$PWD/$install_dir ;;
    esac
    mkdir -p "$install_dir"
    [ ! -d "$install_dir/yam" ] || fail "$install_dir/yam is a directory"

    # Stage on the destination filesystem so a failed download or extraction
    # leaves an existing install intact, and replacement is a single rename.
    work=$(mktemp -d "$install_dir/.yam-install.XXXXXXXX")
    trap 'rm -rf "$work"' 0
    trap 'exit 1' HUP INT TERM

    github -o "$work/archive.tar.gz" "$releases/download/$tag/$archive.tar.gz" || fail 'could not download the release archive'
    # Extract only the binary, not the other paths in the archive.
    tar -xOzf "$work/archive.tar.gz" "$archive/yam" > "$work/yam" || fail 'could not extract the release binary'
    [ -s "$work/yam" ] || fail 'release binary is empty'
    chmod 755 "$work/yam"
    mv -f "$work/yam" "$install_dir/yam"
    printf 'Installed yam %s to %s/yam\n' "${tag#v}" "$install_dir"
}

main
