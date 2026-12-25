#!/bin/sh
# Deployed by Ansible (imp1sh.ansible_managemynetwork.ansible_nftables)
#
# Loads a candidate ruleset and restores the previous one unless the change is
# confirmed in time. A ruleset only becomes the persistent one on "confirm",
# so an unconfirmed ruleset does not survive a reboot either.
#
#   mmn-safe-apply.sh apply   NFT TABLE CANDIDATE ACTIVE TIMEOUT
#   mmn-safe-apply.sh confirm NFT TABLE CANDIDATE ACTIVE
set -u

action=$1 nft=$2 table=$3 candidate=$4 active=$5
run="/run/mmn-nftables-$table"

rollback() {
    # mv is atomic: either rollback or confirm gets the pending marker. The
    # token makes sure that an old timer never rolls back a newer ruleset.
    mv "$run/pending-$1" "$run/rolledback" 2>/dev/null || exit 0
    if [ -f "$active" ] && "$nft" -f "$active"; then
        :
    else
        "$nft" delete table inet "$table"
    fi
    command -v logger >/dev/null && logger -t mmn-nftables "ruleset not confirmed, rolled back"
}

case $action in
apply)
    timeout=$6
    mkdir -p -m 0700 "$run" || exit 1
    if ls "$run"/pending-* >/dev/null 2>&1; then
        echo "another ruleset is still waiting for confirmation, try again in a minute" >&2
        exit 1
    fi
    rm -rf "$run/confirmed" "$run/rolledback"
    "$nft" -c -f "$candidate" || exit 1
    : >"$run/pending-$$" || exit 1
    setsid sh "$0" timer "$nft" "$table" "$candidate" "$active" "$timeout" "$$" </dev/null >/dev/null 2>&1 &
    if ! "$nft" -f "$candidate"; then
        rm -f "$run/pending-$$"
        exit 1
    fi
    ;;
timer)
    sleep "$6"
    rollback "$7"
    ;;
confirm)
    if ! mv "$run"/pending-* "$run/confirmed" 2>/dev/null; then
        echo "the ruleset was already rolled back" >&2
        exit 1
    fi
    cp -p "$candidate" "$active.tmp" && mv "$active.tmp" "$active"
    ;;
*)
    echo "unknown action $action" >&2
    exit 2
    ;;
esac
