#!/usr/bin/env python3
"""Compare the helper's results with the OP/ED chapters that releases ship.

The helper never looks at chapters, so they can serve as the correct answers.

    evaluate.py scan LIBRARY catalog.jsonl          read durations and chapters (ffprobe)
    evaluate.py extract catalog.jsonl AUDIO         copy the audio to a fast disk (optional)
    evaluate.py run catalog.jsonl AUDIO [options]   run the helper and report

AUDIO holds the same tree as LIBRARY. It can be LIBRARY itself, but then every
run reads the whole library again. Nothing is ever written to LIBRARY.
"""
import argparse, collections, json, os, re, shutil, statistics, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
TRUTH = {
    "op": re.compile(r"^(op|opening|opening credits)\b", re.I),
    "ed": re.compile(r"^(ed|ending|ending credits|credits start)\b", re.I),
}
# Names used by streaming services. "Intro" can also be a cold open, so these
# only count as a match, never as a miss.
SOFT = {"op": re.compile(r"^(intro|avant\+op)$", re.I), "ed": re.compile(r"^credits$", re.I)}


def scan(library, catalog):
    with open(catalog, "w") as out:
        for folder, _, files in sorted(os.walk(library)):
            for name in sorted(f for f in files if f.endswith((".mkv", ".mp4"))):
                path = os.path.join(folder, name)
                probe = subprocess.run(
                    ["ffprobe", "-v", "error", "-of", "json", "-show_format", "-show_chapters", path],
                    capture_output=True, text=True)
                entry = json.loads(probe.stdout or "{}")
                if "format" in entry:
                    entry["path"] = os.path.relpath(path, library)
                    entry["library"] = os.path.abspath(library)
                    out.write(json.dumps(entry) + "\n")


def extract(catalog, audio, lang):
    for e in load(catalog):
        target = os.path.join(audio, e["path"])
        if os.path.exists(target):
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        part = target + ".part"
        subprocess.run(
            ["mpv", "--no-config", "--load-scripts=no", "--vid=no", "--sid=no", "--really-quiet",
             "--alang=" + lang, "--audio-samplerate=11025", "--audio-channels=mono", "--audio-format=s16",
             "--of=matroska", "--oac=flac", "--o=" + part, os.path.join(e["library"], e["path"])], check=True)
        os.rename(part, target)


def load(catalog):
    return [json.loads(line) for line in open(catalog)]


def chapters(entry, kind, patterns):
    duration = float(entry["format"]["duration"])
    for c in entry.get("chapters", []):
        start, end = float(c["start_time"]), float(c["end_time"])
        title = c.get("tags", {}).get("title", "")
        # A marker without a real end (Credits Start) is compared by its start only.
        if patterns[kind].match(title) and end - start > 25 and duration < 4200:
            yield start, end


def judge(entry, kind, found):
    """(verdict, start error, end error)"""
    truth = list(chapters(entry, kind, TRUTH))
    other = "ed" if kind == "op" else "op"
    if not found:
        return ("missed" if truth else "none"), 0, 0
    near = lambda t: min(found["end"], t[1]) - max(found["start"], t[0]) > 20
    for t in truth:
        if near(t):
            return "found", found["start"] - t[0], found["end"] - t[1]
    for t in [*chapters(entry, kind, SOFT), *chapters(entry, other, TRUTH), *chapters(entry, other, SOFT)]:
        if near(t):
            return "soft", found["start"] - t[0], found["end"] - t[1]
    return ("extra" if truth or entry.get("chapters") else "unknown"), 0, 0


def run_show(entries, args):
    if args.keep:
        cache = os.path.join(args.keep, os.path.dirname(entries[0]["path"]))
        os.makedirs(cache, exist_ok=True)
    else:
        cache = tempfile.mkdtemp(prefix="oped-eval-")
    rows = []
    for i, e in enumerate(entries):
        path = os.path.join(args.audio, e["path"])
        if args.no_templates or i == 0:
            for f in os.listdir(cache):
                if f.endswith((".op", ".ed", ".show")):
                    os.remove(os.path.join(cache, f))
        found = {}
        for kind in ("op", "ed"):
            out = subprocess.run([args.helper, kind, "--cache", cache, "--mpv", "mpv", path],
                                 capture_output=True, text=True).stdout
            r = json.loads(out)
            found[kind] = r
        for kind, r in found.items():
            verdict, ds, de = judge(e, kind, r.get(kind))
            other = found["ed" if kind == "op" else "op"]
            # An opening played as the ending is reported as the ending.
            if verdict == "missed" and judge(e, kind, other.get("ed", other.get("op")))[0] == "found":
                verdict = "none"
            rows.append((e, kind, r, verdict, ds, de))
    if not args.keep:
        shutil.rmtree(cache)
    return rows


def run(args):
    shows = collections.OrderedDict()
    for e in load(args.catalog):
        if args.only.lower() in e["path"].lower() and os.path.exists(os.path.join(args.audio, e["path"])):
            shows.setdefault(os.path.dirname(e["path"]), []).append(e)
    with ThreadPoolExecutor(args.jobs) as pool:
        results = list(pool.map(lambda s: run_show(s, args), shows.values()))
    total, starts, ends = collections.Counter(), [], []
    for folder, rows in zip(shows, results):
        for kind in ("op", "ed"):
            mine = [r for r in rows if r[1] == kind]
            c = collections.Counter(r[3] for r in mine)
            total.update((kind, k) for k in c.elements())
            hits = [r for r in mine if r[3] == "found"]
            starts += [r[4] for r in hits]
            ends += [r[5] for r in hits]
            worst = max((max(abs(r[4]), abs(r[5])) for r in hits), default=0)
            print(f"{folder[-58:]:58} {kind} " + " ".join(f"{k}:{c[k]}" for k in sorted(c)) + f"  worst {worst:.2f}s")
            for e, _, r, verdict, ds, de in mine:
                off = verdict in ("found", "soft") and max(abs(ds), abs(de)) > 1
                if args.verbose or verdict in ("missed", "extra") or off or "error" in r:
                    f = r.get(kind) or {}
                    where = f"{f['start']:.1f}-{f['end']:.1f}" if f else "-"
                    print(f"      {verdict:7} {os.path.basename(e['path'])[-50:]:50} {where:>15} "
                          f"{ds:+.2f} {de:+.2f} {r.get('how', r.get('error'))} {r.get('ms')}ms")
    print()
    for kind in ("op", "ed"):
        print(kind.upper(), {k: n for (kk, k), n in sorted(total.items()) if kk == kind})
    for name, errors in (("start", starts), ("end", ends)):
        if errors:
            a = sorted(map(abs, errors))
            print(f"{name} error: median {statistics.median(a):.2f}s  95% {a[int(len(a) * .95)]:.2f}s  "
                  f"max {a[-1]:.2f}s  over 1s: {sum(x > 1 for x in a)} of {len(a)}")


p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
sub = p.add_subparsers(dest="command", required=True)
s = sub.add_parser("scan"); s.add_argument("library"); s.add_argument("catalog")
s = sub.add_parser("extract"); s.add_argument("catalog"); s.add_argument("audio"); s.add_argument("--lang", default="jpn,ja,Japanese")
s = sub.add_parser("run"); s.add_argument("catalog"); s.add_argument("audio")
s.add_argument("--helper", default=os.path.join(HERE, "../target/release/oped"))
s.add_argument("--only", default="", help="only paths containing this")
s.add_argument("--jobs", type=int, default=6, help="shows at once; use 1 on a hard disk")
s.add_argument("--no-templates", action="store_true", help="compare episodes every time")
s.add_argument("--keep", metavar="DIR", help="keep fingerprints there, so that the next run reads no audio")
s.add_argument("-v", "--verbose", action="store_true")
a = p.parse_args()
if a.command == "scan":
    scan(a.library, a.catalog)
elif a.command == "extract":
    extract(a.catalog, a.audio, a.lang)
else:
    run(a)
