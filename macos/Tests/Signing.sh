#!/bin/bash
# Compare two signed builds without opening either or requesting any TCC grants.
set -euo pipefail
if [[ $# != 2 ]]; then
    echo 'Usage: Tests/Signing.sh old.app new.app' >&2
    exit 2
fi

designated_requirement() {
    /usr/bin/codesign -dr- "$1" 2>&1 | sed -n 's/^designated => //p'
}
build_hash() {
    /usr/bin/codesign -dvvv "$1" 2>&1 | sed -n 's/^CDHash=//p'
}
first=$(designated_requirement "$1")
second=$(designated_requirement "$2")
if [[ "$first" != 'identifier "local.tinyasr.dictation" and certificate leaf = H"'* || "$first" != "$second" ]]; then
    echo "Expected the same local signing certificate and bundle identifier." >&2
    exit 1
fi
hash1=$(build_hash "$1")
hash2=$(build_hash "$2")
if [[ -z "$hash1" || -z "$hash2" || "$hash1" == "$hash2" ]]; then
    echo "Expected different signed builds." >&2
    exit 1
fi
/usr/bin/codesign --verify --strict -R="$first" "$2"
/usr/bin/codesign --verify --strict -R="$second" "$1"
echo "OK • two different builds, same signing identity and compatible requirements"
