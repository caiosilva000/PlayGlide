<div align="center">

<img src="../src/PlayGlide/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" height="128" alt="PlayGlide 앱 아이콘" />

# PlayGlide

**Apple Silicon Mac을 콘솔 및 HDMI 기기를 위한 저지연, 2× 실시간 프레임 보간 디스플레이로 전환하세요.**

[English](../README.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

[![Release](https://img.shields.io/github/v/release/eliosxie/PlayGlide?style=flat-square&color=0ea5e9&label=Release)](https://github.com/eliosxie/PlayGlide/releases) [![Platform](https://img.shields.io/badge/macOS-26%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple&logoColor=white)](#시스템-요구-사항) [![Swift](https://img.shields.io/badge/Swift-6.0%20%7C%20Metal%203.1-f97316?style=flat-square&logo=swift&logoColor=white)](#소스에서-빌드) [![License](https://img.shields.io/badge/License-GPL--3.0-22c55e?style=flat-square)](../LICENSE)

[주요 기능](#주요-기능) · [빠른 시작](#빠른-시작) · [단축키](#키보드-단축키) · [아키텍처](#아키텍처) · [소스에서 빌드](#소스에서-빌드) · [자주 묻는 질문](#자주-묻는-질문)

</div>

---

**PlayGlide**는 Swift 6, VideoToolbox, MetalFX, Metal로 구축된 네이티브 macOS 앱입니다. USB HDMI 캡처 카드만 연결하면 Mac을 **PlayStation, Xbox, Nintendo Switch** 및 기타 비암호화 HDMI 소스를 위한 빠르고 쾌적한 디스플레이로 활용할 수 있습니다.

창 모드, 창 내 확장 뷰포트, 또는 방해 요소 없는 전체 화면으로 플레이하며 **2× 실시간 프레임 보간(30 → 60 fps)**, **HDR10(BT.2020 PQ)** 미리보기, **MetalFX Spatial** 업스케일링, 그리고 **화면 표시 시점에 동기화된 HDMI 오디오**를 경험해 보세요.

<p align="center">
  <img src="assets/preview.png" alt="PlayGlide 4K HDR10 2× 실시간 프레임 보간 작업 공간" width="100%" />
  <br />
  <sub><em>Apple Silicon + Elgato 4K X 4K HDR10 실기 캡처 — 30 → 60 fps 실시간 보간, 하단 라이브 상태 바, 표시 시점 동기화 HDMI 오디오.</em></sub>
</p>

---

## 주요 기능

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>실시간 2× 프레임 보간</h3>
      <p>30 fps 콘솔 게임플레이를 부드러운 60 fps 화면으로 실시간 변환합니다. 캡처 카드가 60 Hz 또는 59.94 Hz 신호 안에 30 fps 영상을 담아 전송하더라도 중복 프레임을 자동 감지하고 USB 전송 지터를 보정하며, 네이티브 60 fps 메뉴나 게임 화면으로 전환되면 자동으로 패스스루합니다.</p>
    </td>
    <td width="50%" valign="top">
      <h3>1080p / 1440p / 4K 하이브리드 보간 파이프라인</h3>
      <p>1080p, 1440p, 4K 입력 모두에서 원본 프레임은 네이티브 해상도를 그대로 유지하고, 보간 프레임은 VideoToolbox 저지연 보간, 병렬 미디어 엔진 모션 추정, 전·후방 일관성 가림(Occlusion) 검사를 결합해 생성합니다. 정적 HUD와 선명한 UI 텍스트는 깜빡임 없이 원본 그대로 보존되며, 안티 링잉, HUD 디헤일로 보호, 신뢰도 적응형 CAS 샤프닝을 제공합니다.</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>HDR10(BT.2020 PQ) &amp; MetalFX Spatial</h3>
      <p>SDR(Rec.709), HDR10(BT.2020 PQ) 및 자동 SDR/HDR 신호 감지를 지원하며, <strong>Enhanced Contrast</strong>와 <strong>Reference(BT.2100 PQ)</strong> 두 가지 톤 스타일, 내장 8-bit UVC 디밴딩, 디스플레이 HDR 자동 전환, 최대 4K의 10-bit <strong>MetalFX Spatial</strong> 업스케일링을 제공합니다.</p>
    </td>
    <td width="50%" valign="top">
      <h3>화면 표시 시점 동기화 HDMI 오디오</h3>
      <p>캡처 카드의 동반 USB HDMI 오디오를 자동 페어링(내장 마이크 오선택 방지)하고 원하는 CoreAudio 출력 기기로 라우팅합니다. 실제 프레임 표시 시각을 기준점으로 부드럽게 클록 속도를 미세 조정하며, <code>-40 ms</code> ~ <code>+150 ms</code> 실시간 오프셋 조정을 지원합니다.</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>저지연 Direct Metal 출력</h3>
      <p>사전 컴파일된 Metal 셰이더와 <code>CAMetalDisplayLink</code>를 통해 <code>CAMetalLayer</code>에 직접 렌더링하며, 장시간 부하에서도 부드러움을 유지하는 적응형 저지연 스케줄링과 USB 캡처 카드 콜드 스타트 검은 화면 자동 복구를 지원합니다. 전체 화면에서 일정 시간 입력이 없으면 UI와 커서를 숨겨 Direct-to-Display 스캔아웃을 유지합니다.</p>
    </td>
    <td width="50%" valign="top">
      <h3>실시간 전환 &amp; 좌우 분할 비교</h3>
      <p><strong>Compare with Original</strong>을 켜서 즉시 좌우 분할로 원본과 비교할 수 있으며, 캡처나 오디오를 끊지 않고 보간 품질(<strong>1080p High Detail</strong> / <strong>720p Low Latency</strong> / <strong>Off</strong>)이나 업스케일링을 실시간으로 전환하고 FPS 및 앱 내 p50/p95 지연 시간을 모니터링할 수 있습니다.</p>
    </td>
  </tr>
</table>

---

## 시스템 요구 사항

| 항목 | 세부 사항 |
| :--- | :--- |
| **Mac** | Apple Silicon Mac(`arm64`) — M3 Max에서 개발 및 테스트됨 |
| **OS** | macOS 26 이상 |
| **캡처 카드** | macOS에서 인식되는 모든 USB HDMI 캡처 카드(UVC) |
| **HDMI 신호** | 비암호화 HDMI 출력(콘솔/소스 기기에서 HDCP 비활성화 필요) |
| **HDR10(선택)** | HDR 입력 신호, HDR 패스스루 지원 캡처 카드(하드웨어 톤 매핑 끄기) 및 HDR 지원 디스플레이 |

---

## 빠른 시작

### 1. 다운로드 및 설치

1. [**GitHub Releases**](https://github.com/eliosxie/PlayGlide/releases)에서 최신 `PlayGlide-v*-macOS-arm64.dmg`(또는 `.zip`)를 다운로드합니다.
2. *(선택)* 함께 제공되는 `SHA256SUMS.txt`로 파일 무결성을 검증할 수 있습니다:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt
   ```
3. DMG를 열고 **PlayGlide.app**을 **Applications(응용 프로그램)** 폴더로 드래그합니다.

> [!NOTE]
> 현재 릴리스 빌드는 Hardened Runtime이 적용된 애드혹(ad-hoc) 서명 상태이며 아직 Apple 공증(Notarization)을 받지 않아 첫 실행 시 macOS Gatekeeper가 실행을 차단할 수 있습니다. [확인되지 않은 개발자의 앱 열기에 대한 Apple 가이드](https://support.apple.com/ko-kr/102445)를 참고해 **시스템 설정 → 개인정보 보호 및 보안**에서 한 번 허용해 주세요.

### 2. 하드웨어 연결

1. 콘솔에서 **HDCP**를 비활성화합니다(예: PlayStation의 경우 *설정 → 시스템 → HDMI → HDCP 활성화 → 끄기*).
2. 콘솔의 **HDMI 출력**을 캡처 카드의 **HDMI 입력**에 연결합니다.
3. 캡처 카드를 **USB**로 Mac에 연결합니다(비압축 4K60 캡처에는 USB 3.2 Gen 2 / 10 Gbps 포트와 케이블을, 1080p60에는 USB 3.0 / 5 Gbps 이상을 권장합니다).

### 3. Elgato 캡처 카드 설정 (권장)

**Elgato** 캡처 카드(**Elgato 4K X** 등)를 사용하는 경우, **Elgato Capture Device Utility**를 설치하세요 *(macOS용 Elgato Studio에는 수동 `HDR Tonemapping` 끄기 스위치가 없습니다)* — [**직접 다운로드 (.app.zip)**](https://edge.elgato.com/egc/macos/ecdu/1.3.1/ElgatoCaptureDeviceUtility-1.3.1.684.app.zip)(압축 해제 후 **Applications(응용 프로그램)** 폴더로 드래그) 또는 Homebrew로 설치:

```bash
brew install --cask elgato-capture-device-utility
```

**Elgato Capture Device Utility**를 열고 캡처 카드를 선택한 뒤 아래 두 가지 핵심 설정을 변경하세요:

- **HDR Tonemapping → 끄기(Off)**: 캡처 카드가 콘솔의 원본 **HDR10(BT.2020 PQ)** 신호를 SDR(Rec.709)로 비가역 압축하는 것을 막아, 진짜 HDR10 다이내믹 레인지와 정확한 색상을 유지하고 하드웨어 톤 매핑으로 인한 중복 프레임 지터(30 → 60 fps 보간 리듬 저하)를 방지합니다. (창 모드나 SDR 모니터에서는 PlayGlide 셰이더가 자동으로 PQ → sRGB 톤 매핑을 처리합니다.)
- **USB 10 Gbps → 켜기(On)**: macOS에서 USB 3.2 Gen 2(10 Gbps) 모드를 활성화하여 비압축 `4K @ 59.94 fps`(`420v`) 캡처 포맷을 사용할 수 있게 합니다.
- **Audio Input**은 **HDMI Audio**, **HDMI Color Range**는 **Bypass (same as input)**로 유지한 뒤, 설정을 마치면 **Elgato Capture Device Utility를 종료**하고 PlayGlide에서 캡처를 시작하세요.

<p align="center">
  <img src="assets/elgato-capture-device-utility.png" alt="Elgato Capture Device Utility 권장 설정: HDR Tonemapping 끄기, USB 10 Gbps 켜기" width="620" />
  <br />
  <sub><em>Elgato Capture Device Utility의 Elgato 4K X 권장 설정 — <strong>HDR Tonemapping 끄기</strong> 및 <strong>USB 10 Gbps 켜기</strong>.</em></sub>
</p>

### 4. 플레이 시작

1. **PlayGlide**를 실행하고 캡처 카드와 원하는 **Format**을 선택(PlayStation / Xbox + Elgato 4K X 조합에서는 프레임 레이트 비트 지터를 피하기 위해 `60.00 fps`보다 비압축 **`59.94 fps` · `420v`**를 권장합니다. 또는 **Window**로 전환해 임의의 macOS 창 보간)한 뒤 **Start Session**(`⌘ Return`)을 클릭합니다.
2. Elgato 4K X 같은 UVC 캡처 카드로 콘솔의 **HDR10**을 입력할 때는 **Color Mode**에서 **HDR10**을 수동으로 선택하세요 — macOS UVC `420v` 스트림은 Rec.709 메타데이터를 보고하므로 **Auto**에서는 HDR10을 자동 감지할 수 없습니다.
3. UVC 장치에서 비디오를 캡처할 수 있도록 메시지가 표시되면 **카메라** 권한을 허용합니다.
4. 게임 소리를 재생하려면 인스펙터의 **Audio** 스위치를 켜고, 캡처 카드의 동반 HDMI 오디오 스트림을 읽을 수 있도록 **마이크** 권한을 허용합니다.

> [!TIP]
> 도구 막대의 지구본 아이콘 또는 상단 메뉴 막대의 **Language / 语言**에서 캡처를 중단하지 않고도 앱 UI 언어를 **English**와 **简体中文** 간에 언제든지 전환할 수 있습니다.

---

## 화면, 보간 및 오디오 제어

| 영역 | 옵션 |
| :--- | :--- |
| **신호 소스** | **Capture Card**(USB HDMI UVC, 비압축 120 Hz 및 콜드 스타트 자동 복구 지원) 또는 **Window**(네이티브 `ScreenCaptureKit` 창 선택, 저지연 직접 합성, 실행 중 창 전환 및 실시간 리사이즈 지원) |
| **콘텐츠 케이던스** | **Detect Repeated Frames**(30-over-60 / 29.97-over-59.94 자동 중복 제거, 네이티브 60/120 fps 자동 패스스루) 또는 **Keep All Input Frames** |
| **프레임 보간** | **Off (Passthrough)**, **2× (30 → 60 / 60 → 120)**(**High Detail 1080p** / **Low Latency 720p**), 120 Hz 입력에서의 **3× (40 → 120)**, 및 급격한 카메라 회전용 선택형 **Fast-Pan Guard** |
| **표시 및 절전** | **Low Latency** / **Steady Playback** 스케줄링 및 **Low Latency (Performance Hold)** / **Power Saving** 응답 설정 |
| **색상 및 HDR10** | **Auto (SDR / HDR10)**(기본값), **SDR · Rec.709**, **HDR10 · BT.2020 PQ**; **Enhanced Contrast** / **Reference (BT.2100 PQ)** 톤 스타일; 디스플레이 HDR 자동화(**Fullscreen** / **During Capture** / **Manual**) |
| **업스케일링** | **Off (Source Resolution)** 또는 **MetalFX Spatial**(`2×`, `2560 × 1440`, 또는 `3840 × 2160`, 최대 4K) |
| **캡처 오디오** | 동반 HDMI 오디오 자동 매칭, 실시간 설정 전환 시 끊김·팝 노이즈 방지, 이벤트 기반 CoreAudio 출력 라우팅 및 기본 기기 자동 추적, 볼륨/음소거, 실시간 **Sync Offset**(`-40 ms` ~ `+150 ms`) |
| **실시간 상태 및 업데이트** | 메인 하단 상태 바(해상도, 입력→출력 FPS, p50 지연 시간, HDR10/EDR 상태, 오디오 싱크 편차), 선택적 전체 화면 HUD(`⌥ ⌘ S`), 자동 GitHub Release 업데이트 확인 |

---

## 키보드 단축키

| 단축키 | 동작 |
| :--- | :--- |
| `⌘ Return` | 세션 시작 / 중지 |
| `⌃ ⌘ F` | 전체 화면 진입 / 종료 |
| `⇧ ⌘ M` 또는 더블 클릭 | 창 내 미리보기 확장 / 작업 공간 복원(`Esc` 복원; 전체 화면 더블 클릭으로 종료) |
| `⌥ ⌘ I` | 인스펙터 사이드바 표시 / 숨기기 |
| `⌥ ⌘ C` | 좌우 분할 **원본 / 처리됨** 비교 전환 |
| `⌥ ⌘ M` | 캡처 오디오 음소거 / 음소거 해제 |
| `⌘ 0` | 실시간 전환: **Passthrough · Interpolation Off** |
| `⌘ 1` | 실시간 전환: **2× High Detail (1080p Engine)** |
| `⌘ 2` | 실시간 전환: **2× Low Latency (720p Engine)** |
| `⌥ ⌘ S` | 전체 화면 미니멀 FPS 및 지연 시간 HUD 표시 / 숨기기 |

---

## 아키텍처

PlayGlide는 엄격 동시성(Strict Concurrency)이 적용된 **Swift 6** Actor 파이프라인(`.userInteractive` QoS에서 실행되는 `PlayGlide.pipeline.session` 및 `PlayGlide.frame.processor`)과 커스텀 **Metal 3.1** 컴퓨트/렌더 셰이더를 중심으로 설계되었습니다.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/architecture-ko-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/architecture-ko-light.svg" />
    <img alt="PlayGlide 아키텍처 파이프라인" src="assets/architecture-ko-light.svg" width="100%" />
  </picture>
</p>

### 프로젝트 구조

```text
PlayGlide/
├── project.yml                         # XcodeGen 설정 파일 (Swift 6, macOS 26+, arm64)
├── PlayGlide.xcodeproj/                # 바로 열 수 있는 Xcode 프로젝트
├── config/
│   ├── Info.plist                      # 앱 번들 메타데이터 및 카메라/마이크 권한 안내
│   └── PlayGlide.entitlements          # App Sandbox, 카메라, 오디오 입력 및 업데이트 확인 권한
├── scripts/
│   └── build-preview.sh                # 독립 실행형 Swift + Metal CLI 프리뷰 빌드 스크립트
└── src/PlayGlide/
    ├── App/                            # 런처(단일 인스턴스 잠금), 메뉴 명령, WorkspaceModel
    ├── Capture/                        # AVFoundation UVC + CoreAudio 캡처, 개발 테스트 및 창 입력 소스
    ├── Domain/                         # SessionDraft, ContentCadence, PresentationLatency, 업데이트 확인, 다국어
    ├── Features/Workspace/             # SwiftUI 작업 공간, 하단 실시간 상태 바, SessionInspector
    ├── Pipeline/                       # PipelineSession 오케스트레이션 및 PerformanceHold 상태 유지
    ├── Presentation/                   # FrameMailbox, MetalPreviewSurface 및 CAMetalDisplayLink 루프
    ├── Processing/                     # VideoProcessingStage, HybridInterpolator, FlowInterpolator, SpatialUpscaler
    └── Shaders/                        # HybridShaders.metal, PreviewShaders.metal, FlowShaders.metal
```

---

## 소스에서 빌드

### 사전 요구 사항

- **macOS 26** 이상을 실행하는 **Apple Silicon Mac**
- **macOS 26 SDK**가 포함된 **Xcode 26** 이상(Xcode 27 / macOS 27 SDK 호환; Metal Toolchain 설치 시 `default.metallib` 자동 사전 컴파일, 미설치 시 번들된 `.metal` 셰이더로 자동 폴백)

### Xcode로 빌드

1. 저장소를 클론합니다:
   ```bash
   git clone https://github.com/eliosxie/PlayGlide.git
   cd PlayGlide
   ```
2. Xcode에서 [PlayGlide.xcodeproj](../PlayGlide.xcodeproj)를 엽니다.
3. **PlayGlide** 스킴을 선택하고 **`⌘ R`**을 눌러 빌드 및 실행합니다.

> [!NOTE]
> `PlayGlide.xcodeproj`는 [project.yml](../project.yml)로부터 생성됩니다(XcodeGen ≥ 2.46.0). 소스 파일을 추가하거나 경로를 변경한 경우 `xcodegen generate`를 실행해 Xcode 프로젝트를 갱신하세요.

### 명령줄에서 빌드

Xcode IDE를 열지 않고도 Swift 툴체인으로 로컬 `.app` 번들을 직접 컴파일할 수 있습니다:

```bash
# 표준 로컬 프리뷰 빌드 -> .build/preview/PlayGlide.app
./scripts/build-preview.sh

# 진단 도구가 포함된 개발 빌드 -> .build/development/PlayGlide.app
./scripts/build-preview.sh --development
```

`--development` 옵션을 전달하면 `PLAYGLIDE_DEVELOPMENT` 플래그가 정의되며, 실행 시 `PLAYGLIDE_DEV_UI=1`을 함께 지정하면 개발자용 도구가 표시됩니다:
- **내장 합성 테스트 패턴**(30-over-60, 29.97-over-59.94, 프레임 드롭, 동적 30↔60 전환, 장면 전환 — 캡처 카드 없이 테스트 가능)
- **4× 보간(30 → 120)** 및 처리 백엔드 직접 선택(**VideoToolbox Low Latency**, **VideoToolbox Native FRC**, **Vision Optical Flow**)
- **개발자 성능 진단** 시트

---

## 자주 묻는 질문

<details>
<summary><strong>macOS에서 PlayGlide를 열 수 없거나 확인되지 않은 개발자라고 표시됩니다</strong></summary>

현재 릴리스 빌드는 애드혹 서명을 사용하며 아직 Apple 공증을 받지 않았습니다. **시스템 설정 → 개인정보 보호 및 보안**을 열고 보안 섹션으로 스크롤하여 **확인 없이 열기**를 클릭하거나 [Apple 공식 안내](https://support.apple.com/ko-kr/102445)를 따르세요.

</details>

<details>
<summary><strong>콘솔을 연결했는데 검은 화면이 나오거나 "입력 대기 중"으로 멈춰 있습니다</strong></summary>

1. 콘솔의 HDMI 설정에서 **HDCP**가 꺼져 있는지 확인하세요 — PlayGlide는 암호화되지 않은 HDMI 신호만 캡처할 수 있습니다.
2. 캡처 카드가 충분한 대역폭의 USB 포트(USB 3.0 / 5 Gbps 이상 권장)에 연결되어 있는지 확인하고 **Refresh Devices and Formats**를 클릭해 보세요.
3. 콘솔이 방금 해상도나 SDR/HDR 모드를 변경했다면 HDMI 핸드셰이크가 완료될 때까지 잠시 기다려 주세요.

</details>

<details>
<summary><strong>HDR10 화면이 물 빠진 듯 흐릿하거나 하이라이트가 날아갑니다</strong></summary>

1. 원본 BT.2020 PQ 신호가 macOS로 그대로 전달되도록 캡처 카드 전용 유틸리티에서 **하드웨어 HDR→SDR 톤 매핑**을 비활성화하세요(Elgato 카드의 경우 **Elgato Capture Device Utility**에서 **HDR Tonemapping → 끄기**).
2. PlayGlide의 **Color Mode**에서 **HDR10**을 수동으로 선택하고(Elgato 4K X 같은 UVC `420v` 카드는 macOS에서 Rec.709로 보고되므로 **Auto**로는 HDR10이 자동 활성화되지 않습니다), Mac 디스플레이에서 HDR이 활성화되어 있는지 확인하세요(또는 **Display HDR**을 *Enable in Fullscreen*으로 유지).
3. **HDR Tone**에서 취향에 맞게 **Enhanced**와 **Reference** 사이를 전환해 보세요.

</details>

<details>
<summary><strong>오디오가 살짝 밀리거나 앞서 나오는 문제는 어떻게 조정하나요?</strong></summary>

인스펙터에서 **Audio** 스위치를 켜고 **Devices & Sync Offset**를 펼쳐 **Audio Output** 기기를 확인한 뒤 **Sync Offset** 슬라이더(`-40 ms` ~ `+150 ms`)를 조절하세요. 양수 값은 오디오를 지연시키고(지연이 큰 외부 모니터/TV에 유용), 음수 값은 오디오를 앞당깁니다. 변경 사항은 캡처를 재시작하지 않고 즉시 적용됩니다.

</details>

---

## 기여하기

버그 제보, 캡처 카드 호환성 정보 공유, Pull Request 모두 환영합니다!
- 버그를 제보할 때는 Mac 모델, macOS 버전, 캡처 카드 모델명, 입력 포맷을 함께 적어 [Issue](https://github.com/eliosxie/PlayGlide/issues)를 열어 주세요.
- PR을 올리기 전에 Swift 6 엄격 동시성 모드에서 정상적으로 빌드되는지 확인하고(PR 시 `.github/workflows/macos.yml` 자동 실행), `.swift-format` 및 `.editorconfig` 규칙을 준수해 주세요.

## 라이선스

PlayGlide는 **[GNU 일반 공중 사용 허가서 v3.0(GPL-3.0)](../LICENSE)**에 따라 배포되는 자유 소프트웨어입니다.
