#!/bin/sh
# change-kind.sh EVENT REF BASE: does this run need the builds and the tests of
# the packages? Prints "code=false" only for a pull request or a push to main
# whose changes are documentation (docs/, *.md in the repository root), and
# "code=true" for everything else, including anything that cannot be told.
event="$1" ref="$2" base="$3" code=true
case "$ref" in
refs/tags/*) ;;
*)
	case "$event" in
	pull_request|push)
		if [ -n "$base" ] && files="$(git diff --name-only --no-renames "$base" HEAD)" && [ -n "$files" ]; then
			printf '%s\n' "$files" | grep -qvE '^(docs/.*|[^/]*\.md)$' || code=false
		fi ;;
	esac ;;
esac
echo "code=$code"
