#!/usr/bin/env bash
# List Claude Code sessions for a project, title/content filter/search, then open (resume), clone or delete them.
# Requires: bash 3.2+, jq. Optional: rg (faster content search). Runs on macOS and Linux.
set -u

PROJECTS_ROOT="$HOME/.claude/projects"

# GNU (Linux) and BSD (macOS) stat/date take different flags; pick once.
if stat -c %Y / >/dev/null 2>&1; then
  file_mtime_size() { stat -c '%Y %s' "$1"; }
else
  file_mtime_size() { stat -f '%m %z' "$1"; }
fi
if date -d @0 >/dev/null 2>&1; then
  fmt_time() { date -d "@$1" '+%b %d %H:%M'; }
else
  fmt_time() { date -r "$1" '+%b %d %H:%M'; }
fi

new_uuid() {
  if command -v uuidgen >/dev/null; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  elif [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    return 1
  fi
}

# How long to wait after Esc for the rest of an arrow-key sequence. bash 3.2
# (macOS default) only takes whole seconds, so a bare Esc lags there.
ESC_TIMEOUT=1
((BASH_VERSINFO[0] >= 4)) && ESC_TIMEOUT=0.05

has_sessions() { compgen -G "$1/*.jsonl" >/dev/null; }

# Sets PROJECT_DIR from, in order: the argument, the current folder if it holds
# sessions, the Claude project for the current folder, or a pick from all projects.
resolve_project_dir() {
  local arg="${1:-}" d n i ans
  local -a dirs
  if [ -n "$arg" ]; then
    PROJECT_DIR="${arg/#\~/$HOME}"
    [ -d "$PROJECT_DIR" ] || { echo "Not a directory: $PROJECT_DIR"; exit 1; }
    return
  fi
  if has_sessions "$PWD"; then
    PROJECT_DIR="$PWD"
    return
  fi
  # Claude Code names a project's folder after its path, with non-alphanumerics as '-'.
  PROJECT_DIR="$PROJECTS_ROOT/$(printf '%s' "$PWD" | sed 's/[^A-Za-z0-9]/-/g')"
  has_sessions "$PROJECT_DIR" && return
  dirs=()
  while IFS= read -r d; do
    has_sessions "$d" && dirs+=("${d%/}")
  done < <(ls -td "$PROJECTS_ROOT"/*/ 2>/dev/null)
  [ ${#dirs[@]} -gt 0 ] || { echo "No Claude sessions found in $PROJECTS_ROOT"; exit 1; }
  echo "No sessions for $PWD. Pick a project:"
  for ((i = 0; i < ${#dirs[@]}; i++)); do
    n=$(ls "${dirs[i]}"/*.jsonl | wc -l | xargs)
    printf "%2d) %s (%s sessions)\n" $((i + 1)) "$(basename "${dirs[i]}")" "$n"
  done
  read -r -p "> " ans || exit 1
  [[ $ans =~ ^[0-9]+$ ]] && ((ans >= 1 && ans <= ${#dirs[@]})) || { echo "Invalid choice"; exit 1; }
  PROJECT_DIR="${dirs[ans - 1]}"
}

# Prints "<cwd>\t<branch>\t<turns>\t<title>" for one session file ('-' for empty fields,
# since read with a tab IFS collapses empty columns).
# Title: last custom-title, else Claude's generated ai-title, else first summary /
# plain-text user message.
# Turns: user messages you typed (not tool results, system-injected text or
# compaction summaries).
read_session() {
  jq -Rrn '
    [inputs | fromjson? | objects] as $l
    | ([$l[] | .cwd // empty | select(. != "")] | first // "-") as $cwd
    | ([$l[] | .gitBranch // empty | select(. != "" and . != "HEAD")] | last // "-") as $branch
    | ([$l[] | select(.type == "user" and .isCompactSummary != true)
        | (.message.content? // "")
        | if type == "array" then (map(select(.type == "text") | .text // "") | first // "")
          elif type == "string" then .
          else "" end
        | select(. != "" and (startswith("<") | not))] | length) as $turns
    | ([$l[] | select(.type == "custom-title") | .customTitle // empty | select(. != "")] | last) as $custom
    | ([$l[] | select(.type == "ai-title") | .aiTitle // empty | select(. != "")] | last) as $ai
    | ([$l[]
        | if .type == "summary" then .summary // ""
          elif .type == "user" then
            (.message.content? // "")
            | if type == "array" then (map(select(.type == "text") | .text // "") | first // "")
              elif type == "string" then .
              else "" end
            | if startswith("<") then "" else (gsub("^\\s+|\\s+$"; "") | gsub("\n"; " ") | .[:60]) end
          else empty end
        | select(. != "")] | first) as $first
    | "\($cwd)\t\($branch)\t\($turns)\t\(($custom // $ai // $first // "(no title)") | gsub("\t"; " "))"
  ' "$1" 2>/dev/null
}

# Per-session columns, kept as parallel arrays.
FIELDS="FILES UIDS MTIMES SIZES TITLES CWDS BRANCHES TURNS SNIPPETS"

load_sessions() {
  FILES=() UIDS=() MTIMES=() SIZES=() TITLES=() CWDS=() BRANCHES=() TURNS=() SNIPPETS=()
  local f cwd branch turns title mtime size
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    IFS=$'\t' read -r cwd branch turns title < <(read_session "$f")
    read -r mtime size < <(file_mtime_size "$f")
    FILES+=("$f")
    UIDS+=("$(basename "$f" .jsonl)")
    MTIMES+=("$(fmt_time "$mtime")")
    SIZES+=("$(( size / 1024 ))K")
    TITLES+=("${title:-(no title)}")
    [ "$cwd" = "-" ] && cwd=""
    CWDS+=("$cwd")
    BRANCHES+=("${branch:--}")
    TURNS+=("${turns:-0}")
    SNIPPETS+=("")
  done < <(ls -t "$PROJECT_DIR"/*.jsonl 2>/dev/null)
}

# Prints "<file>:<first matching line>" for each file containing $1 (fixed string,
# case-insensitive). Uses ripgrep when installed (searches files in parallel).
first_matches() {
  local q=$1; shift
  if command -v rg >/dev/null; then
    rg -iF -m1 --with-filename --no-line-number --no-heading --no-messages -e "$q" -- "$@"
  else
    grep -iF -m1 -H -e "$q" -- "$@" 2>/dev/null
  fi
}

# Session files are JSON, so a query has to be searched for as it's stored there
# (a typed \ is written as \\, a " as \").
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Line number of the first line in file $1 matching the content filter, or nothing
# when there's no content filter or no match.
match_line() {
  [ "$SEARCH_MODE" = content ] && [ -n "$FILTER" ] || return 0
  local esc
  esc="$(json_escape "$FILTER")"
  if command -v rg >/dev/null; then
    rg -iF -m1 --line-number --no-heading --no-messages -e "$esc" -- "$1" | cut -d: -f1
  else
    grep -iF -m1 -n -e "$esc" -- "$1" 2>/dev/null | cut -d: -f1
  fi
}

# Keeps only sessions matching FILTER (case-insensitive): by title, or anywhere
# in the session file when SEARCH_MODE is "content". Content matches also fill
# SNIPPETS with the text around the first hit, the match highlighted.
apply_filter() {
  [ -z "$FILTER" ] && return
  local i a f snip esc hits=""
  local -a keep=() tmp
  if [ "$SEARCH_MODE" = content ]; then
    esc="$(json_escape "$FILTER")"
    # First matching line per file, then cut the snippet in awk (a context regex
    # like '.{0,30}q.{0,30}' is very slow in BSD grep).
    hits="$(first_matches "$esc" "${FILES[@]}" | Q="$FILTER" E="$esc" awk '
      BEGIN { q = ENVIRON["Q"]; e = ENVIRON["E"] }
      {
        k = index($0, ".jsonl:"); if (!k) next
        f = substr($0, 1, k + 5); s = substr($0, k + 7)
        if (f in seen) next; seen[f] = 1
        p = index(tolower(s), tolower(e)); if (!p) next
        st = p > 30 ? p - 30 : 1
        s = substr(s, st, p - st + length(e) + 30)
        # Undo JSON escapes so the snippet reads like the original text:
        # \n \r \t become spaces, any other \x becomes x.
        out = ""
        for (i = 1; i <= length(s); i++) {
          c = substr(s, i, 1)
          if (c == "\\" && i < length(s)) {
            d = substr(s, ++i, 1)
            out = out ((d == "n" || d == "r" || d == "t") ? " " : d)
          } else out = out (c == "\t" ? " " : c)
        }
        s = out
        p = index(tolower(s), tolower(q))
        if (p) s = substr(s, 1, p - 1) "\033[1;33m" substr(s, p, length(q)) "\033[0m" substr(s, p + length(q))
        print f "\t" s
      }')"
    # Walk the list in its own order (newest first); rg returns files in any order.
    hits=$'\n'"$hits"$'\n'
    for ((i = 0; i < ${#FILES[@]}; i++)); do
      f=$'\n'"${FILES[i]}"$'\t'
      [[ $hits == *"$f"* ]] || continue
      snip="${hits#*"$f"}"
      SNIPPETS[i]="${snip%%$'\n'*}"
      keep+=("$i")
    done
  else
    shopt -s nocasematch
    for ((i = 0; i < ${#UIDS[@]}; i++)); do
      [[ ${TITLES[i]} == *"$FILTER"* ]] && keep+=("$i")
    done
    shopt -u nocasematch
  fi
  for a in $FIELDS; do
    tmp=()
    for i in ${keep[@]+"${keep[@]}"}; do eval "tmp+=(\"\${$a[i]}\")"; done
    eval "$a=(\${tmp[@]+\"\${tmp[@]}\"})"
  done
}

# Snapshot of the full list, so each keystroke re-filters without re-reading files.
cache_sessions() {
  local a
  for a in $FIELDS; do eval "A_$a=(\"\${$a[@]}\")"; done
}

restore_sessions() {
  local a
  for a in $FIELDS; do eval "$a=(\"\${A_$a[@]}\")"; done
}

# Columns: modified | size | turns | git branch | short id | title.
# Short IDs work in commands too (prefix match).
print_sessions() {
  local n=${#UIDS[@]} i
  local w=${#n}
  if [ "$SEARCH_MODE" = content ] && [ -n "$FILTER" ]; then
    # Content matches: shorter title, plus the text found.
    printf "%${w}s  %-12s | %6s | %4s | %-18s | %-8s | %-30s | %s\n" "#" "MODIFIED" "SIZE" "MSGS" "BRANCH" "ID" "TITLE" "MATCH"
    for ((i = 0; i < n; i++)); do
      printf "%${w}d) %s | %6s | %4s | %-18.18s | %.8s | %-30.30s | %s\n" $((i + 1)) "${MTIMES[i]}" "${SIZES[i]}" \
        "${TURNS[i]}" "${BRANCHES[i]}" "${UIDS[i]}" "${TITLES[i]}" "${SNIPPETS[i]}"
    done
    return
  fi
  printf "%${w}s  %-12s | %6s | %4s | %-18s | %-8s | %s\n" "#" "MODIFIED" "SIZE" "MSGS" "BRANCH" "ID" "TITLE"
  for ((i = 0; i < n; i++)); do
    printf "%${w}d) %s | %6s | %4s | %-18.18s | %.8s | %s\n" $((i + 1)) "${MTIMES[i]}" "${SIZES[i]}" \
      "${TURNS[i]}" "${BRANCHES[i]}" "${UIDS[i]}" "${TITLES[i]}"
  done
}

# Accepts list numbers ('3', '1,4', '2-5') or full/prefix session IDs.
# Sets SELECTED to the matching 0-based indexes (deduped). Returns 1 on error.
parse_selection() {
  SELECTED=()
  local n=${#UIDS[@]} tok a b i idx hits
  local -a idxs
  for tok in ${1//,/ }; do
    idxs=()
    if [[ $tok =~ ^([0-9]+)-([0-9]+)$ ]]; then
      a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
      ((a > b)) && { i=$a; a=$b; b=$i; }
      for ((i = a; i <= b; i++)); do idxs+=($((i - 1))); done
    elif [[ $tok =~ ^[0-9]+$ ]]; then
      idxs=($((tok - 1)))
    else
      hits=()
      for ((i = 0; i < n; i++)); do [[ ${UIDS[i]} == "$tok"* ]] && hits+=("$i"); done
      if [ ${#hits[@]} -ne 1 ]; then
        echo "Error: '$tok' matches ${#hits[@]} sessions"
        return 1
      fi
      idxs=("${hits[0]}")
    fi
    for idx in "${idxs[@]}"; do
      if ((idx < 0 || idx >= n)); then
        echo "Error: no session #$((idx + 1))"
        return 1
      fi
      [[ " ${SELECTED[*]-} " == *" $idx "* ]] || SELECTED+=("$idx")
    done
  done
}

# Runs claude with the given arguments from folder $1, in a subshell so the
# script's list comes back when it exits. Returns 1 if claude isn't installed.
run_claude() {
  local dir=$1; shift
  command -v claude >/dev/null || { echo '`claude` not found on PATH'; return 1; }
  (
    # Sessions are scoped per project, so run from the directory they were started in.
    [ -n "$dir" ] && [ -d "$dir" ] && cd "$dir"
    echo "Running claude $* in $PWD ..."
    claude "$@"
  )
}

open_session() {
  run_claude "${CWDS[$1]}" --resume "${UIDS[$1]}"
}

# Folder the project's sessions were started in (any session's cwd), else $PWD.
project_cwd() {
  local d
  for d in ${A_CWDS[@]+"${A_CWDS[@]}"}; do
    [ -n "$d" ] && [ -d "$d" ] && { echo "$d"; return; }
  done
  echo "$PWD"
}

# Starts a new session in the project's folder, named $1 (asked for when empty).
new_session() {
  local name=$1
  [ -n "$name" ] || read -e -r -p "Name for the new session (Enter for none): " name
  if [ -n "$name" ]; then
    run_claude "$(project_cwd)" --name "$name"
  else
    run_claude "$(project_cwd)"
  fi
}

# jq helpers shared by preview and fork: a message's text, and whether it's a
# prompt you typed (not a tool result, system-injected text or compaction summary).
JQ_DEFS='
  def txt: (.message.content? // "")
    | if type == "string" then .
      elif type == "array" then (map(select(.type? == "text") | .text // "") | join("\n"))
      else "" end;
  def prompt: .type == "user" and .isCompactSummary != true and (txt | . != "" and (startswith("<") | not));
  def entries: [inputs] | to_entries
    | [.[] | (.value | fromjson? // null) as $e | select($e | type == "object") | {line: (.key + 1), e: $e}];
'

# Shows the messages around the content match in session $1 (the last few
# messages when there's no content filter), in a pager.
preview_session() {
  local i=$1 m
  m="$(match_line "${FILES[i]}")"
  {
    printf '%s  %s\n' "${UIDS[i]}" "${TITLES[i]}"
    [ -n "$m" ] && printf 'First match for "%s" is around the >> message. f %s forks from that point.\n' "$FILTER" $((i + 1))
    echo
    jq -Rrn --argjson m "${m:-1e18}" --arg q "${m:+$FILTER}" "$JQ_DEFS"'
      def rx: gsub("(?<c>[.*+?^${}()|\\[\\]\\\\/])"; "\\\(.c)");
      def mark: if $q == "" then . else gsub("(?<x>" + ($q | rx) + ")"; "\u001b[1;33m\(.x)\u001b[0m"; "i") end;
      # Long messages: keep the part around the match.
      def around($n):
        if length <= $n then .
        else ((if $q == "" then null else (match($q | rx; "i").offset? // null) end) // 0) as $o
          | ([$o - ($n / 2 | floor), 0] | max) as $s
          | (if $s > 0 then "… " else "" end) + .[$s:$s + $n] + (if $s + $n < length then " …" else "" end)
        end;
      entries as $all
      | [$all[] | select(.e | prompt or .isCompactSummary == true or (.type == "assistant" and (txt != "")))] as $d
      | if ($d | length) == 0 then "(no messages to show)" else
          (([$d | to_entries[] | select(.value.line <= $m)] | last | .key) // 0) as $c
          # With a match: 2 messages either side of it. Without: the last 5.
          | (if $q == "" then 4 else 2 end) as $before
          | [range([$c - $before, 0] | max; [$c + 3, ($d | length)] | min)]
          | map(. as $k | $d[$k] | (.e.isCompactSummary == true) as $sum
              | (if $k == $c and $q != "" then ">> " else "   " end)
                + (if $sum then "Summary (from compacting)"
                   elif .e.type == "user" then "You" else "Claude" end) + ":\n      "
                + (.e | txt | around(if $sum then 4000 elif $k == $c then 1500 else 300 end)
                   | mark | gsub("\n"; "\n      "))
                + (if $k == $c and $q != "" and .line != $m then "\n      (the match itself is in a tool call or result that follows)" else "" end))
          | join("\n\n")
        end
    ' "${FILES[i]}"
  } | if command -v less >/dev/null; then less -R; else cat; read -rsn1 -p "Press any key to continue..." _; fi
}

# Forks session $1 at the turn holding the first content match: the new session
# keeps the messages up to the end of that turn, the original stays unchanged.
# Uses claude's hidden --resume-session-at option.
fork_at_match() {
  local i=$1 m point uuid prompt title
  m="$(match_line "${FILES[i]}")"
  [ -n "$m" ] || { echo "Search contents first (Tab, then type) so there's a match to fork from."; return 1; }
  # Fork point: the last entry before the next prompt you typed after the match.
  point="$(jq -Rrn --argjson m "$m" "$JQ_DEFS"'
    entries as $all
    | (([$all[] | select(.line > $m and (.e | prompt)) | .line] | first) // infinite) as $next
    | ([$all[] | select(.line < $next and (.e.uuid | type) == "string")] | last | .e.uuid) as $uuid
    | ([$all[] | select(.line <= $m and (.e | prompt))] | last | .e | txt) as $p
    | select($uuid != null)
    | "\($uuid)\t\(($p // "") | gsub("\\s+"; " ") | .[:80])"
  ' "${FILES[i]}")"
  [ -n "$point" ] || { echo "Couldn't find a message to fork from."; return 1; }
  IFS=$'\t' read -r uuid prompt <<< "$point"
  title="${TITLES[i]}"
  [ "$title" = "(no title)" ] && title="${UIDS[i]}"
  echo "Forking ${UIDS[i]} after the turn that starts: ${prompt:-(unknown)}"
  run_claude "${CWDS[i]}" --resume "${UIDS[i]}" --resume-session-at "$uuid" --fork-session --name "${title}_forked"
}

HANDOFF_PROMPT="Write a handoff note so another Claude session can continue this work without \
reading this conversation. Use these headings: Goal, Current state, Decisions (with the reasons), \
Files changed, Open tasks and next steps, Gotchas. Be specific: names, paths, commands, IDs. \
Keep it under 500 words. Reply with the note only."

# Asks session $1's own Claude for a handoff note. It runs in print mode with no
# tools and isn't saved, so the original session is left unchanged.
handoff_note() {
  local i=$1
  command -v claude >/dev/null || return 1
  (
    [ -n "${CWDS[i]}" ] && [ -d "${CWDS[i]}" ] && cd "${CWDS[i]}"
    claude -p --resume "${UIDS[i]}" --no-session-persistence --tools "" "$HANDOFF_PROMPT" </dev/null
  )
}

# A digest of session $1 built from its file, without calling Claude: your
# prompts, the files Claude edited and its last reply.
digest_session() {
  jq -Rrn "$JQ_DEFS"'
    entries | map(.e) as $es
    | [$es[] | select(prompt) | txt | gsub("\\s+"; " ") | .[:300]] as $p
    | (([$es[] | select(.type == "assistant" and (txt != "")) | txt] | last) // "") as $last
    | ([$es[] | select(.type == "assistant") | .message.content[]?
        | select(.type? == "tool_use" and (.name | IN("Edit", "Write", "MultiEdit", "NotebookEdit")))
        | .input.file_path // .input.notebook_path // empty] | unique) as $files
    | "Your prompts (\($p | length)):\n"
      + ($p | if length > 30 then .[:5] + ["…"] + .[-25:] else . end | map("- " + .) | join("\n"))
      + "\n\nFiles Claude edited:\n"
      + (if ($files | length) == 0 then "- (none)" else ($files | map("- " + .) | join("\n")) end)
      + "\n\nClaude'"'"'s last reply:\n" + ($last | .[:1500])
  ' "${FILES[$1]}"
}

# Starts a new session named $1 seeded with notes from the selected sessions.
# $2=1 uses the quick digests instead of asking each session for a handoff note.
merge_sessions() {
  local name=$1 fast=$2 i k=0 note cwd label prompt paths="" others=""
  ((${#SELECTED[@]} >= 2)) || { echo "Pick at least two sessions to merge (e.g. m 2,5)."; return 1; }
  for i in "${SELECTED[@]}"; do echo "  ${UIDS[i]} | ${TITLES[i]}"; done
  [ -n "$name" ] || read -e -r -p "Name for the merged session: " name
  [ -n "$name" ] || { echo "Cancelled."; return 1; }
  # The new session starts in the first session's folder; other folders are listed.
  cwd="${CWDS[${SELECTED[0]}]}"
  [ -n "$cwd" ] && [ -d "$cwd" ] || cwd="$(project_cwd)"
  if ((fast)); then
    label="digests (extracted automatically from each transcript, so decisions and reasons may be missing)"
  else
    label="handoff notes (each written by that session's own Claude)"
  fi
  prompt="This session merges ${#SELECTED[@]} earlier Claude Code sessions. Their $label are below."
  for i in "${SELECTED[@]}"; do
    k=$((k + 1))
    if ((fast)); then
      note="$(digest_session "$i")"
    else
      echo "Asking session $k/${#SELECTED[@]} (${TITLES[i]}) for a handoff note..."
      if ! note="$(handoff_note "$i")" || [ -z "$note" ]; then
        echo "  Couldn't get a note from Claude; using a quick digest instead."
        note="(Automatic digest; Claude couldn't write a handoff note.)"$'\n'"$(digest_session "$i")"
      fi
    fi
    prompt+=$'\n\n'"## Session $k: ${TITLES[i]} (${UIDS[i]}, folder ${CWDS[i]:-unknown})"$'\n\n'"$note"
    paths+=$'\n'"- ${FILES[i]}"
    [ -n "${CWDS[i]}" ] && [ "${CWDS[i]}" != "$cwd" ] && others+=$'\n'"- ${CWDS[i]}"
  done
  [ -n "$others" ] && prompt+=$'\n\n'"This session runs in $cwd. The other sessions worked in:$others"
  prompt+=$'\n\n'"If you need a detail the notes leave out, the full transcripts are JSON Lines files:$paths"
  prompt+=$'\n'"They're large, so search them (for example with grep) instead of reading them whole."
  prompt+=$'\n\n'"First, reply with a short merged summary: the shared goal, what's done, the open tasks, "
  prompt+="and anything the sessions disagree on or that conflicts. Then wait for my instructions."
  run_claude "$cwd" --name "$name" "$prompt"
}

delete_sessions() {
  local i ans
  for i in "${SELECTED[@]}"; do echo "  ${UIDS[i]} | ${TITLES[i]}"; done
  read -r -p "Delete ${#SELECTED[@]} session(s) from disk? [y/N] " ans
  [[ $ans == [yY] ]] || { echo "Cancelled."; return; }
  for i in "${SELECTED[@]}"; do
    rm -f "${FILES[i]}"
    # Side folder with subagent transcripts / tool results, if present.
    [ -d "$PROJECT_DIR/${UIDS[i]}" ] && rm -rf "${PROJECT_DIR:?}/${UIDS[i]}"
    echo "Deleted ${UIDS[i]}"
  done
}

# Title to build new names from: the session's title, else its ID.
base_title() {
  if [ "${TITLES[$1]}" = "(no title)" ]; then echo "${UIDS[$1]}"; else echo "${TITLES[$1]}"; fi
}

# Copies session $1 under a new ID titled $2, and sets CLONED_ID to that ID.
clone_one() {
  local i=$1 title=$2 new
  new="$(new_uuid)" || { echo "Can't generate a session ID (install uuidgen)"; return 1; }
  # Every line carries the session ID; rewrite it so the copy is its own session.
  sed "s/${UIDS[i]}/$new/g" "${FILES[i]}" > "$PROJECT_DIR/$new.jsonl" || { echo "Failed to clone ${UIDS[i]}"; return 1; }
  jq -nc --arg t "$title" --arg s "$new" '{type: "custom-title", customTitle: $t, sessionId: $s}' >> "$PROJECT_DIR/$new.jsonl"
  if [ -d "$PROJECT_DIR/${UIDS[i]}" ]; then
    cp -R "$PROJECT_DIR/${UIDS[i]}" "$PROJECT_DIR/$new"
  fi
  CLONED_ID=$new
  echo "Cloned ${UIDS[i]} -> $new | $title"
}

# Copies each selected session under a new ID, titled "<title>_forked".
clone_sessions() {
  local i
  for i in "${SELECTED[@]}"; do
    clone_one "$i" "$(base_title "$i")_forked"
  done
}

COMPACT_INSTRUCTIONS="Write the summary so the work can continue without the earlier messages. \
Keep: the goal and the current state of the work; every decision with its reason; exact file paths, \
commands, IDs, versions, config values and error messages, copied as they were, not generalised; \
the user's preferences and corrections; approaches that were tried and failed, and why; \
open tasks and next steps."

# Compacts session $1 with Claude's /compact, using instructions aimed at keeping
# context. $2 is an optional focus. With $3=1, compacts a renamed copy instead,
# leaving the original as it was. Either way the file keeps every earlier message;
# compacting only changes what Claude loads on resume.
compact_session() {
  local i=$1 focus=$2 clone=$3 title name ans id file cwd instr tokens before after out
  title="$(base_title "$i")"
  if ((clone)); then
    read -e -r -p "Name for the compacted copy [${title}_compacted]: " name
    clone_one "$i" "${name:-${title}_compacted}" || return 1
    id=$CLONED_ID file="$PROJECT_DIR/$CLONED_ID.jsonl"
  else
    echo "After compacting, resuming \"$title\" loads Claude's summary instead of the full history."
    echo "Earlier messages stay in the file. Use --clone to compact a copy instead."
    read -r -p "Compact ${UIDS[i]} in place? [y/N] " ans
    [[ $ans == [yY] ]] || { echo "Cancelled."; return 1; }
    id=${UIDS[i]} file=${FILES[i]}
  fi
  # The transcript path lets the compacted session search the full history later.
  instr="$COMPACT_INSTRUCTIONS Include this path in the summary, saying it holds the full earlier \
transcript as JSON Lines that can be searched with grep: $file"
  [ -n "$focus" ] && instr+=" Pay particular attention to: $focus"
  command -v claude >/dev/null || { echo '`claude` not found on PATH'; return 1; }
  cwd="${CWDS[i]}"
  echo "Compacting $id (this can take a minute)..."
  # Claude can exit 0 without compacting (e.g. if it treats /compact as a plain
  # prompt), so success means a new compaction marker landed in the file.
  before="$(grep -c '"compact_boundary"' "$file")"
  out="$(
    [ -n "$cwd" ] && [ -d "$cwd" ] && cd "$cwd"
    claude -p --resume "$id" "/compact $instr" </dev/null 2>&1
  )"
  after="$(grep -c '"compact_boundary"' "$file")"
  if [ "${after:-0}" -le "${before:-0}" ]; then
    echo "Compaction failed: Claude didn't write a compaction marker to $file."
    [ -n "$out" ] && printf 'Claude said:\n%s\n' "$(printf '%s\n' "$out" | tail -n 15)"
    return 1
  fi
  # Token counts Claude recorded in the compaction marker.
  tokens="$(jq -Rrn '[inputs | fromjson? | objects
      | select(.type == "system" and .subtype == "compact_boundary") | .compact_metadata] | last
    | select(. != null) | "\(.pre_tokens) → \(.post_tokens // "?") tokens"' "$file")"
  echo "Compacted $id${tokens:+: $tokens}. Use p to read the summary."
}

# Reads and runs one command against the current (filtered) list. Returns 1 to quit.
run_command() {
  local cmd rest sel name fast clone
  echo "<n|id> open · p <n> preview · n [name] new · c <n,n-m|id...> clone · f <n> fork at match"
  echo "m <n,n...> [name] [--fast] merge · k <n> [focus] [--clone] compact · d <n,n-m|id...> delete · q quit"
  read -e -r -p "> " cmd || return 1
  cmd="$(echo "$cmd" | xargs)"
  [ -z "$cmd" ] && return 0
  case "$(echo "$cmd" | tr '[:upper:]' '[:lower:]')" in
    q | quit | exit) return 1 ;;
    n | "n "*)
      new_session "${cmd:2}" && return 0 ;;
    "p "*)
      if parse_selection "${cmd:2}"; then
        [ ${#SELECTED[@]} -eq 1 ] && { preview_session "${SELECTED[0]}"; return 0; }
        echo "Pick exactly one session to preview."
      fi ;;
    "f "*)
      if parse_selection "${cmd:2}"; then
        if [ ${#SELECTED[@]} -ne 1 ]; then
          echo "Pick exactly one session to fork."
        else
          fork_at_match "${SELECTED[0]}" && return 0
        fi
      fi ;;
    "m "*)
      rest=" ${cmd:2} " fast=0
      [[ $rest == *" --fast "* ]] && { fast=1; rest="${rest// --fast / }"; }
      read -r sel name <<< "$rest"
      if parse_selection "$sel"; then
        merge_sessions "$name" "$fast" && return 0
      fi ;;
    "k "*)
      rest=" ${cmd:2} " clone=0
      [[ $rest == *" --clone "* ]] && { clone=1; rest="${rest// --clone / }"; }
      read -r sel name <<< "$rest"
      if parse_selection "$sel"; then
        if [ ${#SELECTED[@]} -ne 1 ]; then
          echo "Pick exactly one session to compact."
        else
          compact_session "${SELECTED[0]}" "$name" "$clone"
        fi
      fi ;;
    "d "*)
      parse_selection "${cmd:2}" && delete_sessions ;;
    "c "*)
      parse_selection "${cmd:2}" && clone_sessions ;;
    *)
      if parse_selection "$cmd"; then
        if [ ${#SELECTED[@]} -ne 1 ]; then
          echo "Pick exactly one session to open."
        else
          open_session "${SELECTED[0]}" && return 0
        fi
      fi ;;
  esac
  read -rsn1 -p "Press any key to continue..." _
}

# Typing filters the list by title live; '/' opens the command prompt.
main() {
  command -v jq >/dev/null || { echo "jq is required (macOS: brew install jq · Debian/Ubuntu: sudo apt install jq)"; exit 1; }
  resolve_project_dir "$@"
  local key rest rows reload=1
  FILTER="" SEARCH_MODE=title
  while true; do
    if ((reload)); then
      load_sessions
      if [ ${#UIDS[@]} -eq 0 ]; then
        echo "No sessions in $PROJECT_DIR"
        return
      fi
      cache_sessions
      reload=0
    fi
    restore_sessions
    apply_filter
    rows=$(( $(tput lines 2>/dev/null || echo 24) - 5 ))
    printf '\033[H\033[2J'
    print_sessions | head -n "$rows"
    [ ${#UIDS[@]} -eq 0 ] && echo "(no matches)"
    echo
    echo "Type to filter · Tab title/content · Enter open first · Backspace edit · Ctrl-U/Esc clear · / commands"
    printf 'Filter [%s]: %s' "$SEARCH_MODE" "$FILTER"
    IFS= read -rsn1 key || { echo; return; }
    case "$key" in
      '')
        # Enter opens the top session of the (filtered) list.
        if [ ${#UIDS[@]} -gt 0 ]; then
          echo
          open_session 0 || read -rsn1 -p "Press any key to continue..." _
          reload=1
        fi ;;
      /)
        echo
        run_command || return
        reload=1 ;;
      $'\t')
        if [ "$SEARCH_MODE" = title ]; then SEARCH_MODE=content; else SEARCH_MODE=title; fi ;;
      $'\x7f' | $'\b') FILTER="${FILTER%?}" ;;
      $'\x15') FILTER="" ;;
      $'\e')
        # Arrow keys send ESC + 2 bytes at once; a bare Esc times out and clears.
        IFS= read -rsn2 -t "$ESC_TIMEOUT" rest || FILTER="" ;;
      ' ') [ -n "$FILTER" ] && FILTER+=" " ;;
      [[:print:]]) FILTER+="$key" ;;
    esac
  done
}

main "$@"
