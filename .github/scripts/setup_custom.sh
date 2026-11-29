#!/usr/bin/env bash
# UniFi 재실 드라이버용 커스텀 Capability 및 화면 구성 준비
#  - 재실 장치 : presence-view (+ device-config vid)
#  - 컨트롤러   : ctrl-status(현황) / ctrl-list(단말 목록) (vid 없이 기본 화면 → 설정 화면 유지)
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

# ensure_cap <이름>  → capability ID 출력 (.github/custom/unifi-<이름>-capability.json / -presentation.json)
ensure_cap() {
  local name="$1" key="cap:$1" id
  local capfile="$DIR/unifi-$name-capability.json" presfile="$DIR/unifi-$name-presentation.json"
  id="$(jq -r --arg k "$key" '.[$k] // empty' "$STATE")"
  if [ -z "$id" ]; then
    echo "▶ 커스텀 capability 생성: $name" >&2
    smartthings capabilities:create -i "$capfile" -j -o "$TMP/cap.json" "${AUTH[@]}" >&2
    id="$(jq -r '.id' "$TMP/cap.json")"
    [ -n "$id" ] && [ "$id" != "null" ] || { cat "$TMP/cap.json" >&2; exit 1; }
    jq --arg k "$key" --arg c "$id" '.[$k] = $c' "$STATE" > "$TMP/s" && mv "$TMP/s" "$STATE"
  fi
  sed "s/__CAP_ID__/$id/g" "$presfile" > "$TMP/pres-$name.json"
  if smartthings capabilities:presentation "$id" --capability-version 1 -j "${AUTH[@]}" </dev/null >/dev/null 2>&1; then
    echo "▶ presentation 갱신: $id" >&2
    retry smartthings capabilities:presentation:update "$id" --capability-version 1 -i "$TMP/pres-$name.json" -j "${AUTH[@]}" >/dev/null
  else
    echo "▶ presentation 생성: $id" >&2
    retry smartthings capabilities:presentation:create "$id" --capability-version 1 -i "$TMP/pres-$name.json" -j "${AUTH[@]}" >/dev/null
  fi
  # 화면 구성이 조회될 때까지 대기 (패키징 시 자동 생성되는 화면에 반영되도록)
  for i in $(seq 1 12); do
    smartthings capabilities:presentation "$id" --capability-version 1 -j "${AUTH[@]}" </dev/null >/dev/null 2>&1 && break
    echo "  presentation 대기($id, $i)…" >&2; sleep 10
  done
  echo "$id"
}

PRESENCE="$(ensure_cap presence-view)";  echo "✔ 재실 장치: $PRESENCE"
STATUS="$(ensure_cap ctrl-status)";      echo "✔ 컨트롤러 현황: $STATUS"
LIST="$(ensure_cap ctrl-list)";          echo "✔ 컨트롤러 단말 목록: $LIST"

# 재실 장치 device config → vid
echo "▶ device config(vid) 생성"
sed "s/__CAP_ID__/$PRESENCE/g" "$DIR/unifi-presence-device-config.json" > "$TMP/dc.json"
retry smartthings presentation:device-config:create -i "$TMP/dc.json" -j -o "$TMP/dc-out.json" "${AUTH[@]}"
VID="$(jq -r '.vid' "$TMP/dc-out.json")"
MNMN="$(jq -r '.mnmn // "SmartThingsCommunity"' "$TMP/dc-out.json")"
[ -n "$VID" ] && [ "$VID" != "null" ] || { cat "$TMP/dc-out.json"; exit 1; }
jq --arg v "$VID" --arg m "$MNMN" '.presenceVid = $v | .mnmn = $m' "$STATE" > "$TMP/s" && mv "$TMP/s" "$STATE"
echo "✔ vid: $VID ($MNMN)"

# 프로필/루아 반영
python3 - "$DRIVER" "$VID" "$MNMN" "$PRESENCE" "$STATUS" "$LIST" <<'PY'
import sys, yaml
drv, vid, mnmn, presence, status, devlist = sys.argv[1:7]

def set_caps(path, cap_ids, metadata=None):
    prof = yaml.safe_load(open(path, encoding="utf-8"))
    caps = [c for c in prof["components"][0]["capabilities"] if "." not in c["id"]]  # 이전 커스텀 제거
    prof["components"][0]["capabilities"] = [{"id": c, "version": 1} for c in cap_ids] + caps
    if metadata:
        prof["metadata"] = {**(prof.get("metadata") or {}), **metadata}  # ocfDeviceType 등 유지
    with open(path, "w", encoding="utf-8") as f:
        yaml.safe_dump(prof, f, allow_unicode=True, sort_keys=False)

set_caps(f"{drv}/profiles/unifi-presence.yml", [presence], {"mnmn": mnmn, "vid": vid})
set_caps(f"{drv}/profiles/unifi-controller.yml", [status, devlist])
with open(f"{drv}/src/custom_ids.lua", "w", encoding="utf-8") as f:
    f.write("-- 자동 생성 파일 (.github/scripts/setup_custom.sh)\n")
    f.write("return {\n")
    for k, v in [("presence", presence), ("status", status), ("list", devlist)]:
        f.write(f'  {k} = "{v}",\n')
    f.write("}\n")
print("profiles / custom_ids.lua updated")
PY
