#!/usr/bin/env python3
"""Turn `trivy image --format json` output into SARIF for GitHub code scanning.

Usage: trivy-sarif.py image trivy.json compose.yml > trivy.sarif
One result per (package, vulnerability), anchored on the image's line in the compose
file, so the alert points at what to bump or replace. Trivy's own SARIF anchors on paths
inside the image, which don't exist in the repository. The repository is public: code
scanning alerts are only visible to people with write access, unlike the run log, which
only gets counts.
"""
import json
import sys

# Rules are tagged docker (vulnix-sarif.py tags nixos) to tell both apart in the Security
# tab, along with tool:trivy / tool:vulnix.

# Exposure of each image, also a tag (exposure-<tier>), to filter the Security tab with
# tag:exposure-internet first:
#   internet  reads untrusted input from the internet without a login: the public sites
#             (Caddy, Authelia, Home Assistant, Jellyfin, FileBrowser's share links), the BitTorrent peers
#             (qBittorrent) and the pages of the indexers (Byparr's browser)
#   authelia  web UI only reachable after Authelia (password + TOTP)
#   internal  no web UI published (VPN, Thread/Matter, background jobs)
# The tier is part of the rule id: rules are shared by every image of an analysis set,
# and a CVE found in two images of different tiers would otherwise get one set of tags.
# An image missing here fails the scan, so a new service gets classified.
EXPOSURE = {
    "caddy": "internet",
    "authelia/authelia": "internet",
    "ghcr.io/home-assistant/home-assistant": "internet",
    "jellyfin/jellyfin": "internet",
    "gtstef/filebrowser": "internet",
    "lscr.io/linuxserver/qbittorrent": "internet",
    "ghcr.io/thephaseless/byparr": "internet",
    "lscr.io/linuxserver/prowlarr": "authelia",
    "lscr.io/linuxserver/sonarr": "authelia",
    "lscr.io/linuxserver/radarr": "authelia",
    "lscr.io/linuxserver/bazarr": "authelia",
    "ghcr.io/cleanuparr/cleanuparr": "authelia",
    "ghcr.io/autobrr/autobrr": "authelia",
    "qmcgaw/gluetun": "internal",
    "openthread/border-router": "internal",
    "ghcr.io/matter-js/matterjs-server": "internal",
    "ghcr.io/cross-seed/cross-seed": "internal",
    "ghcr.io/stuffanthings/qbit_manage": "internal",
}

# Trivy's severity (the distribution's rating when it has one) mapped into GitHub's
# security-severity bands: over 9.0 critical, 7.0 to 8.9 high, 4.0 to 6.9 medium
SEVERITY = {"CRITICAL": "9.5", "HIGH": "8.0", "MEDIUM": "5.5", "LOW": "2.0"}

image, path, compose = sys.argv[1], sys.argv[2], sys.argv[3]
report = json.load(open(path))

name = image.split(":")[0]
if name not in EXPOSURE:
    sys.exit(f"{name}: no exposure tier, add it to EXPOSURE in {sys.argv[0]}")
tier = EXPOSURE[name]

line = 1
with open(compose) as f:
    for n, text in enumerate(f, 1):
        if text.split("#")[0].strip() in (f"image: {image}", f'image: "{image}"'):
            line = n
            break

rules = {}
results = []
for target in report.get("Results") or []:
    for v in target.get("Vulnerabilities") or []:
        vid = v["VulnerabilityID"]
        url = v.get("PrimaryURL") or f"https://avd.aquasec.com/nvd/{vid.lower()}"
        severity = SEVERITY.get(v.get("Severity", ""), "")
        rule_id = f"{tier}/{vid}"
        rule = {
            "id": rule_id,
            "shortDescription": {"text": v.get("Title") or vid},
            "helpUri": url,
            "help": {"text": url, "markdown": f"[{vid}]({url})"},
            "properties": {"tags": ["security", "trivy", "docker", f"exposure-{tier}"]},
        }
        if severity:
            rule["properties"]["security-severity"] = severity
        rules[rule_id] = rule
        pkg = v.get("PkgName", "?")
        where = v.get("PkgPath") or target.get("Target", "")
        # OS packages: the distribution, not its release, so a base image bump keeps them
        place = target.get("Type", "") if target.get("Class") == "os-pkgs" else where
        results.append(
            {
                "ruleId": rule_id,
                "level": "error" if v.get("Severity") == "CRITICAL" else "warning",
                "message": {
                    "text": f"{image}: {pkg} {v.get('InstalledVersion', '?')}, "
                    f"fixed in {v.get('FixedVersion') or '?'} ({where}): "
                    f"{v.get('Title') or vid}"
                },
                "locations": [
                    {
                        "physicalLocation": {
                            "artifactLocation": {"uri": "config/server/docker-compose.yml"},
                            "region": {"startLine": line},
                        }
                    }
                ],
                # Same alert across image updates, until the package is fixed
                "partialFingerprints": {
                    "trivy/v1": f"{image.split(':')[0]}/{place}/{pkg}/{vid}"
                },
            }
        )

json.dump(
    {
        "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
        "version": "2.1.0",
        "runs": [
            {
                "tool": {
                    "driver": {
                        "name": "trivy",
                        "informationUri": "https://github.com/aquasecurity/trivy",
                        "rules": list(rules.values()),
                    }
                },
                "results": results,
            }
        ],
    },
    sys.stdout,
    indent=1,
)
# Counts only, for the run log (which is public)
print(f"{image} ({tier}): {len(results)} findings", file=sys.stderr)
