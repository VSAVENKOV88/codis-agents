#!/bin/zsh
# tests:quiet - commands of 1.5 s stopped and continued by signals at fixed moments; timings stretch under load
# The code of a slot command reaches heavy.sh / medium.sh and the journal as the command's own exit code, whatever
# SIGSTOP / SIGCONT its process group or its holder's group got meanwhile. zsh 5.9 hands every recorded state change of
# a background child to `wait` one by one (stopped: 145, continued: 19, then the exit), so a code taken from the first
# `wait` after the child is gone is 19 or 145. The code comes from waitpid(2) instead: `slot-group.pl run` leads the
# command's group, waits for the command and writes its code to <slot>.rc.<pgid>; the holder writes its own code to
# <got-file>.rc for slot_run. Without a code file (the leader or the holder killed by KILL) `wait` is repeated until
# "not a child", and the last status before it is the code. A temporary slot directory and a fake machine.
#   usage: tests/slots-rc.test.sh   (SLOTS_H=<dir with slots.zsh/heavy.sh/...> - check other copies)
# Cells K1-K12, K12a, K12b of the p-slot-rc19 diagnosis and its check (G3-G6):
#   K1 STOP and CONT at once to the command's group, exit 0; K2 the same, exit 3, heavy.sh and medium.sh; K3 STOP, a
#   pause of 0.3 s, CONT; K4 the command's own 19 / 145 (also under STOP+CONT), 127, 126; K5 a command killed by TERM
#   (by itself, from outside): 143; K5b TERM to the group, trapped by the command: its code; K6 TERM to heavy.sh under STOP+CONT: 143, slot free, no marker or code file left;
#   K7 the leader gone, a member left: the command's code, not 137; K8 KILL to the whole group after STOP+CONT: 137;
#   K9 kill -9 of the holder: the code file of the dead group is removed by the next waiter; K10 the command is a member
#   of the marked group led by perl `run`, not its leader; K11 the command's signal dispositions (INT/QUIT ignored as a
#   background job, TERM default); K12a STOP+CONT of the holder's group (at once, paused, exit 0); K12b both groups;
#   G3 a holder that lost the race writes 75 to its code file; G4 SLOT_RETRY_RC=75 under STOP+CONT goes back to the
#   queue; G5 kill -9 of the holder after STOP+CONT of its group: 137; G5b the holder's own KILL of a leader that got
#   STOP+CONT (no code file): 137; F1 the holder's code is the leader's code file,
#   F2 slot_run's is the holder's code file (each file wins over the exit status it accompanies).
H=${SLOTS_H:-${0:A:h:h}/scripts}
zmodload zsh/datetime zsh/system
T=$(mktemp -d "${${TMPDIR:-/tmp}%/}/slots-rc.XXXXXX"); T=${T:A}
export XDG_CONFIG_HOME=$T/no-xdg; unset CODIS_AGENTS_MACHINE
unset GUARDS_EXCLUSIVE_LOCK SLOT_MEDIUM_N SLOT_HEAVY_N SLOT_TOTAL_MAX GUARDS_JOBS_ALONE GUARDS_JOBS_SHARED SLOT_EXCL_TOOLS SLOT_PATH SLOT_LABEL SLOT_KIND SLOT_RETRY_RC SLOT_PRIORITY SLOT_KILL_GRACE SLOT_EMPTY_WAIT SLOT_EXEC_NOTE GUARDS_EXCLUSIVE_HELD CODIS_SLOT_HELD SLOT_SWAP_MIN_MB SLOT_THIRD_FREE_PCT SLOT_THIRD_SWAP_GROW_MB SLOT_PROC GUARDS_EXCL_GLOB GUARDS_EXCL_MARKER
export SLOTS_DIR=$T/slots SLOT_JOURNAL=$T/journal.tsv SLOT_LEGACY_LOCK= SLOT_POLL=0.2 SLOT_SAY=1 SLOT_THIRD_WINDOW=1 SLOT_HIST_GAP=2
export SLOT_HEAVY_N=1 SLOT_MEDIUM_N=1 SLOT_KILL_GRACE=2 SLOT_EMPTY_WAIT=2
export SLOT_OS=darwin TMPDIR=$T/tmp
mkdir -p $T/wts/xo $T/shared $T/bin $T/tmp
print -r -- '{"repoDir": "'$T'/main", "worktreeRoot": "'$T'/wts", "sharedDir": "'$T'/shared",
  "guardCommand": "cd {wt} && ./g.sh {jobs}"}' > $T/cfg.json
export CODIS_AGENTS_CONFIG=$T/cfg.json
print -r -- '#!/bin/zsh
[[ $1 == -n && $2 == vm.swapusage ]] || exec /usr/sbin/sysctl "$@"
print -r -- "total = 30000,00M  used = 1000,00M  free = 20000,00M  (encrypted)"' > $T/bin/sysctl
print -r -- '#!/bin/zsh
print -r -- "System-wide memory free percentage: 20%"' > $T/bin/memory_pressure
print -r -- '#!/bin/zsh
print -r -- "Mach Virtual Memory Statistics: (page size of 16384 bytes)"
print -r -- "Swapouts:                                   0."' > $T/bin/vm_stat
print -r -- '#!/bin/zsh
print -r -- "Filesystem 1M-blocks Used Available Capacity Mounted"
print -r -- "/dev/disk3s6 100000 0 0 0% /System/Volumes/VM"' > $T/bin/df
chmod +x $T/bin/*; export PATH=$T/bin:$PATH
S1=$SLOTS_DIR/heavy.1.lock M1=$SLOTS_DIR/medium.1.lock

pass=0 fail=0
ok() { if eval "$2"; then (( pass++ )); print -r -- "  ok   $1"; else (( fail++ )); print -r -- "  FAIL $1${3:+
       $3}"; fi }
waitfor() { local i; for i in {1..${2:-100}}; do eval "$1" && return 0; sleep 0.1; done; return 1 }
_tree() { local c; for c in $(pgrep -P $1 2>/dev/null); do _tree $c; done; print -r -- $1 }
typeset -a BG GROUPS_MADE
cleanup() { local p g i; for p in $BG; do for i in $(_tree $p); do kill -9 $i 2>/dev/null; done; done
  for g in $GROUPS_MADE; do [[ $g == <2-> ]] && kill -9 -- -$g 2>/dev/null; done }
trap 'cleanup; rm -rf $T' EXIT
bwait() { waitfor "! kill -0 $1 2>/dev/null" ${2:-100}; kill -0 $1 2>/dev/null && { local i; for i in $(_tree $1); do kill -9 $i 2>/dev/null; done; wait $1 2>/dev/null; return 124; }; wait $1 }
busy() { [[ -e $1 ]] || return 1; ( zsystem flock -t 0 -f _f $1 ) 2>/dev/null; (( $? == 1 )) }
# the group named by the exec marker of a slot file (empty while there is none)
mgroup() { local m=( $1.exec.<->(N) ); [[ -n $m ]] && print -r -- ${m[1]##*.exec.} }
# the holder's group: the holder is the parent of the leader of the command's group, and it leads its own group
hgroup() { local p=$(ps -o ppid= -p $1 2>/dev/null | tr -d ' '); [[ -n $p ]] && ps -o pgid= -p $p 2>/dev/null | tr -d ' ' }
# sc <pause> <pgid...> - SIGSTOP to every group, the pause (0: none), SIGCONT to every group, from one perl
sc() { perl -e 'my $p = shift; kill "STOP", map { -$_ } @ARGV; select(undef, undef, undef, $p) if $p > 0; kill "CONT", map { -$_ } @ARGV' "$@" }
jrc() { tail -1 $SLOT_JOURNAL 2>/dev/null | cut -f9 }
leftover() { print -r -- $SLOTS_DIR/*.(exec|exectmp|rc|rctmp).*(N:t) $TMPDIR/slotgot.*.rc(N:t) }

# run_sc <script> <slot file> <target: cmd|holder|both|none> <pause> <command...> - the command through heavy.sh or
# medium.sh; 0.5 s after its marker appears, STOP+CONT to the named groups. Sets RC (the script's code), JRC (journal)
run_sc() { local sh=$1 sf=$2 tgt=$3 ps=$4 p g hg i; shift 4
  : > $T/run.out
  $H/$sh "$@" > $T/run.out 2>&1 & p=$!; BG+=$p
  RC= JRC= G=
  waitfor "[[ -n \$(mgroup $sf) ]]" 100 || { bwait $p 100; RC=$?; RC="no-marker($RC)"; return }
  g=$(mgroup $sf); G=$g; GROUPS_MADE+=$g; hg=$(hgroup $g)
  sleep 0.5
  case $tgt in
    cmd) sc $ps $g;; holder) sc $ps $hg;; both) sc $ps $g $hg;; none) ;;
  esac
  bwait $p 150; RC=$?; JRC=$(jrc)
}
say() { print -r -- "rc $RC journal $JRC group $G; $(tail -3 $T/run.out | tr '\n' ' ')" }

[[ -f $H/slots.zsh && -f $H/slot-holder.zsh ]] || { print -r -- "  FAIL no $H/slots.zsh"; exit 1; }

# K1, K2, K3: the command's group
run_sc heavy.sh $S1 cmd 0 sh -c 'sleep 1.5; exit 0'
ok "K1. STOP and CONT at once to the command's group, exit 0: heavy.sh 0, journal 0" '[[ $RC == 0 && $JRC == 0 ]]' "$(say)"
run_sc heavy.sh $S1 cmd 0 sh -c 'sleep 1.5; exit 3'
ok "K2. the same, exit 3: heavy.sh 3, journal 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"
run_sc medium.sh $M1 cmd 0 sh -c 'sleep 1.5; exit 3'
ok "K2. the same through medium.sh: 3, journal 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"
run_sc heavy.sh $S1 cmd 0.3 sh -c 'sleep 1.5; exit 3'
ok "K3. STOP, a pause of 0.3 s, CONT to the command's group: heavy.sh 3, journal 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"
run_sc medium.sh $M1 cmd 0.3 sh -c 'sleep 1.5; exit 3'
ok "K3. the same through medium.sh: 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"

# K12a, K12b: the holder's group, both groups
run_sc heavy.sh $S1 holder 0 sh -c 'sleep 1.5; exit 3'
ok "K12a. STOP and CONT at once to the holder's group: heavy.sh 3, journal 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"
run_sc heavy.sh $S1 holder 0.3 sh -c 'sleep 1.5; exit 3'
ok "K12a. STOP, 0.3 s, CONT to the holder's group: 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"
run_sc heavy.sh $S1 holder 0 sh -c 'sleep 1.5; exit 0'
ok "K12a. ... exit 0: 0" '[[ $RC == 0 && $JRC == 0 ]]' "$(say)"
run_sc heavy.sh $S1 both 0 sh -c 'sleep 1.5; exit 3'
ok "K12b. STOP and CONT at once to both groups: 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"
run_sc heavy.sh $S1 both 0.3 sh -c 'sleep 1.5; exit 3'
ok "K12b. STOP, 0.3 s, CONT to both groups: 3" '[[ $RC == 3 && $JRC == 3 ]]' "$(say)"
run_sc medium.sh $M1 both 0 sh -c 'sleep 1.5; exit 0'
ok "K12b. ... medium.sh, exit 0: 0" '[[ $RC == 0 && $JRC == 0 ]]' "$(say)"
ok "K1-K12b. no marker or code file left behind" '[[ -z $(leftover) ]]' "$(leftover)"

# K4: the command's own codes
for n in 19 145; do
  run_sc heavy.sh $S1 none 0 sh -c "sleep 0.6; exit $n"
  ok "K4. the command's own exit $n: heavy.sh $n, journal $n" '[[ $RC == '$n' && $JRC == '$n' ]]' "$(say)"
done
run_sc heavy.sh $S1 both 0 sh -c 'sleep 1.5; exit 19'
ok "K4. its own 19 under STOP+CONT of both groups: 19" '[[ $RC == 19 && $JRC == 19 ]]' "$(say)"
$H/heavy.sh $T/no-such-command > $T/k4.out 2>&1; rc=$?
ok "K4. a command not found: 127" '(( rc == 127 )) && [[ $(jrc) == 127 ]]' "rc $rc; $(cat $T/k4.out)"
print -r -- 'exit 0' > $T/noexec; chmod -x $T/noexec
$H/heavy.sh $T/noexec > $T/k4.out 2>&1; rc=$?
ok "K4. a command not executable: 126" '(( rc == 126 )) && [[ $(jrc) == 126 ]]' "rc $rc; $(cat $T/k4.out)"

# K5: killed by a signal
run_sc heavy.sh $S1 cmd 0 sh -c 'sleep 1.5; kill -TERM $$'
ok "K5. the command kills itself with TERM after STOP+CONT: 143" '[[ $RC == 143 && $JRC == 143 ]]' "$(say)"
heavy_bg() { $H/heavy.sh "$@" > $T/run.out 2>&1 & p=$!; BG+=$p; waitfor "[[ -n \$(mgroup $S1) ]]" 100; G=$(mgroup $S1); GROUPS_MADE+=$G }
heavy_bg zsh -c 'print -r -- $$ > '$T'/k5.c; sleep 1.5; exit 3'
waitfor '[[ -s $T/k5.c ]]'; sc 0 $G; kill -TERM $(<$T/k5.c); bwait $p 100; RC=$?; JRC=$(jrc)
ok "K5. the command killed by TERM from outside after STOP+CONT: 143" '[[ $RC == 143 && $JRC == 143 ]]' "$(say)"

# K5b: TERM to the whole group from outside: the leader ignores it, the command handles it and its code stands
heavy_bg sh -c 'trap "exit 5" TERM; sleep 1.5 & wait'
sleep 0.3; kill -TERM -- -$G; bwait $p 100; RC=$?; JRC=$(jrc)
ok "K5b. TERM to the command's group, the command traps it and exits 5: heavy.sh 5 (the perl leader ignores TERM)" '[[ $RC == 5 && $JRC == 5 ]]' "$(say)"

# K6: TERM to heavy.sh while its command runs, both groups stopped and continued before
heavy_bg sh -c 'sleep 20'
sleep 0.4; sc 0 $G $(hgroup $G); t0=$EPOCHREALTIME; kill -TERM $p; bwait $p 100; RC=$?; JRC=$(jrc)
ok "K6. TERM to heavy.sh after STOP+CONT of both groups: 143, journal 143, slot free, group gone" '[[ $RC == 143 && $JRC == 143 ]] && ! busy $S1 && ! kill -0 -- -$G 2>/dev/null' "$(say)"
ok "K6. ... no marker or code file left behind" '[[ -z $(leftover) ]]' "$(leftover)"

# K7: the command exits, a member of its group remains: the command's code, the member stopped
run_sc heavy.sh $S1 cmd 0 sh -c 'sleep 30 & sleep 1.5; exit 3'
ok "K7. the command exits 3 leaving a member of its group: 3 (not 137), the group gone" '[[ $RC == 3 && $JRC == 3 ]] && ! kill -0 -- -$G 2>/dev/null' "$(say)"

# K8: KILL to the whole group (the leader included) after STOP+CONT: no code file, the code is the KILL
heavy_bg sh -c 'sleep 20'
sleep 0.4; sc 0 $G; sleep 0.2; kill -KILL -- -$G; bwait $p 100; RC=$?; JRC=$(jrc)
ok "K8. KILL of the whole group after STOP+CONT: 137 (not 19), journal 137" '[[ $RC == 137 && $JRC == 137 ]]' "$(say)"
ok "K8. ... no marker or code file left behind" '[[ -z $(leftover) ]]' "$(leftover)"

# K10, K11: the group contract and the command's signal dispositions
$H/heavy.sh perl -e 'printf "%d %d %d %s %s %s\n", $$, getpgrp(0), getppid(), $SIG{INT} // "-", $SIG{QUIT} // "-", $SIG{TERM} // "-"; my @m = glob("$ENV{SLOT_PATH}.exec.*"); print "@m\n"' > $T/k10.out 2>&1; rc=$?
k10=( $(head -1 $T/k10.out) ); m10=$(sed -n 2p $T/k10.out)
ok "K10. the command is a member of the marked group, not its leader; the marker names that group" '(( rc == 0 )) && [[ -n $k10[2] && $k10[1] != $k10[2] && $m10 == $S1.exec.$k10[2] ]]' "rc $rc; $(cat $T/k10.out)"
ok "K10. ... the leader of the group is its parent, perl slot-group.pl run" '[[ $k10[3] == $k10[2] ]]' "$(cat $T/k10.out)"
ok "K11. the command's dispositions: INT and QUIT ignored (a background job), TERM default" '[[ $k10[4] == IGNORE && $k10[5] == IGNORE && $k10[6] == - ]]' "$(cat $T/k10.out)"

# K9 and G5: kill -9 of the holder
heavy_bg zsh -c 'print -r -- $$ > '$T'/k9.c; sleep 1.5; exit 3'
waitfor '[[ -s $T/k9.c ]]'; hg=$(hgroup $G); sleep 0.3
sc 0 $hg; sleep 0.2; kill -9 $hg; bwait $p 100; RC=$?; JRC=$(jrc)
ok "G5. STOP+CONT of the holder's group, then kill -9 of the holder: heavy.sh 137 (not 19)" '[[ $RC == 137 && $JRC == 137 ]]' "$(say)"
waitfor "! kill -0 -- -$G 2>/dev/null" 50
ok "K9. the command ended after its holder died: its leader wrote 3 to a code file nobody reads; the slot is free" '! kill -0 -- -$G 2>/dev/null && [[ $(cat $S1.rc.$G 2>/dev/null) == 3 ]] && ! busy $S1' "$(leftover)"
$H/heavy.sh true > $T/k9.out 2>&1; rc=$?
ok "K9. ... the next waiter takes the slot and removes the dead group's marker and code file" '(( rc == 0 )) && [[ -z $(leftover) ]]' "rc $rc, left '$(leftover)'"

# G4: SLOT_RETRY_RC=75 under STOP+CONT of both groups goes back to the queue, the second run gives its code
rm -f $T/g4.once
: > $T/run.out
zsh -c 'source "$1/slots.zsh" || exit $?; shift; SLOT_RETRY_RC=75 slot_run heavy "$@"' g4 $H sh -c '[ -e '$T'/g4.once ] && exit 0; : > '$T'/g4.once; sleep 1.5; exit 75' > $T/run.out 2>&1 & p=$!; BG+=$p
waitfor "[[ -n \$(mgroup $S1) ]]" 100; G=$(mgroup $S1); GROUPS_MADE+=$G; sleep 0.5; sc 0 $G $(hgroup $G)
bwait $p 150; RC=$?
ok "G4. the command's 75 under STOP+CONT is SLOT_RETRY_RC: back to the queue, the second run gives 0" '[[ $RC == 0 ]] && [[ $(tail -2 $SLOT_JOURNAL | cut -f9 | tr "\n" " ") == "75 0 " ]]' "$(say); journal $(tail -2 $SLOT_JOURNAL | cut -f9 | tr '\n' ' ')"

# G3: a holder that lost the race for its slot writes 75 to its code file
zsh -c 'zmodload zsh/system; : >> '$S1'; zsystem flock -f fd '$S1'; touch '$T'/g3.held; sleep 30' & f3=$!; BG+=$f3
waitfor '[[ -e $T/g3.held ]]'
: > $T/g3.got; rm -f $T/g3.got.rc
perl $H/slot-group.pl lead zsh $H/slot-holder.zsh $T/g3.got $S1 true; rc=$?
ok "G3. a holder that lost the race exits 75 and writes 75 to <got-file>.rc" '(( rc == 75 )) && [[ $(cat $T/g3.got.rc 2>/dev/null) == 75 ]]' "rc $rc, file '$(cat $T/g3.got.rc 2>&1)'"
kill -9 $f3 2>/dev/null

# G5b: the holder alone (as slot_run starts it), its command ignores TERM: TERM to the holder, STOP+CONT of the command's
# group in the pause, then the holder's KILL takes the leader too (no code file). zsh holds the stop, the continue and
# the KILL of the leader for `wait`; the holder's code (<got-file>.rc) is the last of them, 137
: > $T/g5.got; rm -f $T/g5.got.rc
SLOT_KILL_GRACE=1.5 perl $H/slot-group.pl lead zsh $H/slot-holder.zsh $T/g5.got $S1 sh -c 'trap "" TERM; while :; do sleep 0.1; done' > $T/g5.out 2>&1 & h5=$!; BG+=$h5
waitfor "[[ -n \$(mgroup $S1) ]]" 100; G=$(mgroup $S1); GROUPS_MADE+=$G
sleep 0.3; kill -TERM $h5; sleep 0.4; sc 0 $G
bwait $h5 100; rc=$?
ok "G5b. the holder's KILL of a leader after its STOP+CONT: the holder's code is 137 (not 145 or 19), in <got-file>.rc too" '(( rc == 137 )) && [[ $(cat $T/g5.got.rc 2>/dev/null) == 137 ]]' "rc $rc, file '$(cat $T/g5.got.rc 2>/dev/null)'; $(cat $T/g5.out)"

# the code files are the source, not the exit status: a copy of slot-group.pl whose leader writes the code + 100 to the
# file (it still exits with the code), and a holder stand-in that writes 7 to <got-file>.rc and exits 3
HF=$T/hf; cp -R $H $HF
perl -pi -e 's/print\(\$f "\$rc\\n"\)/print(\$f (\$rc + 100) . "\\n")/' $HF/slot-group.pl
ok "F1. (setup) the copy's leader writes the code + 100" 'grep -q "rc + 100" $HF/slot-group.pl'
$HF/heavy.sh sh -c 'exit 3' > $T/f1.out 2>&1; rc=$?
ok "F1. the holder takes the command's code from <slot>.rc.<pgid> (103 from the copy), not from the leader's exit (3)" '(( rc == 103 ))' "rc $rc; $(cat $T/f1.out)"
: > $T/f2.got
zsh -c 'source "$1/slots.zsh" || exit $?; zsh -c "print -r -- 7 > \$1.rc; exit 3" f2 $2 & _slot_holder_rc $! $2; print -r -- $REPLY' f2 $H $T/f2.got > $T/f2.out 2>&1
ok "F2. slot_run takes the holder's code from <got-file>.rc (7), not from its exit status (3)" '[[ $(<$T/f2.out) == 7 ]]' "$(cat $T/f2.out)"

print -r -- "slots-rc: $pass ok, $fail failed"
(( fail == 0 ))
