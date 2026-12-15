"""Compare the shipped HTTPS endpoint with the signed bytes on gh-pages."""

import argparse
import hashlib
import http.client
from pathlib import Path
import sys
import time
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET


PUBLIC = "https://w3d-su.github.io/plainsong/appcast.xml"
BRANCH = "https://raw.githubusercontent.com/w3d-su/plainsong/gh-pages/appcast.xml"
LIMIT = 16 * 1024 * 1024


def download(url):
    target = urlsplit(url)
    connection = http.client.HTTPSConnection(target.hostname, timeout=10)
    try:
        connection.request("GET", target.path, headers={"Cache-Control": "no-cache"})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError(f"{url} returned HTTP {response.status}")
        data = response.read(LIMIT + 1)
        if not data or len(data) > LIMIT:
            raise ValueError(f"{url} returned an empty or oversized feed")
        if response.length not in (0, None):
            raise ValueError(f"{url} returned a truncated feed")
        return data
    finally:
        connection.close()


def describe(data):
    return f"{len(data)} bytes, sha256={hashlib.sha256(data).hexdigest()}"


def check(expected, attempts):
    if len(expected) > LIMIT:
        raise ValueError("oversized gh-pages feed")
    root = ET.fromstring(expected)
    if root.tag != "rss" or root.find("./channel/item/enclosure") is None:
        raise ValueError("invalid gh-pages feed")
    print(f"gh-pages/appcast.xml {describe(expected)}", flush=True)
    for attempt in range(1, attempts + 1):
        try:
            actual = download(PUBLIC)
            if actual != expected:
                raise ValueError(f"{PUBLIC} returned different bytes ({describe(actual)})")
        except (ValueError, OSError, http.client.HTTPException) as error:
            if attempt == attempts:
                raise
            print(f"attempt {attempt}/{attempts} failed. {error}. Retrying in 10s.", flush=True)
            time.sleep(10)
        else:
            print(f"{PUBLIC} HTTP 200, byte-identical to gh-pages")
            return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--published", type=Path, help="appcast.xml from the exact published git tree")
    parser.add_argument("--attempts", type=int, default=1)
    args = parser.parse_args()
    if not 1 <= args.attempts <= 20:
        parser.error("use 1 to 20 attempts")
    try:
        check(args.published.read_bytes() if args.published else download(BRANCH), args.attempts)
    except (ValueError, OSError, http.client.HTTPException, ET.ParseError) as error:
        sys.exit(f"Public appcast check failed. {error}")


if __name__ == "__main__":
    main()
