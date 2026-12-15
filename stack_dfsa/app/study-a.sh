# study-a.sh - offload_dfsa Study A driver (static placement), sourced by testbed-ctl.sh:
#   ./testbed-ctl.sh offload [--preset oat|grid|cross|cont|extra|quick[,...]] [--n N] [--reps R] [--seed S] [--only co,edge,ue]
#   bash testbed.sh --detach offload ...   (from the PC: keeps running if the PC's ssh drops;
#                                           the results are copied back when it ends)
# The centraloffice and the edge must have this version: ./testbed-ctl.sh pull.
#
# Each configuration: placement (ue | co | edge), kind (sha | yolo), work (MiB for sha),
# payload (bytes for sha; yolo sends a 640x480 JPEG frame), model (yolo), the UE's CPU
# quota (ue_app --cpus; 0.63 = 1 core at 1.2 of 1.9 GHz, 0.32 = half of that) and the
# centraloffice distance (netem, ms one way, both hosts) and the server contention (0, or
# that many busy-loop containers sa_hog_1..N on the server's CPU, one loop each: the kernel
# shares a CPU between cgroups by weight, not by process count, so N loops in one container
# take only half the core however large N is. The server gets 1/(1+N) of its core and its
# own cgroup counters stay clean).
# The UE's CPU budget (quota) is set with a 10 ms period (cpu.max), not docker's 100 ms:
# with 100 ms a task under ~60 ms of CPU could run at full speed within one period, so
# short tasks were not slowed down by the quota.
#   preset oat (default): one factor at a time around the default
#       sha, 24 MiB (~100 ms on a full core), 100 kB, UE 0.63, 5 ms
#     work 2.4 / 24 / 240 MiB and payload 1 kB / 100 kB / 1 MB: every placement
#     UE quota 0.32 / 0.63 / 1.0: the UE placement (the servers do not depend on it)
#     distance 0 / 2 / 5 / 10 ms: the centraloffice placement (the edge's path does not
#       cross it once the UE is on cuup_e; the UE placement has no network)
#     YOLOX nano / tiny / s on a 640x480 frame: every placement
#   preset grid: centraloffice x work 2.4 / 24 / 240 MiB x distance 0 / 2 / 5 / 10 / 20 / 50 ms
#     (the edge and the UE do not depend on the distance: their oat runs are the reference)
#   preset cross: the offloading crossover. UE: work 6 / 12 / 48 MiB. Edge and
#     centraloffice: work 6 / 12 / 48 MiB at 1 kB and at 100 kB, and payload 10 / 30 /
#     300 kB at 24 MiB
#   preset cont: edge and centraloffice, sha default and YOLOX-tiny, contention 1 and 2
#   preset extra: grid + cross + cont in one study (~47 configurations)
#   preset quick: default sha and YOLOX-tiny, every placement (a check of the chain)
# Before each run the UE is put on the CU-UP of its placement (co: cuup_co 3585, edge:
# cuup_e 3586), so the edge placement is really near: with the CU-CP's telnet command
# "rrc cuup_reloc", or reloc-ctl if that fails. Runs are grouped by CU-UP: per repetition
# the placements come in random order, the configurations within each in random order.
# --only keeps the configurations of some placements (to complete a study; the analysis
# takes several study folders together).
# Per run (results/data/offload_studyA_<date>/NNN_<placement>_<kind>/):
#   tasks.csv (one line per task, from offload_bench.py), meta.env (configuration, serving
#   CU-UP, netem, clock offsets, batch start/end), co/ and edge/ (measure.sh: RAPL and CPU
#   sampler, perf cycles per container, cgroup cpu.stat before/after).
# At the end: netem off, ue_app back to its quota, ../results/offload_results.py writes the
# summary and the plots, then DONE.

SA_W=24; SA_B=100000; SA_Q=0.63; SA_D=5      # the default configuration

sa_plan() {       # one configuration per line: placement kind work payload model ue_cpus netem contention
  local p w b q d m c
  case $1 in
    quick)
      for p in ue co edge; do echo "$p sha $SA_W $SA_B - $SA_Q $SA_D 0"; echo "$p yolo 0 0 yolox_tiny $SA_Q $SA_D 0"; done ;;
    oat)
      { for p in ue co edge; do
          for w in 2.4 24 240; do echo "$p sha $w $SA_B - $SA_Q $SA_D 0"; done
          for b in 1000 100000 1000000; do echo "$p sha $SA_W $b - $SA_Q $SA_D 0"; done
          for m in yolox_nano yolox_tiny yolox_s; do echo "$p yolo 0 0 $m $SA_Q $SA_D 0"; done
        done
        for q in 0.32 0.63 1.0; do echo "ue sha $SA_W $SA_B - $q $SA_D 0"; done
        for d in 0 2 5 10; do echo "co sha $SA_W $SA_B - $SA_Q $d 0"; done
      } | awk '!seen[$0]++' ;;
    grid)
      for w in 2.4 24 240; do for d in 0 2 5 10 20 50; do echo "co sha $w $SA_B - $SA_Q $d 0"; done; done ;;
    cross)
      for w in 6 12 48; do echo "ue sha $w $SA_B - $SA_Q $SA_D 0"; done
      for p in edge co; do
        for w in 6 12 48; do for b in 1000 100000; do echo "$p sha $w $b - $SA_Q $SA_D 0"; done; done
        for b in 10000 30000 300000; do echo "$p sha $SA_W $b - $SA_Q $SA_D 0"; done
      done ;;
    cont)
      for p in edge co; do for c in 1 2; do
        echo "$p sha $SA_W $SA_B - $SA_Q $SA_D $c"; echo "$p yolo 0 0 yolox_tiny $SA_Q $SA_D $c"
      done; done ;;
    extra)
      { sa_plan grid; sa_plan cross; sa_plan cont; } | awk '!seen[$0]++' ;;
    *) say "unknown preset $1 (oat, grid, cross, cont, extra, quick)"; return 1 ;;
  esac
}

SA_HOGS="sa_hog sa_hog_1 sa_hog_2 sa_hog_3 sa_hog_4"
sa_hog() {        # sa_hog HOST SERVER N: N busy-loop containers on SERVER's CPUs (0 = none); sa_hog HOST - 0 stops
  local h=$1 ct=$2 n=$3 i
  R "$h" "docker rm -f $SA_HOGS >/dev/null 2>&1; true"
  [ "$n" = 0 ] && return 0
  # separate containers on the same cpuset, one loop each; each ends by itself after 15 min
  # if the driver dies
  for i in $(seq 1 "$n"); do
    R "$h" "docker run -d --rm --name sa_hog_$i --network none --cpuset-cpus \$(docker inspect -f '{{.HostConfig.CpusetCpus}}' $ct) \
      --entrypoint sh \$(docker inspect -f '{{.Config.Image}}' $ct) -c '(while :; do :; done) & sleep 900; kill 0' >/dev/null" \
      || { say "sa_hog: could not start busy loop $i next to $ct on $h"; return 1; }
  done
}

sa_quota() {      # the UE's CPU budget $1 (cores) with a 10 ms period, written to the cgroup's cpu.max
  R "$CO" "id=\$(docker inspect -f '{{.Id}}' ue_app) && q=\$(awk -v c=$1 'BEGIN{printf \"%d\", c*10000}') && echo \"\$q 10000\" | sudo -n tee /sys/fs/cgroup/system.slice/docker-\$id.scope/cpu.max >/dev/null"
}

SA_CUCP=${SA_CUCP:-192.168.71.140}     # the CU-CP's telnet server (core_net), port 9090
sa_telnet_reloc() {   # the CU-CP's own command: rrc cuup_reloc <rrc_ue_id> <gNB-CU-UP ID>
  timeout 5 bash -c "exec 3<>/dev/tcp/$SA_CUCP/9090 || exit 1; printf 'rrc cuup_reloc %s %s\nexit\n' $1 $2 >&3; cat <&3" 2>&1 \
    | tr -d '\r' | sed -E 's/^softmodem[^>]*> ?//' | grep -vE '^\s*$|^bye' | tail -2 | tr '\n' ' '
}

sa_relocate() {   # put the UE on CU-UP $1 (3585 cuup_co, 3586 cuup_e); 0 = it is there
  # 1. the CU-CP's telnet command (the same nr_rrc_trigger_cuup_reloc() the RC CONTROL of
  #    the trigger xApp calls), with no dependence on KPM reports reaching the RIC;
  # 2. if that does not move it within 30 s: reloc-ctl /now (the trigger xApp), which fires
  #    on the DU's KPM report for the UE. An idle UE is not in the reports, so a light ping
  #    (20/s) on eMBB and URLLC runs while waiting, as in cr-test.sh.
  local want=$1 sv ue cur i try rc=1 out
  sv=$(cucp_serving); read -r ue cur <<< "$sv"
  [ "$cur" = "$want" ] && return 0
  out=$(sa_telnet_reloc "${ue:-1}" "$want")
  say "relocating UE ${ue:-1}: CU-UP ${cur:-unknown} -> $want (CU-CP telnet: ${out:-no answer})"
  for i in $(seq 1 15); do
    sleep 2; sv=$(cucp_serving)
    [ "${sv#* }" = "$want" ] && { say "UE on CU-UP $want after $((i * 2)) s"; sleep 3; return 0; }
  done
  say "not moved by the telnet command within 30 s: trying reloc-ctl"
  [ "${SA_NOKPM:-0}" = 1 ] && { say "no relocation to $want: the E2/KPM path is stuck (see above)"; return 1; }
  R "$CO" "docker exec -d ue_0 ping -i 0.05 -I oaitun_ue1 192.168.72.135; docker exec -d ue_0 ping -i 0.05 -I oaitun_ue1p2 192.168.82.135" >/dev/null 2>&1
  for try in 1 2; do
    # unknown (log truncated): ask anyway; if the UE is there already the CU-CP says so
    say "relocating UE ${ue:-1}: CU-UP ${cur:-unknown} -> $want (try $try; waits for a DU KPM report)"
    curl -s -m 5 -X POST -H 'Accept: application/json' "http://$CORE_IP:8095/now?ue=${ue:-1}&target=$want" >/dev/null
    for i in $(seq 1 30); do
      sleep 3; sv=$(cucp_serving)
      [ "${sv#* }" = "$want" ] && { say "UE on CU-UP $want after $((i * 3)) s"; rc=0; break 2; }
      # the trigger's per-slice progress fills from the DU's KPM reports; still empty after
      # 75 s means no report reaches it (RIC or E2 agent stuck): retrying will not help
      if [ $i = 25 ] && [ "$(curl -s -m 3 "http://$CORE_IP:8095/status" | python3 -c '
import sys, json
d = json.load(sys.stdin); r = (d.get("runs") or [{}])[0]
fresh = [p for p in d.get("progress") or [] if (p.get("tstamp") or 0) >= (r.get("started") or 0)]
print("stuck" if r.get("state") == "armed" and not fresh else "ok")' 2>/dev/null)" = stuck ]; then
        say "the trigger has had no KPM report from the DU in 75 s: the E2/KPM path is stuck"
        say "  fix: ssh to the core, docker restart flexric, wait 1 min, ./testbed-ctl.sh run reloc; else ./testbed-ctl.sh up --fresh"
        SA_NOKPM=1; break 2
      fi
    done
    # why not: reloc-ctl's view of the run, and its log, before stopping the trigger
    say "no relocation to $want within 90 s; reloc-ctl run: $(curl -s -m 3 "http://$CORE_IP:8095/status" | python3 -c '
import sys, json
r = (json.load(sys.stdin).get("runs") or [{}])[0]
print("id %s state %s fired %s acked %s complete %s" % (r.get("id"), r.get("state"), r.get("fired"), r.get("acked"), r.get("complete")))' 2>/dev/null)"
    { echo "== $(date -Is) relocation to $want, try $try"; curl -s -m 3 "http://$CORE_IP:8095/status"; echo
      docker exec flexric sh -c 'tail -25 /usr/local/etc/flexric_logs/reloc_ctl.log' 2>&1
      docker logs --since 100s cucp 2>&1 | grep -iE "reloc|CU-UP|RC Control|served" | tail -10; } | R "$CO" "cat >> $RES/$SA_STUDY/relocation_failures.txt"
    docker exec flexric sh -c 'tail -6 /usr/local/etc/flexric_logs/reloc_ctl.log' 2>&1 | sed 's/^/    /'
    curl -s -m 5 -X POST "http://$CORE_IP:8095/stop" >/dev/null
  done
  R "$CO" "docker exec ue_0 pkill -f 'ping -i 0.05 -I oaitun_ue1'" >/dev/null 2>&1
  [ $rc = 0 ] && sleep 3
  return $rc
}

SA_NETEM=""
sa_netem() {      # distance $1 ms one way on both hosts, only when it changes
  # 0 ms is netem with no delay, not "off": the same qdiscs as the other distances (removing
  # them took ~4-5 ms off the eMBB task time on 14 Dec, besides the delay itself).
  # The cleanup at the end turns netem off.
  [ "$1" = "$SA_NETEM" ] && return 0
  local h
  for h in "$CO" "$EDGE"; do
    R "$h" "bash ./netem.sh on $1" >/dev/null || { say "netem $1 failed"; return 1; }
  done
  SA_NETEM=$1
}

sa_ue_ok() {      # eMBB and URLLC pass; otherwise recreate the UE once
  local s; s=$(slice_pings)
  case $s in *"eMBB ok"*"URLLC ok"*) return 0 ;; esac
  say "UE slices: $s -> recreating the UE"
  R "$CO" "./deploy-ue.sh --restart </dev/null" 2>&1 | filt
  sleep 5; s=$(slice_pings)
  case $s in *"eMBB ok"*"URLLC ok"*) say "UE back: $s"; return 0 ;; esac
  say "UE still without traffic: $s"; return 1
}

sa_run() {        # one configuration: rep placement kind work payload model ue_cpus netem contention
  local rep=$1 pl=$2 kind=$3 work=$4 pay=$5 model=$6 q=$7 d=$8 c=${9:-0}
  local run dir srv tag oco oed sv t0 t1 args rc hh=""
  SA_IDX=$((SA_IDX + 1))
  run=$(printf '%03d_%s_%s' "$SA_IDX" "$pl" "$kind"); [ "$model" != - ] && run=${run}_${model#yolox_}; [ "$c" != 0 ] && run=${run}_c$c
  dir=$RES/$SA_STUDY/$run
  sa_ue_ok || { say "$run: skipped (no UE traffic)"; echo "$run skipped no-ue" | R "$CO" "cat >> $RES/$SA_STUDY/runs.txt"; return 2; }
  case $pl in
    co)   sa_relocate 3585 || { echo "$run skipped relocation" | R "$CO" "cat >> $RES/$SA_STUDY/runs.txt"; return 1; }
          srv="--server 192.168.64.142:5555 --dev oaitun_ue1" ;;
    edge) sa_relocate 3586 || { echo "$run skipped relocation" | R "$CO" "cat >> $RES/$SA_STUDY/runs.txt"; return 1; }
          srv="--server 192.168.82.135:5555 --dev oaitun_ue1p2" ;;
    ue)   srv="--server local" ;;
  esac
  sa_netem "$d" || return 1
  sa_quota "$q" || { say "setting the UE's CPU budget $q (cpu.max) failed"; return 1; }
  case $kind in
    sha)  args="--kind sha --work $work --payload $pay" ;;
    yolo) args="--kind yolo --model $model --resize 640x480" ;;
  esac
  sv=$(cucp_serving); oco=$(offset "$CO"); oed=$(offset "$EDGE")
  R "$CO" "mkdir -p $dir"
  tag=sa$(date +%H%M%S)_$SA_IDX
  case $pl in co) hh=$CO; sa_hog "$CO" app_co "$c" || return 1 ;; edge) hh=$EDGE; sa_hog "$EDGE" app_e "$c" || return 1 ;; esac
  local hog_co="" hog_e="" hogs=""; [ "$c" != 0 ] && hogs=$(seq -f 'sa_hog_%g' -s ' ' 1 "$c")
  [ "$c" != 0 ] && case $pl in co) hog_co=$hogs ;; edge) hog_e=$hogs ;; esac
  R "$CO" "bash app/measure.sh start ${tag}_co ue_app app_co $hog_co"; R "$EDGE" "bash app/measure.sh start ${tag}_edge app_e $hog_e"
  sleep 3                                     # baseline power and CPU before the batch
  t0=$(R "$CO" "date +%s.%N")
  R "$CO" "docker exec -u \$(id -u):\$(id -g) ue_app python3 /app/offload_bench.py client $srv --placement $pl $args --n $SA_N --warmup 3 --timeout 30 --out /results/$SA_STUDY/$run/tasks.csv --tag $run" 2>&1 \
    | tail -1 | sed "s/^/  [rep $rep] /"; rc=${PIPESTATUS[0]}
  t1=$(R "$CO" "date +%s.%N")
  sleep 1
  R "$CO" "bash app/measure.sh stop ${tag}_co $dir/co >/dev/null"
  R "$EDGE" "bash app/measure.sh stop ${tag}_edge -" | R "$CO" "mkdir -p $dir/edge && tar -C $dir/edge -xf -"
  [ "$c" != 0 ] && [ -n "$hh" ] && sa_hog "$hh" - 0
  printf 'run=%s\nrep=%s\nplacement=%s\nkind=%s\nwork=%s\npayload=%s\nmodel=%s\nue_cpus=%s\nnetem_ms=%s\ncontention=%s\nhog_containers=%s\nue_cpu_period_us=10000\nnetem_qdisc=on\nn=%s\nwarmup=3\nserving_cuup=%s\noff_co=%s\noff_edge=%s\nt0=%s\nt1=%s\nrc=%s\n' \
    "$run" "$rep" "$pl" "$kind" "$work" "$pay" "$model" "$q" "$d" "$c" "$c" "$SA_N" "${sv#* }" "$oco" "$oed" "$t0" "$t1" "$rc" | R "$CO" "cat > $dir/meta.env"
  echo "$run done" | R "$CO" "cat >> $RES/$SA_STUDY/runs.txt"
}

sa_cleanup() {
  trap '' INT TERM HUP
  say "cleaning up: netem off, ue_app back to its quota"
  local h; for h in "$CO" "$EDGE"; do R "$h" "docker rm -f $SA_HOGS >/dev/null 2>&1; bash ./netem.sh off; sudo -n pkill -f '[m]etrics-sampler.sh /tmp/tbm_'; sudo -n pkill -INT -f '[p]erf stat -a -x, -e cycles,instructions --for-each-cgroup'; true" >/dev/null 2>&1; done
  R "$CO" "docker exec ue_0 pkill -f 'ping -i 0.05 -I oaitun_ue1'; [ -f testbed.env ] && . ./testbed.env; docker update --cpus \${UE_APP_CPUS:-1.0} ue_app >/dev/null 2>&1; id=\$(docker inspect -f '{{.Id}}' ue_app) && q=\$(awk -v c=\${UE_APP_CPUS:-1.0} 'BEGIN{printf \"%d\", c*100000}') && echo \"\$q 100000\" | sudo -n tee /sys/fs/cgroup/system.slice/docker-\$id.scope/cpu.max >/dev/null 2>&1; true"
}

sa_interrupted() { say "interrupted"; sa_cleanup; exit 130; }

offload_study() {
  local preset=oat reps=3 seed="" plan blocks b line rep n only=""
  SA_N=50; SA_IDX=0
  while [ $# -gt 0 ]; do case $1 in
    --preset) preset=$2; shift ;; --n) SA_N=$2; shift ;; --reps) reps=$2; shift ;; --seed) seed=$2; shift ;;
    --only) only=$2; shift ;;
    *) say "unknown option $1"; return 1 ;; esac; shift; done
  [ "$preset" = quick ] && [ "$SA_N" = 50 ] && SA_N=10
  need_access
  # the hosts run this folder's scripts: they must have pulled this version
  local h miss=0
  for h in "$CO" "$EDGE"; do
    R "$h" "test -f app/measure.sh && test -f app/offload_bench.py" || { say "$h has no app/measure.sh: git pull there first (./testbed-ctl.sh pull)"; miss=1; }
  done
  R "$CO" "test -f ../results/offload_results.py" || { say "the centraloffice has no results/offload_results.py: ./testbed-ctl.sh pull"; miss=1; }
  [ $miss = 0 ] || return 1
  plan=$(for p_ in ${preset//,/ }; do sa_plan "$p_" || exit 1; done | awk '!seen[$0]++') || return 1
  [ -n "$only" ] && plan=$(echo "$plan" | awk -v o=",$only," 'index(o, "," $1 ",")')
  [ -n "$plan" ] || { say "no configuration left (--only $only: ue, co, edge, comma-separated)"; return 1; }
  seed=${seed:-$(date +%s)}
  SA_STUDY=offload_studyA_$(date +%Y%m%d_%H%M%S); R "$CO" "mkdir -p $RES/$SA_STUDY"
  echo "$plan" | R "$CO" "cat > $RES/$SA_STUDY/plan.txt"
  printf '{"preset":"%s","only":"%s","n":%s,"reps":%s,"seed":%s,"configs":%s,"started":"%s","git":"%s"}\n' "$preset" "$only" "$SA_N" "$reps" "$seed" \
    "$(echo "$plan" | grep -c .)" "$(date -Is)" "$(git rev-parse --short HEAD 2>/dev/null)" | R "$CO" "cat > $RES/$SA_STUDY/study.json"
  say "Study A $SA_STUDY: preset $preset, $(echo "$plan" | grep -c .) configurations x $reps, $SA_N tasks each (seed $seed)"
  trap sa_interrupted INT TERM HUP
  RANDOM=$seed
  for rep in $(seq 1 "$reps"); do
    blocks=$(echo "$plan" | awk '{print $1}' | sort -u | shuf --random-source=<(yes "$seed$rep"))
    for b in $blocks; do
      SA_NOKPM=0
      # fd 3: the ssh calls inside sa_run must not read the list
      while read -r line <&3; do
        # shellcheck disable=SC2086
        sa_run "$rep" $line
      done 3< <(echo "$plan" | awk -v p="$b" '$1 == p' | shuf --random-source=<(yes "$seed$rep$b"))
    done
  done
  trap - INT TERM HUP
  sa_cleanup
  say "analysis"
  if R "$CO" "python3 -c 'import matplotlib' 2>/dev/null"; then
    R "$CO" "python3 ../results/offload_results.py $RES/$SA_STUDY" || say "analysis failed (the runs are complete anyway)"
  else
    R "$CO" "python3 ../results/offload_results.py $RES/$SA_STUDY --no-plots" || say "analysis failed"
  fi
  R "$CO" "printf 'finished %s\nruns %s\n' \"\$(date -Is)\" \"\$(grep -c ' done' $RES/$SA_STUDY/runs.txt)\" > $RES/$SA_STUDY/DONE"
  say "saved: centraloffice:DFS/results/data/$SA_STUDY (DONE written)"
}
