# NTFS Drive

macOS에서 Windows **NTFS** 외장 디스크 및 파티션을 별도의 커널 확장(kext)이나 macFUSE 없이 열고, 앱 내부에서 직접 파일을 **읽고 쓸 수 있는** 네이티브 SwiftUI 파일 탐색기 앱입니다.

## 주요 기능

- **NTFS 읽기 / 쓰기**: `libntfs-3g` 엔진 기반의 안정적인 파일 복사(가져오기/내보내기), 폴더 생성, 이름 변경, 삭제, Finder 드래그 앤 드롭 지원
- **안전 보호 모드**: Windows 최대 절전 모드(`hiberfil.sys`) 또는 Dirty 볼륨 감지 시 자동으로 읽기 전용 모드로 열어 데이터 손상 방지
- **목록 / 아이콘 보기**: 목록 보기와 아이콘 보기 전환, 아이콘 크기 조절, 이름·수정일·크기·종류별 정렬 및 오름/내림차순 지원
- **썸네일 & 빠른 보기(Quick Look)**: 이미지·PDF·동영상 썸네일 표시, 스페이스바로 macOS 기본 미리보기(Quick Look) 실행, `⌘R` 새로고침
- **자동 업데이트 확인**: GitHub Releases 최신 버전을 확인하고 새 버전 알림 제공

## 시스템 요구 사항

- macOS 15.4 이상 (Apple Silicon / Intel Universal)

## 설치 방법

1. [Releases](https://github.com/creatorjosephkr/NTFS-Drive/releases/latest)에서 `NTFS-Drive-1.0.0-macOS.dmg` 파일을 다운로드합니다.
2. DMG 파일을 열고 `NTFSDrive.app`을 `Applications` 폴더로 드래그합니다.
3. 앱을 처음 실행할 때 미서명 앱 보안 경고가 표시되면 **시스템 설정 → 개인정보 보호 및 보안** 하단에서 **확인 없이 열기**를 누르거나, 터미널에서 아래 명령어를 실행합니다:
   ```bash
   xattr -cr /Applications/NTFSDrive.app
   ```
4. **전체 디스크 접근 권한 설정** (최초 1회):
   - 앱 실행 시 나타나는 안내 창에서 **권한 설정 열기**를 클릭합니다.
   - 함께 열린 Finder 창의 `NTFSDrive.app`을 **시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한** 목록으로 드래그해 추가하고 스위치를 켭니다.
   - 앱을 다시 실행하면 연결된 NTFS 드라이브를 바로 열고 읽고 쓸 수 있습니다.

## 직접 빌드하기

```bash
xcodegen generate
xcodebuild -project NTFSDrive.xcodeproj -scheme NTFSDriveApp -configuration Release build
```

DMG 생성:
```bash
./Scripts/build_dmg.sh 1.0.0
```

## 라이선스

본 프로젝트는 `libntfs-3g`를 포함하며 **GNU General Public License v2.0 (GPLv2)** 라이선스를 따릅니다.
