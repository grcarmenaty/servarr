#!/usr/bin/env python3
"""Measure a GPU worker (docs/18): speed, temperature, power, video memory.

    sudo python3 measure.py          # one long text and one long answer, ~1 minute
    sudo python3 measure.py 30       # keep the card busy for 30 minutes
"""
import http.client, json, random, subprocess, sys, time, urllib.request

URL = "http://127.0.0.1:8080/v1/chat/completions"
WORDS = "house river stone cloud paper green seven music table window garden silver".split()


def ask(words, tokens):
    # Random text, so that nothing comes from the prompt cache.
    text = " ".join(random.choice(WORDS) for _ in range(words))
    body = {"messages": [{"role": "user", "content": text + "\n\nWrite a long story with these words."}],
            "max_tokens": tokens, "ignore_eos": True}
    key = open("secrets/llama_keys").readline().strip()
    r = urllib.request.Request(URL, json.dumps(body).encode(),
                               {"Content-Type": "application/json", "Authorization": "Bearer " + key})
    return json.load(urllib.request.urlopen(r, timeout=900))["timings"]


def card():
    """temperature, watts, MiB used, MiB total, throttling because of heat"""
    q = "temperature.gpu,power.draw,memory.used,memory.total,clocks_throttle_reasons.hw_thermal_slowdown,clocks_throttle_reasons.sw_thermal_slowdown"
    try:
        out = subprocess.run(["nvidia-smi", "--query-gpu=" + q, "--format=csv,noheader,nounits"],
                             capture_output=True, text=True, timeout=10, check=True).stdout.splitlines()[0].split(", ")
        return float(out[0]), float(out[1]), float(out[2]), float(out[3]), "Active" in (out[4], out[5])
    except (OSError, ValueError, IndexError, subprocess.SubprocessError):
        return None


def main():
    minutes = float(sys.argv[1]) if len(sys.argv) > 1 else 0
    end, first, last, hottest, throttled = time.time() + minutes * 60, None, None, 0, False
    print("  reading t/s  answering t/s   card")
    while True:
        try:
            t = ask(4000 if minutes == 0 or first is None else 1000, 400)
        except (OSError, http.client.HTTPException) as e:
            c = card()
            sys.exit(f"  PROBLEM: no answer from the model ({e})" + (f", card at {c[0]:.0f} C" if c else "")
                     + "\n  If gpu-guard stopped it because of heat: journalctl -u gpu-guard")
        c = card()
        last = t["predicted_per_second"]
        first = first or last
        info = "no nvidia-smi here"
        if c:
            hottest, throttled = max(hottest, c[0]), throttled or c[4]
            info = f"{c[0]:.0f} C, {c[1]:.0f} W, {c[2]:.0f} of {c[3]:.0f} MiB"
        print(f"  {t['prompt_per_second']:11.0f}  {last:13.1f}   {info}", flush=True)
        if time.time() >= end:
            break
    problems = []
    if hottest >= 80:
        problems.append(f"reached {hottest:.0f} C: improve the airflow")
    if throttled:
        problems.append("the card slowed itself down because of heat")
    if last < 0.85 * first:
        problems.append(f"answers became slower: {first:.1f} to {last:.1f} t/s")
    print("  PROBLEM: " + "; ".join(problems) if problems else "  ok")
    sys.exit(bool(problems))


main()
