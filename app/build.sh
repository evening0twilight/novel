#!/bin/sh
set -eu
source_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_dir=$(dirname "$source_dir")
bundle="$project_dir/书稿协作.app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
MACOSX_DEPLOYMENT_TARGET=14.0 swiftc -parse-as-library -O "$source_dir/ManuscriptDesk.swift" "$source_dir/ReviewStudio.swift" -o "$bundle/MacOS/ManuscriptDesk"
cp "$source_dir/desk.py" "$source_dir/providers.py" "$source_dir/harness-key.yml" "$bundle/Resources/"
cp "$source_dir/Info.plist" "$bundle/Info.plist"
codesign --force --sign - "$project_dir/书稿协作.app"
