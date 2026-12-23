#!/bin/bash
# Build in an empty folder. Only the signed app travels with the ZIP.
set -euo pipefail
cd "$(dirname "$0")"
version=$(plutil -extract CFBundleShortVersionString raw -o - Info.plist)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/随听.app"
output="${SUITING_ARCHIVE:-../随听-${version}-AppleSilicon.zip}"
if [[ -e "$output" || -L "$output" ]]; then echo '压缩包已存在，请通过 SUITING_ARCHIVE 指定新位置。' >&2; exit 1; fi
SUITING_SILENT_TEST=0 SUITING_APP="$app" bash build.sh
if [[ -n "$(find "$app" \( -iname Magenta -o -iname worker.py -o -name Models -o -name Runtime -o -iname '*.safetensors' -o -iname '*.gguf' -o -iname '*.pt' -o -iname '*.bin' -o -iname '*.mlxfn' -o -iname '*.tflite' -o -iname '*.model' -o -iname '*.whl' -o -name '*.part' \) -print -quit)" ]]; then
    echo '安装包包含模型或推理环境。' >&2
    exit 1
fi
ditto -c -k --norsrc --keepParent "$app" "$work/release.zip"
ditto -x -k "$work/release.zip" "$work/check"
codesign --verify --strict --verbose=2 "$work/check/随听.app"
diff -rq "$app" "$work/check/随听.app"
cp -n "$work/release.zip" "$output"
echo "$output"
