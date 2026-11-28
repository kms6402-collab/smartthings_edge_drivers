# SmartThings Edge Drivers

삼성 SmartThings 허브용 Edge 드라이버 모음입니다.

## 바로 설치

<!-- ST_INSTALL_START -->
[![SmartThings에 설치](https://img.shields.io/badge/SmartThings-%EB%93%9C%EB%9D%BC%EC%9D%B4%EB%B2%84%20%EC%84%A4%EC%B9%98-15BFFF?style=for-the-badge&logo=smartthings&logoColor=white)](https://bestow-regional.api.smartthings.com/invite/Nxlw67Env2AR)

설치 링크: https://bestow-regional.api.smartthings.com/invite/Nxlw67Env2AR
<!-- ST_INSTALL_END -->

1. 위 **SmartThings에 설치** 버튼(초대 링크)을 엽니다.
2. Samsung 계정으로 로그인 → 약관 동의 → **Enroll(가입)** 으로 허브를 채널에 가입합니다.
3. **Available Drivers** 에서 원하는 드라이버를 **Install** 합니다.
4. SmartThings 앱 → **+ → 기기 추가 → 주변 기기 검색** 을 하면 장치가 생성됩니다.

## 드라이버 목록

| 드라이버 | 설명 |
|---|---|
| [UniFi WiFi Presence](./unifi-wifi-presence) | UniFi 공유기에 등록한 단말(MAC)이 접속되면 **재실**, 일정 시간 끊기면 **외출**로 감지. 한 사람당 여러 단말 등록, '누군가 재실' 통합 센서 지원 |

---

## (관리자용) 채널 배포 방법

설치 버튼은 SmartThings **드라이버 채널 초대 링크**입니다. GitHub Actions가 채널 생성 → 드라이버 업로드 → 초대 링크 생성 → README 버튼 갱신을 자동으로 처리합니다.

1. https://account.smartthings.com/tokens 에서 **새 토큰 생성**
   - 권한: **Channels(읽기/쓰기)**, **Drivers / Edge(읽기/쓰기)** 를 포함해 선택 (모르면 전체 선택)
   - ⚠️ 새로 만든 토큰은 **24시간만 유효**합니다.
2. 이 저장소 **Settings → Secrets and variables → Actions → New repository secret**
   - Name: `SMARTTHINGS_TOKEN` / Secret: 발급한 토큰
3. **Actions → SmartThings 채널 배포 → Run workflow** 실행
4. 완료되면 `.smartthings/channel.json` 에 채널 정보가 저장되고, README 상단에 설치 버튼이 생깁니다.

드라이버를 수정한 뒤 다시 배포할 때도 (토큰이 만료됐으면 시크릿을 새 토큰으로 바꾸고) 3번만 다시 실행하면 됩니다. 채널과 설치 링크는 그대로 유지되고, 이미 설치한 허브에는 새 버전이 자동으로 업데이트됩니다.

새 드라이버는 `config.yml` 이 있는 하위 폴더를 추가하면 함께 배포됩니다.
