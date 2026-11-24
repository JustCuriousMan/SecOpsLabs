#!/usr/bin/env python3
"""Deletes TheHive alerts older than the configured retention period.

Run daily by a systemd timer so that one writer (the Wazuh integration) cannot grow
TheHive's storage without bound between classroom sessions. Only deletes alerts that
were never promoted into a case: an alert with a caseId is evidence a student has
already triaged and is left alone regardless of age.
"""
import argparse
import sys
import time

from thehive4py import TheHiveApi
from thehive4py.errors import TheHiveError
from thehive4py.query.filters import Lt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--apikey", required=True)
    parser.add_argument("--retention-days", required=True, type=int)
    args = parser.parse_args()

    api = TheHiveApi(url=args.url, apikey=args.apikey)
    cutoff_ms = int((time.time() - args.retention_days * 86400) * 1000)

    try:
        stale = api.alert.find(filters=Lt("date", cutoff_ms))
    except TheHiveError as error:
        print("could not list alerts: %s" % error, file=sys.stderr)
        return 1

    deleted = 0
    for alert in stale:
        if alert.get("caseId"):
            continue
        try:
            api.alert.delete(alert["_id"])
            deleted += 1
        except TheHiveError as error:
            print("could not delete alert %s: %s" % (alert["_id"], error), file=sys.stderr)

    print(
        "retention: deleted %d of %d alerts older than %d days"
        % (deleted, len(stale), args.retention_days)
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
