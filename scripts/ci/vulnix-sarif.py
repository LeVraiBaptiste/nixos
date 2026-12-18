#!/usr/bin/env python3
"""Turn `vulnix --json` output into SARIF for GitHub code scanning.

Usage: vulnix-sarif.py [--min-cvss N] host vulnix.json [runtime-drvs.txt] > vulnix.sarif
With the output of runtime-drvs.py, only packages in the runtime closure are
reported. One result per (package, CVE), anchored on hosts/<host>/default.nix:
the repository is public, and code scanning alerts are only visible to people
with write access, unlike issues, logs and artifacts.
"""
import json
import os
import re
import subprocess
import sys

R_CVE = re.compile(r"CVE-\d{4}-\d+", re.IGNORECASE)


def patched_cves(drvs):
    """CVEs named by the patches of each derivation.

    vulnix does this from `patches` in the .drv environment, but with
    __structuredAttrs (now the nixpkgs default) they live in the structured
    attrs and vulnix sees none. Patch names are read like vulnix does, and the
    contents of the ones already in the store too: some, like glibc's
    2.44-master.patch, backport several CVE fixes under a single name.
    """
    if not drvs:
        return {}
    shown = json.loads(
        subprocess.run(
            ["nix", "derivation", "show", *drvs],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
    )
    shown = shown.get("derivations", shown)
    result = {}
    for drv, d in shown.items():
        env = d.get("env", {})
        attrs = d.get("structuredAttrs") or json.loads(env.get("__json", "{}"))
        patches = attrs.get("patches") or env.get("patches", "")
        if isinstance(patches, str):
            patches = patches.split()
        cves = set()
        for patch in patches:
            cves |= {c.upper() for c in R_CVE.findall(os.path.basename(patch))}
            if os.path.isfile(patch):
                with open(patch, errors="replace") as f:
                    cves |= {c.upper() for c in R_CVE.findall(f.read())}
        result[os.path.basename(drv)] = cves
    return result


# --min-cvss 7 keeps high and critical only (workstations); unscored CVEs always stay
args = sys.argv[1:]
min_cvss = 0.0
if args[:1] == ["--min-cvss"]:
    min_cvss = float(args[1])
    args = args[2:]
host, path = args[0], args[1]
# fish completions generated from a package's man pages repeat its findings
findings = [
    f
    for f in json.load(open(path))
    if f["affected_by"] and not f["name"].endswith("_fish-completions")
]

# Drop what nixpkgs already patches
patched = patched_cves(sorted({f["derivation"] for f in findings if f.get("derivation")}))
hidden = 0
for f in findings:
    fixed = patched.get(os.path.basename(f.get("derivation") or ""), set())
    hidden += len(set(f["affected_by"]) & fixed)
    f["affected_by"] = [c for c in f["affected_by"] if c not in fixed]
findings = [f for f in findings if f["affected_by"]]

build_only = 0
if len(args) > 2:
    # Match on name-version: vulnix keeps one .drv per name, not always the one installed
    runtime = {
        re.sub(r"^/nix/store/[a-z0-9]+-|\.drv$", "", line.strip())
        for line in open(args[2])
    }
    kept = [f for f in findings if f["name"] in runtime]
    build_only = len(findings) - len(kept)
    findings = kept


results = []
below = 0
rules = {}
for f in findings:
    scores = f["cvssv3_basescore"]
    for cve in sorted(f["affected_by"]):
        score = scores.get(cve, 0)
        if score and score < min_cvss:
            below += 1
            continue
        url = f"https://nvd.nist.gov/vuln/detail/{cve}"
        rules[cve] = {
            "id": cve,
            "shortDescription": {"text": cve},
            "helpUri": url,
            "help": {"text": url, "markdown": f"[{cve}]({url}) on NVD"},
            # Shown as critical/high/medium/low; 0 means unknown
            "properties": {"tags": ["security", "vulnix", "nixos"], "security-severity": str(score or "")},
        }
        results.append(
            {
                "ruleId": cve,
                "level": "error" if score >= 7 else "warning",
                "message": {"text": f"{f['name']} on {host}: {cve} (CVSS {score or '?'})"},
                "locations": [
                    {
                        "physicalLocation": {
                            "artifactLocation": {"uri": f"hosts/{host}/default.nix"},
                            "region": {"startLine": 1},
                        }
                    }
                ],
                # Same alert across version bumps, until the CVE no longer applies
                "partialFingerprints": {"vulnix/v1": f"{host}/{f['pname']}/{cve}"},
            }
        )

for r in rules.values():
    if not r["properties"]["security-severity"]:
        del r["properties"]["security-severity"]

json.dump(
    {
        "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
        "version": "2.1.0",
        "runs": [
            {
                "tool": {
                    "driver": {
                        "name": "vulnix",
                        "informationUri": "https://github.com/nix-community/vulnix",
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
print(f"{host}: {len(results)} findings, {build_only} packages only in build dependencies, {hidden} CVEs patched in nixpkgs, {below} below CVSS {min_cvss:g}", file=sys.stderr)
