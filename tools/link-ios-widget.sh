#!/usr/bin/env bash
# Validate xtool's packaged extension. Preserve the system extension bootstrap
# and the Swift WidgetBundle entry just as in the other WidgetKit projects.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
python3 "$root/tools/verify-ios-ipa.py" xtool/ZHeadscale.ipa
