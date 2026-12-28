#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
worker="$root/build/blink-cmp-nuspell-mock"
fixture="$root/tests/fixtures"

output="$({
  printf '1\tStrasse\n'
  printf '2\tHau\n'
  printf '3\tHaus\n'
  printf '4\tHuas\n'
  printf '5\tYar\n'
  printf 'P\t%s\n' "$fixture/de_DE.personal.add"
  printf '6\tNus\n'
  printf '7\tMyP\n'
  printf '8\tmyP\n'
  printf '9\tYar\n'
  printf '10\tNus\n'
  printf '11\tHau\n'
} | "$worker" --aff "$fixture/de_DE.aff" --max-completions 5 --max-suggestions 3)"

expect_line() {
  local line="$1"
  grep -Fqx "$line" <<<"$output" || {
    printf 'Missing expected worker response: %s\n\nActual output:\n%s\n' "$line" "$output" >&2
    exit 1
  }
}

expect_line $'READY\t1'
expect_line $'1\tS\tStraße'
expect_line $'1\t.\t'
expect_line $'2\tC\tHaus'
expect_line $'2\tC\tHausboot'
expect_line $'2\tC\tHaustür'
expect_line $'2\t.\t'
expect_line $'3\tC\tHausboot'
expect_line $'3\tC\tHaustür'
expect_line $'3\t.\t'
expect_line $'4\tS\tHaus'
expect_line $'4\t.\t'
expect_line $'5\t.\t'
expect_line $'RELOADED'
expect_line $'6\tP\tNuspellPlugin'
expect_line $'6\t.\t'
expect_line $'7\tP\tMyProject'
expect_line $'7\t.\t'
expect_line $'8\t.\t'
expect_line $'9\t.\t'
expect_line $'10\tP\tNuspellPlugin'
expect_line $'10\t.\t'
expect_line $'11\tC\tHaustür'
expect_line $'11\t.\t'
if grep -Fqx $'11\tC\tHausboot' <<<"$output"; then
  echo 'forbidden personal word leaked into base dictionary completions' >&2
  exit 1
fi

printf 'mock worker protocol tests passed\n'
