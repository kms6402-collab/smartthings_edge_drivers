#!/usr/bin/env bash
# UniFi 재실 드라이버용 커스텀 Capability("재실 감지됨/외출 감지됨" 표시) 및 화면 구성(vid) 준비
# - 최초 1회: capability 생성 + presentation 생성
# - 매번: presentation 갱신, device-config(vid) 생성 → 프로필/루아 ID 파일 갱신
set -euo pipefail
: "${ST_TOKEN:?}"

DIR=".github/custom"
STATE=".smartthings/custom.json"
DRIVER="unifi-wifi-presence"
TMP="$(mktemp -d)"
AUTH=(--token "$ST_TOKEN")

[ -f "$STATE" ] || echo '{}' > "$STATE"
CAP_ID="$(jq -r '.presenceCapabilityId // empty' "$STATE")"

retry() { local n=0; until "$@"; do n=$((n+1)); [ $n -ge 6 ] && return 1; echo "  재시도($n)…"; sleep 10; done; }

# 1) capability
if [ -z "$CAP_ID" ]; then
  echo "▶ 커스텀 capability 생성"
  smartthings capabilities:create -i "$DIR/unifi-presence-capability.json" -j -o "$TMP/cap.json" "${AUTH[@]}"
  CAP_ID="$(jq -r '.id' "$TMP/cap.json")"
  [ -n "$CAP_ID" ] && [ "$CAP_ID" != "null" ] || { cat "$TMP/cap.json"; exit 1; }
  jq --arg c "$CAP_ID" '.presenceCapabilityId = $c' "$STATE" > "$TMP/s" && mv "$TMP/s" "$STATE"
fi
echo "✔ capability: $CAP_ID"

# 2) presentation (생성 또는 갱신)
sed "s/__CAP_ID__/$CAP_ID/g" "$DIR/unifi-presence-presentation.json" > "$TMP/pres.json"
if smartthings capabilities:presentation "$CAP_ID" --capability-version 1 -j "${AUTH[@]}" </dev/null >/dev/null 2>&1; then
  echo "▶ presentation 갱신"
  retry smartthings capabilities:presentation:update "$CAP_ID" --capability-version 1 -i "$TMP/pres.json" -j "${AUTH[@]}" >/dev/null
else
  echo "▶ presentation 생성"
  retry smartthings capabilities:presentation:create "$CAP_ID" --capability-version 1 -i "$TMP/pres.json" -j "${AUTH[@]}" >/dev/null
fi

# 3) device config → vid
echo "▶ device config(vid) 생성"
sed "s/__CAP_ID__/$CAP_ID/g" "$DIR/unifi-presence-device-config.json" > "$TMP/dc.json"
retry smartthings presentation:device-config:create -i "$TMP/dc.json" -j -o "$TMP/dc-out.json" "${AUTH[@]}"
VID="$(jq -r '.vid' "$TMP/dc-out.json")"
MNMN="$(jq -r '.mnmn // "SmartThingsCommunity"' "$TMP/dc-out.json")"
[ -n "$VID" ] && [ "$VID" != "null" ] || { cat "$TMP/dc-out.json"; exit 1; }
jq --arg v "$VID" --arg m "$MNMN" '.presenceVid = $v | .mnmn = $m' "$STATE" > "$TMP/s" && mv "$TMP/s" "$STATE"
echo "✔ vid: $VID ($MNMN)"

# 4) 프로필/루아 반영
python3 - "$CAP_ID" "$VID" "$MNMN" "$DRIVER" <<'PY'
import sys, yaml
cap, vid, mnmn, drv = sys.argv[1:5]
p = f"{drv}/profiles/unifi-presence.yml"
prof = yaml.safe_load(open(p, encoding="utf-8"))
caps = prof["components"][0]["capabilities"]
caps = [c for c in caps if "." not in c["id"]]          # 이전 커스텀 capability 제거
caps.insert(0, {"id": cap, "version": 1})
prof["components"][0]["capabilities"] = caps
prof["metadata"] = {"mnmn": mnmn, "vid": vid}
with open(p, "w", encoding="utf-8") as f:
    yaml.safe_dump(prof, f, allow_unicode=True, sort_keys=False)
with open(f"{drv}/src/custom_ids.lua", "w", encoding="utf-8") as f:
    f.write("-- 자동 생성 파일 (.github/scripts/setup_custom.sh)\n")
    f.write(f'return {{ presence_cap = "{cap}" }}\n')
print("profile / custom_ids.lua updated")
PY
