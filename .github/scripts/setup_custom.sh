#!/usr/bin/env bash
# UniFi 재실 드라이버용 커스텀 Capability 및 화면 구성 준비
#  - presence : 재실 장치 "🏠 재실 감지됨 / 🚶 외출 감지됨" 표시 (+ device-config vid)
#  - bridge   : 컨트롤러 장치 "연결 상태 / 등록 장치 / 재실 이력" 표시 (vid 없이 기본 화면 사용 → 설정 화면 유지)
# 최초 1회 capability 생성, 매번 presentation 갱신 → 프로필/루아 ID 파일 갱신
set -euo pipefail
: "${ST_TOKEN:?}"

DIR=".github/custom"
STATE=".smartthings/custom.json"
DRIVER="unifi-wifi-presence"
TMP="$(mktemp -d)"
AUTH=(--token "$ST_TOKEN")

[ -f "$STATE" ] || echo '{}' > "$STATE"

retry() { local n=0; until "$@"; do n=$((n+1)); [ $n -ge 6 ] && return 1; echo "  재시도($n)…" >&2; sleep 10; done; }

# ensure_cap <state key> <capability json> <presentation json>  → CAP_ID 출력
ensure_cap() {
  local key="$1" capfile="$2" presfile="$3" id
  id="$(jq -r --arg k "$key" '.[$k] // empty' "$STATE")"
  if [ -z "$id" ]; then
    echo "▶ 커스텀 capability 생성: $capfile" >&2
    smartthings capabilities:create -i "$capfile" -j -o "$TMP/cap.json" "${AUTH[@]}" >&2
    id="$(jq -r '.id' "$TMP/cap.json")"
    [ -n "$id" ] && [ "$id" != "null" ] || { cat "$TMP/cap.json" >&2; exit 1; }
    jq --arg k "$key" --arg c "$id" '.[$k] = $c' "$STATE" > "$TMP/s" && mv "$TMP/s" "$STATE"
  fi
  sed "s/__CAP_ID__/$id/g" "$presfile" > "$TMP/pres-$key.json"
  if smartthings capabilities:presentation "$id" --capability-version 1 -j "${AUTH[@]}" </dev/null >/dev/null 2>&1; then
    echo "▶ presentation 갱신: $id" >&2
    retry smartthings capabilities:presentation:update "$id" --capability-version 1 -i "$TMP/pres-$key.json" -j "${AUTH[@]}" >/dev/null
  else
    echo "▶ presentation 생성: $id" >&2
    retry smartthings capabilities:presentation:create "$id" --capability-version 1 -i "$TMP/pres-$key.json" -j "${AUTH[@]}" >/dev/null
  fi
  echo "$id"
}

CAP_ID="$(ensure_cap presenceCapabilityId "$DIR/unifi-presence-capability.json" "$DIR/unifi-presence-presentation.json")"
echo "✔ capability(재실): $CAP_ID"
BRIDGE_ID="$(ensure_cap bridgeCapabilityId "$DIR/unifi-bridge-capability.json" "$DIR/unifi-bridge-presentation.json")"
echo "✔ capability(컨트롤러): $BRIDGE_ID"

# 재실 장치 device config → vid
echo "▶ device config(vid) 생성"
sed "s/__CAP_ID__/$CAP_ID/g" "$DIR/unifi-presence-device-config.json" > "$TMP/dc.json"
retry smartthings presentation:device-config:create -i "$TMP/dc.json" -j -o "$TMP/dc-out.json" "${AUTH[@]}"
VID="$(jq -r '.vid' "$TMP/dc-out.json")"
MNMN="$(jq -r '.mnmn // "SmartThingsCommunity"' "$TMP/dc-out.json")"
[ -n "$VID" ] && [ "$VID" != "null" ] || { cat "$TMP/dc-out.json"; exit 1; }
jq --arg v "$VID" --arg m "$MNMN" '.presenceVid = $v | .mnmn = $m' "$STATE" > "$TMP/s" && mv "$TMP/s" "$STATE"
echo "✔ vid: $VID ($MNMN)"

# 프로필/루아 반영
python3 - "$CAP_ID" "$VID" "$MNMN" "$DRIVER" "$BRIDGE_ID" <<'PY'
import sys, yaml
cap, vid, mnmn, drv, bridge = sys.argv[1:6]

def set_cap(path, cap_id, metadata=None):
    prof = yaml.safe_load(open(path, encoding="utf-8"))
    caps = [c for c in prof["components"][0]["capabilities"] if "." not in c["id"]]  # 이전 커스텀 제거
    caps.insert(0, {"id": cap_id, "version": 1})
    prof["components"][0]["capabilities"] = caps
    if metadata:
        prof["metadata"] = metadata
    with open(path, "w", encoding="utf-8") as f:
        yaml.safe_dump(prof, f, allow_unicode=True, sort_keys=False)

set_cap(f"{drv}/profiles/unifi-presence.yml", cap, {"mnmn": mnmn, "vid": vid})
set_cap(f"{drv}/profiles/unifi-controller.yml", bridge)
with open(f"{drv}/src/custom_ids.lua", "w", encoding="utf-8") as f:
    f.write("-- 자동 생성 파일 (.github/scripts/setup_custom.sh)\n")
    f.write(f'return {{ presence_cap = "{cap}", bridge_cap = "{bridge}" }}\n')
print("profiles / custom_ids.lua updated")
PY
