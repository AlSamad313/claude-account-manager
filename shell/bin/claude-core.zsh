# Shared launch rules for claude and claude-as (design flow 1). Sourced, not run.
# Reads two plain-text files and never parses JSON.

root="$HOME/.claude-profiles"
bin_dir="$root/bin"
names_file="$root/names"
default_file="$root/default"

# Fields of the chosen profile, filled in by find_by_*.
p_cmd="" p_id="" p_disp="" p_dir=""

find_by() {  # $1 = column name (cmd or id), $2 = value
  local cmd id disp color dir
  [[ -r "$names_file" ]] || return 1
  while IFS=$'\t' read -r cmd id disp color dir; do
    if { [[ $1 == cmd && $cmd == "$2" ]] || [[ $1 == id && $id == "$2" ]] }; then
      p_cmd=$cmd p_id=$id p_disp=$disp p_dir=$dir
      return 0
    fi
  done < "$names_file"
  return 1
}

list_names() {
  local cmd rest
  [[ -r "$names_file" ]] || return 0
  while IFS=$'\t' read -r cmd rest; do print -ru2 -- "  $cmd"; done < "$names_file"
}

real_binary() {
  local d want=${bin_dir:A}
  for d in $path; do
    [[ -n $d && ${d:A} != $want && -x $d/claude && ! -d $d/claude ]] || continue
    print -r -- "$d/claude"
    return 0
  done
  return 1
}

resume_id() {  # prints the session ID in the arguments, if there is one
  local i=1 n=$# a
  while (( i <= n )); do
    a=${@[i]}
    case $a in
      --resume=*) print -r -- "${a#--resume=}"; return ;;
      --resume|-r) (( i < n )) && print -r -- "${@[i+1]}"; return ;;
    esac
    (( i++ ))
  done
}

folder_of() {  # $1 = configDir field
  [[ $1 == - ]] && print -r -- "$HOME/.claude" || print -r -- "$1"
}

check_owner() {  # refuses a session that belongs to another profile
  local sid=$1 own hits cmd id disp color dir
  [[ $sid =~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' ]] || return 0
  own=$(folder_of "$p_dir")
  hits=("$own"/projects/*/"$sid".jsonl(N))
  (( $#hits )) && return 0
  while IFS=$'\t' read -r cmd id disp color dir; do
    [[ $id == "$p_id" ]] && continue
    hits=("$(folder_of "$dir")"/projects/*/"$sid".jsonl(N))
    if (( $#hits )); then
      print -ru2 -- "Session $sid belongs to profile $disp."
      print -ru2 -- "Use: claude-as $cmd --resume $sid"
      exit 1
    fi
  done < "$names_file"
}

warn_login_vars() {
  local v
  for v in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN; do
    [[ -n ${(P)v-} ]] && print -ru2 -- "$v is set. Claude Code will report it instead of this profile's login."
  done
  return 0
}

log_launch() {  # $1 = label, $2 = folder. A logging failure never blocks a launch.
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ)	$1	${PWD//$'\t'/ }	$2"
  { print -r -- "${line//$'\n'/ }" >> "$root/logs/launch.log"; } 2>/dev/null || true
}

json_text() {  # $1 = text. Prints it as the inside of a JSON string.
  local c=${1//[[:cntrl:]]/}
  c=${c//\\/\\\\}
  print -rn -- "${c//\"/\\\"}"
}

# Writes a small private file in the app's own folder. A failure never blocks a launch.
write_private() {  # $1 = file, $2 = content
  local mask=$(umask)
  umask 077
  { mkdir -p "${1:h}" && print -r -- "$2" > "$1.tmp" && mv -f "$1.tmp" "$1"; } 2>/dev/null || true
  umask $mask
  return 0
}

is_tracked() { [[ ( -t 0 && -t 1 ) || -n ${CPM_RECORD_WITHOUT_TTY-} ]] }

this_tty() {
  local t
  t=$(tty 2>/dev/null) || t=""
  [[ $t == /dev/* ]] && print -r -- "$t"
  return 0
}

# Lets the app match this terminal to its chat exactly: which process, account, chat, folder and
# terminal. Only for a chat in a terminal.
record_live() {  # $1 = chat ID, or empty when Claude Code will choose one. $2 = the process, if not this one.
  is_tracked || return 0
  local pid=${2:-$$}
  write_private "$root/run/live/$pid.json" \
    "{\"pid\":$pid,\"profileId\":\"$p_id\",\"sessionId\":\"$1\",\"cwd\":\"$(json_text "$PWD")\",\"tty\":\"$(this_tty)\",\"started\":$(date +%s)}"
}

# The ledger: one hidden file per chat started in a terminal, kept after it ends. It says how the
# chat ended, so the app can reopen one that crashed or was cut off by a restart.
ledger_file="" ledger_head=""
ledger_start() {  # $1 = chat ID or empty
  ledger_file="$root/run/ledger/$(date +%s)-$$.json"
  ledger_head="\"pid\":$$,\"profileId\":\"$p_id\",\"sessionId\":\"$1\",\"cwd\":\"$(json_text "$PWD")\",\"tty\":\"$(this_tty)\",\"started\":$(date +%s)"
  write_private "$ledger_file" "{$ledger_head,\"state\":\"running\"}"
}
ledger_end() {  # $1 = exit code
  write_private "$ledger_file" "{$ledger_head,\"state\":\"ended\",\"exitCode\":$1,\"hangup\":${got_hup:-0},\"terminated\":${got_term:-0},\"ended\":$(date +%s)}"
}

# Subcommands are not chats, so they are not kept in the ledger.
is_subcommand() {
  case ${1-} in
    auth|login|logout|mcp|config|update|upgrade|doctor|install|setup-token|plugin|plugins|migrate-installer|help|-v|--version|-h|--help|-p|--print) return 0 ;;
  esac
  return 1
}

# Runs Claude Code as a child instead of replacing this shell, so its end is written down. The
# child records itself as the live process, so stopping it from the app signals Claude Code itself.
run_tracked() {  # $1 = chat ID or empty, then the arguments
  local sid=$1 real code
  shift
  real=$(real_binary) || { print -ru2 -- "claude-profiles: cannot find the real claude binary on PATH."; exit 1 }
  zmodload zsh/system 2>/dev/null || { record_live "$sid"; exec "$real" "$@" }
  ledger_start "$sid"
  got_hup=0 got_term=0
  trap 'got_hup=1' HUP
  trap 'got_term=1' TERM
  trap 'true' INT
  ( trap - HUP TERM INT; record_live "$sid" $sysparams[pid]; exec "$real" "$@" )
  code=$?
  ledger_end $code
  exit $code
}

run_real() {
  local real
  real=$(real_binary) || { print -ru2 -- "claude-profiles: cannot find the real claude binary on PATH."; exit 1 }
  exec "$real" "$@"
}

launch() {
  local sid
  sid=$(resume_id "$@")
  [[ -n $sid ]] && check_owner "$sid"
  warn_login_vars
  if [[ $p_dir == - ]]; then
    unset CLAUDE_CONFIG_DIR
  else
    export CLAUDE_CONFIG_DIR=$p_dir
  fi
  export CLAUDE_PROFILE_ID=$p_id
  export CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1
  if [[ -t 1 ]]; then
    printf '\033]0;%s\007' "$p_disp" > /dev/tty 2>/dev/null
  fi
  log_launch "$p_id" "$(folder_of "$p_dir")"
  # A new chat with no arguments gets an ID chosen here, so the record above is exact. Any other
  # arguments are passed on untouched, because an added option could break a subcommand.
  local new=""
  (( $# == 0 )) && new=$(uuidgen 2>/dev/null | tr 'A-Z' 'a-z')
  [[ -n $new ]] && set -- --session-id "$new"
  if is_tracked && ! is_subcommand "${1-}"; then
    run_tracked "${new:-$sid}" "$@"
  fi
  record_live "${new:-$sid}"
  run_real "$@"
}

main_claude() {
  # A value outside our folder was set on purpose. A value inside may be stale.
  if [[ -n ${CLAUDE_CONFIG_DIR-} && ${CLAUDE_CONFIG_DIR:A} != ${root:A}/* ]]; then
    print -ru2 -- "CLAUDE_CONFIG_DIR is set to $CLAUDE_CONFIG_DIR, so this session ignores your default profile."
    export CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1
    log_launch override "$CLAUDE_CONFIG_DIR"
    run_real "$@"
  fi
  if [[ -n ${CLAUDE_PROFILE_ID-} ]] && find_by id "$CLAUDE_PROFILE_ID"; then
    launch "$@"
  fi
  local id=""
  [[ -r $default_file ]] && IFS= read -r id < "$default_file"
  if [[ -z $id ]] || ! find_by id "$id"; then
    print -ru2 -- "claude-profiles: cannot read your default profile from $default_file."
    print -ru2 -- "Claude Code was not started, to avoid using the wrong account. Run: cpm doctor --fix"
    exit 1
  fi
  launch "$@"
}

main_claude_as() {
  if (( $# == 0 )); then
    print -ru2 -- "Usage: claude-as <name> [claude arguments]"
    list_names
    exit 1
  fi
  local name=$1
  shift
  if ! find_by cmd "$name"; then
    print -ru2 -- "claude-profiles: no profile named '$name'. Valid names:"
    list_names
    exit 1
  fi
  launch "$@"
}
