#!/usr/bin/env python3
"""usage: gpu_time.py <pid>  -> accumulated GPU time in ns of the pid (AGXDeviceUserClient AppUsage)."""
import plistlib
import subprocess
import sys

pid = sys.argv[1]
items = plistlib.loads(subprocess.run(["ioreg", "-r", "-a", "-c", "AGXDeviceUserClient"], capture_output=True).stdout)
tot = 0
for it in items:
    if str(it.get("IOUserClientCreator", "")).startswith(f"pid {pid},"):
        for u in it.get("AppUsage", []) or []:
            tot += int(u.get("accumulatedGPUTime", 0))
print(tot)
