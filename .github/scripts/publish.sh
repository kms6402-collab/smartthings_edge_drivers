#!/usr/bin/env bash
# SmartThings 채널 생성(최초 1회) + 초대 링크 생성 + 드라이버 패키징/채널 배포
# 필요: ST_TOKEN (SmartThings Personal Access Token), smartthings CLI, jq, python3
set -euo pipefail

: "${ST_TOKEN:?SMARTTHINGS_TOKEN 시크릿이 비어 있습니다. README의 '배포 방법'을 참고하세요.}"

REPO_URL="https://github.com/${GITHUB_REPOSITORY:-kms6402-collab/smartthings_edge_drivers}"
OWNER="${GITHUB_REPOSITORY_OWNER:-kms6402-collab}"
CHANNEL_NAME="${CHANNEL_NAME:-${OWNER} Edge Drivers}"
STATE_DIR=".smartthings"
STATE="${STATE_DIR}/channel.json"
TMP="$(mktemp -d)"
ST=(smartthings)
AUTH=(--token "$ST_TOKEN")

mkdir -p "$STATE_DIR"
[ -f "$STATE" ] || echo '{}' > "$STATE"

CHANNEL_ID="${CHANNEL_ID_INPUT:-}"
[ -n "$CHANNEL_ID" ] || CHANNEL_ID="$(jq -r '.channelId // empty' "$STATE")"
ACCEPT_URL="$(jq -r '.acceptUrl // empty' "$STATE")"
# 채널을 직접 지정했으면 기존 초대 링크는 새로 만듦
if [ -n "${CHANNEL_ID_INPUT:-}" ] && [ "${CHANNEL_ID_INPUT}" != "$(jq -r '.channelId // empty' "$STATE")" ]; then
  ACCEPT_URL=""
fi

# 1) 채널 생성 (없을 때만)
if [ -z "$CHANNEL_ID" ]; then
  echo "▶ 채널 생성: ${CHANNEL_NAME}"
  jq -n --arg name "$CHANNEL_NAME" --arg url "$REPO_URL" '{
    name: $name,
    description: "SmartThings Edge drivers by \($name) - \($url)",
    termsOfServiceUrl: $url,
    type: "DRIVER"
  }' > "$TMP/channel-in.json"
  "${ST[@]}" edge:channels:create -i "$TMP/channel-in.json" -j -o "$TMP/channel-out.json" "${AUTH[@]}"
  CHANNEL_ID="$(jq -r '.channelId // .id' "$TMP/channel-out.json")"
  [ -n "$CHANNEL_ID" ] && [ "$CHANNEL_ID" != "null" ] || { echo "채널 생성 실패"; cat "$TMP/channel-out.json"; exit 1; }
fi
echo "✔ 채널 ID: $CHANNEL_ID"
# 이후 단계가 실패해도 채널이 중복 생성되지 않도록 바로 저장
jq --arg ch "$CHANNEL_ID" --arg name "$CHANNEL_NAME" '.channelId = $ch | .channelName = $name' "$STATE" > "$TMP/state" && mv "$TMP/state" "$STATE"

# 1.5) 커스텀 capability / 화면 구성 준비
bash .github/scripts/setup_custom.sh

# 2) 드라이버 패키징 + 채널 배포 (config.yml 이 있는 모든 하위 폴더)
DRIVERS_JSON="[]"
for cfg in */config.yml; do
  dir="$(dirname "$cfg")"
  echo "▶ 드라이버 배포: $dir"
  "${ST[@]}" edge:drivers:package "$dir" --channel "$CHANNEL_ID" -j -o "$TMP/$dir.json" "${AUTH[@]}"
  DRIVERS_JSON="$(jq --argjson d "$(cat "$TMP/$dir.json")" --arg dir "$dir" \
    '. + [{dir: $dir, driverId: $d.driverId, name: $d.name, version: $d.version}]' <<<"$DRIVERS_JSON")"
done

# 3) 초대 링크 생성 (없을 때만) → 이것이 '설치 버튼' 링크
if [ -z "$ACCEPT_URL" ]; then
  echo "▶ 초대 링크 생성"
  jq -n --arg ch "$CHANNEL_ID" --arg name "$CHANNEL_NAME" --arg owner "$OWNER" --arg url "$REPO_URL" '{
    resource: { root: { service: "developer" }, components: [ { id: $ch, kind: "channel" } ] },
    profileId: "61a79569-e8fd-4a4d-9b9c-a4a55ccdd15e",
    metadata: { name: $name, description: "SmartThings Edge drivers (\($url))", owner: $owner, termsUrl: $url }
  }' > "$TMP/invite-in.json"
  "${ST[@]}" edge:channels:invites:create -i "$TMP/invite-in.json" -j -o "$TMP/invite-out.json" "${AUTH[@]}"
  ACCEPT_URL="$(jq -r '.acceptUrl // empty' "$TMP/invite-out.json")"
  if [ -z "$ACCEPT_URL" ]; then
    INVITE_ID="$(jq -r '.id // .invitationId // empty' "$TMP/invite-out.json")"
    [ -n "$INVITE_ID" ] && ACCEPT_URL="https://bestow-regional.api.smartthings.com/invite/${INVITE_ID}"
  fi
  [ -n "$ACCEPT_URL" ] || { echo "초대 링크 생성 실패"; cat "$TMP/invite-out.json"; exit 1; }
fi
echo "✔ 설치 링크: $ACCEPT_URL"

# 4) 상태 저장
jq -n --arg ch "$CHANNEL_ID" --arg name "$CHANNEL_NAME" --arg url "$ACCEPT_URL" --argjson drivers "$DRIVERS_JSON" \
  '{channelId: $ch, channelName: $name, acceptUrl: $url, drivers: $drivers, updatedAt: (now | todate)}' > "$STATE"

# 5) README 설치 버튼 갱신
python3 .github/scripts/update_readme.py "$ACCEPT_URL"

{
  echo "## SmartThings 배포 결과"
  echo "- 채널: \`$CHANNEL_NAME\` (\`$CHANNEL_ID\`)"
  echo "- 설치 링크: $ACCEPT_URL"
  echo "- 드라이버: $(jq -r 'map("\(.name) v\(.version)") | join(", ")' <<<"$DRIVERS_JSON")"
} >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
