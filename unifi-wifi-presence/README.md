# UniFi WiFi Presence – SmartThings Edge 드라이버

UniFi 공유기(컨트롤러)에 **등록한 단말(MAC)이 접속되어 있으면 "재실"**, **일정 시간 끊겨 있으면 "외출"** 로 SmartThings에 표시하는 Edge 드라이버입니다.
이 장치를 조건으로 써서 SmartThings 자동화(루틴)를 만들 수 있습니다.

## 바로 설치

<!-- ST_INSTALL_START -->
[![SmartThings에 설치](https://img.shields.io/badge/SmartThings-%EB%93%9C%EB%9D%BC%EC%9D%B4%EB%B2%84%20%EC%84%A4%EC%B9%98-15BFFF?style=for-the-badge&logo=smartthings&logoColor=white)](https://bestow-regional.api.smartthings.com/invite/Nxlw67Env2AR)

설치 링크: https://bestow-regional.api.smartthings.com/invite/Nxlw67Env2AR
<!-- ST_INSTALL_END -->

링크를 열고 허브를 채널에 가입(Enroll)한 뒤 **UniFi WiFi Presence** 드라이버를 Install 하세요. 이후 아래 [1. UniFi 쪽 준비](#1-unifi-쪽-준비)와 [3. 장치 추가 및 설정](#3-장치-추가-및-설정)을 따르면 됩니다. (CLI로 직접 설치하려면 2번 참고)

## 동작 방식

```
SmartThings Hub (Edge 드라이버)
   └─ 30초마다 HTTPS ──▶ UniFi 컨트롤러 (접속 클라이언트 목록 조회)
                         └─ 등록된 MAC 중 하나라도 있으면 → 재실
                            모두 없고 '외출 판정 지연' 시간이 지나면 → 외출
```

- **UniFi 재실 컨트롤러** 장치 1개: 설정(IP, 인증, MAC 목록)을 입력하는 곳
- **재실 - 사람 1~6** 장치: 사람별 재실 센서 (`presenceSensor`)
- **재실 - 누군가 재실** 장치: 등록된 사람 중 한 명이라도 재실이면 재실 (선택)
- **한 사람이 단말을 여러 개** 쓰는 경우(휴대폰 + 워치 + 태블릿 등) 쉼표로 구분해 여러 MAC 등록 가능 → **하나라도 접속되면 재실**
- 앱에는 **"재실 감지됨" / "외출 감지됨"** 으로 표시되고, 상세 화면에 **언제부터인지**(`외출 · 08:17부터`)와 **경과 시간**(`1시간 4분째`)이 보입니다.
- 모든 화면 항목은 **한 항목 = 한 줄(전체 폭)** 으로 표시되어 글자가 잘리지 않습니다.
- **UniFi 재실 컨트롤러** 화면 (위에서부터 한 줄씩):
  - 재실 현황 `재실 2 / 2명` · 연결 상태 · 최근 이벤트
  - 등록 단말 (최대 8줄): `무석 아이폰: 재실 87:AD:4C`
  - 재실 기록 (최근 10줄): `11-29 01:12:30 무석 아이폰: 재실`
  - 접속 단말 목록 (10줄씩, [다음 목록 보기]) → 재실로 등록할 번호 입력
  - 컨트롤러의 **기록(History)** 탭에 모든 단말의 재실/외출 변경이 누적됩니다.
- 재실/외출이 바뀔 때마다 **기록**이 남습니다.
  - 앱: 장치 → **기록(History)** 탭에 "재실 감지됨 · 2026-11-28 15:40:12" 형태로 누적
  - 드라이버 로그: `smartthings edge:drivers:logcat` 에서 조회마다 사람별 판정 근거가 남습니다.
    ```
    [UniFi] 조회 성공: integration API, 접속 42대
    [UniFi] 아빠(mac1): aa:bb:cc:dd:ee:ff ✘미접속 → 재실 감지됨 (미접속 120초, 180초 후 외출 처리)
    [재실 기록] 아빠 : 외출 감지됨 (2026-11-29 09:10:00) - 등록 단말 모두 미접속
    ```
- 컨트롤러 조회에 잠깐 실패하면 재실 상태를 바꾸지 않고, 실패가 **외출 판정 지연** 시간 이상 계속되면 **외출**로 표시합니다 (설정 `조회 실패 시 외출 처리` 로 끌 수 있음).

## 지원 환경

| 컨트롤러 | 포트 | 인증 |
|---|---|---|
| UniFi OS (UDM, UDM Pro/SE, UCG, UX, Cloud Key Gen2+) | 443 | API 키(권장) 또는 로컬 계정 |
| 구형 UniFi Network Controller (소프트웨어 설치형) | 8443 | 로컬 계정 |

## 1. UniFi 쪽 준비

### 방법 A – API 키 (권장, UniFi Network 9.0 이상)
1. UniFi Network 웹 접속 → **Settings → Control Plane → Integrations**
2. **Create API Key** → 키 복사

### 방법 B – 로컬 관리자 계정
1. UniFi OS 설정 → Admins & Users → **로컬 계정(Restrict to local access only)** 추가
   - 2단계 인증(2FA)이 켜진 Ubiquiti 클라우드 계정은 사용할 수 없습니다.
   - 권한은 *Network: View Only* 면 충분합니다.

### 단말 MAC 확인 및 ⚠️ 비공개 MAC 끄기 (중요)
- iPhone: 설정 → Wi-Fi → 집 SSID (i) → **비공개 Wi-Fi 주소 끔**
- Android(삼성): 설정 → 연결 → Wi-Fi → 집 SSID 톱니 → 고급 → **MAC 주소 유형: 휴대전화 MAC**
- 위 설정 후 UniFi Client 목록에서 해당 단말의 MAC을 확인합니다.

## 2. 드라이버 설치 (SmartThings CLI)

1. [SmartThings CLI](https://github.com/SmartThingsCommunity/smartthings-cli/releases) 설치 후 `smartthings login`
2. 이 폴더(`config.yml` 이 있는 폴더)에서:

```bash
# 패키징 + 업로드
smartthings edge:drivers:package .

# 채널 생성 (최초 1회)
smartthings edge:channels:create

# 드라이버를 채널에 등록
smartthings edge:channels:assign

# 허브를 채널에 가입 (최초 1회)
smartthings edge:channels:enroll

# 허브에 설치
smartthings edge:drivers:install
```

## 3. 장치 추가 및 설정

1. SmartThings 앱 → **+ → 기기 추가 → 주변 기기 검색(Scan nearby)**
2. **UniFi 재실 컨트롤러** 장치가 생성됩니다.
3. 해당 장치 → 우측 상단 ⋮ → **설정** 에서 입력:

| 항목 | 예시 |
|---|---|
| 컨트롤러 IP | 192.168.1.1 |
| 포트 | 443 (UniFi OS) / 8443 (구형) |
| 컨트롤러 종류 | UniFi OS |
| 인증 방식 | API 키 |
| API 키 | 발급받은 키 |
| 사이트 이름 | default |
| 기본 조회 주기(초) | 15 (모두 재실일 때. 외출자가 있으면 5초마다 조회. 10 미만은 15로 처리) |
| 보조 단말 인정 시간(분) | 30 (워치 등 보조 단말은 주 단말이 이 시간 안에 보였을 때만 재실로 인정. 0이면 무시) |
| 외출 판정 지연(초) | 300 (휴대폰 절전 대비. 0이면 끊기는 즉시 외출) |

4. 저장하면 **재실 - 사람 N** 장치가 자동 생성됩니다. 앱에서 이름을 "아빠", "엄마" 등으로 바꾸면 됩니다.
   - MAC 형식은 `aa:bb:cc:dd:ee:ff`, `AA-BB-CC-DD-EE-FF`, `aabbccddeeff` 모두 허용됩니다.
   - 슬롯의 MAC을 지워도 자식 장치는 자동 삭제되지 않습니다. 필요 없으면 앱에서 직접 삭제하세요.

### 재실 단말 등록 (토글)

1. **UniFi 재실 컨트롤러** 화면의 **단말 목록**에 등록된 단말이 먼저, 그다음 무선 접속 단말이 8개씩 표시됩니다.
   - 각 줄: `78:3F:4D:87:AD:4C · 무석 아이폰 · 재실` (전체 MAC · 이름 · 상태)
2. 토글을 **켜면 등록** → `재실 - 이름` 장치가 자동 생성됩니다. **끄면 해제** → 재실 장치가 삭제됩니다.
3. 더 보려면 **다음 목록 보기**, 접속 단말이 바뀌었으면 **목록 새로고침**.
4. 설정의 MAC 입력 칸은 없앴습니다 (v1.6.0 에서 기존 입력값은 자동으로 등록 목록으로 옮겨짐).

## 4. 자동화 예시

- **외출 시**: `재실 - 누군가 재실` 이 *외출* 이 되면 → 조명/에어컨 끄기, 보안 모드 켜기
- **귀가 시**: `재실 - 사람 1` 이 *재실* 이 되면 → 현관등 켜기

## 팁 / 문제 해결

- **외출이 너무 자주 잡힘**: 휴대폰이 절전 중 Wi-Fi를 끊는 경우입니다. `외출 판정 지연`을 600초 이상으로 늘리세요. (아이폰은 잠금 상태에서 끊김이 잦습니다.) 워치처럼 항상 붙어 있는 단말을 함께 등록하면 정확도가 올라갑니다.
- **재실이 안 바뀜 / '⚠ 조회 실패' 표시**: 컨트롤러 조회가 실패하면 재실 장치 상세 화면의 **경과 시간** 칸에 원인이 표시됩니다 (예: `인증 실패(HTTP 401) - API 키/계정 확인`, `응답 없음(timeout) - IP/포트 확인`). 원인을 고치면 자동으로 원래 문구로 돌아갑니다.
  - 조회가 실패해도 장치를 오프라인으로 만들지 않고, 재실 상태도 바꾸지 않습니다.
- **재실 장치를 지웠거나 상태가 이상할 때**: 앱에서 **주변 기기 검색**을 다시 하면 지워진 재실 장치를 다시 만들고 즉시 재조회합니다 (컨트롤러 장치는 중복 생성되지 않음).
- 로그는 아래 명령으로 볼 수 있습니다.
  ```bash
  smartthings edge:drivers:logcat
  ```
- 허브와 UniFi 컨트롤러는 같은 내부망에 있어야 합니다.

## 파일 구성

```
config.yml                     드라이버 설정 (LAN 권한)
profiles/unifi-controller.yml  컨트롤러 장치 프로필 + 설정 항목
profiles/unifi-presence.yml    재실 센서 프로필
src/init.lua                   드라이버 코드
```

### 주 단말 지정 (v1.10)
한 사람에 단말을 2개 이상 등록하면 첫 번째 단말이 **주 단말**(재실 판정 기준)이 됩니다. 바꾸려면 컨트롤러의 **[등록 방식 바꾸기]** 를 눌러 `주 단말 지정` 으로 맞춘 뒤, 주 단말로 삼을 단말 행을 누르세요. 이 모드에서는 행을 눌러도 등록/해제가 되지 않습니다.
