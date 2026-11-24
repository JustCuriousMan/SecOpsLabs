#!/usr/bin/env python3
"""Wazuh integration that turns a qualifying Wazuh alert into one TheHive alert.

Wazuh runs the custom-w2thive wrapper with the alert file, the service API key and the
hook URL, in that order, and this script keeps that argument order. It is the maintained
successor of the integration published in the Wazuh and TheHive article: the alert
workflow and the filters are the article's, while the client calls target the pinned
thehive4py v2 API.

The TheHive proxy of the lab presents a self-signed certificate and is reachable only
inside the lab subnet, so certificate verification is turned off for this connection.
Provide a trusted lab CA bundle in verify_tls to require validation instead.
"""

import hashlib
import json
import logging
import sys
from datetime import datetime, timezone

from thehive4py import TheHiveApi
from thehive4py.errors import TheHiveError

CONFIG_PATH = "/var/ossec/etc/w2thive.json"
LOG_FORMAT = "%(asctime)s w2thive %(levelname)s %(message)s"

DEFAULTS = {
    "lab": "lab2",
    "min_rule_level": 0,
    "max_suricata_severity": 3,
    "verify_tls": False,
}

# Wazuh observable fields worth promoting to TheHive observables.
OBSERVABLE_FIELDS = (
    ("srcip", "ip"),
    ("dstip", "ip"),
    ("srcuser", "other"),
    ("dstuser", "other"),
    ("url", "url"),
    ("hostname", "hostname"),
)

logger = logging.getLogger("w2thive")


def load_config():
    config = dict(DEFAULTS)
    try:
        with open(CONFIG_PATH, encoding="utf-8") as handle:
            config.update(json.load(handle))
    except FileNotFoundError:
        logger.warning("%s is missing, using the built-in defaults", CONFIG_PATH)
    except (OSError, ValueError) as error:
        logger.warning("cannot read %s (%s), using the built-in defaults", CONFIG_PATH, error)
    return config


def load_alert(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def is_suricata_alert(alert):
    groups = alert.get("rule", {}).get("groups", [])
    if "suricata" not in groups:
        return False
    return isinstance(alert.get("data", {}).get("alert"), dict)


def suricata_severity(alert):
    severity = alert["data"]["alert"].get("severity")
    try:
        return int(severity)
    except (TypeError, ValueError):
        return None


def qualifies(alert, config):
    """Applies the article's filters: ordinary alerts by Wazuh rule level, Suricata
    alerts by the severity of the recorded signature."""
    if is_suricata_alert(alert):
        severity = suricata_severity(alert)
        if severity is None:
            logger.info("skipping Suricata alert without a severity value")
            return False
        return severity <= int(config["max_suricata_severity"])

    level = int(alert.get("rule", {}).get("level", 0))
    return level >= int(config["min_rule_level"])


def source_ref(alert, config):
    """A deterministic reference keeps a redelivery of the same event from creating a
    second TheHive alert."""
    identity = "|".join(
        [
            str(config["lab"]),
            str(alert.get("manager", {}).get("name", "wazuh")),
            str(alert.get("id", "")),
        ]
    )
    return hashlib.sha256(identity.encode("utf-8")).hexdigest()[:32]


def event_timestamp(alert):
    stamp = alert.get("timestamp")
    if not stamp:
        return int(datetime.now(tz=timezone.utc).timestamp() * 1000)
    try:
        parsed = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    except ValueError:
        return int(datetime.now(tz=timezone.utc).timestamp() * 1000)
    return int(parsed.timestamp() * 1000)


def thehive_severity(alert):
    """Maps the Wazuh rule level to the TheHive severity scale."""
    level = int(alert.get("rule", {}).get("level", 0))
    if level >= 12:
        return 4
    if level >= 9:
        return 3
    if level >= 6:
        return 2
    return 1


def observables(alert):
    found = []
    seen = set()
    data = alert.get("data", {})
    for field, data_type in OBSERVABLE_FIELDS:
        value = data.get(field) or alert.get("agent", {}).get(field)
        if not value or not isinstance(value, str):
            continue
        key = (data_type, value)
        if key in seen:
            continue
        seen.add(key)
        found.append({"dataType": data_type, "data": value, "message": "Wazuh field %s" % field})

    signature = data.get("alert", {}) if isinstance(data.get("alert"), dict) else {}
    signature_id = signature.get("signature_id")
    if signature_id:
        found.append(
            {
                "dataType": "other",
                "data": "suricata-sid-%s" % signature_id,
                "message": "Suricata signature id",
            }
        )
    return found


def build_alert(alert, config):
    rule = alert.get("rule", {})
    agent = alert.get("agent", {})
    signature = alert.get("data", {}).get("alert", {})
    signature = signature if isinstance(signature, dict) else {}

    tags = ["wazuh", "lab:%s" % config["lab"], "rule:%s" % rule.get("id", "unknown")]
    if agent.get("name"):
        tags.append("agent:%s" % agent["name"])
    for group in rule.get("groups", []):
        tags.append("group:%s" % group)
    if signature.get("signature_id"):
        tags.append("sid:%s" % signature["signature_id"])

    description = "\n".join(
        [
            "**Rule** %s (level %s): %s" % (rule.get("id"), rule.get("level"), rule.get("description")),
            "**Endpoint** %s (id %s)" % (agent.get("name", "unknown"), agent.get("id", "unknown")),
            "**Manager** %s" % alert.get("manager", {}).get("name", "unknown"),
            "**Wazuh alert id** %s" % alert.get("id", "unknown"),
            "**Event time** %s" % alert.get("timestamp", "unknown"),
            "",
            "```json",
            json.dumps(alert, indent=2, sort_keys=True)[:8000],
            "```",
        ]
    )

    title = signature.get("signature") or rule.get("description") or "Wazuh alert"

    return {
        "type": "suricata" if signature else "wazuh-alert",
        "source": "wazuh:%s" % alert.get("manager", {}).get("name", "wazuh"),
        "sourceRef": source_ref(alert, config),
        "title": "[%s] %s" % (agent.get("name", "lab"), title),
        "description": description,
        "severity": thehive_severity(alert),
        "date": event_timestamp(alert),
        "tags": tags,
        "observables": observables(alert),
    }


def main(argv):
    logging.basicConfig(
        filename="/var/ossec/logs/integrations.log",
        level=logging.INFO,
        format=LOG_FORMAT,
    )

    if len(argv) < 4:
        logger.error("usage: custom-w2thive.py <alert file> <api key> <hook url>")
        return 1

    alert_path, thive_api_key, thive = argv[1], argv[2], argv[3]

    if not thive_api_key or thive_api_key == "PENDING":
        logger.error(
            "no TheHive service API key is configured, run lab2-thehive-apikey as root "
            "on this host to store the key generated on the TheHive host"
        )
        return 0

    config = load_config()

    try:
        alert = load_alert(alert_path)
    except (OSError, ValueError) as error:
        logger.error("cannot read the alert file %s: %s", alert_path, error)
        return 1

    if not qualifies(alert, config):
        logger.info(
            "skipping Wazuh alert %s: rule level %s does not meet the lab filters",
            alert.get("id", "unknown"),
            alert.get("rule", {}).get("level"),
        )
        return 0

    verify = config.get("verify_tls", False)
    thive_api = TheHiveApi(url=thive, apikey=thive_api_key, verify=verify)
    payload = build_alert(alert, config)

    try:
        created = thive_api.alert.create(alert=payload)
    except TheHiveError as error:
        # The key itself must never reach a log file.
        reason = str(error).replace(thive_api_key, "***")
        if "already exist" in reason.lower() or "conflict" in reason.lower():
            logger.info(
                "Wazuh alert %s already has TheHive alert with source reference %s, "
                "no second alert created",
                alert.get("id", "unknown"),
                payload["sourceRef"],
            )
            return 0
        logger.error(
            "TheHive rejected source reference %s: %s", payload["sourceRef"], reason[:500]
        )
        return 1

    logger.info(
        "created TheHive alert %s from Wazuh alert %s with source reference %s",
        created.get("_id"),
        alert.get("id", "unknown"),
        payload["sourceRef"],
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
