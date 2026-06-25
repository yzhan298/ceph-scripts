#!/bin/bash
# author - Steven Zhang
# ceph_datapath_analysis.sh — standalone OSD write data-path bottleneck analyzer.
#
# Profiles a single OSD over a measurement window using ONLY stock Ceph
# instrumentation + /proc, and prints where write latency/throughput is lost:
# scheduler/PG-lock wait, local prepare, replication, BlueStore commit (kv_sync),
# throttles, per-thread CPU, memory (mempools), and device utilization.
#
# Works on any Ceph cluster (no custom build). Counter collection uses
# `ceph tell osd.N ...` so it runs from any admin host; per-thread CPU and
# device I/O are gathered only when the OSD process is local (auto-detected).
#
# Usage:
#   ./ceph_datapath_analysis.sh [-o OSD] [-w SECONDS] [-b POOL] [-d DEVS] [-p]
#     -o OSD       OSD id to analyze (default: first local OSD, else 0)
#     -w SECONDS   measurement window (default: 30)
#     -b POOL      drive load with `rados bench POOL` during the window
#                  (default: measure existing live load over the window)
#     -d DEVS      comma list of block devs to watch, e.g. sdc,sdd
#                  (default: auto — all active whole-disks)
#     -P POOL      pool to inspect for pg_num/size (default: the -b pool)
#     -p           also run `perf record` for CPU/lock hot symbols (needs perf
#                  + perf_event_paranoid access; best-effort)
#   Env: BENCH_ARGS extra rados-bench args (default: "-t 16 -b 4194304 --no-cleanup")
#
# Requires: ceph (in PATH, with working auth/conf), jq, python3.
# Read-only except optional `rados bench` writes to POOL when -b is given.

set -uo pipefail

OSD=""; WINDOW=30; BENCH_POOL=""; DEVS=""; DO_PERF=0; POOL=""
BENCH_ARGS="${BENCH_ARGS:--t 16 -b 4194304 --no-cleanup}"
while getopts "o:w:b:d:P:ph" opt; do
  case "$opt" in
    o) OSD="$OPTARG";; w) WINDOW="$OPTARG";; b) BENCH_POOL="$OPTARG";;
    d) DEVS="$OPTARG";; p) DO_PERF=1;; P) POOL="$OPTARG";;
    h) sed -n '2,30p' "$0"; exit 0;;
    *) echo "see -h"; exit 1;;
  esac
done
POOL="${POOL:-$BENCH_POOL}"   # pool to inspect for pg_num/size (defaults to bench pool)

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: '$1' required but not found"; exit 1; }; }
need ceph; need jq; need python3

OUT=$(mktemp -d /tmp/ceph_dpa.XXXXXX)
trap 'rm -rf "$OUT"' EXIT
say() { echo "[$(date +%H:%M:%S)] $*" >&2; }

# ── locate the OSD and its local pid (if any) ───────────────────────────────────
if [[ -z "$OSD" ]]; then
  OSD=$(pgrep -af '[c]eph-osd' 2>/dev/null | sed -nE 's/.* -i +([0-9]+).*/\1/p' | head -1)
  OSD=${OSD:-0}
fi
TELL="ceph tell osd.$OSD"
if ! $TELL version >/dev/null 2>&1; then
  echo "ERROR: cannot reach osd.$OSD via 'ceph tell' (check id / auth / conf)"; exit 1
fi
PID=$(pgrep -af '[c]eph-osd' 2>/dev/null | sed -nE "s/^([0-9]+) .* -i +$OSD( .*|$)/\1/p" | head -1)
LOCAL=0; [[ -n "${PID:-}" && -r "/proc/$PID/stat" ]] && LOCAL=1

say "analyzing osd.$OSD  window=${WINDOW}s  local_pid=${PID:-none}  bench_pool=${BENCH_POOL:-<live load>}"

# ── identify the OSD's REAL backing devices (cephadm OSDs live on LVM/dm) ───────────
# ceph osd metadata lists the physical devices behind this OSD; prefer those over guessing.
ceph osd metadata "$OSD" 2>/dev/null > "$OUT/metadata.json"
OSD_DEVS=$(jq -r '[.devices, .bluefs_db_devices, .bluefs_wal_devices] | map(select(. != null and . != "")) | join(",")' "$OUT/metadata.json" 2>/dev/null)
if [[ -z "$DEVS" ]]; then
  if [[ -n "$OSD_DEVS" ]]; then
    DEVS="$OSD_DEVS"          # the actual data/db/wal disks for this OSD
    say "watching osd.$OSD backing devices from metadata: $DEVS"
  elif [[ "$LOCAL" -eq 1 ]]; then
    DEVS=$(lsblk -dno NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}' | grep -vE '^loop|^sr' | paste -sd, -)
    say "WARNING: could not read OSD devices from metadata; watching ALL whole-disks ($DEVS) — may not be where this OSD writes"
  fi
fi
IFS=',' read -r -a DEV_ARR <<< "${DEVS:-}"

# diskstats matches the kernel name in field 3 (e.g. dm-0, sdb1, nvme0n1); try exact then basename
snap_disk() { for d in "${DEV_ARR[@]:-}"; do [[ -n "$d" ]] && awk -v x="$d" '$3==x' /proc/diskstats; done; }
snap_cpu() { # per-thread utime+stime + comm
  [[ "$LOCAL" -eq 1 ]] || return 0
  for t in /proc/$PID/task/*/; do
    tid=$(basename "$t")
    read -r comm < "$t/comm" 2>/dev/null || continue
    # stat: utime=14 stime=15 (fields are space-sep; comm in parens may contain spaces)
    s=$(sed -E 's/^[0-9]+ \(.*\) //' "$t/stat" 2>/dev/null) || continue
    set -- $s; echo "$tid ${13} ${14} $comm"   # after removing "pid (comm) ", field13=utime field14=stime
  done
}

# ── snapshot 1 ──────────────────────────────────────────────────────────────────
$TELL perf dump > "$OUT/perf1.json" 2>/dev/null
snap_disk > "$OUT/disk1.txt"; snap_cpu > "$OUT/cpu1.txt"
T0=$(date +%s.%N)

PERF_PID=""
if [[ "$DO_PERF" -eq 1 && "$LOCAL" -eq 1 ]] && command -v perf >/dev/null 2>&1; then
  perf record -g -o "$OUT/perf.data" -p "$PID" -- sleep "$WINDOW" >/dev/null 2>&1 & PERF_PID=$!
fi

# ── drive or observe load for the window ────────────────────────────────────────
if [[ -n "$BENCH_POOL" ]]; then
  say "running: rados bench -p $BENCH_POOL $WINDOW write $BENCH_ARGS"
  rados bench -p "$BENCH_POOL" "$WINDOW" write $BENCH_ARGS > "$OUT/rados.txt" 2>&1
else
  say "observing live load for ${WINDOW}s"
  sleep "$WINDOW"
fi
[[ -n "$PERF_PID" ]] && wait "$PERF_PID" 2>/dev/null

# ── snapshot 2 ──────────────────────────────────────────────────────────────────
T1=$(date +%s.%N)
$TELL perf dump > "$OUT/perf2.json" 2>/dev/null
snap_disk > "$OUT/disk2.txt"; snap_cpu > "$OUT/cpu2.txt"

# ── one-shot collections ────────────────────────────────────────────────────────
$TELL dump_historic_ops      > "$OUT/historic.json" 2>/dev/null
$TELL dump_historic_slow_ops > "$OUT/historic_slow.json" 2>/dev/null
$TELL dump_mempools          > "$OUT/mempools.json" 2>/dev/null
$TELL config show 2>/dev/null | jq '{
    osd_op_num_shards, osd_op_num_shards_hdd, osd_op_num_shards_ssd,
    osd_op_num_threads_per_shard, osd_op_num_threads_per_shard_hdd, osd_op_num_threads_per_shard_ssd,
    osd_op_queue, osd_op_queue_cut_off,
    bluestore_throttle_bytes, bluestore_throttle_deferred_bytes, bluestore_throttle_cost_per_io,
    bluestore_prefer_deferred_size_hdd, bluestore_prefer_deferred_size_ssd, osd_memory_target
  }' > "$OUT/config.json" 2>/dev/null
[[ "$LOCAL" -eq 1 ]] && awk '/VmRSS/{print $2*1024}' /proc/$PID/status > "$OUT/rss.txt" 2>/dev/null
if [[ -n "$PERF_PID" && -s "$OUT/perf.data" ]]; then
  perf report -i "$OUT/perf.data" --stdio 2>/dev/null | grep -E '^\s+[0-9]' | head -25 > "$OUT/perf_report.txt"
fi

# ── cluster context (always available via `ceph`; key for distributed bottlenecks) ──
ceph osd perf -f json 2>/dev/null > "$OUT/osdperf.json"
ceph -s 2>/dev/null > "$OUT/status.txt"
# mClock scheduler config + device class. A low measured IOPS capacity silently paces ops
# even on idle HW; and an OSD classed HDD uses iops_hdd AND osd_op_num_shards_hdd=1.
{
  echo "osd_op_queue $(ceph config get osd.$OSD osd_op_queue 2>/dev/null || ceph config get osd osd_op_queue 2>/dev/null)"
  echo "osd_mclock_profile $(ceph config get osd.$OSD osd_mclock_profile 2>/dev/null)"
  echo "iops_ssd $(ceph config get osd.$OSD osd_mclock_max_capacity_iops_ssd 2>/dev/null)"
  echo "iops_hdd $(ceph config get osd.$OSD osd_mclock_max_capacity_iops_hdd 2>/dev/null)"
  echo "rotational $(jq -r '.rotational // empty' "$OUT/metadata.json" 2>/dev/null)"
  echo "bdev_type $(jq -r '.bluestore_bdev_type // empty' "$OUT/metadata.json" 2>/dev/null)"
  echo "device_class $(jq -r '.default_device_class // .device_class // empty' "$OUT/metadata.json" 2>/dev/null)"
  echo "op_shards_hdd $(ceph config get osd.$OSD osd_op_num_shards_hdd 2>/dev/null)"
  echo "op_shards_ssd $(ceph config get osd.$OSD osd_op_num_shards_ssd 2>/dev/null)"
} > "$OUT/mclock.txt" 2>/dev/null
# pool geometry (too few PGs serializes ops per-PG → low concurrency on idle HW)
if [[ -n "$POOL" ]]; then
  pgn=$(ceph osd pool get "$POOL" pg_num 2>/dev/null | awk '{print $2}')
  psz=$(ceph osd pool get "$POOL" size 2>/dev/null | awk '{print $2}')
  nosd=$(ceph osd ls 2>/dev/null | wc -l)
  echo "$POOL pg_num=$pgn size=$psz num_osds=$nosd" > "$OUT/pool.txt"
fi

echo "$T0 $T1" > "$OUT/window.txt"
say "collected; analyzing"

# ════════════════════════════════════════════════════════════════════════════════
python3 - "$OUT" "$OSD" <<'PY'
import json, sys, os, glob
from datetime import datetime

D, OSD = sys.argv[1], sys.argv[2]
t0, t1 = map(float, open(f"{D}/window.txt").read().split())
W = max(t1 - t0, 1e-6)

def load(f):
    try: return json.load(open(f))
    except Exception: return {}
p1, p2 = load(f"{D}/perf1.json"), load(f"{D}/perf2.json")

def g(d, *path):
    for k in path:
        if not isinstance(d, dict) or k not in d: return None
        d = d[k]
    return d

def ctr(section, name):           # plain counter delta over window
    a, b = g(p1, section, name), g(p2, section, name)
    if isinstance(a,(int,float)) and isinstance(b,(int,float)): return b-a
    return None

def tavg_ms(section, name):       # windowed avg latency (ms) of a time_avg counter
    a, b = g(p1, section, name), g(p2, section, name)
    if not (isinstance(a,dict) and isinstance(b,dict)): return None
    dc = (b.get("avgcount",0) - a.get("avgcount",0))
    ds = (b.get("sum",0.0)   - a.get("sum",0.0))
    if dc <= 0: return None
    return (ds/dc)*1000.0

def line(label, val, unit="", w=34):
    v = f"{val:.3f}" if isinstance(val,float) else ("—" if val is None else str(val))
    print(f"  {label:<{w}} {v:>12} {unit}")

H=lambda t: (print("\n"+"═"*76), print("  "+t), print("═"*76))

# ── 1. THROUGHPUT & OP LATENCY ─────────────────────────────────────────────────
H("1. THROUGHPUT & CLIENT OP LATENCY (osd.%s, window=%.1fs)"%(OSD,W))
opw   = ctr("osd","op_w") or 0
opwb  = ctr("osd","op_w_in_bytes") or 0
opr   = ctr("osd","op_r") or 0
print(f"  write ops/s            {opw/W:>10.1f}    write MB/s {opwb/1e6/W:>8.1f}    read ops/s {opr/W:>8.1f}")
print()
line("op_w_latency (total)",        tavg_ms("osd","op_w_latency"), "ms")
line("  op_before_dequeue_op_lat",  tavg_ms("osd","op_before_dequeue_op_lat"), "ms  (arrival→dequeue: sched/PG-lock wait)")
line("  op_w_prepare_latency",      tavg_ms("osd","op_w_prepare_latency"), "ms  (dequeue→prepared)")
line("  op_w_process_latency",      tavg_ms("osd","op_w_process_latency"), "ms  (full process incl. replication)")
line("subop_w_latency (replica)",   tavg_ms("osd","subop_w_latency"), "ms")

# ── 2. STAGE BREAKDOWN from historic ops ────────────────────────────────────────
H("2. PER-OP STAGE BREAKDOWN (avg gap between consecutive events, ms)")
hist = load(f"{D}/historic.json")
ops = (hist.get("ops") or hist.get("Ops") or [])
def parse_ts(s):
    try: return datetime.strptime(s, "%Y-%m-%dT%H:%M:%S.%f%z").timestamp()
    except Exception:
        try: return datetime.strptime(s.split('+')[0].split('.')[0], "%Y-%m-%dT%H:%M:%S").timestamp()
        except Exception: return None
from collections import defaultdict
gaps = defaultdict(lambda: [0.0,0]); nops=0
for op in ops:
    evs = g(op,"type_data","events") or []
    pts=[]
    for e in evs:
        ts=parse_ts(e.get("time",""));
        if ts is not None: pts.append((ts, e.get("event","?")))
    if len(pts) < 2: continue
    nops+=1
    for (ta,na),(tb,nb) in zip(pts, pts[1:]):
        d=(tb-ta)*1000.0
        if d>=0: k=f"{na} → {nb}"; gaps[k][0]+=d; gaps[k][1]+=1
if nops:
    rows=sorted(((s/c, k, c) for k,(s,c) in gaps.items() if c), reverse=True)
    print(f"  ({nops} ops in historic buffer; stages ranked by avg duration)\n")
    for avg,k,c in rows[:14]:
        print(f"  {avg:>9.3f} ms   {k}   (n={c})")
else:
    print("  no historic ops with parseable events (idle OSD? raise osd_op_history_size)")

# ── 3. BLUESTORE STAGE LATENCIES ────────────────────────────────────────────────
H("3. BLUESTORE TXC STAGE LATENCIES (windowed avg, ms)")
for nm,lbl in [("state_prepare_lat","prepare (build txc, onode load)"),
               ("txc_throttle_lat","THROTTLE wait (blocks PG-worker!)"),
               ("state_kv_queued_lat","kv_queued (wait for kv_sync thread)"),
               ("state_kv_commiting_lat","kv_committing"),
               ("kv_sync_lat","kv_sync (RocksDB submit_transaction_sync)"),
               ("kv_commit_lat","kv_commit"),
               ("state_deferred_aio_wait_lat","deferred aio wait"),
               ("commit_lat","txc total commit"),
               ("submit_lat","txc submit")]:
    line(nm, tavg_ms("bluestore",nm), "ms  "+lbl)
oh, om = ctr("bluestore","onode_hits"), ctr("bluestore","onode_misses")
if oh is not None and om is not None and (oh+om)>0:
    print(f"  onode cache: {oh} hits / {om} misses  ({100*oh/(oh+om):.0f}% hit) over window")

# ── 4. THROTTLES ────────────────────────────────────────────────────────────────
H("4. THROTTLES (windowed wait latency + saturation)")
thr=[k for k in (p2 or {}) if k.startswith("throttle-")]
printed=False
for k in sorted(thr):
    wait=tavg_ms(k,"wait")
    val=g(p2,k,"val"); mx=g(p2,k,"max")
    gof=ctr(k,"get_or_fail_fail")
    full = (f"{100*val/mx:.0f}% full" if (isinstance(val,(int,float)) and isinstance(mx,(int,float)) and mx) else "")
    if (wait and wait>0.01) or (gof and gof>0) or full:
        printed=True
        print(f"  {k.replace('throttle-',''):<40} wait={('%.3f ms'%wait) if wait else '—':>10}  {full}  blocked={gof or 0}")
if not printed: print("  no throttle showing measurable wait or saturation")

# ── 5. PER-THREAD CPU ───────────────────────────────────────────────────────────
H("5. PER-THREAD CPU (grouped by thread name; % of one core)")
def read_cpu(f):
    out={}
    for ln in open(f) if os.path.exists(f) else []:
        p=ln.split();
        if len(p)>=4:
            tid=p[0]; ut=int(p[1]); st=int(p[2]); comm=" ".join(p[3:])
            out[tid]=(ut+st, comm)
    return out
c1,c2=read_cpu(f"{D}/cpu1.txt"),read_cpu(f"{D}/cpu2.txt")
CLK=os.sysconf("SC_CLK_TCK")
if c1 and c2:
    grp=defaultdict(float)
    import re
    for tid,(tot2,comm) in c2.items():
        if tid in c1:
            dt=(tot2-c1[tid][0])/CLK
            name=re.sub(r'\d+$','',comm).rstrip('-_') or comm   # strip trailing index (msgr-worker-1→msgr-worker)
            grp[name]+=dt
    total=sum(grp.values())
    print(f"  (Σ ≈ {100*total/W:.0f}% of one core = {total/W:.2f} cores busy in ceph-osd)\n")
    for name,dt in sorted(grp.items(),key=lambda x:-x[1])[:12]:
        pct=100*dt/W
        bar='█'*min(int(pct/5),40)
        print(f"  {name:<22} {pct:>7.1f}%  {bar}")
else:
    print("  (OSD not local or /proc unreadable — CPU profiling skipped)")

# ── 6. MEMORY ───────────────────────────────────────────────────────────────────
H("6. MEMORY (mempools + RSS)")
mp=load(f"{D}/mempools.json")
pools=g(mp,"mempool","by_pool") or {}
rows=[]
for name,v in pools.items():
    if isinstance(v,dict) and "bytes" in v: rows.append((v["bytes"],v.get("items",0),name))
for b,it,name in sorted(rows,reverse=True)[:12]:
    print(f"  {name:<32} {b/1e6:>9.1f} MB   items={it}")
if os.path.exists(f"{D}/rss.txt"):
    rss=int(open(f"{D}/rss.txt").read().strip() or 0)
    tgt=g(load(f"{D}/config.json"),"osd_memory_target")
    print(f"\n  process RSS {rss/1e6:.0f} MB" + (f"  (osd_memory_target={int(float(tgt))/1e6:.0f} MB)" if tgt else ""))

# ── 7. DEVICES ──────────────────────────────────────────────────────────────────
H("7. BLOCK DEVICES (over window)")
def rd(f):
    o={}
    for ln in open(f) if os.path.exists(f) else []:
        x=ln.split()
        if len(x)>=14: o[x[2]]=dict(rd=int(x[3]),srd=int(x[5]),msr=int(x[6]),wr=int(x[7]),swr=int(x[9]),msw=int(x[10]),tk=int(x[12]),wq=int(x[13]))
    return o
a,b=rd(f"{D}/disk1.txt"),rd(f"{D}/disk2.txt")
if a and b:
    print(f"  {'dev':<8}{'r/s':>8}{'w/s':>8}{'rMB/s':>8}{'wMB/s':>8}{'r_await':>9}{'w_await':>9}{'aqu':>6}{'%util':>7}")
    for dev in b:
        if dev not in a: continue
        d={k:b[dev][k]-a[dev][k] for k in b[dev]}
        ra=d['msr']/d['rd'] if d['rd'] else 0; wa=d['msw']/d['wr'] if d['wr'] else 0
        print(f"  {dev:<8}{d['rd']/W:>8.1f}{d['wr']/W:>8.1f}{d['srd']*512/1e6/W:>8.1f}{d['swr']*512/1e6/W:>8.1f}{ra:>9.2f}{wa:>9.2f}{d['wq']/(W*1000):>6.2f}{min(d['tk']/(W*1000)*100,100):>6.1f}%")
else:
    print("  (devices not local or none specified — skipped; use -d sdX,sdY)")

# ── cluster context (for distributed bottlenecks) ───────────────────────────────
import re, statistics
def read_kv(path):
    d={}
    if os.path.exists(path):
        for ln in open(path):
            p=ln.split(None,1)
            if len(p)==2 and p[1].strip() not in ("","None"): d[p[0]]=p[1].strip()
    return d
mcl  = read_kv(f"{D}/mclock.txt")
pool = open(f"{D}/pool.txt").read().strip() if os.path.exists(f"{D}/pool.txt") else ""
# per-OSD commit latency (straggler check)
opj=load(f"{D}/osdperf.json")
infos = g(opj,"osdstats","osd_perf_infos") or opj.get("osd_perf_infos") or []
oslat={}
for e in infos:
    i=e.get("id"); cl=g(e,"perf_stats","commit_latency_ms")
    if i is not None and cl is not None: oslat[i]=cl
# health / recovery
st = open(f"{D}/status.txt").read() if os.path.exists(f"{D}/status.txt") else ""
recovering = any(w in st for w in ("recovery","backfill","recovering","degraded","misplaced"))

# ── replica-vs-local split from §2 event gaps ───────────────────────────────────
def gap_avg(pred):
    tot=0.0; cnt=0
    for k,(s,c) in gaps.items():
        if pred(k): tot+=s; cnt+=c
    return ((tot/cnt) if cnt else None)
repl_wait    = gap_avg(lambda k: k=="op_commit → sub_op_commit_rec")
local_commit = gap_avg(lambda k: k.startswith("waiting for subops") and k.endswith("→ op_commit"))
straggle     = gap_avg(lambda k: k=="sub_op_commit_rec → sub_op_commit_rec")

# ── 8. SYNTHESIS ────────────────────────────────────────────────────────────────
H("8. LIKELY BOTTLENECK (evidence-based)")
print("  cluster context:")
if pool:        print(f"    pool          {pool}")
if oslat:
    med=statistics.median(oslat.values()); mx=max(oslat.values()); mxo=max(oslat,key=oslat.get)
    print(f"    osd commit_lat median={med:.0f}ms max={mx:.0f}ms (osd.{mxo})  [ceph osd perf — snapshot, run during load]")
if mcl.get("osd_op_queue"): print(f"    scheduler     {mcl.get('osd_op_queue')}  profile={mcl.get('osd_mclock_profile','?')}  "
                                   f"iops_ssd={mcl.get('iops_ssd','?')} iops_hdd={mcl.get('iops_hdd','?')}")
_rot=mcl.get("rotational"); _bdev=mcl.get("bdev_type"); _dclass=mcl.get("device_class")
_is_hdd = (_rot=="1") or (_bdev=="hdd") or (_dclass=="hdd")
if _rot is not None or _bdev or _dclass:
    print(f"    device        class={_dclass or '?'} rotational={_rot or '?'} bdev_type={_bdev or '?'}  "
          f"op_shards(hdd/ssd)={mcl.get('op_shards_hdd','?')}/{mcl.get('op_shards_ssd','?')}")
print(f"    recovery/scrub active: {'YES' if recovering else 'no'}")
print()

flags=[]
opw_lat = tavg_ms("osd","op_w_latency")
deq     = tavg_ms("osd","op_before_dequeue_op_lat")
kvsync  = tavg_ms("bluestore","kv_sync_lat")
thrwait = tavg_ms("bluestore","txc_throttle_lat")
kvq     = tavg_ms("bluestore","state_kv_queued_lat")

# straggler = one OSD's commit latency far above peers AND meaningfully high in
# absolute terms (an idle `ceph osd perf` snapshot is ~0ms, so require a real floor).
straggler_osd=None
if oslat:
    _med=statistics.median(oslat.values()); _mx=max(oslat.values()); _mxo=max(oslat,key=oslat.get)
    if _mx > 50 and _mx > 3*max(_med,1): straggler_osd=_mxo

# Replication-bound takes priority: when waiting for peer acks dwarfs local commit.
repl_bound = (repl_wait and local_commit and repl_wait > 1.5*local_commit and repl_wait > 20) \
             or (repl_wait and opw_lat and repl_wait > 0.5*opw_lat)
if repl_bound:
    msg=(f"REPLICATION-BOUND: this OSD waits ~{repl_wait:.0f}ms for peer commit acks "
         f"(op_commit→sub_op_commit_rec) while its own local commit is only ~{local_commit or 0:.0f}ms"
         + (f"; the two peer acks arrive ~{straggle:.0f}ms apart" if straggle else "") + ".")
    # straggler vs systemic?
    if straggler_osd is not None:
        msg+=f" A STRAGGLER stands out: osd.{straggler_osd} commit_lat={oslat[straggler_osd]:.0f}ms ≫ peers — fix/replace it."
    else:
        msg+=(" Latency is UNIFORM across OSDs (no straggler — but note ceph osd perf is a snapshot;"
              " re-check during load), so the limiter is the path between OSDs — ops queue on idle"
              " hardware. Ranked suspects:")
    flags.append(msg)
    if straggler_osd is None:
        sched=(mcl.get("osd_op_queue") or "")
        # is the watched device actually busy? (decides genuine-HDD-limit vs mClock-pacing)
        maxutil=None
        if a and b:
            for dev in b:
                if dev in a:
                    dd={k:b[dev][k]-a[dev][k] for k in b[dev]}; uu=min(dd['tk']/(W*1000)*100,100)
                    maxutil=uu if maxutil is None else max(maxutil,uu)
        if "mclock" in sched:
            eff = mcl.get('iops_hdd') if _is_hdd else mcl.get('iops_ssd')
            cls = "HDD" if _is_hdd else ("SSD" if (_bdev=="ssd" or _dclass=="ssd" or _rot=="0") else "?")
            base=(f"(a) mCLOCK + DEVICE CLASS — scheduler={sched}, this OSD is classed {cls} "
                  f"(rotational={_rot or '?'}/bdev={_bdev or '?'}), so mClock uses iops_{'hdd' if _is_hdd else 'ssd'}"
                  f"={eff or '?'} as capacity" + (f" and forces osd_op_num_shards={mcl.get('op_shards_hdd','?')} (HDD default, vs ssd={mcl.get('op_shards_ssd','?')})" if _is_hdd else "") + ". ")
            if _is_hdd:
                if maxutil is not None and maxutil < 50:
                    base+=(f"The watched device is only ~{maxutil:.0f}% busy, so either (i) mClock is pacing the HDDs BELOW "
                           f"their capacity (tune: osd_mclock_profile=high_client_ops, or re-measure/raise "
                           f"osd_mclock_max_capacity_iops_hdd), OR (ii) the wrong device is being watched (verify with "
                           f"`ceph osd metadata {OSD} | grep devices`). ")
                elif maxutil is not None:
                    base+=(f"The watched device is ~{maxutil:.0f}% busy — if it nears 100%, these HDDs are simply at their "
                           f"throughput limit (expected for HDD; not a software bug). ")
                else:
                    base+=("Device util wasn't captured — check the OSD's real device util during load to tell "
                           "'mClock pacing below capacity' from 'HDDs genuinely maxed'. ")
                base+=("Only reclassify to ssd if these are actually fast disks misreporting rotational=1 (e.g. some "
                       "VMs/RAID); do NOT reclassify real HDDs. ")
            base+="Decisive test: `ceph config set osd osd_op_queue wpq` + restart OSDs → throughput up & util rises ⇒ mClock was pacing; flat & util high ⇒ device-bound."
            flags.append(base)
        else:
            flags.append(f"(a) scheduler={sched or '?'} (not mClock) — pacing unlikely; focus on (b)/(c).")
        if pool:
            m=re.search(r'pg_num=(\d+) size=(\d+) num_osds=(\d+)', pool)
            if m:
                pn,sz,no=map(int,m.groups()); tgt=max(no*100//max(sz,1),pn)
                if pn < no*50//max(sz,1):
                    flags.append(f"(b) TOO FEW PGs — {pool}. {pn} PGs over {no} OSDs serializes ops per-PG (PG lock), "
                                 f"capping parallelism on idle HW. Target ≈ {tgt} (round to power of 2). "
                                 f"`ceph osd pool set <pool> pg_num <N>`.")
        flags.append("(c) NETWORK BANDWIDTH — ping latency may be fine yet each 4MB write ships ~2× to replicas; "
                     "a saturated virtual NIC queues data. Test throughput (not ping): `iperf3` between OSD hosts; "
                     "compare to NIC speed (`ethtool`).")

# Local-OSD signals (reported, but demoted when replication-bound).
local_notes=[]
if opw_lat and deq and deq > 0.4*opw_lat:
    local_notes.append(f"SCHEDULER/PG-LOCK WAIT: op_before_dequeue={deq:.2f}ms ({100*deq/opw_lat:.0f}% of op_w_latency). Knobs: osd_op_num_shards*, osd_op_num_threads_per_shard*.")
if opw_lat and (kvq or 0)+(kvsync or 0) > 0.4*opw_lat:
    local_notes.append(f"KV COMMIT PATH: kv_queued={kvq or 0:.2f}+kv_sync={kvsync or 0:.2f}ms — single kv_sync/RocksDB fsync. Look at DB device/compaction.")
if thrwait and thrwait > 1.0:
    note=f"local txc_throttle_lat={thrwait:.2f}ms"
    if repl_bound: local_notes.append(note+" — SYMPTOM of the backed-up pipeline (replication), not the root cause; ignore unless replication is ruled out.")
    else: flags.append(f"BLUESTORE THROTTLE STALL: txc_throttle_lat={thrwait:.2f}ms — PG-worker blocks for write budget. Knobs: bluestore_throttle_bytes/_deferred_bytes (and the device).")
if a and b:
    for dev in b:
        if dev in a:
            d={k:b[dev][k]-a[dev][k] for k in b[dev]}; u=min(d['tk']/(W*1000)*100,100)
            wa=d['msw']/d['wr'] if d['wr'] else 0; ra=d['msr']/d['rd'] if d['rd'] else 0
            aw=max(wa,ra); ios=d['wr']+d['rd']
            if u>90:
                flags.append(f"DEVICE SATURATED: {dev} at {u:.0f}% util — storage is the hard limit.")
            elif aw>10 and u<50 and ios>0:
                flags.append(f"LATENCY-BOUND DEVICE: {dev} await={aw:.0f}ms at only {u:.0f}% util ({ios/W:.0f} IO/s) — "
                             f"the backing store is HIGH-LATENCY, not bandwidth-limited. Classic of NETWORK/REMOTE storage "
                             f"(RBD/iSCSI/SAN), NESTED virtualization (OSD on a VM disk backed by another Ceph/RBD), or a "
                             f"shared/contended backend. Each commit waits on it, so latency stays high while the disk looks "
                             f"idle. If OSDs sit on network-backed volumes, THAT is your floor — local NVMe/SSD is needed for "
                             f"real throughput; mClock/PG tuning won't move it. (Check: is this device an RBD/virtio/SAN LUN?)")
if c1 and c2:
    grp=defaultdict(float)
    for tid,(tot2,comm) in c2.items():
        if tid in c1: grp[re.sub(r'\d+$','',comm).rstrip('-_') or comm]+=(tot2-c1[tid][0])/CLK
    for name,dt in grp.items():
        if 100*dt/W>85: flags.append(f"CPU-BOUND THREAD GROUP: '{name}' ≈ {100*dt/W:.0f}% of a core.")

if not flags:
    print("  No single dominant signal. Compare §2 stage gaps and the §1 latency split;\n  the largest stage is your starting point.")
else:
    for i,f in enumerate(flags,1): print(f"  [{i}] {f}\n")
if local_notes:
    print("  local-OSD notes (this node):")
    for n in local_notes: print(f"    - {n}")
    print()
print("  Method note: stock Ceph has no direct mutex-contention counter. PG-lock/")
print("  scheduler contention shows up as op_before_dequeue_op_lat and the")
print("  'queued_for_pg → reached_pg' gap in section 2. For actual lock symbols,")
print("  re-run with -p (perf) — see section below if captured.")
pr=f"{D}/perf_report.txt"
if os.path.exists(pr) and os.path.getsize(pr):
    print("\n  ── perf hot symbols (look for *mutex*, *lock*, rocksdb, crc/csum) ──")
    for ln in open(pr): print("   "+ln.rstrip())
print()
PY
say "done"
