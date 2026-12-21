#!/usr/bin/env python3
"""Application health checker.

Checks one or more HTTP(S) endpoints and reports each one as UP (the response
status is in the expected range) or DOWN (unexpected status, timeout,
connection refused, DNS or TLS failure). Standard library only.

Exit codes: 0 = all UP, 1 = at least one DOWN, 2 = usage error.
"""
from __future__ import annotations

import argparse
import http.client
import json
import socket
import ssl
import sys
import time
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass
from datetime import UTC, datetime
from urllib.parse import urlsplit


@dataclass
class Result:
    url: str
    up: bool
    status: int | None
    reason: str
    latency_ms: float
    checked_at: str


def parse_expected(spec: str) -> set[int]:
    """'200-399' or '200,204' or '200-299,301' -> set of status codes."""
    codes: set[int] = set()
    for part in spec.split(","):
        part = part.strip()
        if "-" in part:
            lo, hi = (int(x) for x in part.split("-", 1))
            codes.update(range(lo, hi + 1))
        elif part:
            codes.add(int(part))
    if not codes:
        raise ValueError("empty expected-status spec")
    return codes


def install_resolve(hosts: set[str], ip: str) -> None:
    """Send connections for `hosts` to `ip` (like curl --resolve); SNI and cert checks still use the hostname."""
    real_getaddrinfo = socket.getaddrinfo

    def getaddrinfo(host, *args, **kwargs):
        return real_getaddrinfo(ip if host in hosts else host, *args, **kwargs)

    socket.getaddrinfo = getaddrinfo


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def check(url: str, timeout: float, retries: int, expected: set[int],
          ctx: ssl.SSLContext, follow_redirects: bool = True) -> Result:
    handlers: list = [urllib.request.HTTPSHandler(context=ctx)]
    if not follow_redirects:
        handlers.append(_NoRedirect())
    opener = urllib.request.build_opener(*handlers)
    status: int | None = None
    reason = ""
    latency = 0.0
    for attempt in range(retries + 1):
        start = time.monotonic()
        status, reason = None, ""
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "app-health-checker/1.0"})
            with opener.open(req, timeout=timeout) as resp:
                status = resp.status
                resp.read(4096)
        except urllib.error.HTTPError as exc:
            status = exc.code
        except urllib.error.URLError as exc:
            reason = f"{type(exc.reason).__name__}: {exc.reason}"
        except (OSError, http.client.HTTPException) as exc:
            reason = f"{type(exc).__name__}: {exc}"
        latency = (time.monotonic() - start) * 1000
        if status is not None:
            reason = f"HTTP {status}"
            if status in expected:
                break
        if attempt < retries:
            time.sleep(min(0.5 * 2 ** attempt, 5))
    return Result(url=url, up=status is not None and status in expected, status=status,
                  reason=reason, latency_ms=round(latency, 1),
                  checked_at=datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"))


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Check whether applications are UP or DOWN by HTTP status code.")
    p.add_argument("urls", nargs="*", help="URLs to check")
    p.add_argument("-f", "--file", help="file with one URL per line (# for comments)")
    p.add_argument("--expect", default="200-399", help="expected status codes, e.g. 200 or 200-299,301 (default 200-399)")
    p.add_argument("--timeout", type=float, default=5.0, help="seconds per request (default 5)")
    p.add_argument("--retries", type=int, default=2, help="retries before declaring DOWN (default 2)")
    p.add_argument("--no-follow", action="store_true", help="do not follow redirects")
    p.add_argument("--cacert", help="CA bundle to verify TLS certificates against")
    p.add_argument("--insecure", action="store_true", help="skip TLS verification (not recommended)")
    p.add_argument("--resolve", metavar="IP", help="connect to IP for every URL host (like curl --resolve)")
    p.add_argument("--interval", type=float, default=0, help="watch mode: seconds between rounds (0 = check once)")
    p.add_argument("--count", type=int, default=0, help="watch mode: number of rounds (0 = until Ctrl-C)")
    p.add_argument("--json", action="store_true", help="print JSON instead of a table")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    urls = list(args.urls)
    if args.file:
        with open(args.file, encoding="utf-8") as fh:
            urls += [ln.strip() for ln in fh if ln.strip() and not ln.lstrip().startswith("#")]
    if not urls:
        build_parser().print_usage(sys.stderr)
        print("error: give at least one URL", file=sys.stderr)
        return 2
    try:
        expected = parse_expected(args.expect)
    except ValueError as exc:
        print(f"error: bad --expect: {exc}", file=sys.stderr)
        return 2

    ctx = ssl.create_default_context(cafile=args.cacert)
    if args.insecure:
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    if args.resolve:
        install_resolve({urlsplit(u).hostname for u in urls}, args.resolve)

    rounds = 0
    ups = {u: 0 for u in urls}
    last: dict[str, Result] = {}
    try:
        while True:
            rounds += 1
            for url in urls:
                r = check(url, args.timeout, args.retries, expected, ctx, not args.no_follow)
                prev = last.get(url)
                last[url] = r
                ups[url] += r.up
                if args.json:
                    print(json.dumps(asdict(r)), flush=True)
                elif args.interval == 0 or prev is None or prev.up != r.up:
                    state = "UP  " if r.up else "DOWN"
                    print(f"{r.checked_at}  {state}  {r.reason:<40.40}  {r.latency_ms:>8.1f} ms  {url}", flush=True)
            if args.interval <= 0 or (args.count and rounds >= args.count):
                break
            time.sleep(args.interval)
    except KeyboardInterrupt:
        pass

    if rounds > 1 and not args.json:
        print(f"\nUptime over {rounds} rounds:")
        for url in urls:
            print(f"  {ups[url] / rounds * 100:6.2f}%  {url}")
    return 0 if all(r.up for r in last.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
