#!/usr/bin/env bash
# 진단 수집 → out/ → 암호화(out.enc/). 출력은 모두 파일로만.
set -u
AUTH=(--token "$ST_TOKEN")
DRIVER_ID="$(jq -r '.drivers[0].driverId' .smartthings/channel.json)"
mkdir -p out out.enc
st() { smartthings "$@" "${AUTH[@]}" </dev/null; }

st devices -j > out/devices.json 2> out/devices.err
jq --arg d "$DRIVER_ID" '[.[] | select((.lan.driverId // .edgeChild.driverId // "") == $d)]' out/devices.json > out/ours.json
for id in $(jq -r '.[].deviceId' out/ours.json); do
  st devices:status "$id" -j > "out/status-$id.json" 2>&1
  st devices:history "$id" -j -L 60 > "out/history-$id.json" 2>&1
  st devices:presentation "$id" -j > "out/presentation-$id.json" 2>&1
done
# 허브에 설치된 드라이버 버전
for hub in $(jq -r '.[] | select(.type=="HUB") | .deviceId' out/devices.json); do
  st edge:drivers:installed --hub "$hub" -j > "out/installed-$hub.json" 2>&1
done
st capabilities:presentation prepareclever10969.unifiBridgeStatus 1 -j > out/bridge-pres.json 2>&1
st capabilities:presentation prepareclever10969.unifiPresenceStatus 1 -j > out/presence-pres.json 2>&1

tar czf out.tgz out
echo "$PUBKEY_B64" | base64 -d > pub.pem
openssl rand -hex 32 > key.txt
openssl enc -aes-256-cbc -pbkdf2 -salt -in out.tgz -out out.enc/data.bin -pass file:key.txt
openssl pkeyutl -encrypt -pubin -inkey pub.pem -pkeyopt rsa_padding_mode:oaep -in key.txt -out out.enc/key.bin
rm -rf out out.tgz key.txt
