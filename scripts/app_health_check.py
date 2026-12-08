#!/usr/bin/env python3
"""
app_health_check.py - HTTP application health checker.
AccuKnox DevOps assignment, Problem Statement 2, objective 4.

An application is UP when it answers with an expected HTTP status code (by default
any 2xx or 3xx) within the timeout. It is DOWN when it answers with any other
status (4xx/5xx), times out, refuses the connection, or fails DNS or TLS. A failed
check is retried before the application is declared DOWN, so one dropped request
does not count as an outage.

Watch mode (--interval N) keeps checking every N seconds, logs every UP/DOWN state
change, and prints each URL's uptime % when stopped.

Uses the Python standard library only, so it runs anywhere Python 3.8+ is installed.

Exit codes: 0 = every URL is UP, 1 = at least one URL is DOWN, 2 = usage error.
"""
from __future__ import annotations

import argparse
import http.client
import logging
import signal
import ssl
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from typing import Optional

USER_AGENT = "app-health-check/1.0"
log = logging.getLogger("app_health_check")


@dataclass
class Result:
    url: str
    up: bool
    detail: str           # e.g. "HTTP 200 OK" or "timed out after 5s"
    elapsed_ms: int
    attempts: int
    status: Optional[int] = None   # None when there was no HTTP response at all


@dataclass
class UrlState:
    """Watch-mode bookkeeping for one URL."""
    checks: int = 0
    ups: int = 0
    up: Optional[bool] = None
    since: float = field(default_factory=time.monotonic)


# ---------------------------------------------------------------------------
# Checking
# ---------------------------------------------------------------------------
def _ms_since(start: float) -> int:
    return int((time.monotonic() - start) * 1000)


def check_once(url: str, timeout: float, ssl_ctx: ssl.SSLContext, expected: set) -> Result:
    """One HTTP GET. Never raises: every failure becomes a DOWN result."""
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT}, method="GET")
    start = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=timeout, context=ssl_ctx) as response:
            response.read(1024)  # make sure a body actually starts arriving
            status, reason = response.status, response.reason or ""
    except urllib.error.HTTPError as err:          # 4xx / 5xx: the app answered
        status, reason = err.code, err.reason or ""
    except urllib.error.URLError as err:           # DNS, refused, TLS, connect timeout
        return Result(url, False, f"unreachable: {err.reason}", _ms_since(start), 1)
    except TimeoutError:                           # read timeout
        return Result(url, False, f"timed out after {timeout:g}s", _ms_since(start), 1)
    except (http.client.HTTPException, OSError) as err:  # bad response, reset connection
        return Result(url, False, f"error: {err.__class__.__name__}: {err}", _ms_since(start), 1)

    detail = f"HTTP {status} {reason}".strip()
    return Result(url, status in expected, detail, _ms_since(start), 1, status)


def check_with_retries(url: str, timeout: float, retries: int, retry_delay: float,
                       ssl_ctx: ssl.SSLContext, expected: set) -> Result:
    """Retry DOWN results so one dropped request is not reported as an outage."""
    result = check_once(url, timeout, ssl_ctx, expected)
    attempt = 1
    while not result.up and attempt <= retries:
        log.debug("Attempt %d for %s failed (%s); retrying in %gs",
                  attempt, url, result.detail, retry_delay)
        time.sleep(retry_delay)
        attempt += 1
        result = check_once(url, timeout, ssl_ctx, expected)
    result.attempts = attempt
    return result


def report(result: Result) -> None:
    verdict = "UP  " if result.up else "DOWN"
    tries = f" after {result.attempts} attempts" if result.attempts > 1 else ""
    message = f"{verdict} {result.url} - {result.detail} in {result.elapsed_ms} ms{tries}"
    (log.info if result.up else log.error)(message)


# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------
def status_set(spec: str) -> set:
    """'200-399', '200,204' or '200-299,404' -> set of status codes."""
    codes = set()
    try:
        for part in spec.split(","):
            part = part.strip()
            if "-" in part:
                low, high = (int(x) for x in part.split("-", 1))
                codes.update(range(low, high + 1))
            else:
                codes.add(int(part))
    except ValueError:
        raise argparse.ArgumentTypeError(f"invalid status list: {spec!r}")
    if not codes or min(codes) < 100 or max(codes) > 599:
        raise argparse.ArgumentTypeError(f"status codes must be 100-599: {spec!r}")
    return codes


def positive(kind):
    def convert(value: str):
        number = kind(value)
        if number < 0:
            raise argparse.ArgumentTypeError(f"must be >= 0, got {value}")
        return number
    return convert


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Check whether web applications are UP or DOWN from their HTTP status codes.",
        epilog="Exit codes: 0 = all UP, 1 = at least one DOWN, 2 = usage error.")
    parser.add_argument("urls", nargs="*", help="URL(s) to check, e.g. https://wisecow.local")
    parser.add_argument("-f", "--file", help="file with one URL per line (# starts a comment)")
    parser.add_argument("-t", "--timeout", type=positive(float), default=5.0,
                        help="seconds to wait for a response (default: 5)")
    parser.add_argument("-r", "--retries", type=positive(int), default=2,
                        help="extra attempts before declaring DOWN (default: 2)")
    parser.add_argument("--retry-delay", type=positive(float), default=2.0,
                        help="seconds between attempts (default: 2)")
    parser.add_argument("-e", "--expected-status", type=status_set, default=status_set("200-399"),
                        metavar="CODES", help="status codes that mean UP (default: 200-399)")
    parser.add_argument("-k", "--insecure", action="store_true",
                        help="don't verify TLS certificates (self-signed, e.g. wisecow.local)")
    parser.add_argument("-i", "--interval", type=positive(float), default=0,
                        help="watch mode: check every N seconds until stopped (default: once)")
    parser.add_argument("-l", "--log-file", default="app_health.log",
                        help="log file (default: app_health.log; '' to disable)")
    parser.add_argument("-v", "--verbose", action="store_true", help="also log each retry")
    args = parser.parse_args(argv)

    urls = list(args.urls)
    if args.file:
        try:
            with open(args.file, encoding="utf-8") as handle:
                urls += [line.split("#", 1)[0].strip() for line in handle]
        except OSError as err:
            parser.error(f"cannot read {args.file}: {err.strerror}")
    urls = [u for u in urls if u]
    if not urls:
        parser.error("give at least one URL (or --file)")
    for url in urls:
        if not url.startswith(("http://", "https://")):
            parser.error(f"URL must start with http:// or https://: {url}")
    args.urls = urls
    return args


def setup_logging(log_file: str, verbose: bool) -> None:
    formatter = logging.Formatter("%(asctime)s [%(levelname)-7s] %(message)s",
                                  datefmt="%Y-%m-%d %H:%M:%S %Z")
    handlers = [logging.StreamHandler(sys.stdout)]
    if log_file:
        handlers.append(logging.FileHandler(log_file, encoding="utf-8"))
    for handler in handlers:
        handler.setFormatter(formatter)
        log.addHandler(handler)
    log.setLevel(logging.DEBUG if verbose else logging.INFO)


def _duration(seconds: float) -> str:
    minutes, secs = divmod(int(seconds), 60)
    hours, minutes = divmod(minutes, 60)
    return f"{hours}h{minutes:02d}m{secs:02d}s" if hours else f"{minutes}m{secs:02d}s"


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def run_once(args, ssl_ctx) -> int:
    results = [check_with_retries(u, args.timeout, args.retries, args.retry_delay,
                                  ssl_ctx, args.expected_status) for u in args.urls]
    for result in results:
        report(result)
    up = sum(r.up for r in results)
    summary = f"Summary: {up}/{len(results)} UP"
    (log.info if up == len(results) else log.error)(summary)
    return 0 if up == len(results) else 1


def watch(args, ssl_ctx) -> int:
    states = {u: UrlState() for u in args.urls}

    def stop(signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)

    log.info("Watching %d URL(s) every %gs (Ctrl+C to stop)", len(args.urls), args.interval)
    try:
        while True:
            for url in args.urls:
                result = check_with_retries(url, args.timeout, args.retries, args.retry_delay,
                                            ssl_ctx, args.expected_status)
                state = states[url]
                state.checks += 1
                state.ups += result.up
                if state.up is not None and state.up != result.up:
                    was = "UP" if state.up else "DOWN"
                    log.warning("STATE CHANGE: %s is now %s (was %s for %s)", url,
                                "UP" if result.up else "DOWN", was,
                                _duration(time.monotonic() - state.since))
                    state.since = time.monotonic()
                elif state.up is None:
                    state.since = time.monotonic()
                state.up = result.up
                report(result)
            time.sleep(args.interval)
    except KeyboardInterrupt:
        log.info("Stopped. Uptime during this run:")
        for url, state in states.items():
            pct = 100.0 * state.ups / state.checks if state.checks else 0.0
            now = "UP" if state.up else "DOWN"
            log.info("  %s: %.1f%% (%d/%d checks UP), currently %s", url, pct,
                     state.ups, state.checks, now)
        return 0


def main(argv=None) -> int:
    args = parse_args(argv)
    try:
        setup_logging(args.log_file, args.verbose)
    except OSError as err:
        print(f"ERROR: cannot write log file {args.log_file}: {err.strerror}", file=sys.stderr)
        return 2
    ssl_ctx = ssl.create_default_context()
    if args.insecure:
        ssl_ctx.check_hostname = False
        ssl_ctx.verify_mode = ssl.CERT_NONE
    return watch(args, ssl_ctx) if args.interval > 0 else run_once(args, ssl_ctx)


if __name__ == "__main__":
    sys.exit(main())
