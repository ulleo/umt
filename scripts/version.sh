#!/bin/bash
set -euo pipefail
export LC_ALL=C

# Run at the project root. Print display version, macOS short version and build number.
if [[ ${UMT_RELEASE_TAG+x} ]]; then
    part='(0|[1-9][0-9]{0,4})'
    pattern="^umt-v$part\.$part\.$part(-preview\.([1-9][0-9]{0,3}))?$"
    if [[ ! $UMT_RELEASE_TAG =~ $pattern ]] ||
       (( BASH_REMATCH[1] > 65535 || BASH_REMATCH[2] > 65535 || BASH_REMATCH[3] > 65535 ||
          ${BASH_REMATCH[5]:-0} > 9998 )); then
        echo '无效的 UMT_RELEASE_TAG。应为 umt-vX.Y.Z 或 umt-vX.Y.Z-preview.N，版本各段为 0..65535，N 为 1..9998，不能有前导零。' >&2
        exit 1
    fi
    version="${UMT_RELEASE_TAG#umt-v}"
    printf '%s %s %s\n' "$version" "${version%%-*}" "${BASH_REMATCH[5]:-9999}"
    exit 0
fi

# A source archive unpacked inside another repository must not inherit its commit.
version=dev
if [[ -e .git ]] && sha="$(git rev-parse --verify HEAD 2>/dev/null)" &&
   changes="$(git --no-optional-locks status --porcelain --untracked-files=normal 2>/dev/null)"; then
    version="dev-${sha:0:7}"
    if [[ -n $changes ]]; then version+="-dirty"; fi
fi
printf '%s 0.0.0 1\n' "$version"
