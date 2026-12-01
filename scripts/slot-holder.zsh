#!/bin/zsh
# The holder of a memory slot (H), started by slot_run (scripts/slots.zsh) only:
#   perl slot-group.pl lead zsh slot-holder.zsh <got-file> <slot file> <command...>
# It leads a process group of its own, so a signal to the group of the caller (Ctrl-C, wait-step.js's TERM to -pid)
# never reaches it. It takes the slot's fcntl lock (-t 0: busy - exit 75, "lost the race"), writes the got-file
# "<pid> <epoch.ms>", and runs the command C in a process group of its own through `slot-group.pl run`, which names the
# group in the exec marker <slot>.exec.<pgid> before the command's first instruction and leads that group. The lock is never re-opened here
# (closing any descriptor of the file drops an fcntl lock, man zshmodules), so the command is never exec-ed in place of
# the holder.
# The holder is the only one that stops C, and only through slot-group.pl stop. INT/TERM/HUP (slot_run's trap sends TERM
# when its caller is signalled) only set `stop`: a trapped signal interrupts `wait`, and the stop sends TERM and CONT to
# the group of C (or to the perl of `run` before its setpgrp), then the pause SLOT_KILL_GRACE, KILL, and up to
# SLOT_EMPTY_WAIT for it to be gone. The same stop runs when the leader of C's group (the perl of `run`, which leaves once
# C has ended) has exited and members of the group remain.
# A second signal changes nothing: the stop already runs. The marker is removed only once the group is gone; a group not
# gone after KILL keeps its marker, and with it the slot, until it ends (slots.zsh: a slot is busy while a marker names
# a live group).
# CODE: the leader of C's group is the perl of `run`; it writes the command's code from waitpid(2) to <slot>.rc.<pgid>.
# The holder reads it as soon as the leader is gone (before any stop of members left behind) and removes it with the
# marker. zsh's `wait` is not the source: it hands a stop (145) and a continue (19) of the child to the caller before
# its exit, so after a SIGSTOP + SIGCONT to the group its first answer is not the code. Without the file (the leader
# killed by KILL) `wait` is repeated until "not a child", and the last status before it is the leader's. The holder's
# own code - the command's, 75 (lost the race), 143 (a signal before the command started) - is written to
# <got-file>.rc before it exits; slot_run takes it from there for the same reason.
zmodload zsh/system zsh/datetime
G=${0:A:h}/slot-group.pl
got=$1 slot=$2; shift 2
c= stop=0 rc= r=
# out <code> - the holder's code into <got-file>.rc (slot_run reads it once the holder is gone), then exit with it
out() { print -r -- $1 > "$got.rc"; exit $1 }
# w1 <pid> - one `wait`: 1 when the pid is not (or no longer) a child, else 0 and its status in r. Every status the
# loop and the fallback take goes through r, so r ends as the last one: the leader's exit
w1() { local e="$got.hwait" s; : > "$e"; wait $1 2>"$e"; s=$?; [[ -s $e ]] && { rm -f "$e"; return 1 }; rm -f "$e"; r=$s }
# rcfile - rc from <slot>.rc.<pgid>, when the leader wrote it
rcfile() { local v; [[ -f $slot.rc.$c ]] && v=$(<"$slot.rc.$c") && [[ $v == <0-255> ]] && rc=$v }
trap 'stop=1' INT TERM HUP
zsystem flock -t 0 -f _slot_fd "$slot" 2>/dev/null || out 75
t=${EPOCHREALTIME/,/.}; print -r -- $$ ${t%%.*}.${${t#*.}[1,3]} > "$got"
(( stop )) && out 143
perl $G run "$slot" "$@" 0<&0 &
c=$!
# wait for the leader; a trapped signal interrupts `wait` and starts the stop
while (( ! stop )) && kill -0 $c 2>/dev/null; do w1 $c || break; done
# the leader is gone: its code file, written before it exited
rcfile
if (( stop )) || perl $G alive $c; then
  if ! perl $G stop $c $SLOT_KILL_GRACE $SLOT_EMPTY_WAIT; then
    print -u2 -r -- "slot_run: group $c not empty after KILL and ${SLOT_EMPTY_WAIT} s: the slot ${slot:t} stays held by its marker ${slot:t}.exec.$c until the group ends"
    [[ -n $rc ]] || rc=137
    rm -f "$slot.rc.$c"
    out $rc
  fi
fi
# the group is gone: its marker and code file go. The code: the file (after a stop the leader writes it once the
# command has ended), else the last status `wait` gives before "not a child"
[[ -n $rc ]] || rcfile
rm -f "$slot.exec.$c" "$slot.rc.$c"
if [[ -z $rc ]]; then
  while w1 $c; do :; done
  rc=${r:-137}
fi
out $rc
