#!/bin/sh
set -eu

cli="$1"
resources="$2"
scratch="$3"
generator_source="$4"

mkdir -p "$scratch"
work=$(mktemp -d "$scratch/docs.XXXXXX")
trap 'rm -rf "$work"' EXIT

"$cli" reference > "$work/cli.md"
"$cli" --experimental-dump-help > "$work/shisa.json"
swift run --disable-sandbox --package-path "$generator_source" --scratch-path "$scratch/generator" \
    generate-manual "$cli" --output-directory "$work"
mandoc -T lint -W error "$work/shisa.1"

mkdir -p "$resources"
install -m 644 "$work/cli.md" "$work/shisa.json" "$work/shisa.1" "$resources"
