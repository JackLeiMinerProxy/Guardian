#!/usr/bin/env bash
# 合并 Guardian 公开发行包分卷并校验 SHA256。
# 用法：在任意位置执行 bash merge-release.sh（脚本自动定位到自身所在目录）。
set -euo pipefail
cd "$(dirname "$0")"

OUT="Guardian-2.0-release.zip"
EXPECTED="9a8b65a1d3024581ed3701f042396763e85ee42eb88d5c52a1405ac6a3bc2e7f"

if [ -f "$OUT" ]; then
  echo "已存在 $OUT，跳过合并，直接校验。"
else
  cat Guardian-2.0-release.zip.part-* > "$OUT"
  echo "合并完成：$OUT"
fi

echo "$EXPECTED  $OUT" | sha256sum -c -