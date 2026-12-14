# QEMU ARM Toolkit for Windows

Windows에서 ARM32 바이너리를 QEMU로 실행하기 위한 PowerShell 기반 도구킷.

ARM Set-Top Box (STB), 임베디드 시스템, IoT 디바이스의 바이너리를 PC에서 에뮬레이션할 때 사용합니다.

## 주요 기능

- **QEMU 오케스트레이션** — QEMU aarch64 virt 인스턴스 관리 (부팅/빌드/분석)
- **Initrd 빌더** — WSL 없이 PowerShell로 CPIO newc initrd 생성
- **ARM32 크로스 컴파일** — QEMU 내 armhf Alpine chroot에서 .so/.ko 빌드
- **LD_PRELOAD 스텁 프레임워크** — 디바이스 가로채기 + API 스텁 템플릿
- **커널 모듈 템플릿** — 가짜 캐릭터 디바이스 (open/ioctl/mmap) 모듈
- **바이너리 분석** — QEMU 내 armhf binutils로 디스어셈블리/심볼 분석
- **JSON 설정** — 프로젝트별 설정 파일로 반복 가능한 부팅 환경

## 요구사항

- Windows 10/11
- [QEMU for Windows](https://www.qemu.org/download/#windows) (qemu-system-aarch64)
- PowerShell 5.1+ (기본 포함)
- 인터넷 연결 (Alpine Linux 다운로드, 최초 1회)

WSL, Python, Linux 도구 불필요.

## 빠른 시작

```powershell
# 1. 환경 설정 (Alpine 커널/initramfs 다운로드)
.\tools\Setup-Environment.ps1

# 2. 스텁 라이브러리 컴파일 (ARM32 .so)
.\tools\Build-StubLibrary.ps1 `
    -SourceFile .\src\stubs\template\stub_template.c `
    -OutputFile .\build\libstub.so

# 3. 바이너리 분석
.\tools\Invoke-Analysis.ps1 `
    -ConfigFile .\examples\minimal\config.json `
    -ListSymbols

# 4. ARM 바이너리 부팅
.\tools\Start-ArmBoot.ps1 `
    -ConfigFile .\examples\minimal\config.json `
    -Display sdl
```

## 프로젝트 구조

```
qemu-arm-toolkit/
├── src/
│   ├── core/                    # 핵심 PowerShell 모듈
│   │   ├── QemuManager.psm1    # QEMU 프로세스 관리
│   │   ├── CpioBuilder.psm1    # CPIO newc initrd 빌더
│   │   ├── InitScriptBuilder.psm1  # init 스크립트 생성
│   │   └── AlpineBootstrap.psm1    # Alpine 다운로드/캐시
│   ├── stubs/
│   │   ├── template/            # 범용 스텁 템플릿
│   │   │   ├── stub_template.c  # LD_PRELOAD 스텁 C 템플릿
│   │   │   └── fake_device.c    # 가짜 디바이스 커널 모듈 템플릿
│   └── initrd/                  # init 스크립트 추가 템플릿
├── tools/                       # 사용자 실행 스크립트
│   ├── Setup-Environment.ps1    # 환경 초기 설정
│   ├── Build-StubLibrary.ps1    # ARM32 .so 크로스 컴파일
│   ├── Start-ArmBoot.ps1        # ARM 바이너리 부팅
│   └── Invoke-Analysis.ps1      # 바이너리 분석
├── boot/                        # 다운로드된 부팅 파일 (캐시)
├── examples/
│   └── minimal/                 # 최소 구성 예제
│       └── config.json
└── README.md
```

## 설정 파일 (config.json)

각 프로젝트는 JSON 설정 파일로 정의합니다:

```json
{
    "name": "My ARM Project",
    "requireAdmin": false,
    "memory": "1024",
    "drives": [
        { "file": "disk.img", "format": "raw", "interface": "virtio", "snapshot": true }
    ],
    "modules": ["virtio", "virtio_ring", "virtio_pci", "virtio_blk"],
    "partitions": [
        { "device": "/dev/vda1", "mountPoint": "/mnt/target", "fsType": "ext4" }
    ],
    "binaryPath": "/mnt/target/my_binary",
    "stubLibrary": {
        "sourcePath": "libstub.so",
        "targetPath": "/lib/libstub.so"
    },
    "kernelModule": {
        "sourcePath": "fake_device.ko",
        "targetPath": "/lib/modules/fake_device.ko"
    },
    "deviceNodes": [
        { "path": "/dev/mydevice", "major": 30, "minor": 0 }
    ],
    "binaryPatches": [
        { "offset": "1234", "bytes": [0, 32, 112, 71] }
    ]
}
```

### 주요 설정 항목

| 항목 | 설명 |
|------|------|
| `drives` | QEMU에 연결할 디스크 (이미지 파일 또는 물리 디스크) |
| `modules` | 부팅 시 로드할 커널 모듈 |
| `partitions` | 마운트할 파티션 목록 |
| `binaryPath` | 실행할 ARM 바이너리 경로 (마운트된 파일시스템 내) |
| `stubLibrary` | LD_PRELOAD로 주입할 .so 파일 |
| `kernelModule` | insmod할 커널 모듈 (.ko) |
| `deviceNodes` | 생성할 /dev 노드 |
| `binaryPatches` | 실행 전 적용할 바이너리 패치 (파일 오프셋 + 바이트) |
| `snapshot` | true면 디스크 변경사항이 저장되지 않음 (안전 모드) |

## 작동 원리

```
┌─────────────────────────────────────────┐
│  Windows Host                           │
│  PowerShell tools → QEMU 관리           │
│                                         │
│  ┌─────────────────────────────────┐    │
│  │ QEMU (aarch64 virt, cortex-a57) │    │
│  │                                 │    │
│  │ Alpine Linux kernel (aarch64)   │    │
│  │ ├─ Kernel modules (.ko)         │    │
│  │ ├─ Fake device driver           │    │
│  │ │                               │    │
│  │ │ ARM32 binary (compat mode)    │    │
│  │ │ + LD_PRELOAD=libstub.so       │    │
│  │ │   (API stubs + interceptors)  │    │
│  │ │                               │    │
│  │ Target disk (snapshot=on)       │    │
│  └─────────────────────────────────┘    │
│  SDL 창 or Serial 출력                  │
└─────────────────────────────────────────┘
```

1. **커널**: Alpine Linux aarch64 커널이 QEMU virt 머신에서 부팅
2. **ARM32 호환**: aarch64 커널의 ARM32 compat 모드로 32비트 바이너리 실행
3. **LD_PRELOAD**: 스텁 라이브러리가 타겟 바이너리의 함수 호출을 가로챔
4. **커널 모듈**: 가짜 디바이스 드라이버가 하드웨어 의존성 대체
5. **스냅샷**: 원본 디스크를 수정하지 않고 안전하게 실행

## 스텁 라이브러리 작성법

`src/stubs/template/stub_template.c`를 복사하여 수정:

1. `TARGET_DEVICE` — 가로챌 디바이스 경로 설정
2. `ioctl()` — 디바이스별 ioctl 핸들링 추가
3. 타겟 바이너리가 호출하는 API 함수들의 스텁 추가
4. `fault_handler` 커스터마이즈 (필요시)

## 커널 모듈 작성법

`src/stubs/template/fake_device.c`를 복사하여 수정:

1. `DEVICE_MAJOR/MINOR` — 타겟 디바이스의 major/minor 번호
2. `DEVICE_NAME` — 디바이스 이름
3. `dev_ioctl_common()` — 디바이스별 ioctl 응답
4. `MMAP_POOL_SIZE/MMAP_FILL_BYTE` — mmap 메모리 풀 설정

## 라이선스

MIT License
