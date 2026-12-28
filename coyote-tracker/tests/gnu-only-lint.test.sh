#!/bin/bash
# Lint: no GNU-only (or bash 4+) constructs in the shipped scripts (COY-786 / COY-T906).
#
# `date -d` broke every worklog filed from a Mac for four months (COY-593), and
# `head -n -1` in away.sh outlived the cleanup that followed. The macOS job catches
# what the tests execute; this catches the known offenders on every line, tested or not.
#
# A line is exempt when it carries its own BSD fallback (`stat -c … || stat -f …`)
# or an explicit marker saying why it is safe:   # gnu-ok: <reason>
# Whole-line comments are ignored.
#
# Run: bash coyote-tracker/tests/gnu-only-lint.test.sh
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

pass=0; fail=0
ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; fail=$((fail+1)); }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }

# lint <file>... — print "file:line: [rule] text" per violation.
# awk only: the linter must itself run on both userlands.
lint() {
  awk '
    function hit(rule) { printf "%s:%d: [%s] %s\n", FILENAME, FNR, rule, $0 }
    /^[[:space:]]*#/ { next }
    /#[[:space:]]*gnu-ok:[[:space:]]*[^[:space:]]/ { next }
    {
      line = " " $0
      cmd = "[^[:alnum:]_.-]"          # what may precede a command name
      arg = "[^|;&)]*[[:space:]]"      # same command, up to an argument
      if (line ~ (cmd "date" arg "(-[[:alpha:]]*d|--date)"))              hit("date -d")
      if (line ~ (cmd "readlink" arg "(-[[:alpha:]]*f|--canonicalize)"))  hit("readlink -f")
      if (line ~ (cmd "stat" arg "(-[[:alpha:]]*c|--format|--printf)") &&
          line !~ (cmd "stat" arg "-f"))                                 hit("stat -c")
      if (line ~ (cmd "[ef]?grep" arg "(-[[:alpha:]]*P|--perl-regexp)"))  hit("grep -P")
      if (line ~ (cmd "sed" arg "(-[nErs]*i([[:space:]]|$)|--in-place)")) hit("sed -i without a suffix")
      if (line ~ (cmd "head" arg "(-[nc][[:space:]]*-[0-9]|--(lines|bytes)=-)")) hit("head -n -N")
      if (line ~ (cmd "touch" arg "(-[[:alpha:]]*d|--date)"))             hit("touch -d")
      if (line ~ (cmd "find" arg "-printf"))                              hit("find -printf")
      if (line ~ (cmd "(mapfile|readarray)[[:space:]]") ||
          line ~ (cmd "(declare|local|typeset)[[:space:]]+-[[:alpha:]]*A") ||
          line ~ /[$][{][[:alnum:]_]+(\[[^]]*\])?(,|\^)/)                 hit("bash 4+ (macOS ships 3.2)")
    }' "$@"
}

FIX=$(mktemp -d)
trap 'rm -rf "$FIX"' EXIT

echo "The linter flags each construct"
flags() {   # flags <rule> <line>
  local got
  printf '%s\n' "$2" > "$FIX/f.sh"
  got=$(lint "$FIX/f.sh")
  case "$got" in
    *"[$1]"*) ok  "flags: $2" ;;
    *)        bad "flags: $2" "[$1]" "${got:-(nothing)}" ;;
  esac
}
flags "date -d"                   'x=$(date -d "@$e" +%H:%M:%S)'
flags "date -d"                   'date -u -d @0'
flags "date -d"                   'date --date=yesterday'
flags "readlink -f"               'd=$(readlink -f "$0")'
flags "stat -c"                   'm=$(stat -c %Y "$f")'
flags "grep -P"                   "echo x | grep -oP 'a\\Kb'"
flags "sed -i without a suffix"   "sed -i 's/a/b/' f"
flags "sed -i without a suffix"   "sed -E -i '' 's/a/b/' f"
flags "head -n -N"                'head -n -1 "$LOG"'
flags "head -n -N"                'head -c -5 "$LOG"'
flags "touch -d"                  "touch -d '3 days ago' f"
flags "find -printf"              "find . -name x -printf '%p'"
flags "bash 4+ (macOS ships 3.2)" 'mapfile -t a < f'
flags "bash 4+ (macOS ships 3.2)" 'declare -A seen'
flags "bash 4+ (macOS ships 3.2)" 'echo "${name,,}"'

echo "The linter leaves portable lines alone"
passes() {
  printf '%s\n' "$1" > "$FIX/f.sh"
  is "passes: $1" "" "$(lint "$FIX/f.sh")"
}
passes 'stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"'
passes 'x=$(date -d @0)  # gnu-ok: only reached on Linux'
passes '  # `date -d` is GNU-only'
passes 'now=$(date +%s); [ -d "$x" ]'
passes 'date +%s && mkdir -p a-d'
passes "sed -i.bak 's/a/b/' f"
passes "sed -n -E 's/a/b/p' f"
passes 'head -n1 f | grep -c x'
passes 'head -1 "$f"'
passes 'readlink /proc/self/ns/pid'
passes 'echo "${name//,/ } ${x%%,*}"'

# A marker needs a reason: a bare one is a mute button, not an explanation.
printf 'date -d @0 # gnu-ok:\n' > "$FIX/f.sh"
is "a marker with no reason does not exempt the line" "1" "$(lint "$FIX/f.sh" | grep -c 'date -d')"

echo "The shipped scripts are clean"
shipped=$(ls "$PLUGIN_ROOT"/bin/*.sh "$PLUGIN_ROOT"/templates/*.sh.template | wc -l | tr -d ' ')
[ "$shipped" -gt 10 ] && ok "found the shipped scripts ($shipped)" || bad "found the shipped scripts" ">10" "$shipped"
is "no GNU-only construct in bin/ or templates/" "" \
   "$(lint "$PLUGIN_ROOT"/bin/*.sh "$PLUGIN_ROOT"/templates/*.sh.template)"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
