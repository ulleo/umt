#!/bin/bash
set -euo pipefail
unset CDPATH
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/version.sh"
TEST_DIR="$(cd "${TMPDIR:-/tmp}" && mktemp -d "$PWD/umt-version.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT

# 避免继承调用方的仓库、索引、签名和钩子配置。
for key in "${!GIT_@}"; do unset "$key"; done
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset UMT_RELEASE_TAG
mkdir "$TEST_DIR/repo"
cd "$TEST_DIR/repo"

expect_version() {
    /bin/bash "$SCRIPT" > "$TEST_DIR/actual"
    diff -u <(printf '%s\n' "$1") "$TEST_DIR/actual"
}

UMT_RELEASE_TAG=umt-v0.4.0-preview.3 expect_version '0.4.0-preview.3 0.4.0 3'
UMT_RELEASE_TAG=umt-v0.0.0-preview.1 expect_version '0.0.0-preview.1 0.0.0 1'
UMT_RELEASE_TAG=umt-v65535.65535.65535-preview.9998 expect_version '65535.65535.65535-preview.9998 65535.65535.65535 9998'
UMT_RELEASE_TAG=umt-v65535.65535.65535 expect_version '65535.65535.65535 65535.65535.65535 9999'

for tag in '' v1.2.3 umt-V1.2.3 umt-v1.2 umt-v1.2.a umt-v1.2.3.4 umt-v1.2.3-rc.1 umt-v1.2.3+build \
    umt-v01.2.3 umt-v1.00.3 umt-v1.2.03 umt-v65536.2.3 umt-v1.65536.3 umt-v1.2.65536 \
    umt-v1.2.3-preview. umt-v1.2.3-preview.0 umt-v1.2.3-preview.01 umt-v1.2.3-preview.9999 \
    umt-v18446744073709551616.2.3 umt-v1.2.3-preview.18446744073709551617 \
    umt-v1.2.3-preview.1e2 $'umt-v1.2.3\n' 'umt-v1.2.3 extra' 'umt-v1.2.3</string>'; do
    if UMT_RELEASE_TAG="$tag" /bin/bash "$SCRIPT" >/dev/null 2>&1; then
        printf '非法发布标签未被拒绝 %q\n' "$tag" >&2
        exit 1
    fi
done

expect_version 'dev 0.0.0 1'
git init --quiet --template=
expect_version 'dev 0.0.0 1'
echo original > source
git add source
git -c user.name=Test -c user.email=test@example.com commit --quiet -m test
git tag umt-v1.2.3
git config core.abbrev 10
sha="$(git rev-parse HEAD)"
expect_version "dev-${sha:0:7} 0.0.0 1"
mkdir unpacked
(cd unpacked && expect_version 'dev 0.0.0 1')

git config status.showUntrackedFiles no
touch untracked
expect_version "dev-${sha:0:7}-dirty 0.0.0 1"
rm untracked
echo modified > source
expect_version "dev-${sha:0:7}-dirty 0.0.0 1"
UMT_RELEASE_TAG=umt-v0.4.0 expect_version '0.4.0 0.4.0 9999'
echo 'Version tests passed'
