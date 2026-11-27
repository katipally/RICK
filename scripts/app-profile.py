#!/usr/bin/env python3
"""Finds the macOS provisioning profile for a signing certificate, and checks that a profile authorizes an entitlements file.

  app-profile.py find APP_ID KIND CERT_SHA1   prints the profile path. Exit 3: no profile for APP_ID. Exit 4: profiles exist but none can be used (reason on stderr).
  app-profile.py check PROFILE ENTITLEMENTS   exit 4 and a list when the signature would claim something the profile does not grant.

KIND is development (the profile must list this Mac) or developer-id (the profile must cover all devices).
"""
import datetime, fnmatch, hashlib, pathlib, plistlib, re, subprocess, sys

FOLDERS = ["~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles"]
NONE, UNUSABLE = 3, 4


def decode(path):
    out = subprocess.run(["security", "cms", "-D", "-i", str(path)], capture_output=True)
    return plistlib.loads(out.stdout) if out.returncode == 0 else None


def mac_udid():
    out = subprocess.run(["system_profiler", "SPHardwareDataType"], capture_output=True, text=True).stdout
    match = re.search(r"Provisioning UDID: (\S+)", out)
    return match[1] if match else None


def granted(profile_value, claimed):
    values = profile_value if isinstance(profile_value, list) else [profile_value]
    wanted = claimed if isinstance(claimed, list) else [claimed]
    return all(any(fnmatch.fnmatchcase(str(w), str(v)) for v in values) for w in wanted)


def missing(profile, entitlements):
    granting = profile["Entitlements"]
    restricted = (k for k in entitlements if k.startswith(("com.apple.developer.", "com.apple.application-identifier")) or k == "keychain-access-groups")
    return [k for k in restricted if k not in granting or not granted(granting[k], entitlements[k])]


def find(app_id, kind, sha1):
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    paths = [p for folder in FOLDERS for p in pathlib.Path(folder).expanduser().glob("*.provisionprofile")]
    profiles = [(p, d) for p in paths if (d := decode(p)) and d.get("Entitlements", {}).get("com.apple.application-identifier") == app_id and "OSX" in d.get("Platform", [])]
    if not profiles:
        return None, f"no installed macOS provisioning profile for {app_id}"
    reasons = []
    usable = []
    for path, profile in profiles:
        name = profile["Name"]
        if profile["ExpirationDate"] <= now:
            reasons.append(f"'{name}' expired on {profile['ExpirationDate']:%Y-%m-%d}")
        elif sha1 not in (hashlib.sha1(c).hexdigest().upper() for c in profile["DeveloperCertificates"]):
            reasons.append(f"'{name}' does not include the signing certificate {sha1}")
        elif kind == "development" and mac_udid() not in profile.get("ProvisionedDevices", []):
            reasons.append(f"'{name}' does not list this Mac")
        elif kind == "developer-id" and not profile.get("ProvisionsAllDevices"):
            reasons.append(f"'{name}' is not a Developer ID profile")
        else:
            usable.append((profile["ExpirationDate"], path))
    return (max(usable)[1], None) if usable else (None, "; ".join(reasons))


def main(argv):
    if len(argv) == 5 and argv[1] == "find":
        path, reason = find(argv[2], argv[3], argv[4].upper())
        if path:
            print(path)
            return 0
        print(reason, file=sys.stderr)
        return NONE if reason.startswith("no installed") else UNUSABLE
    if len(argv) == 4 and argv[1] == "check":
        profile = decode(argv[2])
        absent = missing(profile, plistlib.loads(pathlib.Path(argv[3]).read_bytes())) if profile else ["profile unreadable"]
        if absent:
            print("The profile does not authorize: " + ", ".join(absent), file=sys.stderr)
            return UNUSABLE
        return 0
    print(__doc__, file=sys.stderr)
    return 2


sys.exit(main(sys.argv))
