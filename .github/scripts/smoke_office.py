"""Probe the public entry points without generating downloads or changing billing."""

from contextlib import closing
import http.client
import json
import sys
import time
from urllib.parse import urlsplit


def verify(origin):
    host = urlsplit(origin)
    if host.scheme != "https" or host.path or host.hostname not in {"officeresume.com", "staging.previews.officeresume.com"}:
        raise ValueError("Expected Office Resume production or staging")
    checks = [("/", 200), ("/api/billing/offers", 200), ("/updates/appcast.xml", 200)]
    if host.hostname == "officeresume.com":
        checks += [("/admin", 303), ("/admin/", 303), ("/admin/sign-in", 200),
                   ("/admin/v1/summary", 401), ("/admin/v1/billing-check", 401),
                   ("/backoffice/", 404), ("/control-panel", 404)]
    else:
        checks += [("/admin", 404), ("/admin/", 404), ("/admin/sign-in", 404),
                   ("/admin/v1/summary", 404), ("/backoffice/", 404)]
    for path, expected in checks:
        with closing(http.client.HTTPSConnection(host.hostname, timeout=20)) as connection:
            connection.request("GET", path)
            reply = connection.getresponse()
            data = reply.read()
            if reply.status != expected:
                raise RuntimeError(f"{path}: expected HTTP {expected}, got {reply.status}")
            if expected == 303 and reply.getheader("Location") != "/admin/sign-in":
                raise RuntimeError(f"{path}: expected redirect to /admin/sign-in, got {reply.getheader('Location')}")
            if path == "/api/billing/offers" and set(json.loads(data)["offers"]) != {"monthly", "yearly", "lifetime"}:
                raise RuntimeError("The billing catalog is missing launch plans")


if __name__ == "__main__":
    for attempt in range(5):
        try:
            verify(sys.argv[1])
            print("Website, billing offers, update feed, admin and back-office access checks passed")
            break
        except (RuntimeError, OSError, ValueError):
            if attempt == 4:
                raise
            time.sleep(4)
