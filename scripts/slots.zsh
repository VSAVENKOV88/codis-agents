# Memory slots for heavy jobs on one machine shared by several agents.
# Sourced by heavy.sh / medium.sh / guards-all.sh / stand.sh:  source slots.zsh || exit $?; slot_run <medium|heavy> <cmd...>
# (sourcing returns 78 when the project config does not validate: see below).
#
# Classes: medium - SLOT_MEDIUM_N slots (default 2: tsc, a plugin build, one bundler build without a browser);
#          heavy  - SLOT_HEAVY_N slots (default 2), one more only while free memory holds and swap does not grow;
#          medium + heavy together (with the optional legacy lock) <= SLOT_TOTAL_MAX (default 4).
# A slot is a file <SLOTS_DIR>/<class>.<i>.lock held with `zsystem flock` (fcntl, zsh/system; the same on macOS and
# Linux) for the whole command. The HOLDER (scripts/slot-holder.zsh) leads a process group of its own, takes the lock
# (-t 0: busy - exit 75, "lost the race"), writes the got-file, runs the command in a process group of its own whose
# leader is the perl of `slot-group.pl run` (the command is that perl's child), and exits with the command's code.
# CODE: the code travels through files, because zsh's `wait` hands a SIGSTOP (145) and a SIGCONT (19) of a background
# child to the caller before its exit (zsh 5.9, measured in the p-slot-rc19 diagnosis): the leader writes the command's
# code from waitpid(2) to <slot>.rc.<pgid>, the holder its own code to <got-file>.rc, which slot_run reads
# (_slot_holder_rc). Only when a code file is missing (its writer killed by KILL before writing it) does the code come
# from `wait`: the last status before "not a child" (the holder: 137 without one; slot_run: 127 without one). A code
# file never makes a slot busy. Measured on macOS (experiments E1-E3 of the U1 analysis): the holder dies
# (kill -9 too) - the kernel drops the lock; the command opening and closing its slot file in its own process does not
# drop the lock (fcntl locks belong to the process that took them). Rule: the holder never opens its own slot file in
# its own process after taking the lock - closing any descriptor of that file drops an fcntl lock (man zshmodules); so
# the command is never exec-ed in place of the holder.
# EXEC MARKER: the command's group is named by the file <slot>.exec.<pgid>, written before the command's first
# instruction (scripts/slot-group.pl run) and removed only once the group is gone. A slot is busy while its lock is
# held, OR a marker names a group that lives (kill(-pgid, 0) succeeds or fails with EPERM - perl tells EPERM from ESRCH,
# zsh cannot), OR a marker's name does not end in a group number. So a command left behind by a dead holder, and any
# member of its group, keeps the slot until it ends (measured in A2b-0, c5c/c5d). Several markers per slot are allowed
# (slot-hold.sh's loop and the group the adapter of a codex role starts in it). A marker of a dead group, and a code file
# <slot>.rc.<pgid> left by a leader whose holder was gone, are removed by the waiter that takes the slot, under
# admit.lock, before its holder starts. Only this version reads markers: a waiter
# of an older copy on the same slot directory sees the lock alone (README, Known gaps).
# STOP: only the holder stops the command. slot_run's trap (INT/TERM/HUP to the caller, or to its process group) sends
# TERM to the holder and waits for it; the holder sends TERM and CONT to the command's group (its perl leader ignores
# TERM, INT and HUP and leaves once the command has ended), waits SLOT_KILL_GRACE s for
# it to be gone, KILLs it and waits up to SLOT_EMPTY_WAIT s more; the slot is given only after that. The same stop runs
# when the command has exited and members of its group remain. A group not gone after KILL keeps its marker (the slot
# stays busy until it ends). KILL without a TERM before it (kill -9 of the caller or of the holder) does not stop the
# command: it runs on in its slot, under its marker, to its end (README, Known gaps). Both pauses default to the pause of
# the roles, 30 s (scripts/role-exec.js KILL_GRACE_MS; the owner, 2026-11-11: "as recommended, 30 s").
# NESTED: CODIS_SLOT_HELD="<class> <slot file>" (set by the adapter of a codex role for the commands it runs in a held
# slot) lets heavy.sh / medium.sh run without a second ticket: only when the slot file lies in this SLOTS_DIR (another
# directory - a test with its own slots - is an ordinary queue), a marker <slot>.exec.<my group> exists and the class
# fits (a held heavy slot serves medium and heavy, a held medium slot medium only); else 64 at once, never the queue (a
# ticket behind the held slot would wait for itself). The group comes from perl (the codex sandbox refuses ps).
# The slot is chosen under a short admission lock (zsystem flock on admit.lock), so two waiters cannot count the same
# "free" and overshoot the ceiling.
# The EXCLUSIVE lock (GUARDS_EXCLUSIVE_LOCK, guards marked `guards:exclusive`) is different: it is a flock(2) lock by
# contract, because the project's own guard runner takes the same file with lockf(1) (macOS) or flock(1) (Linux), and
# on Linux flock(2) and fcntl locks do not see each other. slot_exclusive_run takes it with the first executable of
# SLOT_EXCL_TOOLS (default /usr/bin/lockf /usr/bin/flock /bin/flock; a name ending in "flock" is called as flock(1),
# anything else as lockf(1)); none - one refusal line, code 72.
# Requirements checked when this file is sourced: ps and pgrep (procps: live queue tickets, the helper loops of
# guards-all.sh) and perl (process groups, scripts/slot-group.pl); missing - one refusal line, code 72 (EX_OSFILE),
# never a silent cleaning of every ticket as dead.
# Temporary files use a template with XXXXXX in ${TMPDIR:-/tmp} (BSD and GNU mktemp alike; GNU refuses `-t name`).
# Legacy: while SLOT_LEGACY_LOCK (a single shared lock of an older setup) is held, it counts as one busy heavy slot.
#
# THRESHOLDS COME FROM MEASUREMENT (16 GB macOS machine, ~20k samples every 15 s over five days):
#  * macOS swap grows in 1 GB files under /System/Volumes/VM, so "free" in vm.swapusage is only what is left in the
#    current files. Swap capacity = that rest + free space of the VM volume (df). Any slot needs SLOT_SWAP_MIN_MB (swapMinMB
#    of the machine file, read through the project config; the variable wins; 4000 by default):
#    the ceiling is 4 slots x ~1 GB (bundler + Chromium is about 1 GB), so even if everything goes to swap there is room.
#    4000, not 4096 (owner 2026-10-21): a 4 GiB Linux swap shows SwapTotal 4194300 kB = 4095 MB (its header page).
#  * The extra heavy slot: memory_pressure "free percentage" >= SLOT_THIRD_FREE_PCT (50) as the MINIMUM over a window,
#    not one reading. Under load the mean was 52-55 % and the minimum 29-31 %; one heavy job is ~1 GB, ~6 % of 16 GB,
#    so from 50 % at least 44 % stays, ~13 points above the observed minimum. Under three full guard runs free memory
#    swung 30 <-> 55 % within 15 s; a single reading let the extra slot in at a 43 % mean. Hence the minimum and a long
#    window.
#  * And swap must not grow over the window: the monotonic Swapouts counter (vm_stat, pages x page size) grows by
#    <= SLOT_THIRD_SWAP_GROW_MB (256) and used(now) - used(window start) <= 256 MB. "used minus the window minimum"
#    lied: used dips for a moment (21.4 -> 19.7 GB) and 3.4 GB of growth in 5 minutes showed as <= 0. At rest Swapouts
#    stands still; under three full runs used grew ~0.7 GB/min.
#  * Window SLOT_THIRD_WINDOW = 300 s: the failing run gathered 3.4 GB of swap in 5 minutes, while the free-memory swings
#    take tens of seconds; the window covers several swings. History is written only while somebody waits for the
#    extra slot (every SLOT_POLL), so the window must be covered by samples with no gap > SLOT_HIST_GAP (30 s);
#    otherwise the answer is "unknown" and the extra slot is refused until history accumulates.
# All thresholds and sources can be set in the environment (it wins over the machine file), so tests/slots-check.sh can
# check them on a fake machine.
# LINUX (proc(5); the table is at "Machine measurement" below; not measured on hardware): swap capacity is SwapFree,
# swap-out the pswpout counter x PAGESIZE. A swap smaller than the threshold (SwapTotal / 1024 < SLOT_SWAP_MIN_MB, no
# swap at all included) is a refusal at once, with the numbers, code 78 (SwapFree never exceeds SwapTotal, so waiting
# would never end); a swap at least the threshold but filled up is a wait; SLOT_SWAP_MIN_MB=0 switches the swap check off (a machine without swap is normal: cloud
# VMs). The extra heavy slot is OFF on Linux unless SLOT_THIRD_FREE_PCT is set explicitly: then free memory is
# MemAvailable / MemTotal, a different measure from memory_pressure, so the 50 % above does not carry over.
# NOT MEASURED (a source that cannot be read, an unknown OS): one line "swap not measured (...) - not checked" and the
# slot is given; the extra heavy slot is refused as "memory not measured".
#
# Settings: environment first, then the project config (.claude/codis-agents.json, key "slots"), then the defaults.
#
# JOURNAL: every slot hold appends ONE line to SLOT_JOURNAL (default <SLOTS_DIR>/journal.tsv; empty - off), so that the
# time agents spend queueing for a slot can be told apart from the time the heavy jobs themselves take
# (scripts/slot-journal.js sums it up). Tab-separated, one record per hold, written when the hold ends:
#   v1  request  acquire  release  class  slot  kind  pid  rc  worktree  command
#   request/acquire/release - epoch seconds with milliseconds (acquire "-": never got the slot, e.g. killed while
#   waiting); class medium|heavy|exclusive; slot - its number (exclusive: "-"); kind single|full|whole; pid of the waiter;
#   rc - exit code; worktree - the nearest directory with .git above the working directory (else the directory);
#   command - at most 6 words, each cut to 40 characters, words with "=" (environment, --key=value) masked as "name=*".
# queue wait = acquire - request, hold = release - acquire. A retry with the same ticket (SLOT_RETRY_RC) is a new record
# whose request is the previous release. The line goes out in one write(2) on an O_APPEND file (atomic between
# writers); any error of the write is ignored - the journal never stops or fails a slot. SLOT_LABEL=<text> replaces the
# command shown (wrappers such as guards-all.sh name the real job).

zmodload zsh/system zsh/datetime
_SLOTS_HERE=${${(%):-%x}:A:h}
# ps (start time of a waiter: is its ticket alive) and pgrep (helper loops of guards-all.sh) - procps on Linux; perl
# (process groups and their markers, scripts/slot-group.pl).
() {
  local t miss=()
  for t in ps pgrep perl; do (( $+commands[$t] )) || miss+=$t; done
  (( ${#miss} )) || return 0
  print -u2 -r -- "codis-agents slots: refused - ${(j: and :)miss} not found in PATH (ps tells live queue tickets from dead ones, pgrep stops helper loops, perl leads and probes the process group of a slot's command); install procps (Debian/Ubuntu: apt-get install procps) and perl"
  return 72
} || return 72
_SLOT_GROUP=$_SLOTS_HERE/slot-group.pl
# A project config that exists but does not validate is a refusal, never a silent default: falling back to
# ~/.cache/codis-agents/slots made a second, separate queue whose waiters did not see the first one's (one unknown key
# in the config was enough), and the memory ceiling of the machine no longer held. No config at all keeps the defaults.
# The project's lines (scripts/config.js shellLines) carry the machine file's values, the swap threshold included, and
# set _SLOT_SWAP_FROM (where the threshold comes from, for the refusal below) unless the environment gives one.
_SLOT_SWAP_FROM=
if _slot_cfgf=$(node "$_SLOTS_HERE/config.js" path 2>/dev/null); then
  if _slot_cfg=$(node "$_SLOTS_HERE/config.js" shell "$_slot_cfgf" 2>/dev/null); then eval "$_slot_cfg"
  else
    print -u2 -r -- "codis-agents slots: refused - the project config does not validate, so the slot directory is unknown (no fallback to another directory):"
    node "$_SLOTS_HERE/config.js" check "$_slot_cfgf" >&2
    unset _slot_cfg _slot_cfgf
    return 78
  fi
fi
unset _slot_cfg _slot_cfgf
: ${SLOTS_DIR:=$HOME/.cache/codis-agents/slots}
[[ -v SLOT_LEGACY_LOCK ]] || SLOT_LEGACY_LOCK=
: ${SLOT_MEDIUM_N:=2}
: ${SLOT_HEAVY_N:=2}
: ${SLOT_POLL:=5}                 # pause between attempts, s
: ${SLOT_SAY:=30}                 # "waiting for slot ..." at least this often, s (an agent silent for 10 min is killed)
: ${SLOT_KILL_GRACE:=30}          # stop of a slot's command: TERM, this pause, KILL (s; = role-exec.js KILL_GRACE_MS)
: ${SLOT_EMPTY_WAIT:=30}          # ... then at most this long for its group to be gone (s); not gone - its marker stays
[[ -n $SLOT_SWAP_MIN_MB ]] || _SLOT_SWAP_FROM=${_SLOT_SWAP_FROM:-"the default; without a project config no machine file is read"}
: ${SLOT_SWAP_MIN_MB:=4000}
: ${_SLOT_SWAP_FROM:="the environment variable SLOT_SWAP_MIN_MB"}
_SLOT_THIRD_SET=${SLOT_THIRD_FREE_PCT:+1}   # set explicitly - the extra heavy slot is on on Linux too (see _slot_pick)
: ${SLOT_THIRD_FREE_PCT:=50}
: ${SLOT_THIRD_SWAP_GROW_MB:=256}
: ${SLOT_THIRD_WINDOW:=300}
: ${SLOT_HIST_GAP:=30}
: ${SLOT_TOTAL_MAX:=4}
: ${SLOT_OS:=${${OSTYPE:l}%%[^a-z]*}}   # source of the memory readings: darwin or linux ("darwin25.0" -> darwin)
: ${SLOT_PROC:=/proc}             # the /proc read on Linux
: ${GUARDS_JOBS_ALONE:=6}          # workers of a full guard run while it is the only heavy job
: ${GUARDS_JOBS_SHARED:=3}         # ... while at least one more heavy slot is busy
: ${GUARDS_EXCLUSIVE_LOCK:=$SLOTS_DIR/exclusive.lock}
: ${SLOT_EXCL_TOOLS:=/usr/bin/lockf /usr/bin/flock /bin/flock}   # flock(2) utilities for the exclusive lock, first found
# Which guards are exclusive (project config key guardExclusive; config.js has the same default): zsh patterns of the
# file name, one per line, and the line-comment marker. Not exported: a child shell reads its own project's config.
[[ -v GUARDS_EXCL_GLOB ]] || GUARDS_EXCL_GLOB=$'*-run.js\n*-run.mjs'
: ${GUARDS_EXCL_MARKER:=//}
# Exported so that child shells (which source this file again, possibly from another directory) agree.
[[ -v SLOT_JOURNAL ]] || SLOT_JOURNAL=$SLOTS_DIR/journal.tsv
export GUARDS_EXCLUSIVE_LOCK SLOTS_DIR SLOT_JOURNAL SLOT_LEGACY_LOCK SLOT_MEDIUM_N SLOT_HEAVY_N SLOT_TOTAL_MAX GUARDS_JOBS_ALONE GUARDS_JOBS_SHARED SLOT_KILL_GRACE SLOT_EMPTY_WAIT
mkdir -p "$SLOTS_DIR" 2>/dev/null   # a directory that cannot be created is refused by slot_run (code 77)
_SLOT_HEAVY_MAX=$(( SLOT_HEAVY_N + 1 ))

# -- Journal ---------------------------------------------------------------------------------------------------------
# _slot_wt -> the nearest directory with .git (a file in linked worktrees) above $PWD, else $PWD; no processes forked.
_slot_wt() { local d=$PWD; while [[ $d != / && -n $d ]]; do [[ -e $d/.git ]] && { print -r -- $d; return }; d=${d:h}; done; print -r -- $PWD }
# _slot_cmd <words...> -> a short, secret-free command line for the journal.
_slot_cmd() {
  local w out=() n=0
  for w; do
    (( ++n > 6 )) && { out+=('...'); break }
    w=${w//[$'\t\n\r']/ }
    [[ $w == *=* ]] && w="${w%%=*}=*"
    (( ${#w} > 40 )) && w="${w[1,39]}~"
    out+=("$w")
  done
  print -r -- "${(j: :)out}"
}
# _slot_journal <request> <acquire> <release> <class> <slot> <kind> <rc> <command words...> - one line, errors ignored.
_slot_journal() {
  [[ -n $SLOT_JOURNAL ]] || return 0
  local req=$1 acq=$2 rel=$3 class=$4 slot=$5 kind=$6 rc=$7 cmd; shift 7
  cmd=${SLOT_LABEL:+$(_slot_cmd ${=SLOT_LABEL})}; [[ -n $cmd ]] || cmd=$(_slot_cmd "$@")
  local line="v1"$'\t'$req$'\t'$acq$'\t'$rel$'\t'$class$'\t'$slot$'\t'$kind$'\t'$sysparams[pid]$'\t'$rc$'\t'"${$(_slot_wt)//[$'\t\n']/ }"$'\t'$cmd
  { syswrite -- "$line"$'\n' >> $SLOT_JOURNAL } 2>/dev/null
  return 0
}
# Epoch seconds with milliseconds; no printf (it writes "," under a locale with a decimal comma).
_slot_now() { local t=${EPOCHREALTIME/,/.}; print -r -- ${t%%.*}.${${t#*.}[1,3]} }

# Busy: an fcntl lock is held on the file, or an exec marker of the slot holds it (_slot_marked). The probe runs in a
# subshell (its own process): taking and dropping the lock there never touches a lock of this process. zsystem flock
# -t 0: 0 - free (taken, dropped on exit), 1 - busy.
_slot_busy() {
  SLOT_MARK=
  [[ -n $1 && -e $1 ]] || return 1
  ( zsystem flock -t 0 -f _slot_probe_fd "$1" ) 2>/dev/null; (( $? == 1 )) && return 0
  _slot_marked "$1"
}
# _slot_marked <slot> - 0 when an exec marker holds the slot, with the reason in SLOT_MARK: a marker whose name does not
# end in a group number (cannot be read - busy, to be safe), or one naming a group that lives. Markers exist only
# while commands run, so perl is started only then.
_slot_marked() {
  local f g gs=()
  for f in $1.exec.*(N); do
    g=${f##*.exec.}
    [[ $g == <2-> ]] || { SLOT_MARK="unreadable exec marker ${f:t}"; return 0 }
    gs+=$g
  done
  (( ${#gs} )) && perl $_SLOT_GROUP alive $gs || return 1
  SLOT_MARK="${1:t} held by the exec marker of a live process group (${(j:, :)gs})"
  return 0
}
# A lock this user cannot open for writing -> its path in $SLOT_BAD (return 0). zsystem flock opens the file for
# writing, and a failed open returns 1 - the same code as "busy": a slot file left by sudo (or by root in a container
# over a shared slot directory) counted as busy forever, an unwritable admit.lock was "admission lock busy" forever, and
# the job never got a slot and never learned why. The slot directory and its queue need writing too (files are created
# there). File tests only, no processes forked: it runs on every poll.
_slot_unwritable() {
  local f; SLOT_BAD=
  for f in $SLOTS_DIR $SLOTS_DIR/queue $SLOTS_DIR/admit.lock $SLOTS_DIR/queue.lock $SLOTS_DIR/medium.<->.lock(N) \
    $SLOTS_DIR/heavy.<->.lock(N) $SLOT_LEGACY_LOCK; do
    [[ -e $f && ! -w $f ]] && { SLOT_BAD=$f; return 0 }
  done
  return 1
}
_slot_unwritable_say() {
  print -u2 -r -- "slot_run: refused - $SLOT_BAD is not writable for this user (uid $UID): a slot lock is opened for writing, so it would count as busy forever${$(_slot_sandbox_why):-; fix its owner or mode (left by sudo or by root in a container?)}"
}
# Inside the codex sandbox (codex sets CODEX_SANDBOX) a role writes only its worktree, its task folder and /tmp: the slot
# directory is outside, whatever its owner or mode, and a role takes no slot until the conductor takes it for the role
# (part A2b). The refusal says so instead of pointing at the owner or mode; the refusal itself rests on the failed write.
_slot_sandbox_why() {
  [[ -n $CODEX_SANDBOX ]] && print -r -- "; this process runs in the codex sandbox (CODEX_SANDBOX=$CODEX_SANDBOX): the role sandbox does not include the slot directory; heavy steps on codex wait for A2b"
}
# A temporary file from a template (BSD and GNU mktemp).
_slot_tmp() { mktemp "${${TMPDIR:-/tmp}%/}/$1.XXXXXX" }

# -- Machine measurement: one module, two sources --------------------------------------------------------------------
# SLOT_OS picks the source (default from $OSTYPE: darwin or linux; anything else cannot be measured), SLOT_PROC is the
# /proc directory read on Linux; the tests point both at a fake machine (tests/slots-linux.test.sh).
#   quantity            macOS                                                 Linux (proc(5))
#   swap capacity, MB   vm.swapusage free + free space of /System/Volumes/VM  SwapFree / 1024 (/proc/meminfo, kB)
#   swap used, MB       vm.swapusage used                                     (SwapTotal - SwapFree) / 1024
#   free memory, %      memory_pressure "free percentage"                     MemAvailable * 100 / MemTotal
#   swapped out, MB     vm_stat Swapouts x its page size (monotonic)          pswpout (/proc/vmstat) x getconf PAGESIZE
# A reading that cannot be taken is EMPTY with its reason in SLOT_NM, never 0: a failing sysctl read as "capacity 0 MB"
# and the job waited forever. Linux has not been measured on hardware (no VM; U-16/U-17), and inside a container
# /proc/meminfo shows the memory of the host, not of the cgroup.

# _slot_meminfo -> the kB values of $SLOT_PROC/meminfo in the assoc _SLOT_MI; 1 with SLOT_NM when it cannot be read.
# No process forked ($(<file) is read by the shell itself).
typeset -gA _SLOT_MI
_slot_meminfo() {
  local f=$SLOT_PROC/meminfo l v
  _SLOT_MI=()
  [[ -f $f && -r $f ]] || { SLOT_NM="$f cannot be read"; return 1 }
  for l in "${(@f)$(<$f)}"; do v=${${l#*:}//[^0-9]/}; [[ $l == *:* && -n $v ]] && _SLOT_MI[${l%%:*}]=$v; done
  return 0
}
# _slot_mi_need <keys...> - all present in _SLOT_MI, else 1 with SLOT_NM
_slot_mi_need() {
  local k miss=()
  for k; do [[ -n $_SLOT_MI[$k] ]] || miss+=$k; done
  (( ${#miss} )) || return 0
  SLOT_NM="no ${(j:, :)miss} in $SLOT_PROC/meminfo"; return 1
}
# _slot_swap -> SLOT_SWF swap capacity in MB (and on Linux _SLOT_MI with SwapTotal); 1 with SLOT_NM when not measured.
_slot_swap() {
  local f d
  SLOT_SWF= SLOT_NM=
  case $SLOT_OS in
    darwin)
      f=$(sysctl -n vm.swapusage 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="free"){v=$(i+2); gsub("M","",v); gsub(",",".",v); printf "%d", v}}')
      [[ $f == <-> ]] || { SLOT_NM="sysctl vm.swapusage gave no free value"; return 1 }
      d=$(df -m /System/Volumes/VM 2>/dev/null | awk 'NR==2{print $4}'); [[ $d == <-> ]] || d=0
      SLOT_SWF=$(( f + d )) ;;
    linux)
      _slot_meminfo && _slot_mi_need SwapTotal SwapFree || return 1
      SLOT_SWF=$(( _SLOT_MI[SwapFree] / 1024 )) ;;
    *) SLOT_NM="unknown OS \"$SLOT_OS\" (SLOT_OS: darwin or linux)"; return 1 ;;
  esac
  return 0
}
# _slot_mem_sample -> "free% swap_used_MB swapped_out_MB", or "- <reason>" when any of the three cannot be read.
_slot_mem_sample() {
  local pct used so l pg=
  case $SLOT_OS in
    darwin)
      pct=$(memory_pressure 2>/dev/null | awk -F': ' '/free percentage/{gsub("%","",$2); print $2+0}')
      [[ $pct == <-> ]] || { print -r -- "- memory_pressure gave no free percentage"; return }
      used=$(sysctl -n vm.swapusage 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="used"){v=$(i+2); gsub("M","",v); gsub(",",".",v); printf "%d", v}}')
      [[ $used == <-> ]] || { print -r -- "- sysctl vm.swapusage gave no used value"; return }
      so=$(vm_stat 2>/dev/null | awk '/page size of/{for(i=1;i<=NF;i++) if($i=="of") ps=$(i+1)} /^Swapouts:/{gsub("\\.","",$2); so=$2}
        END{if (so != "" && ps != "") printf "%d", so*ps/1048576}')
      [[ $so == <-> ]] || { print -r -- "- vm_stat gave no Swapouts or page size"; return } ;;
    linux)
      _slot_meminfo && _slot_mi_need MemTotal MemAvailable SwapTotal SwapFree || { print -r -- "- $SLOT_NM"; return }
      (( _SLOT_MI[MemTotal] > 0 )) || { print -r -- "- MemTotal 0 in $SLOT_PROC/meminfo"; return }
      pct=$(( _SLOT_MI[MemAvailable] * 100 / _SLOT_MI[MemTotal] ))
      used=$(( (_SLOT_MI[SwapTotal] - _SLOT_MI[SwapFree]) / 1024 ))
      [[ -f $SLOT_PROC/vmstat && -r $SLOT_PROC/vmstat ]] || { print -r -- "- $SLOT_PROC/vmstat cannot be read"; return }
      for l in "${(@f)$(<$SLOT_PROC/vmstat)}"; do [[ $l == pswpout\ <-> ]] && { so=${l#pswpout }; break }; done
      [[ -n $so ]] || { print -r -- "- no pswpout in $SLOT_PROC/vmstat"; return }
      pg=$(getconf PAGESIZE 2>/dev/null); [[ $pg == <1-> ]] || { print -r -- "- getconf PAGESIZE failed"; return }
      so=$(( so * pg / 1048576 )) ;;
    *) print -r -- "- unknown OS \"$SLOT_OS\" (SLOT_OS: darwin or linux)"; return ;;
  esac
  print -r -- $pct $used $so
}

# Memory history: "epoch free% used_MB swapouts_MB" in <SLOTS_DIR>/mem.hist, last 15 minutes kept.
# Prints "min_free% swapouts_growth_MB used_growth_MB" over the window, "?" when the window is not covered by samples
# without gaps, "- <reason>" when the machine cannot be measured now (no sample is written).
_slot_third_stats() {
  local now=$EPOCHSECONDS h=$SLOTS_DIR/mem.hist smp
  smp=( $(_slot_mem_sample) )
  [[ $smp[1] == - ]] && { print -r -- "$smp"; return }
  print -r -- "$now $smp[1] $smp[2] $smp[3]" >> $h
  sort -n -k1,1 $h | awk -v now=$now -v win=$SLOT_THIRD_WINDOW -v gap=$SLOT_HIST_GAP '
    { t[++n]=$1; p[n]=$2; u[n]=$3; s[n]=$4 }
    END {
      # walk back from now without gaps > gap; the base is the newest sample not later than now-win
      base=0
      for (i=n; i>=1; i--) {
        if (i<n && t[i+1]-t[i] > gap) break
        if (t[i] <= now-win) { base=i; break }
      }
      if (!base) { print "?"; exit }
      min=p[base]; for (i=base; i<=n; i++) if (p[i]<min) min=p[i]
      printf "%d %d %d\n", min, s[n]-s[base], u[n]-u[base]
    }'
  awk -v now=$now '$1 >= now-900' $h > $h.tmp 2>/dev/null && mv -f $h.tmp $h
}

# Admission decision: the slot path goes to $SLOT_PICK (empty - refused), the reason to $SLOT_WHY.
# Busy medium/heavy counts go to $SLOT_M / $SLOT_H (the queues need them: "last slot of the ceiling", see slot_run).
_slot_pick() {
  local class=$1 m=0 h=0 legacy=0 f i
  SLOT_PICK= SLOT_WHY= SLOT_MARKS=
  # slots held by a marker are named in the waiting line (SLOT_MARKS): no holder may be alive for them
  for i in {1..$SLOT_MEDIUM_N}; do _slot_busy $SLOTS_DIR/medium.$i.lock && { (( m++ )); [[ -n $SLOT_MARK ]] && SLOT_MARKS+="; $SLOT_MARK"; }; done
  for i in {1..$_SLOT_HEAVY_MAX}; do _slot_busy $SLOTS_DIR/heavy.$i.lock && { (( h++ )); [[ -n $SLOT_MARK ]] && SLOT_MARKS+="; $SLOT_MARK"; }; done
  _slot_busy "$SLOT_LEGACY_LOCK" && legacy=1
  (( h += legacy ))
  SLOT_M=$m SLOT_H=$h
  # threshold 0 - the swap check is off (a machine without swap): nothing is measured. Not measured - one note per
  # process, and the slot is not held back (like env-check; U1 decision 4).
  if (( SLOT_SWAP_MIN_MB > 0 )); then
    if ! _slot_swap; then
      [[ -n $_SLOT_NM_SAID ]] || { print -u2 -r -- "slot_run: swap not measured ($SLOT_NM) - not checked"; _SLOT_NM_SAID=1 }
    elif (( SLOT_SWF < SLOT_SWAP_MIN_MB )); then SLOT_WHY="swap: capacity ${SLOT_SWF} MB < ${SLOT_SWAP_MIN_MB}"; return
    fi
  fi
  if (( m + h >= SLOT_TOTAL_MAX )); then SLOT_WHY="busy: medium $m + heavy $h = ceiling $SLOT_TOTAL_MAX"; return; fi
  if [[ $class == medium ]]; then
    for i in {1..$SLOT_MEDIUM_N}; do f=$SLOTS_DIR/medium.$i.lock; _slot_busy $f || { SLOT_PICK=$f; return; }; done
    SLOT_WHY="all $SLOT_MEDIUM_N medium slots busy"; return
  fi
  if (( h >= _SLOT_HEAVY_MAX )); then SLOT_WHY="all $_SLOT_HEAVY_MAX heavy slots busy"; (( legacy )) && SLOT_WHY+=" (including the legacy lock)"; return; fi
  if (( h == SLOT_HEAVY_N )); then
    # Linux: off unless SLOT_THIRD_FREE_PCT is set explicitly (U-15) - the 50 % was measured with memory_pressure on
    # macOS, and MemAvailable / MemTotal is a different measure, so the threshold does not carry over.
    if [[ $SLOT_OS == linux && -z $_SLOT_THIRD_SET ]]; then SLOT_WHY="$h heavy busy; extra slot: off on Linux (its threshold was measured with macOS memory_pressure; set SLOT_THIRD_FREE_PCT to switch it on with MemAvailable / MemTotal)"; return; fi
    local st=( $(_slot_third_stats) )
    if [[ $st[1] == - ]]; then SLOT_WHY="$h heavy busy; extra slot: memory not measured (${st[2,-1]}) - refused"; return; fi
    if [[ $st[1] == '?' ]]; then SLOT_WHY="$h heavy busy; extra slot: memory history still accumulating (${SLOT_THIRD_WINDOW} s)"; return; fi
    if (( st[1] < SLOT_THIRD_FREE_PCT )); then SLOT_WHY="$h heavy busy; extra slot: free ${st[1]}% < ${SLOT_THIRD_FREE_PCT}% (minimum over ${SLOT_THIRD_WINDOW} s)"; return; fi
    if (( st[2] > SLOT_THIRD_SWAP_GROW_MB )); then SLOT_WHY="$h heavy busy; extra slot: swap - ${st[2]} MB swapped out in ${SLOT_THIRD_WINDOW} s"; return; fi
    if (( st[3] > SLOT_THIRD_SWAP_GROW_MB )); then SLOT_WHY="$h heavy busy; extra slot: swap grew by ${st[3]} MB in ${SLOT_THIRD_WINDOW} s"; return; fi
  fi
  for i in {1..$_SLOT_HEAVY_MAX}; do f=$SLOTS_DIR/heavy.$i.lock; _slot_busy $f || { SLOT_PICK=$f; return; }; done
  SLOT_WHY="no free slot file"
}

# -- Waiting queue (FIFO) -------------------------------------------------------------------------------------------
# Without a queue the slot went to whoever polled first: a late waiter overtook one that had waited for 15 minutes, and
# a full run without a worker budget left the slot and queued again while single heavy jobs slipped past it.
# A waiter takes a ticket: file <SLOTS_DIR>/queue/<number, 10 digits> "class pid pid_start_time kind" (the number comes
# from the counter queue.seq; both are written only under queue.lock). There are two queues, one per class (medium,
# heavy), with shared numbers. Only the FIRST live ticket of its class may take a slot; those behind it wait even if
# they would pass:
#  * when the first is a full run (SLOT_KIND=full, guards-all.sh) with no worker budget and no adaptive neighbour
#    (slot_guard_plan would return "0 0"), it does not take the slot, but single heavy jobs behind it do not pass
#    either: it is never starved; a run of kind "whole" admitted on the whole budget reserves it in <slot>.whole before
#    its ticket goes, so a single heavy job that takes the next slot right after cannot bump it back to the queue;
#  * the first of its class may take the last slot of the shared ceiling (medium + heavy = SLOT_TOTAL_MAX - 1) only if
#    the head of the OTHER queue (its first priority ticket, else its first ticket) with a smaller number cannot take
#    it right now.
# Priority (SLOT_PRIORITY=1: guards-all.sh --priority, the full run of a train and its attribution - scripts/train.js;
# never inferred from a name): the ticket carries a fifth field "priority", and a priority ticket is ahead of every
# ticket without it in its class; among themselves both keep the order of their numbers. Only an explicit flag sets it;
# nothing is pre-empted (a job holding a slot runs to its end), and the last slot of the shared ceiling still goes by
# number. The command does not inherit it. A waiter of an older copy of the plugin on the same slot directory ignores
# the field and takes the head by number (README, "Memory slots").
# Any waiter removes tickets of dead waiters (no pid, or the pid was reused - a different start time) under admit.lock;
# on TERM/INT/HUP a trap removes its own ticket. SLOT_RETRY_RC=<code>: the command exited with that code - back to the
# queue with the SAME number (guards-all.sh: 75 - the budget was taken between admission and start).

_slot_pstart() { local s; s=$(LC_ALL=C ps -o lstart= -p $1 2>/dev/null) || return 1; print -r -- ${(j::)${=s}} }

# Under admit.lock: remove tickets of dead waiters.
_slot_q_clean() {
  local f t
  for f in $SLOTS_DIR/queue/<->(N); do
    t=( $(<$f) )
    [[ -n $t[2] ]] && kill -0 $t[2] 2>/dev/null && [[ "$(_slot_pstart $t[2])" == $t[3] ]] && continue
    rm -f $f
  done
}

# Ticket (number $1 or a new one; $4 - optional extra field, the worktree of a stand ticket) -> path in $SLOT_QF. Under its own short lock queue.lock, not admit.lock: admit.lock
# is held while a slot is chosen (memory_pressure, ps, the busy probes - up to a second), and a waiter that came earlier but hit
# it got a number after the one that came next. The ticket file goes through tmp + mv: the cleaner (under admit.lock)
# never sees a half-written ticket and never takes it for a dead one.
_slot_q_take() {
  local num=$1 class=$2 kind=$3 extra=$4 pid=$sysparams[pid] seq=0 qfd tmp
  zsystem flock -t 30 -i 0.02 -f qfd $SLOTS_DIR/queue.lock || return 1
  if [[ -z $num ]]; then
    [[ -s $SLOTS_DIR/queue.seq ]] && seq=$(<$SLOTS_DIR/queue.seq); [[ $seq == <-> ]] || seq=0
    num=$(( seq + 1 ))
    print -r -- $num > $SLOTS_DIR/queue.seq.tmp && mv -f $SLOTS_DIR/queue.seq.tmp $SLOTS_DIR/queue.seq
  fi
  SLOT_QF=$SLOTS_DIR/queue/${(l:10::0:)num}; tmp=$SLOTS_DIR/queue/.tmp.$pid
  print -r -- "$class $pid $(_slot_pstart $pid) $kind${extra:+ $extra}" > $tmp && mv -f $tmp $SLOT_QF
  zsystem flock -u $qfd
}

# Under admit.lock: position of ticket $1 in the queue of class $2 -> $SLOT_QPOS; the head of the other queue ->
# $SLOT_QOTHER ("path class kind", empty - none; only medium and heavy share the ceiling, so a stand ticket is never
# the other queue - scripts/stand.sh); the head of my queue -> $SLOT_QHEAD. A head is the first priority ticket of its
# queue, or its first ticket when it has no priority one: the last slot of the ceiling is weighed between the two heads
# (a ticket that is not a head never goes, and yielding to it left the slot idle - each head yielding to the other).
_slot_q_where() {
  local me=$1 class=$2 f t mp= ph= nh= oc= oph= onh=
  SLOT_QPOS=0 SLOT_QOTHER= SLOT_QHEAD=
  case $class in medium) oc=heavy;; heavy) oc=medium;; esac
  [[ -s $me ]] && { t=( $(<$me) ); [[ $t[1] != stand && $t[5] == priority ]] && mp=1; }
  for f in $SLOTS_DIR/queue/<->(N); do       # the glob is sorted by name = by number
    t=( $(<$f) )
    if [[ $t[1] == $class ]]; then
      # ahead of me: a priority ticket with a number up to mine, or any priority ticket if mine is plain, or a plain
      # ticket up to mine if mine is plain (a stand ticket's fifth field is its worktree, never a priority)
      if [[ $t[1] != stand && $t[5] == priority ]]; then
        [[ -z $ph ]] && ph="${f:t} $t[4] priority pid $t[2]"
        [[ -z $mp || ! $f > $me ]] && (( SLOT_QPOS++ ))
      else
        [[ -z $nh ]] && nh="${f:t} $t[4] pid $t[2]"
        [[ -z $mp && ! $f > $me ]] && (( SLOT_QPOS++ ))
      fi
    elif [[ -n $oc && $t[1] == $oc ]]; then
      if [[ $t[5] == priority ]]; then [[ -z $oph ]] && oph="$f $t[1] $t[4]"
      else [[ -z $onh ]] && onh="$f $t[1] $t[4]"
      fi
    fi
  done
  SLOT_QHEAD=${ph:-$nh} SLOT_QOTHER=${oph:-$onh}
  # only a smaller number than mine matters for the other head (by number, priority or not: decision 6 of p-runq)
  [[ -n $SLOT_QOTHER && ${${=SLOT_QOTHER}[1]} > $me ]] && SLOT_QOTHER=
}

# Under admit.lock: may the first of the queue of class $1, kind $2, take a slot now -> $SLOT_PICK / $SLOT_WHY.
# Kind "whole" is a full run whose runner sets its own workers (guardCommand without {jobs}): it is counted as the
# whole budget, so it is admitted only when its budget is the whole GUARDS_JOBS_ALONE. $3 "priority": the train's
# budget (slot_guard_plan, "Priority").
_slot_admit() {
  local class=$1 kind=$2 prio=$3 sc n
  _slot_pick $class
  [[ -n $SLOT_PICK && $class == heavy && $kind == (full|whole) ]] || return 0
  sc=( $(_slot_heavy_scan $SLOT_PICK $prio) )
  n=$(slot_jobs_budget $sc[1] $sc[2] $(( sc[3] + sc[5] )) $sc[6])
  if [[ $kind == whole ]]; then
    (( n >= GUARDS_JOBS_ALONE )) || SLOT_PICK= SLOT_WHY="$(slot_whole_why $n)"
  elif (( n == 0 && sc[4] == 0 )); then
    SLOT_PICK= SLOT_WHY="full run: neighbouring full runs hold the whole budget of $GUARDS_JOBS_ALONE workers until they end - waiting for workers outside the slot, first in the queue"
  fi
}
# slot_whole_why <budget now> -> why a full run without {jobs} waits
slot_whole_why() { print -r -- "full run without {jobs}: the runner sets its own workers and is counted as the whole budget of $GUARDS_JOBS_ALONE workers, $1 free now while other heavy jobs run - waiting outside the slot, first in the queue" }

# slot_run <class> <command...> - waits for a slot (in the queue by ticket), holds it for the command, returns its code.
slot_run() {
  local class=$1; shift
  [[ $class == (medium|heavy) ]] || { print -u2 "slot_run: class must be medium|heavy, not \"$class\""; return 64; }
  if [[ -n $CODIS_SLOT_HELD ]]; then _slot_nested $class "$@"; local nrc=$?; (( nrc != 200 )) && return $nrc; fi
  local got slot fd holder rc why t0=$EPOCHSECONDS said=0 nap= hrc
  got=$(_slot_tmp slotgot) || { print -u2 -r -- "slot_run: no temporary file in ${TMPDIR:-/tmp} (mktemp failed)"; return 73; }
  local kind=${SLOT_KIND:-single} retry=${SLOT_RETRY_RC:-} qnum= qf= pos=0 m h o treq=$(_slot_now) tacq= jslot= jcmd=( "$@" )
  local prio=
  case ${SLOT_PRIORITY:-0} in 0) ;; 1) prio=priority;; *) print -u2 -r -- "slot_run: SLOT_PRIORITY must be 0 or 1, not \"$SLOT_PRIORITY\""; return 64;; esac
  if _slot_unwritable; then _slot_unwritable_say; rm -f $got; _slot_journal $treq - $(_slot_now) $class - $kind 77 "${jcmd[@]}"; return 77; fi
  # Linux swap smaller than the threshold (SwapTotal / 1024 < SLOT_SWAP_MIN_MB; SwapTotal 0 - no swap, a cloud VM) while
  # a slot needs swap capacity: SwapFree never exceeds SwapTotal and Linux swap does not grow by itself, so no slot would
  # ever be given - refuse at once with the numbers (78: the threshold does not suit this machine; U1 decision 3 and the
  # coordinator's decision of 2026-10-21 after review 1), never wait forever. A 4 GiB swap is 4194300 kB = 4095 MB (its
  # header page), above the default 4000; compared as read, never rounded up.
  if (( SLOT_SWAP_MIN_MB > 0 )) && [[ $SLOT_OS == linux ]] && _slot_swap && (( _SLOT_MI[SwapTotal] / 1024 < SLOT_SWAP_MIN_MB )); then
    local swmb=$(( _SLOT_MI[SwapTotal] / 1024 ))
    local mem="MemTotal ${_SLOT_MI[MemTotal]:+$(( _SLOT_MI[MemTotal] / 1024 ))} MB, MemAvailable ${_SLOT_MI[MemAvailable]:+$(( _SLOT_MI[MemAvailable] / 1024 ))} MB"
    if (( _SLOT_MI[SwapTotal] == 0 )); then
      print -u2 -r -- "codis-agents slots: refused - this machine has no swap (SwapTotal 0 kB in $SLOT_PROC/meminfo; $mem), but every slot needs swap capacity SLOT_SWAP_MIN_MB = $SLOT_SWAP_MIN_MB MB ($_SLOT_SWAP_FROM) and would wait forever; on a machine without swap set swapMinMB 0 in the machine file or run with SLOT_SWAP_MIN_MB=0 (swap check off), or add swap"
    else
      print -u2 -r -- "codis-agents slots: refused - the swap of this machine is smaller than the threshold (SwapTotal ${_SLOT_MI[SwapTotal]} kB = $swmb MB in $SLOT_PROC/meminfo; $mem), but every slot needs swap capacity SLOT_SWAP_MIN_MB = $SLOT_SWAP_MIN_MB MB ($_SLOT_SWAP_FROM) and would wait forever (SwapFree never exceeds SwapTotal); set SLOT_SWAP_MIN_MB to $swmb or less (swapMinMB in the machine file, or the variable, which wins; 0 switches the swap check off), or add swap"
    fi
    rm -f $got; _slot_journal $treq - $(_slot_now) $class - $kind 78 "${jcmd[@]}"; return 78
  fi
  # The admission lock, the queue folder and its lock are opened here for writing (append: an existing lock keeps its
  # holders). One that cannot be created or opened - a slot directory under a regular file, or outside the write roots
  # of a sandbox (a check of a commit under codex sandbox: its home is not a root, and an existing slot directory there
  # is read only whatever its mode) - is the same refusal as an unwritable lock: zsystem flock would read the failed
  # open as "busy" and the job would wait forever.
  if ! { : >> $SLOTS_DIR/admit.lock && mkdir -p $SLOTS_DIR/queue && : >> $SLOTS_DIR/queue.lock } 2>/dev/null; then
    print -u2 -r -- "slot_run: refused - $SLOTS_DIR cannot be written by this process (admit.lock, queue/ or queue.lock cannot be created or opened for writing): a slot lock that cannot be opened would count as busy forever${$(_slot_sandbox_why):-; inside a sandbox the slot directory is not among its write roots}"
    rm -f $got; _slot_journal $treq - $(_slot_now) $class - $kind 77 "${jcmd[@]}"; return 77
  fi
  # The trap is set before the holder starts. No holder - stop the pause, remove the ticket and exit 143 at once; a
  # holder - TERM to it (it stops the command's group, see the header) and the code below waits for it: the slot is
  # given only after the group is gone. A second signal sends TERM again, which changes nothing.
  local killed=0
  trap 'killed=1; if [[ -n $holder ]]; then kill -TERM $holder 2>/dev/null; else [[ -n $nap ]] && kill $nap 2>/dev/null; [[ -n $qf ]] && rm -f $qf; rm -f $got; _slot_journal $treq - $(_slot_now) $class - $kind 143 "${jcmd[@]}"; exit 143; fi' INT TERM HUP
  : > $SLOTS_DIR/queue.lock
  _slot_q_take "" $class $kind $prio && { qf=$SLOT_QF; qnum=$(( 10#${qf:t} )); }   # the number is given on arrival
  while true; do
    while true; do
      # a lock turned unwritable while we wait (a sudo job started meanwhile) - the same refusal
      if _slot_unwritable; then
        _slot_unwritable_say; [[ -n $qf ]] && rm -f $qf; rm -f $got
        _slot_journal $treq - $(_slot_now) $class - $kind 77 "${jcmd[@]}"; return 77
      fi
      if zsystem flock -t 30 -i 0.1 -f fd $SLOTS_DIR/admit.lock; then
        _slot_q_clean
        # no ticket (a retry after SLOT_RETRY_RC, or it was cleaned) - the same number; no queue.lock on arrival - a new one
        if [[ -z $qf || ! -e $qf ]]; then _slot_q_take "$qnum" $class $kind $prio && { qf=$SLOT_QF; qnum=$(( 10#${qf:t} )); }; fi
        slot= why=
        if [[ -z $qf ]]; then pos=0; why="no ticket - the queue lock (queue.lock) is busy"
        elif _slot_q_where $qf $class; pos=$SLOT_QPOS; (( pos > 1 )); then
          why="$(( pos - 1 )) ahead; the first is ticket ${SLOT_QHEAD}"
        else
          _slot_admit $class $kind $prio; slot=$SLOT_PICK; why=$SLOT_WHY; [[ -n $slot ]] || why+=$SLOT_MARKS
          m=$SLOT_M h=$SLOT_H
          if [[ -n $slot && -n $SLOT_QOTHER ]] && (( m + h + 1 >= SLOT_TOTAL_MAX )); then
            o=( ${=SLOT_QOTHER} )
            _slot_admit $o[2] $o[3]
            if [[ -n $SLOT_PICK ]]; then
              why="leaving the last slot of ceiling $SLOT_TOTAL_MAX to an earlier waiter ($o[2], ticket ${o[1]:t})"; slot=
            fi
          fi
        fi
        if [[ -n $slot ]]; then
          # the slot was found free under admit.lock: every marker left on it names a dead group (and a half-written
          # one a dead writer) - removed before the holder starts, so it never meets a marker of its own command; the
          # code files of those groups (written by a leader whose holder was gone) go with them
          rm -f $slot.exec.*(N) $slot.exectmp.*(N) $slot.rc.*(N) $slot.rctmp.*(N)
          : > $got; rm -f $got.rc; : >> $slot   # zsystem flock does not create the file; created here, never by the holder
          # The holder (scripts/slot-holder.zsh, in a group of its own): lock (-t 0, busy -> 75), got-file, the command
          # in a group of its own, its code. kind/retry/priority are not for the children.
          SLOT_KIND= SLOT_RETRY_RC= SLOT_PRIORITY= SLOT_LABEL= SLOT_PATH=$slot perl $_SLOT_GROUP lead zsh $_SLOTS_HERE/slot-holder.zsh "$got" "$slot" "$@" 0<&0 &
          holder=$!
          while [[ ! -s $got ]] && kill -0 $holder 2>/dev/null; do sleep 0.1; done
          if [[ -s $got ]]; then
            tacq=${${=$(<$got)}[2]}; [[ -n $tacq ]] || tacq=$(_slot_now)   # the holder's own start time
            jslot=${${slot:t:r}##*.}
            print -r -- "$class $$ $(date '+%F %T') $*" > $slot.who
            rm -f $slot.jobs $slot.limit $slot.limit.active $slot.whole   # numbers of the previous holder (slot_guard_plan) are not inherited
            # kind whole was admitted on the whole budget: reserve it now, under admit.lock, before the ticket goes. A
            # single heavy job behind it may take the next slot at once (as next to a fixed run), and the run's own plan
            # in the slot would then see a neighbour and give 0 - back to the queue behind that job, over and over.
            if [[ $kind == whole ]]; then
              print -r -- $GUARDS_JOBS_ALONE > $slot.whole; print -r -- "fixed $GUARDS_JOBS_ALONE${prio:+ priority}" > $slot.jobs
            fi
            rm -f $qf; qf=                                     # ticket used - the next in the queue is now first
            zsystem flock -u $fd
            break
          fi
          _slot_holder_rc $holder $got; hrc=$REPLY; holder=
          if (( killed || hrc != 75 )); then
            # signalled before the command started, or the holder could not start (no group): nothing ran
            (( killed )) && hrc=143
            (( hrc == 143 )) || print -u2 -r -- "slot_run: the slot holder exited $hrc before the command started"
            zsystem flock -u $fd; [[ -n $qf ]] && rm -f $qf; rm -f $got $got.rc
            _slot_journal $treq - $(_slot_now) $class - $kind $hrc "${jcmd[@]}"; trap - INT TERM HUP; return $hrc
          fi
          why="slot $slot was taken first"   # lost the race for the file (75: held by a waiter without a ticket) - again
        fi
        zsystem flock -u $fd
      else why="admission lock busy"; fi
      if (( EPOCHSECONDS - said >= SLOT_SAY )); then
        print -r -- "waiting for slot $class, position ${pos} in queue ($(( EPOCHSECONDS - t0 )) s): $why"
        said=$EPOCHSECONDS
      fi
      # in the background, so that a signal stops the wait at once (the trap kills the pause)
      sleep $SLOT_POLL & nap=$!; wait $nap; nap=
    done
    # a trapped signal interrupts `wait`: wait again while the holder lives (it is stopping the command)
    _slot_holder_rc $holder $got; rc=$REPLY
    (( killed )) && rc=143
    holder=
    _slot_journal $treq $tacq $(_slot_now) $class $jslot $kind $rc "${jcmd[@]}"
    treq=$(_slot_now)
    [[ -n $retry ]] && (( rc == retry && ! killed )) || break
    # back to the queue with the same number at once: during a pause without a ticket a late waiter would slip past
    _slot_q_take "$qnum" $class $kind $prio && qf=$SLOT_QF
  done
  trap - INT TERM HUP
  rm -f $got $got.rc
  return $rc
}

# _slot_holder_rc <holder pid> <got-file> - REPLY: the holder's code, once it is gone. The holder writes it to
# <got-file>.rc before it exits (scripts/slot-holder.zsh); that file is the source, because zsh's `wait` hands a stop
# (145) and a continue (19) of a background child to the caller before its exit (zsh 5.9, p-slot-rc19 diagnosis), so
# after a SIGSTOP + SIGCONT to the holder's group its first answer is not the code. `wait` is called while the holder
# lives (a trapped signal interrupts it) and, without the file (the holder killed by KILL), repeated until "not a
# child": the last status before it is the holder's.
_slot_holder_rc() {
  local h=$1 f=$2.rc e=$2.wait s v last=
  while true; do
    : > $e; wait $h 2>$e; s=$?
    [[ -s $e ]] && break
    last=$s
  done
  rm -f $e
  if [[ -f $f ]] && v=$(<$f) && [[ $v == <0-255> ]]; then REPLY=$v; else REPLY=${last:-127}; fi
}

# _slot_nested <class> <command...> - the command inside a slot this process already holds (CODIS_SLOT_HELD, see the
# header): its code, or 64 (refused), or 200 - the variable names a slot of another directory and does not apply.
_slot_nested() {
  local class=$1 hc=${CODIS_SLOT_HELD%% *} hp=${CODIS_SLOT_HELD#* } mg nreq rc; shift
  [[ $hp != $CODIS_SLOT_HELD && ${hp:h:A} == ${SLOTS_DIR:A} ]] || return 200
  mg=$(perl $_SLOT_GROUP pgrp 2>/dev/null)
  if [[ $mg != <2-> || ! -e $hp.exec.$mg ]]; then
    print -u2 -r -- "slot_run: refused - CODIS_SLOT_HELD=$CODIS_SLOT_HELD, but ${hp:t} has no exec marker of my process group ${mg:-?}: a second ticket would wait behind the held slot forever"
    return 64
  fi
  if [[ $hc != (medium|heavy) || ( $hc == medium && $class == heavy ) ]]; then
    print -u2 -r -- "slot_run: refused - the held $hc slot ${hp:t} is too small a class for $class (CODIS_SLOT_HELD=$CODIS_SLOT_HELD)"
    return 64
  fi
  nreq=$(_slot_now)
  SLOT_PATH=$hp "$@"; rc=$?
  _slot_journal $nreq $nreq $(_slot_now) $class ${${hp:t:r}##*.} nested $rc "$@"
  return $rc
}

# Is a command argument a guard file marked exclusive (a guard that shares a fixed port, a temp dir or a docker project
# with others and must run alone): its file name matches one of GUARDS_EXCL_GLOB, and it has a line
# `<GUARDS_EXCL_MARKER> guards:exclusive — <reason>` (blanks around the marker allowed, the reason not empty). The
# marker is taken literally (a parameter on the right of == is not a pattern unless ${~...}); the globs are patterns.
slot_is_exclusive_guard() {
  setopt localoptions extendedglob
  local a g l m=$GUARDS_EXCL_MARKER hit
  [[ -n $m ]] || return 1
  for a in "$@"; do
    [[ -f $a ]] || continue
    hit=0; for g in ${(f)GUARDS_EXCL_GLOB}; do [[ -n $g && ${a:t} == ${~g} ]] && { hit=1; break }; done
    (( hit )) || continue
    for l in "${(@f)$(<$a)}"; do
      [[ $l == [[:space:]]#${m}[[:space:]]#guards:exclusive[[:space:]]##—[[:space:]]##[^[:space:]]* ]] && return 0
    done
  done
  return 1
}

# -- Workers of a full guard run -------------------------------------------------------------------------------------
# A full run holds ONE heavy slot. Workers of all full runs together are at most GUARDS_JOBS_ALONE (6): the only heavy
# job -> 6; another heavy job -> at most GUARDS_JOBS_SHARED (3), and with k full runs at most 6/k; and never more than
# what is left of the budget: 6 minus what the neighbours ALREADY hold. Choosing only by "is the second slot busy" gave
# 6 + 3 = 9 when an old runner came first alone (its worker count fixed for the whole run).
# A neighbour writes what it holds next to its slot (slot_run deletes these files when it takes the slot):
#   <slot>.jobs = "fixed N"  - a runner without an adaptive limit, N workers until the end (N = 0 - still waiting);
#               = "adaptive" - a runner with an adaptive limit: the limit in <slot>.limit, running guards in
#                 <slot>.limit.active (written by the runner itself). Such a neighbour counts as max(limit, running):
#                 its limit drops at once, while the guards already running finish.
#   A full run without .jobs (recognised by "guards-all" in <slot>.who) and the legacy lock - worker count unknown,
#   counted as the ceiling 6.
# A newcomer with no budget (0) waits: inside the slot if there is an adaptive neighbour (it will see the newcomer and
# shed workers), outside the slot if the neighbours have fixed counts (holding the slot would be wasted).
# Priority (p-runner-share; guards-all.sh --priority - the full run of a train and its attribution, here and on the
# remote runner): the train goes first in the worker budget too, not only in the queue. A full run with the priority
# marks its share "fixed N priority" / "adaptive priority". Between a run with the priority and one without it:
#   * the run without it yields: the priority neighbour's claim is subtracted from its budget whole - ALONE for an
#     adaptive one, whatever its limit or running guards now (it grows to the whole budget at its next re-evaluation;
#     subtracting only max(limit, running) froze a train that started next to a selection at that share), N of a
#     fixed one - and the priority neighbour never counts as one it waits for in the slot (it does not shed);
#     it neither halves its share. So a selection that comes while the train runs waits outside the slot, first in the
#     queue, or takes what is left; a running one re-evaluates down to 1 (an adaptive runner reads 0 as no limit);
#   * the run with the priority counts a neighbour without it only by what it cannot give back at once: max(its limit,
#     its running guards) (adaptive; the limit because a selection that has just planned starts that many before its
#     runner writes the running count - at most one SLOT_POLL of the train's time; no limit - it waits and holds nothing)
#     or its fixed N - nothing running is stopped - and never shares with it; an adaptive one counts as a neighbour
#     that sheds (the train waits for it in the slot).
# Runs of the same priority (two trains, or no priority anywhere) share as before; a single heavy job (not a full run)
# and the legacy lock are not full runs and count as before for both. The budget is GUARDS_JOBS_ALONE (slots.jobsAlone
# of the machine file) - on the runner its own.

# _slot_heavy_scan <my slot> [priority] -> "other_heavy full_runs sum_fixed adaptive_neighbours sum_adaptive held"
#   the first five count the neighbours I share with (as before); held - workers of neighbours of the other priority
#   (see above), subtracted from my budget only
_slot_heavy_scan() {
  local me=$1 mp=${2:+1} i f others=0 full=0 fx=0 ad=0 adnow=0 held=0 j a l n np
  for i in {1..$_SLOT_HEAVY_MAX}; do
    f=$SLOTS_DIR/heavy.$i.lock; [[ $f == $me ]] && continue
    _slot_busy $f || continue
    if [[ -s $f.jobs ]]; then
      j=( $(<$f.jobs) ); np=
      [[ $j[-1] == priority ]] && np=1
      if [[ $np != $mp ]]; then
        # a full run of the other priority: never shared with, only subtracted
        if [[ $j[1] == fixed ]]; then n=${j[2]}; [[ $n == <-> ]] || n=$GUARDS_JOBS_ALONE; (( held += n ))
        elif [[ -n $mp ]]; then
          # it yields: max(limit, running) - the limit too, since a selection that has just planned starts that many
          # before its runner writes .limit.active (counting only running guards let both start the whole budget);
          # no limit - it waits in its slot and holds nothing. It sheds: I wait for it in the slot
          a=0 l=0
          [[ -s $f.limit.active ]] && a=$(<$f.limit.active); [[ $a == <-> ]] || a=$GUARDS_JOBS_ALONE
          [[ -s $f.limit ]] && l=$(<$f.limit); [[ $l == <-> ]] || l=$GUARDS_JOBS_ALONE
          (( held += (a > l ? a : l), ad++ ))
        else (( held += GUARDS_JOBS_ALONE ))                     # an adaptive train grows to the whole budget: I yield all of it
        fi
        continue
      fi
      (( others++ ))
      if [[ $j[1] == fixed ]]; then (( full++, fx += ${j[2]:-$GUARDS_JOBS_ALONE} ))
      else
        a=0 l=0
        [[ -s $f.limit.active ]] && a=$(<$f.limit.active)
        [[ -s $f.limit ]] && l=$(<$f.limit)
        [[ $a == <-> ]] || a=$GUARDS_JOBS_ALONE; [[ $l == <-> ]] || l=$GUARDS_JOBS_ALONE
        (( full++, ad++, adnow += (a > l ? a : l) ))
      fi
    elif [[ -f $f.who ]] && grep -q ' guards-all ' $f.who; then
      # a full run that has not written its share yet: it plans after me (under admit.lock) and sees mine; for a run
      # with the priority it counts as a single heavy job until then (an adaptive train takes the rest at its next
      # re-evaluation), for one without - as before, the ceiling
      (( others++ ))
      [[ -n $mp ]] || (( full++, fx += GUARDS_JOBS_ALONE ))
    else (( others++ ))
    fi
  done
  _slot_busy "$SLOT_LEGACY_LOCK" && (( others++, full++, fx += GUARDS_JOBS_ALONE ))
  print -r -- $others $full $fx $ad $adnow $held
}

# slot_jobs_budget <other_heavy> <neighbour_full_runs> <their_workers> [held] -> workers for me (0 - wait)
#   held: workers of neighbours of the other priority (_slot_heavy_scan), subtracted from the budget, no share with them
slot_jobs_budget() {
  local others=$1 full=$2 used=$3 held=${4:-0} s r
  if (( others == 0 )); then s=$GUARDS_JOBS_ALONE
  else s=$(( GUARDS_JOBS_ALONE / (full + 1) )); (( s > GUARDS_JOBS_SHARED )) && s=$GUARDS_JOBS_SHARED
  fi
  r=$(( GUARDS_JOBS_ALONE - used - held )); (( r < 0 )) && r=0
  print -r -- $(( s < r ? s : r ))
}

# slot_guard_plan <my slot> <fixed|whole|adaptive> <start|run> [priority] -> "workers_for_me adaptive_neighbours"
# Under the admission lock: two newcomers do not count the same remainder. Writes my share for the neighbours:
# fixed -> "fixed N"; whole (a runner without {jobs}) -> "fixed GUARDS_JOBS_ALONE" when the whole budget is mine (reserved
# at admission in <slot>.whole, or no other heavy job now), else "fixed 0" and "0 0" (wait outside the slot); adaptive -> "adaptive" and the limit in <slot>.limit (at start only when N >= 1; mid-run at least
# 1: the runner reads 0 as "no limit"). With the train's priority (4th argument "priority") the share ends in
# " priority" ("fixed N priority", "adaptive priority"). No lock within 30 s - 0 (wait), nothing written.
slot_guard_plan() {
  local me=$1 mode=$2 phase=$3 pr=${4:+ priority} fd n=0 ad=0 sc
  if zsystem flock -t 30 -f fd $SLOTS_DIR/admit.lock 2>/dev/null; then
    sc=( $(_slot_heavy_scan $me ${4:+priority}) )
    n=$(slot_jobs_budget $sc[1] $sc[2] $(( sc[3] + sc[5] )) $sc[6]); ad=$sc[4]
    # whole: the budget reserved at admission (<slot>.whole, slot_run) is mine, whoever came after it. Without the
    # reservation: an adaptive neighbour sheds only to its share, never to 0, so waiting in the slot cannot help - "0 0"
    if [[ $mode == whole ]]; then
      if [[ -s $me.whole && $(<$me.whole) == $GUARDS_JOBS_ALONE ]]; then n=$GUARDS_JOBS_ALONE
      elif (( n < GUARDS_JOBS_ALONE )); then n=0
      fi
      ad=0
    fi
    if [[ $mode == (fixed|whole) ]]; then print -r -- "fixed $n$pr" > $me.jobs
    else
      print -r -- "adaptive$pr" > $me.jobs
      [[ $phase == run ]] && (( n < 1 )) && n=1
      (( n >= 1 )) && print -r -- $n > $me.limit.tmp && mv -f $me.limit.tmp $me.limit
    fi
    zsystem flock -u $fd
  fi
  print -r -- $n $ad
}

# A guard marked exclusive runs under the exclusive lock, waiting out loud (`lockf -k` without -t waited silently
# while holding a heavy slot). Attempts every SLOT_SAY s; a marker file tells "lock not given" (75 from the utility)
# apart from the command's own exit code. The lock is flock(2) (see the header): lockf(1) -k -t <s>, or flock(1)
# -o (the command does not inherit the lock) -w <s> -E 75. The command gets GUARDS_EXCLUSIVE_HELD (_slot_excl_mark):
# a heavy.sh of an exclusive guard inside it runs without taking the lock again (slot_exclusive_held).
slot_exclusive_run() {
  local m rc t0=$EPOCHSECONDS treq=$(_slot_now) tacq tool w=${SLOT_SAY%.*} pre held=$(_slot_excl_mark)
  for tool in ${=SLOT_EXCL_TOOLS} ''; do [[ -n $tool && -x $tool ]] && break; done
  if [[ -z $tool ]]; then
    print -u2 -r -- "codis-agents slots: refused - the exclusive lock $GUARDS_EXCLUSIVE_LOCK is a flock(2) lock (the project runner takes it with lockf or flock), but none of SLOT_EXCL_TOOLS is executable ($SLOT_EXCL_TOOLS); install util-linux (flock) or set SLOT_EXCL_TOOLS"
    return 72
  fi
  if [[ ${tool:t} == *flock ]]; then pre=( $tool -o -w ${w:-0} -E 75 ); else pre=( $tool -k -t ${w:-0} ); fi
  m=$(_slot_tmp exclgot) || { print -u2 -r -- "slot_exclusive_run: no temporary file in ${TMPDIR:-/tmp} (mktemp failed)"; return 73; }
  rm -f $m
  while true; do
    GUARDS_EXCLUSIVE_HELD=$held $pre "$GUARDS_EXCLUSIVE_LOCK" zsh -c 'zmodload zsh/datetime; t=${EPOCHREALTIME/,/.}; print -r -- ${t%%.*}.${${t#*.}[1,3]} > "$1"; shift; exec "$@"' excl $m "$@" 0<&0
    rc=$?
    if [[ -e $m ]]; then
      tacq=$(<$m); rm -f $m
      _slot_journal $treq ${tacq:--} $(_slot_now) exclusive - single $rc "$@"
      return $rc
    fi
    (( rc == 75 )) || return $rc
    print -r -- "waiting for the exclusive lock ($(( EPOCHSECONDS - t0 )) s): $GUARDS_EXCLUSIVE_LOCK is held by another exclusive guard"
  done
}

# "<lock path> <process group>" of the caller: the lock slot_exclusive_run holds for its command, and the group the
# command runs in (lockf/flock keep the group; perl inherits it). Nothing when the group cannot be read.
_slot_excl_mark() { local g; g=$(perl $_SLOT_GROUP pgrp 2>/dev/null) && [[ $g == <1-> ]] && print -r -- "$GUARDS_EXCLUSIVE_LOCK $g" }
# 0 when the caller runs under the exclusive lock slot_exclusive_run took up the process: GUARDS_EXCLUSIVE_HELD names
# this lock path and this process group. The lock is flock(2): a second open of the file in another process waits for
# the first holder, its own ancestor, forever (G30). A value from elsewhere - another group (an outer shell, a command
# that left the group with setsid), another lock path, an empty one - does not match, and the lock is taken as before.
slot_exclusive_held() { local v; [[ -n $GUARDS_EXCLUSIVE_HELD ]] && v=$(_slot_excl_mark) && [[ -n $v && $GUARDS_EXCLUSIVE_HELD == "$v" ]] }
