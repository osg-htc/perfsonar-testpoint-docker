#!/bin/bash
#
# registry.sh: read-only queries against a Docker v2 / OCI registry (Harbor,
# GHCR), anonymous pull tokens only. Used by build-osg-image.yml.
#
#   registry.sh tags        REPO                  all tags, one per line
#   registry.sh digest      REPO:TAG              index (or manifest) digest
#   registry.sh platform    REPO:TAG|REPO@DIGEST ARCH
#                                                 digest of the linux/ARCH manifest
#   registry.sh labels      REPO:TAG|REPO@DIGEST ARCH
#                                                 config labels of linux/ARCH, as JSON
#   registry.sh next-osg    REPO VERSION          next VERSION-osgN tag (N = max+1)
#
# REPO is host/path, e.g. hub.opensciencegrid.org/osg-htc/perfsonar-testpoint.
# A missing tag gives empty output and exit 0 for digest/platform/labels.

set -euo pipefail

ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'

split_ref() {  # sets HOST PATHN REF (tag or digest)
    local r=$1
    HOST=${r%%/*}
    r=${r#*/}
    if [[ $r == *@* ]]; then PATHN=${r%@*}; REF=${r#*@}
    elif [[ ${r##*/} == *:* ]]; then PATHN=${r%:*}; REF=${r##*:}
    else PATHN=$r; REF=latest; fi
}

token() {  # token HOST PATHN
    local hdr realm service
    # GET, not HEAD: GHCR sends no challenge header on HEAD.
    hdr=$(curl -sS -o /dev/null -D - "https://$1/v2/" | tr -d '\r' | sed -n 's/^www-authenticate: //Ip')
    realm=$(sed -n 's/.*realm="\([^"]*\)".*/\1/p' <<<"$hdr")
    service=$(sed -n 's/.*service="\([^"]*\)".*/\1/p' <<<"$hdr")
    [ -n "$realm" ] || { echo ""; return; }
    curl -fsS -G "$realm" --data-urlencode "service=$service" \
        --data-urlencode "scope=repository:$2:pull" | jq -r '.token // .access_token // empty'
}

get() {  # get URL [ACCEPT]  (uses $TOKEN)
    curl -fsSL -H "Authorization: Bearer $TOKEN" -H "Accept: ${2:-$ACCEPT}" "$1"
}

manifest() {  # manifest; prints JSON or nothing if missing
    local code
    code=$(curl -sSL -o "$TMPF" -w '%{http_code}' -H "Authorization: Bearer $TOKEN" \
        -H "Accept: $ACCEPT" "https://$HOST/v2/$PATHN/manifests/$REF")
    case "$code" in
        200) cat "$TMPF" ;;
        404) ;;
        *) echo "registry.sh: HTTP $code for $HOST/$PATHN:$REF" >&2; return 1 ;;
    esac
}

platform_digest() {  # platform_digest ARCH; on a single-arch manifest, its own digest
    local m
    m=$(manifest) || return 1
    [ -n "$m" ] || return 0
    if jq -e '.manifests' >/dev/null <<<"$m"; then
        jq -r --arg a "$1" '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a)][0].digest // empty' <<<"$m"
    else
        # Single-platform manifest: its digest, if its config is for ARCH.
        local cfg
        cfg=$(jq -r '.config.digest' <<<"$m")
        if [ "$(get "https://$HOST/v2/$PATHN/blobs/$cfg" | jq -r '.architecture')" = "$1" ]; then
            printf 'sha256:%s\n' "$(printf '%s' "$m" | sha256sum | cut -d' ' -f1)"
        fi
    fi
}

TMPF=$(mktemp)
trap 'rm -f "$TMPF"' EXIT

cmd=${1:?usage: registry.sh tags|digest|platform|labels|next-osg ...}
shift
case "$cmd" in
    tags|next-osg)
        split_ref "$1:x"
        TOKEN=$(token "$HOST" "$PATHN")
        TAGS=$(get "https://$HOST/v2/$PATHN/tags/list?n=10000" application/json | jq -r '.tags[]?')
        if [ "$cmd" = tags ]; then
            printf '%s\n' "$TAGS"
        else
            V=${2:?VERSION required}
            N=$(printf '%s\n' "$TAGS" | sed -n "s/^${V//./\\.}-osg\([0-9][0-9]*\)$/\1/p" | sort -n | tail -1)
            echo "$V-osg$(( ${N:-0} + 1 ))"
        fi
        ;;
    digest)
        split_ref "$1"
        TOKEN=$(token "$HOST" "$PATHN")
        code=$(curl -sSIL -o "$TMPF" -w '%{http_code}' -H "Authorization: Bearer $TOKEN" \
            -H "Accept: $ACCEPT" "https://$HOST/v2/$PATHN/manifests/$REF")
        [ "$code" = 404 ] && exit 0
        [ "$code" = 200 ] || { echo "registry.sh: HTTP $code" >&2; exit 1; }
        tr -d '\r' < "$TMPF" | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p' | tail -1
        ;;
    platform)
        split_ref "$1"
        TOKEN=$(token "$HOST" "$PATHN")
        platform_digest "${2:?ARCH required}"
        ;;
    labels)
        split_ref "$1"
        TOKEN=$(token "$HOST" "$PATHN")
        D=$(platform_digest "${2:?ARCH required}")
        [ -n "$D" ] || exit 0
        REF=$D
        CFG=$(manifest | jq -r '.config.digest')
        get "https://$HOST/v2/$PATHN/blobs/$CFG" | jq -c '.config.Labels // {}'
        ;;
    *)
        echo "registry.sh: unknown command $cmd" >&2; exit 2 ;;
esac
