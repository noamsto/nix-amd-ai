# Strata `--expert-cache` 15000 against 10000 and 20000 on v0.2.15 (#388)

halo serves Flash-Next through Strata at `--expert-cache 10000`, chosen in [#354](../qwen38-flash-next-strata-expert-cache-2026-11-16/README.md)
to free GTT at a cost of −18 % decode at 512 and −29 % at 128K. Agent work on halo is estimated to decode at 80–90K tokens of context (not
measured here), so it would pay most of that cost. A middle size was never measured. This run puts 15000 next to 10000 and 20000.

Every number is from one **Strix Halo (Ryzen AI MAX+ 395, Radeon 8060S / gfx1151, 123 GiB RAM, 104 GiB GTT limit)** host,
measured 2026-12-08 on **Strata v0.2.15** (engine `c775728`, `strata --version` 0.1.61) with `UD-IQ4_XS-v31` (4 shards,
Unsloth `Qwen3.8-Flash-Next-GGUF` snapshot `d9620119`), through the #354 harness: stages `foot`, `A` and `B`, `-c 131072`,
`--prefill auto --spec 4 --spec-min-p 0.5 --kv int8 --mmap-experts`, MTP drafting, BF16 mmproj vision. That is the #354
arm, **not** production's flags (`--prefill 16384`, `--batch 2`, `--conversation-cache-mib 12288`, `contextSize 262144`),
so absolute numbers are not production's. Nothing here transfers to gfx1150. One run per cell: differences of a few
percent are not claimed.

The host was shared. The load gate passed at the start of every row (loadavg 1.8–4.0), but another job ran beside the
rows and pushed the 1-minute load average to 20–34 during them. That is the main caveat on the speed table.

## Verdict

**Recommend `--expert-cache 15000` for halo.** It recovers most of the decode that 10000 gives up, at a cost of about
14–16 GiB of MemAvailable against 10000 (against 20000 it leaves 3.6–13.5 GiB more, depending on the source; that figure is noisy and not claimed, see Footprint). Treat the speed gap as large in direction and loose in size: single runs on a
loaded host.

- Decode at 128K (the agent-relevant cell): 36.9 t/s at 20000, **34.7 at 15000 (−6 %)**, 28.3 at 10000 (−23 %).
  At 32K: 38.7 / 37.2 / 28.3. At 512: 40.0 / 35.7 / 25.6.
- Agent replay: 107.4 s at 20000, 117.7 s at 15000 (+10 %), 229.7 s at 10000 (+114 %). The 10000 replay is far above
  #354's 161.8 s for the same size; its A row ran under the heaviest load of the three (peak 30.9), so read it as
  "slower than 15000", not as a measured +114 %.
- Headroom, from the footprint rows: MemAvailable after load is 115.7 − 84.4 = 31.3 GiB at 20000, 34.9 GiB at 15000
  and 50.6 GiB at 10000 (lowest during the row: 22.3 / 30.7 / 50.0). Going 10000 → 15000 costs about **14–16 GiB** of
  MemAvailable (15.7 from the absolute values, 14.6 from the baseline-corrected drops, 13.6–16.4 from `run.sh`'s own
  `mem_after_load` across the foot, A and B rows), and GTT rises 34.9 → 48.3 GiB. The task brief put halo's MemAvailable at about 35 GiB in normal use at 10000; that figure is not measured here. Taking it
  as given, 15000 would leave roughly 20 GiB. The owner decides whether that is enough for builds plus a second resident
  model with vision; if it is not, 10000 stays and its decode cost stands.
- 15000 is not a free lunch against 20000: −6 % at 128K, −11 % at 512, +10 % replay, for 3.6–13.5 GiB more MemAvailable (`footprint.py` against `run.sh`'s `mem_after_load`, which disagree) than
  20000 here. The 20000 row's own footprint is noisy (see Footprint), so that last figure is not claimed.

## Speed

Default arm, 131072 context, MTP on, v0.2.15, halo. Rows `A` (tool call, prefill 4K, decode 512, decode 32K, replay,
vision) and `B` (decode 128K, whose prefill gives the 128K cell); ± is the standard deviation of the iterations inside
the cell. Tool call and vision passed on every row.

| halo, v0.2.15 | --expert-cache 20000 | --expert-cache 15000 | --expert-cache 10000 |
| --- | ---: | ---: | ---: |
| Prefill 4K (t/s) | 716.1 | 408.1 | 340.2 |
| Prefill 32K (t/s) | 732.3 | 698.1 | 432.3 |
| Prefill 128K (t/s) | 663.0 | 641.1 | 438.2 |
| Decode 512 (t/s, T=0.7) | 40.0 ± 1.8 | 35.7 ± 2.3 | 25.6 ± 5.5 |
| Decode 32K (t/s) | 38.7 ± 2.0 | 37.2 ± 1.6 | 28.3 ± 3.0 |
| Decode 128K (t/s) | 36.9 ± 4.3 | 34.7 ± 0.9 | 28.3 ± 1.7 |
| MTP acceptance at 512 / 32K / 128K | 0.525 / 0.571 / 0.567 | 0.501 / 0.568 / 0.611 | 0.469 / 0.580 / 0.569 |
| Agent replay, normalized (s, lower is better) | 107.4 | 117.7 | 229.7 |
| Replay, time to first token summed (s) | 66.2 | 72.4 | 130.6 |
| Load time, spawn to ready (s) | 52.0 | 30.0 | 16.0 |
| Peak 1-minute loadavg during the A / B rows | 22.2 / 20.2 | 25.0 / 28.0 | 30.9 / 34.2 |

- Prefill 4K at 15000 (408) is far below 20000 (716) while 32K and 128K are close to it (698 vs 732, 641 vs 663). A
  4K prompt is the shortest cell and the most exposed to another job's load; no cache-size cause is claimed for it.
- The ranking 20000 > 15000 > 10000 holds in every decode cell, and the loss grows toward the smaller cache, but the
  load peaks also rise in that order (22 → 25 → 31 on A). Load and cache size are therefore not separated: a repeat
  with the host quiet is the way to pin the 10000 numbers. #354 saw 24.8 t/s at 128K for 10000 on v0.2.13; this run's
  28.3 is in the same range.

## Footprint

One `foot` row per size (tool call, prefill 4K, decode 512), sampled by `footprint.py`; all values GiB.

| --expert-cache | GTT peak | GTT loaded | process RSS loaded (file / anon) | GTT + RSS | RSS peak | VmLck | MemAvailable baseline | MemAvailable drop, loaded | MemAvailable drop, lowest |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 20000 | 61.6 | 61.1 | 43.3 (37.2 / 1.9) | 104.4 | 51.5 | 26.8 | 115.7 | 84.4 | 93.4 |
| 15000 | 48.3 | 48.3 | 52.6 (48.5 / 4.1) | 100.9 | 57.1 | 26.8 | 115.3 | 80.4 | 84.6 |
| 10000 | 34.9 | 34.9 | 70.9 (65.2 / 4.7) | 105.8 | 76.4 | 26.8 | 116.4 | 65.8 | 66.4 |

| freed against 20000 | freed GTT | reappeared as locked | as reclaimable file | as anon | rest | MemAvailable drop, change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 15000 | +12.8 | +0.0 | +11.3 | +2.2 | −0.7 | −4.0 |
| 10000 | +26.2 | +0.0 | +28.0 | +2.8 | −4.6 | −18.6 |

- GTT peak and loaded agree at 15000 and 10000; at 20000 the sampler's loaded reading (61.1) sits 0.5 GiB below its peak
  (61.6, the figure #352, #354 and #356 report). The freed-GTT table above uses the loaded column, so against the peak
  it would read +13.3 / +26.7.
- `VmLck` is 26.8 GiB at every size, as in #354: a smaller cache frees GPU memory, not locked memory.
- The freed GTT comes back as reclaimable file pages (11.3 GiB at 15000, 28.0 at 10000), so MemAvailable counts it.
  Whether those pages are reclaimed fast enough under real pressure is **unmeasured**.
- The 20000 row's MemAvailable drop moved between sessions (84.4 here, 91.6 in #354, 73.1 in #352) and its system
  `Mlocked` delta is +20.2 here against +26–27 elsewhere, so the 15000-versus-20000 headroom (+3.6 GiB by `footprint.py`; 6.4 / 13.0 / 13.5 GiB by `run.sh`'s `mem_after_load` on the foot / A / B rows) is the weakest
  figure in this table. 10000 − 15000 (14–16 GiB) is the better-supported one.

## Host load

- `rows.sh` started each row only below loadavg 4: start values 1.75–3.96, waits 0–180 s, none flagged, exit 0 on all
  9 rows, no amdgpu fault lines in the kernel log (`load.jsonl`, committed here). End-of-row load was 9.7–17.0.
- Rows ran stage by stage in the order 15000, 20000, 10000 so that page-cache warmth and host drift do not line up
  with cache size. They did not average out: 10000 still saw the highest peaks.
- A `/v1/stats` busy check returned `not found` on the engine port; the load gate and the signal
  file were the busy checks. lemond's resident model was loaded and answering after the last row (`Qwen3.8-Flash-Next-Strata`).

- The last row ended at 11:06 and lemond's resident model was restored then; it was loaded and answering at about 11:26. At
  11:29, after the run, the host's memory-pressure watchdog saw MemAvailable at 1.4 GiB, unloaded the resident Strata
  model and loaded a smaller one. No row overlapped that event, and it is not an effect of any cache size here.

## Not measured

- Quality: not rerun. #354 showed ΔKLD +0.0004 ± 0.0004 at 10000 against 20000; 15000 was not measured, and no reason
  to expect it to differ was tested.
- Reload cost, behaviour under real memory pressure, repeats of any size, and a quiet-host rerun.
- Production flags (`--prefill 16384`, `--batch 2`, conversation cache): the arm here is #354's.

## Reproduce

```sh
nix build .#strata -o result-strata --max-jobs 2 --cores 12
export WORK=<work dir> CACHE=<corpus cache.json at rev 4166bc4> PY=<python with numpy regex jinja2 pyyaml requests psutil pillow tqdm> \
  STRATA_OUT=$PWD/result-strata MTP_RT=<mtp/rt> MMPROJ=<mmproj file> REF=<Q8_0 reference logits> \
  BASE_PACK=<v31 pack> BASE_SHARD=<v31 shard 1>      # REF is required by rows.sh but never read by foot, A or B
R=bench-logs/qwen38-flash-next-strata-2bit-2026-11-15/rows.sh
D=bench-logs/qwen38-flash-next-strata-expert-cache-2026-11-16
for s in foot A B; do for n in 15000 20000 10000; do $R base $s $n || break 2; done; done   # exit 2: another bench live, retry; exit 9: wedge, stop
python3 $D/tables.py speed --rows $WORK/base/rows.jsonl --sizes 20000,15000,10000
python3 $D/tables.py footprint --dir $WORK/base --sizes 20000,15000,10000
python3 $D/test_tables.py && bash $D/test_rows.sh
```

`rows.jsonl` and `load.jsonl` in this directory are the run's, with the Strata store path replaced by `<strata-0.2.15>`.
`WORK/base` must be empty at the start: `tables.py` keeps the last row for a repeated label.
