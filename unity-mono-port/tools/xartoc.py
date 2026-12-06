#!/usr/bin/env python3
# Read a remote .pkg (xar) header+TOC via HTTP range requests; print Unity payload start & length.
# usage: xartoc.py URL
import struct
import sys
import urllib.request
import xml.etree.ElementTree as ET
import zlib

url = sys.argv[1]


def rng(a, b):
    req = urllib.request.Request(url, headers={"Range": f"bytes={a}-{b}", "User-Agent": "curl/8"})
    return urllib.request.urlopen(req, timeout=60).read()


h = rng(0, 63)
assert h[:4] == b"xar!", h[:4]
hsize, ver, tocc, tocu, ck = struct.unpack(">HHQQI", h[4:28])
_ = (ver, tocu, ck)
root = ET.fromstring(zlib.decompress(rng(hsize, hsize + tocc - 1)))
heap = hsize + tocc


def walk(el, prefix):
    for f in el.findall("file"):
        name = f.findtext("name")
        path = f"{prefix}/{name}" if prefix else name
        d = f.find("data")
        if d is not None and path.endswith("Payload"):
            print(f"{heap + int(d.findtext('offset'))} {d.findtext('length')}")
            return True
        if walk(f, path):
            return True
    return False


if not walk(root.find("toc"), ""):
    sys.exit("Payload entry not found in xar TOC")
