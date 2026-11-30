#!/bin/bash

set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    echo "error: usage: $0 <device-identifier>" >&2
    exit 2
fi

device_identifier="$1"
test_only="${TEST_ONLY:-}"
full_tests="${FULL_TESTS:-0}"
repository_root="$(git rev-parse --show-toplevel)"
cd "$repository_root"

"$repository_root/scripts/repository_guard.sh" install

verified_sha="$(git rev-parse HEAD)"
short_sha="$(git rev-parse --short=12 HEAD)"
source_state_file="$(mktemp)"
trap 'rm -f "$source_state_file"' EXIT
git status --porcelain=v1 --untracked-files=all > "$source_state_file"
derived_data="${NASFINDER_VERIFIED_DERIVED_DATA:-/tmp/NasFinder-verified-$short_sha}"
if [[ "$derived_data" != /* || "$derived_data" == "/" || "$derived_data" == "/tmp" ]]; then
    echo "error: NASFINDER_VERIFIED_DERIVED_DATA는 루트가 아닌 절대 경로여야 합니다: $derived_data" >&2
    exit 2
fi
project="NasFinder.xcodeproj"
scheme="NasFinder"
bundle_identifier="com.armsone.nasfinder"

skip_tests="${SKIP_TESTS:-0}"
movie_test_simulator="${NASFINDER_LOCKED_MOVIE_TEST_SIMULATOR:-}"
if [[ -n "$movie_test_simulator" ]]; then
    if [[ "$skip_tests" != 0 || "$full_tests" != 0 || "$device_identifier" == mac ]]; then
        echo "error: 잠긴 iPhone의 설치 전 검사에는 지원하는 UI 검사 한 건을 지정해 주세요." >&2
        exit 2
    fi
    case "$test_only" in
        NasFinderUITests/MovieStudioFlowTests/testOnePhotoPlaysForOneMinuteAfterReopening) movie_test_mode=verified-still ;;
        NasFinderUITests/MovieStudioFlowTests/testAiShotExitReturnsToMovieAndCandidatesStayInStudio) movie_test_mode=capture-exit ;;
        NasFinderUITests/MovieStudioFlowTests/testFindFilePreviewAndSaveMovie) movie_test_mode=product-flow ;;
        NasFinderUITests/MovieStudioFlowTests/testHomeModesBuildMoviesAndStartCamera) movie_test_mode=home-modes ;;
        NasFinderUITests/MovieStudioFlowTests/testProjectAndSceneTimeFromFirstEditorScreen) movie_test_mode=scene-default ;;
        NasFinderUITests/MovieStudioFlowTests/testProposedMovieTimingAndHighlights) movie_test_mode=duration ;;
        NasFinderUITests/MovieStudioFlowTests/testHomeChromeAppearance) movie_test_mode=chrome ;;
        *) echo "error: 이 테스트는 잠긴 iPhone의 시뮬레이터 검사 대상으로 등록되지 않았습니다." >&2; exit 2 ;;
    esac
fi
if [[ "$skip_tests" != "0" && "$skip_tests" != "1" ]]; then
    echo "error: SKIP_TESTS는 0 또는 1이어야 합니다." >&2
    exit 2
fi
if [[ "$skip_tests" == "1" && ( -n "$test_only" || "$full_tests" == "1" ) ]]; then
    echo "error: SKIP_TESTS=1은 TEST_ONLY 또는 FULL_TESTS=1과 함께 사용할 수 없습니다." >&2
    exit 2
fi

device_configuration="${NASFINDER_DEVICE_CONFIGURATION:-Debug}"
if [[ "$device_configuration" != "Debug" && "$device_configuration" != "Release" ]]; then
    echo "error: NASFINDER_DEVICE_CONFIGURATION은 Debug 또는 Release여야 합니다: $device_configuration" >&2
    exit 2
fi

if [[ "$device_identifier" == "mac" ]]; then
    if [[ "$skip_tests" != "1" ]]; then
        echo "error: Mac 설치는 SKIP_TESTS=1을 명시해야 합니다(테스트 모드는 지원하지 않습니다)." >&2
        exit 2
    fi
    mac_derived_data="${NASFINDER_MAC_DERIVED_DATA:-$repository_root/.build/verified-mac}"
    mac_target="/Applications/NasFinder.app"
    mac_app="$mac_derived_data/Build/Products/Debug-maccatalyst/NasFinder.app"
    mac_prebuilt_app="${NASFINDER_MAC_PREBUILT_APP:-}"
    if [[ -n "$mac_prebuilt_app" ]]; then
        if [[ "$mac_prebuilt_app" != /* || "$mac_prebuilt_app" != *.app || ! -d "$mac_prebuilt_app" ]]; then
            echo "error: NASFINDER_MAC_PREBUILT_APP은 존재하는 .app 디렉터리의 절대 경로여야 합니다: $mac_prebuilt_app" >&2
            exit 2
        fi
        mac_app="$mac_prebuilt_app"
    fi
    mac_work=""
    trap 'rm -f "$source_state_file"; if [[ -n "$mac_work" && "$mac_work" == /* && -d "$mac_work" ]]; then rm -rf "$mac_work"; fi' EXIT

    mac_source_guard() {
        [[ "$(git rev-parse HEAD)" == "$verified_sha" ]] || {
            echo "error: HEAD가 변경됐습니다($1)." >&2
            return 1
        }
        cmp -s "$source_state_file" <(git status --porcelain=v1 --untracked-files=all) || {
            echo "error: 소스 상태가 변경됐습니다($1)." >&2
            return 1
        }
    }
    mac_plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }
    mac_verify_bundle() {
        local bundle="$1" label="$2" id version build appex
        [[ -d "$bundle" && -f "$bundle/Contents/Info.plist" && -d "$bundle/Contents/Resources" \
            && -f "$bundle/Contents/Resources/Assets.car" ]] || {
            echo "error: $label 앱 번들 구성이 올바르지 않습니다: $bundle" >&2
            return 1
        }
        /usr/bin/codesign --verify --deep --strict "$bundle" || {
            echo "error: $label 코드 서명 검증 실패" >&2
            return 1
        }
        id="$(mac_plist "$bundle" CFBundleIdentifier)"
        version="$(mac_plist "$bundle" CFBundleShortVersionString)"
        build="$(mac_plist "$bundle" CFBundleVersion)"
        [[ "$id" == "$bundle_identifier" ]] || {
            echo "error: $label 잘못된 bundle identifier: $id" >&2
            return 1
        }
        if [[ -n "${NASFINDER_EXPECTED_VERSION:-}" && "$version" != "$NASFINDER_EXPECTED_VERSION" ]]; then
            echo "error: $label 버전 불일치: $version != $NASFINDER_EXPECTED_VERSION" >&2
            return 1
        fi
        if [[ -n "${NASFINDER_EXPECTED_BUILD:-}" && "$build" != "$NASFINDER_EXPECTED_BUILD" ]]; then
            echo "error: $label 빌드 불일치: $build != $NASFINDER_EXPECTED_BUILD" >&2
            return 1
        fi
        for appex in "$bundle"/Contents/PlugIns/*.appex; do
            [[ -d "$appex" ]] || continue
            [[ "$(mac_plist "$appex" CFBundleShortVersionString)" == "$version" \
                && "$(mac_plist "$appex" CFBundleVersion)" == "$build" ]] || {
                echo "error: $label 확장 버전이 앱과 다릅니다: $appex" >&2
                return 1
            }
        done
        mac_verified_version="$version"
        mac_verified_build="$build"
    }

    if [[ -n "$mac_prebuilt_app" ]]; then
        echo "[1/5] Tests skipped by user (SKIP_TESTS=1); using prebuilt app $mac_app (build skipped)"
    else
        echo "[1/5] Tests skipped by user (SKIP_TESTS=1); building the Mac Catalyst app"
        "$repository_root/scripts/xcodebuild_project.sh" \
            -project "$project" \
            -scheme "$scheme" \
            -destination "platform=macOS,variant=Mac Catalyst,arch=arm64" \
            -derivedDataPath "$mac_derived_data" \
            build
    fi

    echo "[2/5] Verifying the built app before touching the installed one"
    mac_source_guard "빌드 후"
    mac_verify_bundle "$mac_app" "빌드된"
    built_version="$mac_verified_version"
    built_build="$mac_verified_build"

    mac_work="$(mktemp -d "${TMPDIR:-/tmp}/nasfinder-mac-install.XXXXXX")"
    [[ "$mac_work" == /* ]] || { echo "error: 작업 경로가 절대 경로가 아닙니다." >&2; exit 1; }
    mac_stage="$mac_work/stage-NasFinder"
    mac_backup="$mac_work/backup-NasFinder"
    /usr/bin/ditto "$mac_app" "$mac_stage"
    mac_verify_bundle "$mac_stage" "스테이징된"

    echo "[3/5] Checking that NasFinder is not running"
    if pgrep -x NasFinder > /dev/null; then
        echo "error: NasFinder가 실행 중입니다. 종료한 뒤 다시 실행하세요(프로세스를 강제 종료하지 않습니다)." >&2
        exit 1
    fi

    echo "[4/5] Replacing $mac_target (backup: $mac_backup)"
    mac_source_guard "설치 직전"
    had_previous=0
    if [[ -e "$mac_target" ]]; then
        had_previous=1
        mv "$mac_target" "$mac_backup"
    fi
    mac_rollback() {
        echo "error: 설치 실패, 이전 앱으로 되돌립니다." >&2
        rm -rf "$mac_target"
        if [[ "$had_previous" == "1" && -e "$mac_backup" ]]; then
            mv "$mac_backup" "$mac_target"
        fi
    }
    /usr/bin/ditto "$mac_stage" "$mac_target" || { mac_rollback; exit 1; }
    mac_verify_bundle "$mac_target" "설치된" || { mac_rollback; exit 1; }
    [[ "$mac_verified_version" == "$built_version" && "$mac_verified_build" == "$built_build" ]] || {
        mac_rollback
        echo "error: 설치된 버전이 빌드와 다릅니다." >&2
        exit 1
    }
    mac_source_guard "설치 직후" || { mac_rollback; exit 1; }

    echo "[5/5] Launching the installed app"
    open "$mac_target" || { mac_rollback; exit 1; }

    echo "Verified install complete"
    echo "commit: $verified_sha"
    echo "device: mac"
    echo "version: $built_version ($built_build)"
    echo "backup: $mac_backup"
    # 백업은 롤백 근거로 남기고 스테이징 사본만 지운다.
    rm -rf "$mac_stage"
    mac_work=""
    exit 0
fi

require_locked_iphone() {
    xcrun devicectl device info lockState --device "$device_identifier" --timeout 8 --quiet \
        --json-output /dev/stdout | python3 -c '
import json, sys
state = json.load(sys.stdin)["result"]
if state["passcodeRequired"] is not True or state["unlockedSinceBoot"] is not True:
    sys.exit("error: 실물 iPhone이 현재 사용 중일 수 있어 이 경로에서는 설치를 진행하지 않습니다.")
'
}

require_idle_iphone() {
    local idle_status=0
    python3 - "$device_identifier" "$movie_test_mode" <<'PYTHON' || idle_status=$?
import json, os, subprocess, sys
device = sys.argv[1]
def info(name):
    data = subprocess.check_output(["xcrun", "devicectl", "device", "info", name, "--device", device,
                                    "--timeout", "8", "--quiet", "--json-output", "/dev/stdout"])
    return json.loads(data)["result"]
state = info("lockState")
if state["unlockedSinceBoot"] is not True:
    sys.exit("재시동 후 아직 열리지 않은 기기입니다.")
if state["passcodeRequired"] is True:
    if os.environ.get("NASFINDER_PRESERVE_OPEN_TIME_ENTRY") == "1" and any(p.get("executable", "").endswith("/NasFinder.app/NasFinder") for p in info("processes")["runningProcesses"]):
        sys.exit("기기가 잠겨 있어 기존 편집 화면의 저장 여부를 확인할 수 없습니다. 설치를 보류합니다.")
    print("설치 안전 확인: 기기가 잠겨 기존 촬영 화면이 배경에 있습니다.")
elif not any(p.get("executable","").endswith("/NasFinder.app/NasFinder") for p in info("processes")["runningProcesses"]):
    print("설치 안전 확인: 기기가 열려 있고 기존 NasFinder가 종료되어 있습니다.")
else:
    sys.exit(9)
PYTHON
    [[ "$idle_status" == 0 ]] && return 0
    if [[ "$idle_status" != 9 || "${NASFINDER_CONFIRM_IDLE_HOME:-0}" != 1 || ( "$movie_test_mode" != chrome && "$movie_test_mode" != duration && "$movie_test_mode" != scene-default ) ]]; then
        echo "기기 유휴 상태를 확인할 수 없어 교체를 보류합니다." >&2
        return 1
    fi

    # An existing PID may just be the idle home. Check the installed app via
    # the existing signed UI runner, without deploying the new app or fixtures.
    local check
    check="$(mktemp -d "${TMPDIR:-/tmp}/nasfinder-installed-idle.XXXXXX")"
    python3 - "$derived_data-device/Build/Products" "$check/Installed.xctestrun" <<'PYTHON'
import plistlib, sys
from pathlib import Path
plans = list(Path(sys.argv[1]).glob("NasFinderUITests_iphoneos*.xctestrun"))
if len(plans) != 1:
    sys.exit("설치된 앱 확인용 실물 테스트 빌드를 찾지 못했습니다.")
plan = plistlib.loads(plans[0].read_bytes())
target = plan["NasFinderUITests"]
if target["TestHostBundleIdentifier"] != "com.armsone.nasfinder.uitests.xctrunner":
    sys.exit("기존 iPhone 검사 실행기의 식별자가 다릅니다.")
for key in ["TestHostPath", "TestBundlePath", "UITargetAppPath", "DependentProductPaths"]:
    target.pop(key, None)
target.update(UseDestinationArtifacts=True, UITargetAppBundleIdentifier="com.armsone.nasfinder",
              TestBundleDestinationRelativePath="__TESTHOST__/PlugIns/NasFinderUITests.xctest",
              SystemAttachmentLifetime="keepNever", UserAttachmentLifetime="keepNever",
              PreferredScreenCaptureFormat="screenshots")
target["EnvironmentVariables"]["NASFINDER_INSTALLED_DEVICE_CHECK"] = "1"
Path(sys.argv[2]).write_bytes(plistlib.dumps(plan))
PYTHON
    local check_method=testPrepareIdleInstalledAppForUpdate
    if [[ "${NASFINDER_PRESERVE_OPEN_TIME_ENTRY:-0}" == 1 ]]; then check_method=testPrepareVisibleIdleHomeForUpdate; fi
    "$repository_root/scripts/xcodebuild_project.sh" -quiet -xctestrun "$check/Installed.xctestrun" \
        -destination "platform=iOS,id=$device_identifier" -parallel-testing-enabled NO \
        -collect-test-diagnostics never -resultBundlePath "$check/Idle.xcresult" \
        "-only-testing:NasFinderUITests/MovieStudioFlowTests/$check_method" test-without-building || return 1
    xcrun xcresulttool get test-results summary --path "$check/Idle.xcresult" | python3 -c '
import json, sys
result = json.load(sys.stdin)
if (result["result"], result["passedTests"], result["totalTestCount"]) != ("Passed", 1, 1):
    sys.exit("기존 앱의 종료 또는 유휴 상태가 확인되지 않아 교체를 보류합니다.")
'
    echo "설치 안전 확인: 기존 앱 실물 화면 검사 통과 · $check/Idle.xcresult"
}

if [[ -n "$movie_test_simulator" ]]; then
    # Require a connected physical iPhone in the stated lock condition. The
    # fixture runner separately verifies the named simulator and its empty slot.
    xcrun devicectl device info details --device "$device_identifier" --timeout 8 --quiet \
        --json-output /dev/stdout | python3 -c '
import json, sys
hardware = json.load(sys.stdin)["result"]["hardwareProperties"]
if (hardware["reality"], hardware["deviceType"], hardware["udid"]) != ("physical", "iPhone", sys.argv[1]):
    sys.exit("error: 설치할 실물 iPhone의 UDID를 지정해 주세요.")
' "$device_identifier"
    if [[ "$movie_test_mode" == product-flow || "$movie_test_mode" == home-modes || "$movie_test_mode" == chrome || "$movie_test_mode" == duration || "$movie_test_mode" == scene-default ]]; then require_idle_iphone; else require_locked_iphone; fi
    echo "[1/5] 검사할 iPhone 시뮬레이터 $movie_test_simulator · 검사 $test_only"
    echo "      서명 빌드·설치·실행 대상 실물 iPhone $device_identifier"
    NASFINDER_MOVIE_TEST_LOCK= NASFINDER_STUDIO_TEST_MODE="$movie_test_mode" \
        "$repository_root/scripts/test_movie_studio_simulator.sh" "$movie_test_simulator"
elif [[ "$skip_tests" == "1" ]]; then
    echo "[1/5] Tests skipped by user (SKIP_TESTS=1)"
else
    test_arguments=()
    if [[ "$full_tests" == "1" ]]; then
        echo "[1/5] Running the complete test suite on device $device_identifier at $verified_sha"
    elif [[ -n "$test_only" ]]; then
        IFS=',' read -r -a test_selectors <<< "$test_only"
        for selector in "${test_selectors[@]}"; do
            [[ -n "$selector" ]] || continue
            test_arguments+=("-only-testing:$selector")
        done
        [[ ${#test_arguments[@]} -gt 0 ]] || {
            echo "error: TEST_ONLY에 하나 이상의 테스트 선택자를 지정해 주세요." >&2
            exit 2
        }
        echo "[1/5] Running related device tests: $test_only"
    else
        echo "error: 관련 테스트는 TEST_ONLY=<target/test>로, 전체 테스트는 FULL_TESTS=1로 지정해 주세요." >&2
        exit 2
    fi

    test_command=(
        "$repository_root/scripts/xcodebuild_project.sh"
        -project "$project"
        -scheme "$scheme"
        -destination "id=$device_identifier"
        -derivedDataPath "$derived_data-device-tests"
        -allowProvisioningUpdates
        test
    )
    if [[ ${#test_arguments[@]} -gt 0 ]]; then
        test_command+=("${test_arguments[@]}")
    fi
    "${test_command[@]}"

    # Device test products include the full VLCKit framework and can consume
    # several gigabytes. They are no longer needed once the selected tests pass;
    # release them before producing the separately signed install build.
    rm -rf "$derived_data-device-tests"
fi

[[ "$(git rev-parse HEAD)" == "$verified_sha" ]] || {
    echo "error: 테스트 중 HEAD가 변경됐습니다." >&2
    exit 1
}
cmp -s "$source_state_file" <(git status --porcelain=v1 --untracked-files=all) || {
    echo "error: 테스트 중 소스 상태가 변경됐습니다." >&2
    exit 1
}

echo "[2/5] Building the signed device app ($device_configuration)"
"$repository_root/scripts/xcodebuild_project.sh" \
    -project "$project" \
    -scheme "$scheme" \
    -configuration "$device_configuration" \
    -destination "id=$device_identifier" \
    -derivedDataPath "$derived_data-device" \
    -allowProvisioningUpdates \
    build

app_path="$derived_data-device/Build/Products/$device_configuration-iphoneos/NasFinder.app"
info_plist="$app_path/Info.plist"
assets_car="$app_path/Assets.car"

[[ -d "$app_path" && -f "$info_plist" && -f "$assets_car" ]] || {
    echo "error: 완성된 앱 번들을 찾을 수 없습니다: $app_path" >&2
    exit 1
}

echo "[3/5] Verifying bundle identity and app icons"
actual_bundle_identifier="$(
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info_plist"
)"
primary_icon="$(
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' \
        "$info_plist"
)"
alternate_icon="$(
    /usr/libexec/PlistBuddy -c \
        'Print :CFBundleIcons:CFBundleAlternateIcons:AppIconAlternate:CFBundleIconName' \
        "$info_plist"
)"
vibe_coder_icon="$(
    /usr/libexec/PlistBuddy -c \
        'Print :CFBundleIcons:CFBundleAlternateIcons:AppIconVibeCoder:CFBundleIconName' \
        "$info_plist"
)"
cyber_vault_icon="$(
    /usr/libexec/PlistBuddy -c \
        'Print :CFBundleIcons:CFBundleAlternateIcons:AppIconCyberVault:CFBundleIconName' \
        "$info_plist"
)"
network_nas_icon="$(
    /usr/libexec/PlistBuddy -c \
        'Print :CFBundleIcons:CFBundleAlternateIcons:AppIconNetworkNAS:CFBundleIconName' \
        "$info_plist"
)"
enamel_icon="$(
    /usr/libexec/PlistBuddy -c \
        'Print :CFBundleIcons:CFBundleAlternateIcons:AppIconEnamel:CFBundleIconName' \
        "$info_plist"
)"

[[ "$actual_bundle_identifier" == "$bundle_identifier" ]] || {
    echo "error: 잘못된 bundle identifier: $actual_bundle_identifier" >&2
    exit 1
}
[[ "$primary_icon" == "AppIcon" \
    && "$alternate_icon" == "AppIconAlternate" \
    && "$vibe_coder_icon" == "AppIconVibeCoder" \
    && "$cyber_vault_icon" == "AppIconCyberVault" \
    && "$network_nas_icon" == "AppIconNetworkNAS" \
    && "$enamel_icon" == "AppIconEnamel" ]] || {
    echo "error: 기본 또는 보조 앱 아이콘 등록이 빠졌습니다." >&2
    exit 1
}
asset_info="$(xcrun assetutil --info "$assets_car")"
grep -q '"Name" : "AppIcon"' <<< "$asset_info"
grep -q '"Name" : "AppIconAlternate"' <<< "$asset_info"
grep -q '"Name" : "AppIconVibeCoder"' <<< "$asset_info"
grep -q '"Name" : "AppIconCyberVault"' <<< "$asset_info"
grep -q '"Name" : "AppIconNetworkNAS"' <<< "$asset_info"
grep -q '"Name" : "AppIconEnamel"' <<< "$asset_info"

[[ "$(git rev-parse HEAD)" == "$verified_sha" ]] || {
    echo "error: 빌드 중 HEAD가 변경됐습니다." >&2
    exit 1
}

echo "[4/5] Installing verified commit $verified_sha ($device_configuration)"
codesign --verify --deep --strict "$app_path"
if [[ "${movie_test_mode:-}" == capture-exit ]]; then require_locked_iphone; fi
if [[ "${movie_test_mode:-}" == product-flow || "${movie_test_mode:-}" == home-modes || "${movie_test_mode:-}" == chrome || "${movie_test_mode:-}" == duration || "${movie_test_mode:-}" == scene-default ]]; then require_idle_iphone; fi
xcrun devicectl device install app \
    --device "$device_identifier" \
    "$app_path"

echo "[5/5] Launching the installed app"
if [[ "${movie_test_mode:-}" == capture-exit || "${movie_test_mode:-}" == product-flow || "${movie_test_mode:-}" == home-modes || "${movie_test_mode:-}" == chrome || "${movie_test_mode:-}" == duration || "${movie_test_mode:-}" == scene-default ]]; then
    # Installation already replaces the old executable. If the user has opened
    # the new app in the meantime, leave that process and its capture intact.
    xcrun devicectl device process launch --device "$device_identifier" "$bundle_identifier"
else
    xcrun devicectl device process launch \
        --terminate-existing \
        --device "$device_identifier" \
        "$bundle_identifier"
fi

echo "Verified install complete"
echo "commit: $verified_sha"
echo "device: $device_identifier"
echo "configuration: $device_configuration"
