#!/usr/bin/env python3
"""
DISCLAIMER:
This is a sample script provided for educational purposes only.
Use this script at your own risk. The author assumes no liability for any damages or issues caused by its use.

Convert an EPM agent policy file (vf_policies.xml) into an importable
Idira Endpoint Privilege Manager policy export (.epmp, JSON).

Usage:
    python3 EPM-ConvertPolicyXmlToEpmp.py [input.xml] [output.epmp]

Defaults: vf_policies.xml next to this script -> vf_policies_converted.epmp
A <output>_REPORT.md file is written next to the .epmp.
Requires Python 3.8+ (standard library only).

Field mappings were calibrated against a console-generated .epmp export
(QuickStart objects present in both formats were compared 1:1).

Converted:
  * Application Groups                           -> AppGroups (PolicyType 14)
  * Allow / Block / Elevate / Elevate-if-needed   -> Policies (PolicyType 11)
    application policies (incl. default app-group policies)
Not converted (listed in the report):
  * Agent configuration and exclusion lists - use EPM-ImportAgentConfigFromXML.ps1
  * UAC monitoring, developer-apps policy
  * Trusted sources (predefined updaters/distributors, publisher trusted sources)
"""
import json
import re
import sys
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
SRC = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "vf_policies.xml"
DST = Path(sys.argv[2]) if len(sys.argv) > 2 else HERE / "vf_policies_converted.epmp"
REPORT = DST.with_name(DST.stem + "_REPORT.md")

ZERO = "00000000-0000-0000-0000-000000000000"
NS = uuid.UUID("6f1c2a52-6a0e-4c43-9a1f-0b7f3c5d9e11")  # namespace for deterministic new IDs

COMPARE = {"exact": 0, "prefix": 1, "contains": 2, "wildcard": 3, "regex": 4}
ACTION_NAME = {1: "Allow", 2: "Block", 3: "Elevate", 4: "Elevate if necessary"}
VERINFO_KEY = {
    "OriginalFilename": "ORIGINAL_FILE_NAME",
    "ProductName": "PRODUCT_NAME",
    "FileDescription": "FILE_DESCRIPTION",
    "CompanyName": "COMPANY_NAME",
}
MSIINFO_KEY = {
    "ProductName": "PRODUCT_NAME",
    "ProductCode": "PRODUCT_CODE",
    "UpgradeCode": "UPGRADE_CODE",
    "Manufacturer": "COMPANY_NAME",
}
APP_TYPE = {"Executable": 3, "Script": 4, "MSI": 5, "MSU": 6}

warnings = []   # (object name, message)


def new_id(seed):
    return str(uuid.uuid5(NS, seed))


def strip_braces(g):
    return g.strip("{}").lower() if g else g


def truthy(v, default=False):
    if v is None:
        return default
    return v.strip().lower() == "true"


def text(e):
    return (e.text or "").strip()


def compare_as(e, default):
    v = e.get("compareAs")
    if v is None:
        return default
    if v not in COMPARE:
        raise ValueError(f"Unknown compareAs '{v}'")
    return COMPARE[v]


# ---------------------------------------------------------------- patterns
def publisher(e):
    # <Publisher>X</Publisher> with no attributes == console "starts with", case-insensitive
    has_attrs = "compareAs" in e.attrib or "caseSensitive" in e.attrib
    return {
        "@type": "Publisher",
        "caseSensitive": truthy(e.get("caseSensitive"), False),
        "compareAs": compare_as(e, 0 if has_attrs else 1),
        "content": text(e),
        "isEmpty": False,
        "separator": ";",
        "signatureLevel": 2,
    }


def file_info(e, element_name, attr):
    return {
        "@type": "FileInfo",
        "elementName": element_name,
        "attributeInfoName": attr,
        "caseSensitive": truthy(e.get("caseSensitive"), False),
        "compareAs": compare_as(e, 0),
        "content": text(e),
        "isEmpty": False,
    }


def file_name(e):
    h = e.get("hash", "") or ""
    alg = (e.get("hashAlgorithm", "") or "").upper()
    if h and alg not in ("SHA1", "SHA256"):
        raise ValueError(f"unsupported hash algorithm {alg}")
    return {
        "@type": "FileName",
        "caseSensitive": truthy(e.get("caseSensitive"), False),
        "compareAs": compare_as(e, 0),
        "content": text(e),
        "fileSize": 0,
        # Console only accepts SHA1 in hash/hashAlgorithm; SHA256 goes in hashSHA256 alone.
        "hash": h if alg == "SHA1" else "",
        "hashAlgorithm": "SHA1" if alg == "SHA1" else "",
        "hashSHA256": h if alg == "SHA256" else "",
        "isEmpty": False,
    }


def build_app(t, owner_name, group_ids, group_names):
    """Convert one <Executable>/<MSI>/<Script> target to a JSON application."""
    kind = t.tag
    if kind not in APP_TYPE:
        raise ValueError(f"unsupported target type {kind}")
    pats = {}

    def put(key, val):
        if key in pats:
            raise ValueError(f"{owner_name}: duplicate condition {key} in target {t.get('targetId')}")
        pats[key] = val

    for c in t:
        tag = c.tag
        if tag == "Publisher":
            pub = publisher(c)
            if "PUBLISHER" in pats:   # multiple publishers = OR, joined with the ';' separator
                prev = pats["PUBLISHER"]
                if (prev["compareAs"], prev["caseSensitive"]) != (pub["compareAs"], pub["caseSensitive"]):
                    raise ValueError(f"{owner_name}: multiple publishers with different match options")
                prev["content"] += prev["separator"] + pub["content"]
            else:
                pats["PUBLISHER"] = pub
        elif tag == "FileVerInfo":
            key = VERINFO_KEY.get(c.get("name"))
            if not key:
                raise ValueError(f"unsupported FileVerInfo name {c.get('name')}")
            put(key, file_info(c, "FileVerInfo", c.get("name")))
        elif tag == "FileMsiInfo":
            key = MSIINFO_KEY.get(c.get("name"))
            if not key:
                raise ValueError(f"unsupported FileMsiInfo name {c.get('name')}")
            put(key, file_info(c, "FileMsiInfo", c.get("name")))
            if key == "PRODUCT_CODE":
                warnings.append((owner_name, f"MSI target {t.get('targetId')} matches on ProductCode "
                                             f"{text(c)}; confirm this condition shows on the MSI after import."))
        elif tag == "FileName":
            put("FILE_NAME", file_name(c))
        elif tag == "Arguments":
            pats["ARGUMENTS"] = {
                "@type": "Text",
                "caseSensitive": truthy(c.get("caseSensitive"), False),
                "compareAs": compare_as(c, 0),
                "content": text(c),
                "isEmpty": False,
            }
        elif tag == "Location":
            if c.get("locationType"):
                pats["LOCATION_TYPE"] = {"@type": "LocationType", "isEmpty": False,
                                         "locationType": c.get("locationType")}
            if text(c) and text(c) != "*":
                pats["LOCATION"] = {
                    "@type": "Location",
                    "caseSensitive": False,
                    "content": text(c),
                    "isEmpty": False,
                    "withSubfolders": truthy(c.get("subfolders"), True),
                }
        elif tag == "Owner":
            pats["OWNER"] = {
                "@type": "AdAccounts",
                "accounts": [{
                    "accountType": "GROUP" if c.get("accountType") == "Group" else "SINGLE",
                    "name": text(c),
                    "sid": c.get("SID", ""),
                }],
                "isEmpty": False,
            }
        elif tag == "Parent":
            gid = strip_braces(c.get("appGroup"))
            if gid not in group_ids:
                raise ValueError(f"Parent references unknown app group {gid}")
            pats["PARENT_PROCESS"] = {
                "@type": "ParentProcess",
                "AllAncestors": truthy(c.get("allAncestors"), False),
                "ApplicationGroupId": group_ids[gid],
                "ApplicationGroupName": group_names[gid],
                "isEmpty": False,
            }
        else:
            raise ValueError(f"unsupported pattern element <{tag}>")

    if t.get("minVersion") or t.get("minProductVersion"):
        warnings.append((owner_name,
                         f"Target {t.get('targetId')} ({pats.get('FILE_NAME', {}).get('content', kind)}): "
                         f"minimum version (file {t.get('minVersion')}, product {t.get('minProductVersion')}) "
                         "was NOT carried over - add it manually in the console if required."))

    app = {
        "applicationType": APP_TYPE[kind],
        "description": "",
        "displayName": "",
        "id": new_id("app" + (t.get("targetId") or "") + owner_name),
        "patterns": pats,
        "protectInstalledFiles": False,
        "restrictOpenSaveFileDialog": truthy(t.get("restrictFileDlg"), False),
    }
    if kind in ("Executable", "Script"):
        app = {"applicationType": app["applicationType"],
               "childProcess": truthy(t.get("inheritable"), False), **{k: v for k, v in app.items() if k != "applicationType"}}
    if t.get("token") and kind in ("Executable", "Script"):
        app["securityTokenId"] = strip_braces(t.get("token"))
    return app


# ---------------------------------------------------------------- policies
def account_list(p):
    ugl = p.find("UserGroupList")
    accts = []
    if ugl is None:
        return accts
    for u in ugl:
        if u.tag == "User":
            sam = text(u)
            is_group = u.get("accountType") == "Group"
            accts.append({
                "AccountType": 7 if is_group else 6,       # 7 = AD group, 6 = AD user
                "DisplayName": u.get("internalDisplayName") or sam,
                "SamName": sam,
                "Sid": u.get("SID", ""),
            })
            if not u.get("SID"):
                warnings.append((p.get("name"), f"Account '{sam}' has no SID in the source XML; "
                                                "verify it resolves after import."))
        elif u.tag == "IdpGroup":
            accts.append({"AccountType": 9, "DisplayName": text(u), "SamName": text(u), "Sid": ""})  # 9 = IdP group
            warnings.append((p.get("name"), f"IdP group '{text(u)}' imported without an IdP domain prefix; "
                                            "verify it in the policy's Users/Groups after import."))
        else:
            raise ValueError(f"unsupported account element <{u.tag}>")
    return accts


def ui(kind):
    return {"AllowedDialogType": kind, "Id": ZERO}


def empty_accounts():
    return {"CollectionId": ZERO, "CollectionName": None, "Operator": 0,
            "SelectedAccountCollection": None, "UserGroupCollection": None}


def priority(order):
    order = int(order)
    return (order // 100) * 10 if order < 1000 else 40


def build_policy(p, apps):
    action = int(p.get("action"))
    pol = {
        "Id": new_id("policy" + p.get("serverPolicyId", "") + p.get("id", "")),
        "Name": p.get("name"),
        "PolicyType": 11,
        "Action": action,
        "PreviouslyAppGroup": False,
        "AccessControl": None,
        "Accounts": account_list(p),
        "Activation": None,
        "Applications": apps,
        "Audit": action != 1,
        "ConditionalEnforcement": [],
        "Description": f"Converted from agent policy XML (agent policy id {p.get('id')}, "
                       f"server id {strip_braces(p.get('serverPolicyId'))}).",
        "ExcludeADComputerGroups": [],
        "ExcludeAccounts": empty_accounts(),
        "ExcludeComputerGroups": [],
        "Executors": [],
        "IncludeADComputerGroups": [],
        "IncludeAccounts": empty_accounts(),
        "IncludeComputerGroups": [],
        "IsActive": True,
        "IsAppliedToAllComputers": True,
        "LinkedAgentPolicies": [],
        "Priority": priority(p.get("order")),
        "RecordAuditVideo": False,
    }
    video = {"UIAuditVideo": ui("AuditVideoConfirmation"),
             "UIAuditVideoError": ui("AuditVideoLowDisk"),
             "UIAuditVideoInit": ui("AuditVideoNotify")}
    if action == 1:
        pol.update(video, UIOnStart=ui("StartAlert"), UIOnStartAdmin=ui("StartAlert"),
                   UIReplaceUAC=ui("StartAlert"), UIReplaceUacAdmin=ui("StartAlert"))
    elif action == 2:
        for k in ("AccessControl", "RecordAuditVideo"):
            pol.pop(k)
        pol.update(KillRunningApps=True, UIOnBlock=ui("Block"), UIOnStop=ui("KillApp"))
    elif action == 3:
        pol.update(video, UIOnStart=ui("Elevate"), UIOnStartAdmin=ui("Elevate"))
    elif action == 4:
        pol.update(ReplaceUAC=truthy(p.get("replaceUAC"), True),
                   ReplaceUacAdmin=truthy(p.get("replaceAdminUAC"), True),
                   ShellExtension=truthy(p.get("shellExtension"), False),
                   **video,
                   UIReplaceUAC=ui("ElevateOnDemand"), UIReplaceUacAdmin=ui("ElevateOnDemand"),
                   UIShellExtension=ui("ElevateOnDemand"))
    return pol


# ---------------------------------------------------------------- skipped
SKIP_REASON = {
    10: "Agent configuration - import it with EPM-ImportAgentConfigFromXML.ps1.",
    12: "Exclusion list (part of agent configuration) - import it with EPM-ImportAgentConfigFromXML.ps1.",
    16: "Threat Protection exclusion list (part of agent configuration) - import it with EPM-ImportAgentConfigFromXML.ps1.",
    19: "macOS exclusion list (part of agent configuration) - import it with EPM-ImportAgentConfigFromXML.ps1.",
    5: "UAC monitoring - enable 'Monitor UAC' / collection of UAC events in Agent Configuration.",
    18: "Developer Applications policy - create in console (Developer applications); its app group WAS imported.",
}
TRUST_REASON = {
    "820": "Predefined trusted Software Updater - activate it under Trusted Sources > Software Updaters.",
    "800": "Predefined trusted Software Distributor - activate it under Trusted Sources > Software Distributors.",
    "242": "SCCM trusted Software Distributor - activate the predefined SCCM distributor under Trusted Sources.",
    "244": "'Installed by SCCM' half of the SCCM trusted distributor - covered by activating SCCM.",
    "280": "Trusted Source by publisher signature - create a Trusted Source (Publisher) in the console.",
    "281": "'Installed by' half of the publisher trusted source above - covered by that Trusted Source.",
}


def summarize_targets(p):
    t = p.find("Targets")
    if t is None:
        return ""
    out = []
    for e in t:
        bits = [f"{c.tag}={text(c) or c.attrib}" for c in e if text(c) or c.attrib]
        out.append(f"{e.tag}(" + "; ".join(bits) + ")")
    return out


def main():
    root = ET.fromstring(SRC.read_bytes().decode("utf-16") if SRC.read_bytes()[:2] in (b"\xff\xfe", b"\xfe\xff")
                         else SRC.read_bytes())

    # --- application groups
    group_ids, group_names, groups = {}, {}, []
    for g in root.find("ApplicationGroups") or []:
        gid = strip_braces(g.get("id"))
        group_ids[gid] = new_id("group" + gid)
        group_names[gid] = g.get("name")
    for g in root.find("ApplicationGroups") or []:
        gid = strip_braces(g.get("id"))
        apps = [build_app(t, g.get("name"), group_ids, group_names) for t in g]
        groups.append({
            "Id": group_ids[gid],
            "Name": g.get("name"),
            "PolicyType": 14,
            "Description": "Converted from agent policy XML.",
            "LinkedAgentPolicies": [],
            "Applications": apps,
        })

    # --- policies
    policies, skipped = [], []
    for p in root.findall("Policy"):
        action = int(p.get("action"))
        itype = p.get("internalType")
        name = p.get("name")
        if action in SKIP_REASON:
            skipped.append((name, SKIP_REASON[action], p))
            continue
        if itype in TRUST_REASON or action == 13:
            skipped.append((name, TRUST_REASON.get(itype, "Trusted source"), p))
            continue
        if action not in ACTION_NAME or itype not in (None, "3"):
            skipped.append((name, f"Unrecognized policy type (action={action}, internalType={itype}).", p))
            continue
        apps = []
        for t in p.find("Targets"):
            if t.tag == "ApplicationGroup":
                gid = strip_braces(t.get("id"))
                apps.append({
                    "applicationType": 2,
                    "description": "",
                    "displayName": group_names[gid],
                    "id": group_ids[gid],
                    "patterns": {},
                    "protectInstalledFiles": False,
                    "restrictOpenSaveFileDialog": False,
                })
            else:
                apps.append(build_app(t, name, group_ids, group_names))
        policies.append(build_policy(p, apps))

    # sanity checks
    names = [p["Name"] for p in policies]
    dup = {n for n in names if names.count(n) > 1}
    if dup:
        warnings.append(("(set)", f"Duplicate policy names: {sorted(dup)}"))
    for p in policies:
        if not p["Applications"]:
            warnings.append((p["Name"], "Policy has no applications."))

    out = {"Policies": policies, "AppGroups": groups, "TrustSoftwareDistributors": [],
           "UserAccessTokens": [], "EndUserUIs": []}
    DST.write_text(json.dumps(out, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")

    # --- report
    L = [f"# Conversion report: {SRC.name} -> {DST.name}", ""]
    L += [f"- Application policies converted: **{len(policies)}**",
          f"- Application groups converted: **{len(groups)}**",
          f"- Source policies not converted: **{len(skipped)}** (see below)", ""]
    L += ["## Converted policies", "", "| Policy | Action | Priority | Apps | Accounts |", "|---|---|---|---|---|"]
    for p in sorted(policies, key=lambda x: (x["Priority"], x["Name"].lower())):
        L.append(f"| {p['Name']} | {ACTION_NAME[p['Action']]} | {p['Priority']} | {len(p['Applications'])} | "
                 f"{len(p['Accounts']) or 'Everyone'} |")
    L += ["", "## Converted application groups", "", "| Group | Apps |", "|---|---|"]
    for g in groups:
        L.append(f"| {g['Name']} | {len(g['Applications'])} |")
    L += ["", "## Warnings (review after import)", ""]
    L += [f"- **{n}**: {m}" for n, m in warnings] or ["- none"]
    L += ["", "## Not converted - configure manually", ""]
    for name, reason, p in skipped:
        L.append(f"### {name}")
        L.append(f"{reason}")
        tg = summarize_targets(p)
        if tg:
            L.append("")
            L.append("<details><summary>Source targets</summary>")
            L.append("")
            L += [f"- `{x}`" for x in tg]
            L.append("")
            L.append("</details>")
        L.append("")
    L += ["## Conversion assumptions", "",
          "- All policies are imported **active** and applied to **all computers** (the agent XML carries no computer targeting).",
          "- Default (built-in) end-user dialogs are used for every policy; custom dialogs in the XML were the stock ones.",
          "- Audit is ON for Block / Elevate / Elevate-if-necessary policies and OFF for Allow policies.",
          "- Priority derived from agent order (e.g. 430 -> 40, 220 -> 20); built-in Allow/Block/Elevate group policies -> 40.",
          "- New GUIDs are generated (deterministic from the source IDs) so they cannot collide with the original set.",
          ]
    REPORT.write_text("\n".join(L) + "\n", encoding="utf-8")
    print(f"Wrote {DST} ({len(policies)} policies, {len(groups)} app groups)")
    print(f"Wrote {REPORT} ({len(skipped)} skipped, {len(warnings)} warnings)")


if __name__ == "__main__":
    main()
