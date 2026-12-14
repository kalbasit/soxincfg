import json
import plistlib
import subprocess
import sys

DOMAIN = "com.googlecode.iterm2"
DEFAULTS = "/usr/bin/defaults"
REMOVED_KEYS = ["PrefsCustomFolder"]


def export_domain():
    result = subprocess.run(
        [DEFAULTS, "export", DOMAIN, "-"], capture_output=True, check=False
    )
    if result.returncode != 0 or not result.stdout:
        return {}
    return plistlib.loads(result.stdout)


def merge_profiles(current, managed):
    merged = [dict(profile) for profile in current]
    index = {profile.get("Guid"): i for i, profile in enumerate(merged)}
    for profile in managed:
        guid = profile["Guid"]
        if guid in index:
            merged[index[guid]].update(profile)
        else:
            merged.append(dict(profile))
    return merged


def merge(current, managed):
    merged = dict(current)
    for key, value in managed.items():
        if key == "New Bookmarks":
            merged[key] = merge_profiles(current.get(key, []), value)
        elif key == "Custom Color Presets":
            merged[key] = {**current.get(key, {}), **value}
        else:
            merged[key] = value
    for key in REMOVED_KEYS:
        merged.pop(key, None)
    return merged


def main():
    with open(sys.argv[1], "rb") as f:
        managed = plistlib.load(f)
    with open(sys.argv[2]) as f:
        managed.update(json.load(f))
    current = export_domain()
    merged = merge(current, managed)
    if merged == current:
        return
    subprocess.run(
        [DEFAULTS, "import", DOMAIN, "-"],
        input=plistlib.dumps(merged, fmt=plistlib.FMT_BINARY),
        check=True,
    )
    running = subprocess.run(
        ["/usr/bin/pgrep", "-qx", "iTerm2"], check=False
    ).returncode == 0
    if running:
        print(
            "iTerm2 settings updated; restart iTerm2 to load them, "
            "it may overwrite them on its next save otherwise."
        )


if __name__ == "__main__":
    main()
