#!/bin/bash
# Renders every yaml example of the README and lets nft check the result.
set -u
cd "$(dirname "$0")"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT; failed=0
awk -v d="$tmp" '/^```yaml/ {n++; on=1; next} /^```/ {on=0} on {print > sprintf("%s/%02d.yml", d, n)}' ../README.md

# zones, so that no rule of an example is skipped because of an inactive zone
cat >"$tmp/zones.json" <<X
{"nftables_zonesgroup": {"all": {"WAN": {"devices": "tst0"}, "LAN": {"devices": "tst1"}, "DMZ": {"devices": "tst2"},
 "MGMT": {"devices": "tst3"}, "GUESTS": {"devices": "tst4"}, "NEIGHBOURS": {"devices": "tst5"}}}}
X
for f in "$tmp"/[0-9]*.yml; do
    n=$(basename "$f" .yml)
    zones=$tmp/zones.json
    grep -q "^nftables_setdefaultzones: false" "$f" && zones=scenarios/common.yml
    if ! ansible-playbook -i inventory.yml render.yml -e "zones=$zones" -e "scenario=$f" -e "output=$tmp/$n.nft" \
        -e '{"group_names": ["webservers", "apps_mariadb_server"]}' >"$tmp/log" 2>&1; then
        echo "FAIL  example $n is refused"; head -3 "$f"; grep -m1 fatal "$tmp/log"; failed=1
    elif ! unshare -rn nft -c -f "$tmp/$n.nft" || grep "^#   " "$tmp/$n.nft" | grep -qv "DHCPv[46] server"; then
        echo "FAIL  example $n"; head -3 "$f"; failed=1
    else
        echo "ok    example $n: $(grep -vE '^ *#' "$f" | head -2 | tr -s ' \n' ' ')"
    fi
    [ -n "${KEEP:-}" ] && cp "$tmp/$n.nft" "$KEEP/"
done
# everything the role knows has to be documented
python3 - <<X || failed=1
import re, sys, yaml
readme = open("../README.md").read()
defaults = yaml.safe_load(open("../defaults/main.yml"))
internal = yaml.safe_load(open("../vars/main.yml"))
names = list(defaults) + list(yaml.safe_load(open("../vars/Debian.yml")))
names += list(defaults["nftables_zonesdefault"]) + list(defaults["nftables_rulesdefault"])
for key, value in internal.items():
    if key.endswith("_keys") or key == "_nftables_include_positions":
        names += value
missing = sorted({n for n in names if not re.search("\`" + re.escape(n) + "\`", readme)})
anchors = {re.sub(r"[^a-z0-9 -]", "", h.lower()).replace(" ", "-") for h in re.findall(r"^#+ (.*)", readme, re.M)}
broken = sorted(set(re.findall(r"\]\(#([^)]*)\)", readme)) - anchors)
print("ok    everything is documented" if not missing else "FAIL  not documented: " + ", ".join(missing))
print("ok    all links work" if not broken else "FAIL  broken links: " + ", ".join(broken))
sys.exit(bool(missing or broken))
X
[ $failed = 0 ] && echo "all tests passed"
exit $failed
