"""Runs the script's background part on its own, the way main.lua starts it."""
import json, os, subprocess, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def work(job, cache, path, lang="", aid=None, script=ROOT):
    """The worker's reply, with the time it took from start to end as "ms"."""
    options = {"job": job, "cache": cache, "file": path, "lang": lang, "aid": aid}
    command = ["mpv", "--no-config", "--idle=yes", "--no-terminal", "--force-window=no", "--vid=no",
               "--load-scripts=no", "--osc=no", "--ytdl=no", "--load-stats-overlay=no", "--load-console=no",
               "--load-auto-profiles=no", "--load-select=no", "--load-positioning=no", "--load-commands=no",
               "--script=" + script]
    command += [f"--script-opts-append=mpv-oped-{k}={v}" for k, v in options.items() if v]
    started = time.monotonic()
    reply = json.loads(subprocess.run(command, capture_output=True, text=True).stdout)
    reply["ms"] = round((time.monotonic() - started) * 1000)
    return reply
