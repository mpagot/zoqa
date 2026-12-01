#!/usr/bin/env bash
# shellcheck shell=bash
# check_no_make_in_scripts.sh - flag tests/**/*.sh scripts that invoke the
# repository Makefile via `make`.
#
# Scripts must call sibling scripts or external tools directly. The Makefile
# is a convenience facade for humans, CI and agents, not a library for other
# scripts: calling it from a script couples the layers and breaks on hosts
# without make (see docs/BUILDSYSTEM.md). Called by `make lint`.
#
# Excluded (not real invocations):
#   - comment lines
#   - echo/printf lines (help text)
#   - heredoc bodies (usage text printed to the user)
#   - `make -C <path>` (third-party builds keep their own Makefile, e.g. AFL++)
set -euo pipefail

# The script lives in tools/, one level under the project root.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

status=0

# Does $1 invoke `make` as a command? Strips leading environment-variable
# assignments (FOO=bar make ...) and separators (; && || |), then checks the
# first word.
invokes_make() {
	local l="$1"
	while [[ "$l" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]+[[:space:]]+(.*)$ ]]; do
		l="${BASH_REMATCH[1]}"
	done
	while [[ "$l" =~ ^(\&\&|\|\||;|\|)[[:space:]]*(.*)$ ]]; do
		l="${BASH_REMATCH[2]}"
	done
	[[ "$l" =~ ^make([[:space:]]|$) ]]
}

while IFS= read -r file; do
	in_heredoc=0
	heredoc_delim=""
	line_no=0
	while IFS= read -r line || [[ -n "$line" ]]; do
		line_no=$((line_no + 1))
		if [[ $in_heredoc -eq 1 ]]; then
			[[ "$line" == "$heredoc_delim" ]] && in_heredoc=0
			continue
		fi
		trimmed="${line#"${line%%[![:space:]]*}"}"
		[[ -z "$trimmed" ]] && continue
		[[ "$trimmed" == \#* ]] && continue
		[[ "$trimmed" =~ ^(echo|printf)[[:space:]] ]] && continue
		[[ "$line" == *"make -C "* ]] && continue

		# Heredoc opener: <<WORD or <<-WORD (a third '<' means here-string).
		rest="$trimmed"
		while [[ "$rest" == *"<<"* ]]; do
			rest="${rest#*<<}"
			[[ "$rest" == "<"* ]] && continue
			if [[ "$rest" =~ ^-?([A-Za-z_][A-Za-z0-9_]*) ]]; then
				in_heredoc=1
				heredoc_delim="${BASH_REMATCH[1]}"
			fi
			break
		done
		[[ $in_heredoc -eq 1 ]] && continue

		if invokes_make "$trimmed"; then
			echo "FAIL: $file:$line_no: invokes the repository Makefile: $trimmed" >&2
			status=1
		fi
	done < "$file"
done < <(find tests -name '*.sh' -type f | sort)

if [[ $status -eq 0 ]]; then
	echo "OK  no tests/** script invokes the repository Makefile"
fi
exit "$status"
