#!/usr/bin/env python3
"""One-time provisioning of the lab organization in TheHive.

Run once after the Compose stack is healthy. Idempotent: reruns (for example after a
reboot) recognize existing objects by name/login and skip creating them again, so a
second `terraform apply` or a manual rerun does not duplicate the organization, its
users, or the Wazuh service account's API key.

Logs in with TheHive's documented default administrator account, then:
  1. creates the lab organization,
  2. creates a student admin account (org-admin profile) with a generated password,
  3. creates a student analyst account (analyst profile) with a generated password,
  4. creates an org-scoped Wazuh service account (Service type) with a profile that has
     alert creation permissions, and prints its generated API key once.

All generated secrets are written to stdout, which the caller redirects into the
protected credentials file; nothing is printed to the systemd journal or returned on
the command line.
"""
import argparse
import secrets
import sys
import time

from thehive4py import TheHiveApi
from thehive4py.errors import TheHiveError
from thehive4py.query.filters import Eq

DEFAULT_ADMIN_LOGIN = "admin@thehive.local"
DEFAULT_ADMIN_PASSWORD = "secret"  # noqa: S105 - TheHive's documented initial login


def wait_for_api(api, attempts=60, delay=10):
    for attempt in range(1, attempts + 1):
        try:
            api.organisation.find()
            return
        except TheHiveError as error:
            if attempt == attempts:
                raise
            print("waiting for TheHive API (%s)" % error, file=sys.stderr)
            time.sleep(delay)


def find_profile(api, *names):
    """Returns the name of the first predefined profile matching one of the given names.

    TheHive 5 identifies profiles by name in user payloads, while `_id` is an opaque
    graph id such as "~8200", so matching has to use `name`."""
    profiles = {profile["name"].lower(): profile["name"] for profile in api.profile.find()}
    for wanted in names:
        if wanted.lower() in profiles:
            return profiles[wanted.lower()]
    raise LookupError(
        "no profile named any of: %s (available: %s)" % (", ".join(names), ", ".join(profiles))
    )


def ensure_organisation(api, name, description):
    for org in api.organisation.find():
        if org["name"] == name:
            return org
    return api.organisation.create({"name": name, "description": description})


def ensure_user(api, login, name, profile, organisation, user_type="Normal"):
    for user in api.user.find(filters=Eq("login", login)):
        return user, False
    created = api.user.create(
        {
            "login": login,
            "name": name,
            "profile": profile,
            "organisation": organisation,
            "type": user_type,
        }
    )
    return created, True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True, help="TheHive base URL, e.g. http://127.0.0.1:9000")
    parser.add_argument("--org-name", required=True)
    parser.add_argument("--admin-login", required=True)
    parser.add_argument("--analyst-login", required=True)
    parser.add_argument("--service-login", required=True)
    parser.add_argument(
        "--rotate-service-key",
        action="store_true",
        help="Print a freshly renewed API key for the service account even if it already existed.",
    )
    args = parser.parse_args()

    bootstrap_api = TheHiveApi(
        url=args.url, username=DEFAULT_ADMIN_LOGIN, password=DEFAULT_ADMIN_PASSWORD
    )
    wait_for_api(bootstrap_api)

    org = ensure_organisation(bootstrap_api, args.org_name, "SecOps lab organization")

    org_admin_profile = find_profile(bootstrap_api, "org-admin", "orgadmin")
    analyst_profile = find_profile(bootstrap_api, "analyst")

    admin_user, admin_created = ensure_user(
        bootstrap_api, args.admin_login, "Lab administrator", org_admin_profile, org["name"]
    )
    analyst_user, analyst_created = ensure_user(
        bootstrap_api, args.analyst_login, "Lab analyst", analyst_profile, org["name"]
    )
    service_user, service_created = ensure_user(
        bootstrap_api,
        args.service_login,
        "Wazuh integration",
        analyst_profile,
        org["name"],
        user_type="Service",
    )

    if admin_created:
        admin_password = secrets.token_urlsafe(18)
        bootstrap_api.user.set_password(admin_user["_id"], admin_password)
        print("thehive_admin_login=%s" % args.admin_login)
        print("thehive_admin_password=%s" % admin_password)
    else:
        print("thehive_admin_login=%s (already existed, password unchanged)" % args.admin_login)

    if analyst_created:
        analyst_password = secrets.token_urlsafe(18)
        bootstrap_api.user.set_password(analyst_user["_id"], analyst_password)
        print("thehive_analyst_login=%s" % args.analyst_login)
        print("thehive_analyst_password=%s" % analyst_password)
    else:
        print("thehive_analyst_login=%s (already existed, password unchanged)" % args.analyst_login)

    if service_created or args.rotate_service_key:
        api_key = bootstrap_api.user.renew_apikey(service_user["_id"])
        print("thehive_wazuh_service_login=%s" % args.service_login)
        print("thehive_wazuh_service_apikey=%s" % api_key)
    else:
        print(
            "thehive_wazuh_service_login=%s (already existed; rerun with "
            "--rotate-service-key to print a new key)" % args.service_login
        )

    print("thehive_organisation=%s" % org["name"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
