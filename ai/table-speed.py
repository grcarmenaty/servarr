#!/usr/bin/env python3
"""Can this disk keep up with the lookup table of the Qwen4 models (docs/18)?

llama.cpp reads 16 random rows of an 11.5 GB table for every token: all at once
for one token while it answers, for 512 tokens at a time while it reads a prompt.
This does the same on the largest model file, without the disk cache.

    python3 table-speed.py /mnt/models/gguf      # seconds; a minute on a hard disk
"""
import glob, mmap, os, random, sys, time

PAGE = 4096
ROWS = 16


def fetch(m, pages):
    """Seconds to read these pages in parallel, the way llama.cpp does."""
    start = time.monotonic()
    for p in sorted(pages):
        m.madvise(mmap.MADV_WILLNEED, p, PAGE)
    for p in pages:
        m[p]
    return time.monotonic() - start


def measure(path, seconds):
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)      # out of the disk cache
    m = mmap.mmap(fd, size, prot=mmap.PROT_READ)
    m.madvise(mmap.MADV_RANDOM)
    seen, out = set(), []
    for count in (ROWS, ROWS * 512):
        times, end = [], time.monotonic() + seconds
        while not times or (time.monotonic() < end and len(times) < 200):
            pages = set()
            while len(pages) < count:                       # never the same page twice
                p = random.randrange(size // PAGE) * PAGE
                if p not in seen:
                    pages.add(p)
            seen |= pages
            if len(seen) > size // PAGE // 4:
                break
            times.append(fetch(m, list(pages)))
        out.append(sorted(times)[len(times) // 2])
    return out[0] * 1000, 512 / out[1]


def main():
    where = sys.argv[1]
    files = glob.glob(where + "/*.gguf") if os.path.isdir(where) else [where]
    if not files:
        sys.exit("no model file in " + where)
    ms, prompt = measure(max(files, key=os.path.getsize), float(sys.argv[2]) if len(sys.argv) > 2 else 5)
    print(f"  while answering:    {ms:.1f} ms more per token (the card itself needs about 28)")
    print(f"  while reading text: at most {prompt:.0f} tokens per second (the card can do about 700)")
    if ms > 10 or prompt < 350:
        print("  TOO SLOW: this disk will hold the card back")
        sys.exit(1)
    print("  fast enough")


main()
