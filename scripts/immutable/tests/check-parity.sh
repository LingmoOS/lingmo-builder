#!/bin/bash
#
# 校验不可变流水线与默认流水线的 lb config 基础参数没有漂移。
#
# 唯一允许的差异是 --iso-volume（默认 "Lingmo OS 5.x"，
# 不可变 "Lingmo OS 5.x Immutable"）。

set -euo pipefail

DEFAULT_CONFIG="${1:-../auto/config}"
IMMUTABLE_CONFIG="${2:-./auto/config}"

extract_lb_config() {
    local file="$1"
    [ -r "$file" ] || { echo "ERROR: cannot read $file" >&2; return 1; }
    awk '/lb config noauto/{flag=1} flag{print} flag && /"\$@"$/{exit}' "$file" \
        | grep -v 'iso-volume' \
        | sed -e 's/[[:space:]]\+/ /g' -e 's/^ //' -e 's/ $//' \
        | grep -v '^$' \
        | grep -v '^\\$'
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

if ! extract_lb_config "$DEFAULT_CONFIG" >"$tmpdir/default"; then
    exit 1
fi
if ! extract_lb_config "$IMMUTABLE_CONFIG" >"$tmpdir/immutable"; then
    exit 1
fi

if ! diff -u "$tmpdir/default" "$tmpdir/immutable" >"$tmpdir/diff"; then
    echo "ERROR: lb config base arguments drifted between pipelines:" >&2
    echo "  default:   $DEFAULT_CONFIG" >&2
    echo "  immutable: $IMMUTABLE_CONFIG" >&2
    cat "$tmpdir/diff" >&2
    exit 1
fi

echo "OK: lb config base arguments match (ignoring --iso-volume)"
