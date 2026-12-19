#!/usr/bin/env bash
# Runs the SandWork performance baseline in release mode and keeps a timestamped report.
# Usage: ./scripts/benchmark.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$REPO_ROOT/bench-results"
mkdir -p "$OUT_DIR"

if ! command -v swift >/dev/null 2>&1; then
  echo "error: 未找到 swift，请先安装 Xcode 27 或更高版本。" >&2
  exit 1
fi

SWIFT_VERSION="$(swift --version 2>&1 | head -n 1)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT_FILE="$OUT_DIR/benchmark-$STAMP.txt"

{
  echo "SandWork benchmark"
  echo "date: $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "swift: $SWIFT_VERSION"
  echo
} > "$OUT_FILE"

cd "$REPO_ROOT/Packages/SandWorkKit"
set +e
swift run -c release SandWorkBench 2>&1 | tee -a "$OUT_FILE"
STATUS=${PIPESTATUS[0]}
set -e

echo
echo "报告已保存：$OUT_FILE"
exit "$STATUS"