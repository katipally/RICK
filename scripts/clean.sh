#!/bin/zsh
# Removes Rick and everything it created on this Mac, in four tiers: app, build output, caches, data.
# Usage: clean.sh [--dry-run] [--keep-data] [--reset-permissions] [-y]
#   --dry-run            list what would go, with sizes, and remove nothing
#   --keep-data          keep ~/.rick, preferences, keychain items, VMs, crash reports and the start-at-login registration
#   --reset-permissions  also reset Screen Recording, Accessibility, Microphone and every other grant for com.rick.app and com.rick.cli
#   -y                   skip the confirmation
# Never touched: Rick.xcodeproj (tracked in git, scripts regenerate it), Config/Signing.local.xcconfig, and Sparkle's release key in the keychain.
# No -e: one locked or missing item must not stop the sweep.
set -uo pipefail
setopt extendedglob nullglob
cd "${0:A:h:h}"
root=$PWD

dry=0 keep_data=0 reset_permissions=0 yes=0
for arg in "$@"; do
  case $arg in
    --dry-run) dry=1 ;;
    --keep-data) keep_data=1 ;;
    --reset-permissions) reset_permissions=1 ;;
    -y|--yes) yes=1 ;;
    -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) print -u2 "error: unknown option $arg (see --help)"; exit 2 ;;
  esac
done

kb_of() { local files=("$@"); print -rN -- $files | xargs -0 du -ck 2>/dev/null | awk '$2 == "total" { sum += $1 } END { print sum + 0 }' }
human() { awk -v kb=$1 'BEGIN { split("KB MB GB TB", unit); i = 1; while (kb >= 1024 && i < 4) { kb /= 1024; i++ } fmt = i == 1 ? "%d %s" : "%.1f %s"; printf fmt, kb, unit[i] }' }
short() { print -r -- "${1/#$HOME/~}" }

items=()
add() {
  [[ $1 == data && $keep_data == 1 ]] && return
  items+=("$1"$'\t'"$2"$'\t'"$3"$'\t'"$4"$'\t'"$5")
}
matches() { local f; for f in ${~1}; do [[ -e $f || -L $f ]] && return 0; done; return 1 }
# Paths and globs alike: a glob that matches nothing plans nothing.
plan() {
  [[ $1 == data && $keep_data == 1 ]] && return
  local tier=$1 pattern=$2 name=${3:-$2} files=() f
  for f in ${~2}; do [[ -e $f || -L $f ]] && files+=($f); done
  (( $#files )) || return 0
  add $tier glob $pattern $(kb_of $files) "$(short $name)$( (( $#files > 1 )) && print " ($#files items)")"
}
plan_keychain() {
  local tier=$1 label=$2; shift 2
  (( $# )) && add $tier keychain "$*" 0 "keychain: $label"
}

# --- app
for p in /Applications/Rick.app /Applications/Rick.app.new /Applications/Rick.app.old ~/Applications/Rick.app $root/dist/Rick.app; do plan app $p; done
plan app "$HOME/Library/LaunchAgents/com.rick.*.plist"
link=~/.local/bin/rick
[[ -L $link && $(readlink $link) == */Rick.app/Contents/Helpers/rick ]] && plan app $link

# --- build output
for p in $root/build $root/.build-dev $root/Packages/RickKit/.build $root/Packages/RickKit/.swiftpm; do plan build $p; done
plan build "$HOME/Library/Developer/Xcode/DerivedData/Rick-*"
plan build "$HOME/Library/Developer/Xcode/DerivedData/RickKit-*"
plan build "/tmp/rick-*"
[[ ${TMPDIR%/} == /tmp || ${TMPDIR%/} == /private/tmp ]] || plan build "${TMPDIR%/}/rick-*"

# --- caches (FluidAudio holds the speech models Rick downloads; they come back on first use)
for p in ~/Library/Caches/com.rick.app ~/Library/Caches/com.rick.cli ~/Library/HTTPStorages/com.rick.app ~/Library/HTTPStorages/com.rick.app.binarycookies \
            ~/Library/HTTPStorages/com.rick.shell ~/Library/WebKit/com.rick.app "$HOME/Library/Saved Application State/com.rick.app.savedState" \
            "$HOME/Library/Application Support/FluidAudio"; do plan cache $p; done
plan cache "$HOME/Library/Containers/com.rick.*"
plan cache "$HOME/Library/Group Containers/*com.rick.*"
plan cache "$HOME/Library/Preferences/com.rick.tests.*.plist"

# --- data
rick_home=${RICK_HOME:-$HOME/.rick}
rick_home=${rick_home/#\~/$HOME}
rick_home=${rick_home:A}
if [[ -d $rick_home ]]; then
  # The same refusals as the app's own data wipe: a RICK_HOME pointed at the wrong folder deletes nothing.
  parts=(${(s:/:)rick_home})
  if (( $#parts < 2 )) || [[ $rick_home == $HOME || $HOME == $rick_home/* || ! ( -f $rick_home/settings.json || -f $rick_home/data/rick.sqlite ) ]]; then
    print -u2 "warning: $(short $rick_home) does not look like Rick's data folder, so it is left alone."
  else plan data $rick_home
  fi
fi
plan data "$HOME/Library/Application Support/Rick"
plan data ~/Library/Logs/com.rick.app
plan data ~/Library/Logs/Rick
plan data "$HOME/Library/Logs/DiagnosticReports/[Rr]ick[-_.]*"
plan data "$HOME/Library/Logs/DiagnosticReports/Retired/[Rr]ick[-_.]*"
for domain in com.rick.app com.rick.cli; do
  [[ -f ~/Library/Preferences/$domain.plist ]] && add data defaults $domain $(kb_of ~/Library/Preferences/$domain.plist) "preferences: $domain"
done
plan data "$HOME/Library/Preferences/com.rick.*.plist~*/com.rick.(tests.*|app.plist|cli.plist)" "$HOME/Library/Preferences/other com.rick.* domains"

services=(${(f)"$(security dump-keychain </dev/null 2>/dev/null | sed -nE 's/^ *"svce"<blob>="(com\.rick\.[^"]*)".*/\1/p' | sort -u)"})
test_services=(${(M)services:#com.rick.tests.*})
own_services=(${services:#com.rick.tests.*})
plan_keychain cache "${#test_services} test items" $test_services
plan_keychain data "${(j:, :)own_services}" $own_services

# Only VMs Rick made, by its own name prefixes. Other lume VMs and images are never touched.
if (( $+commands[lume] )); then
  for vm in ${(f)"$(lume ls 2>/dev/null | awk 'NR > 1 && $1 ~ /^rick-(vm|kept|golden)-/ { print $1 }')"}; do
    [[ -d ~/.lume/$vm ]] && size=$(kb_of ~/.lume/$vm) || size=0
    add data vm $vm $size "lume VM: $vm"
  done
fi

typeset -A tier_kb tier_count
total_kb=0
for entry in $items; do
  field=("${(@ps:\t:)entry}")
  (( tier_kb[$field[1]] += $field[4], tier_count[$field[1]] += 1, total_kb += $field[4] ))
done

tiers=(app build cache data)
print "Rick cleanup plan$( (( dry )) && print ' (dry run, nothing is removed)')"
for tier in $tiers; do
  [[ $tier == data && $keep_data == 1 ]] && { print '  data    kept (--keep-data)'; continue }
  printf '  %-6s %9s  %s item(s)\n' $tier "$(human ${tier_kb[$tier]:-0})" ${tier_count[$tier]:-0}
done
printf '  %-6s %9s\n' total "$(human $total_kb)"

if (( dry )); then
  print
  for entry in $items; do
    field=("${(@ps:\t:)entry}")
    printf '  %-6s %9s  %s\n' $field[1] "$(human $field[4])" $field[5]
  done
  print
  ./scripts/stop-rick.sh --dry-run
  (( keep_data )) || print 'Would turn off start at login first if Rick is running.'
  (( reset_permissions )) && print 'Would reset all privacy grants for com.rick.app and com.rick.cli.'
  exit 0
fi

(( ${#items} )) || { print 'Nothing to remove.'; (( reset_permissions )) || exit 0 }

if (( ! yes )); then
  [[ -t 0 ]] || { print -u2 'error: not a terminal, pass -y to confirm.'; exit 1 }
  (( keep_data )) || print '\nThe data tier is everything Rick remembers: chats, memories, screen history, meeting audio, API keys. It cannot be recovered.'
  (( reset_permissions )) && print 'Privacy grants for Rick will be reset, so macOS asks again.'
  read -r "answer?Remove all of this? [y/N] "
  [[ $answer == [yY]* ]] || { print 'Cancelled.'; exit 1 }
fi

if (( ! keep_data )) && pgrep -f '/Rick\.app/Contents/MacOS/Rick( |$)' >/dev/null; then
  helper=(/Applications/Rick.app ~/Applications/Rick.app $root/dist/Rick.app $root/.build-dev/DerivedData/Build/Products/Debug/Rick.app)
  helper=(${^helper}/Contents/Helpers/rick(N*))
  if (( $#helper )); then
    # Must run before the quit: the engine owns the login item registration.
    "$helper[1]" app login off >/dev/null 2>&1 &
    job=$!
    for (( i = 0; i < 40; i++ )); do kill -0 $job 2>/dev/null || break; sleep 0.25; done
    kill $job 2>/dev/null
  fi
fi
./scripts/stop-rick.sh

removed=0 freed_kb=0 failed=()
for entry in $items; do
  field=("${(@ps:\t:)entry}")
  kind=$field[2] arg=$field[3] ok=0
  case $kind in
    glob)
      files=(${~arg})
      (( $#files )) && print -rN -- $files | xargs -0 rm -rf -- 2>/dev/null
      matches "$arg" || ok=1 ;;
    defaults)
      defaults delete $arg >/dev/null 2>&1
      rm -f ~/Library/Preferences/$arg.plist
      [[ -e ~/Library/Preferences/$arg.plist ]] || ok=1 ;;
    keychain)
      ok=1
      for service in ${=arg}; do
        for (( i = 0; i < 50; i++ )); do security delete-generic-password -s $service >/dev/null 2>&1 || break; done
        security find-generic-password -s $service >/dev/null 2>&1 && ok=0
      done ;;
    vm)
      lume stop $arg >/dev/null 2>&1
      lume delete $arg --force >/dev/null 2>&1
      lume ls 2>/dev/null | awk -v vm=$arg '$1 == vm { found = 1 } END { exit found }' && ok=1 ;;
  esac
  if (( ok )); then (( removed++, freed_kb += field[4] )); else failed+=($field[5]); fi
done
rmdir $root/dist 2>/dev/null

if (( reset_permissions )); then
  for id in com.rick.app com.rick.cli; do tccutil reset All $id >/dev/null 2>&1 && print "Reset privacy grants for $id." || failed+=("tccutil reset $id"); done
fi

print "\nRemoved $removed of ${#items} item(s), freed $(human $freed_kb)."
if (( ${#failed} )); then
  print -u2 "Could not remove (a protected folder may need Full Disk Access for your terminal):"
  for item in $failed; do print -u2 "  $item"; done
fi
(( keep_data )) && print 'Kept your data, preferences, keychain items and privacy grants.'
(( ! reset_permissions && ! keep_data )) && print 'Privacy grants (Screen Recording, Accessibility, ...) were not reset. Use --reset-permissions for that.'
grep -qs '^# rick cli' ~/.zprofile "${ZDOTDIR:-$HOME}/.zprofile" && print 'Left alone: the "# rick cli" PATH block in your .zprofile.'
exit $(( ${#failed} > 0 ))
