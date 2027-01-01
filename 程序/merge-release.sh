#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
read -r version size hash pg schema < ../release.txt
out=Guardian-2.0-release.zip
verify(){
  [[ "$(wc -c < "$1" | tr -d ' ')" == "$size" ]] || return 1
  if command -v sha256sum >/dev/null; then
    printf '%s  %s\n' "$hash" "$1" | sha256sum -c -
  else
    printf '%s  %s\n' "$hash" "$1" | shasum -a 256 -c -
  fi
}
if [[ -f "$out" ]] && verify "$out"; then exit 0; fi
tmp=$(mktemp "./.merge-XXXXXXXX")
trap 'rm -f "$tmp"' EXIT
cat "$out".part-{aa,ab,ac,ad,ae} > "$tmp"
verify "$tmp" || { echo "分卷校验失败，已保留原文件" >&2; exit 1; }
mv "$tmp" "$out"
echo "已生成 $out"
