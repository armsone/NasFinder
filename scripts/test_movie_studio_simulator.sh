#!/bin/bash
# Reuses an installed iPhone simulator. Only runs on an empty NasFinder install slot.
set -euo pipefail
cd "$(dirname "$0")/.."
udid="$(python3 - "${1:-}" "${NASFINDER_STUDIO_TEST_MODE:-editing}" <<'PYTHON'
from pathlib import Path
import json,plistlib,subprocess,sys

requested=sys.argv[1]
wide=sys.argv[2] in ('product-wide','home-wide','chrome-wide','duration-wide','duration-layout-wide','scene-default-wide')
if wide and not requested: sys.exit('넓은 화면 확인에는 기존 iPad 시뮬레이터를 명시해 주세요.')
family='iPad-' if wide else 'iPhone-'
devices=json.loads(subprocess.check_output(['xcrun','simctl','list','devices','available','-j']))['devices']
phones=[d for group in devices.values() for d in group if d.get('deviceTypeIdentifier','').startswith('com.apple.CoreSimulator.SimDeviceType.'+family)
        and d['state'] in ('Booted','Shutdown') and (not requested or d['udid']==requested)]
existing={'com.armsone.nasfinder','group.com.armsone.nasfinder','com.armsone.nasfinder.uitests.xctrunner'}
def empty_slot(phone):
    root=Path(phone['dataPath'])/'Containers'
    for group in ('Bundle/Application','Data/Application','Shared/AppGroup'):
        for info in (root/group).glob('*/.com.apple.mobile_container_manager.metadata.plist'):
            try: identifier=plistlib.loads(info.read_bytes()).get('MCMMetadataIdentifier','').lower()
            except (OSError,plistlib.InvalidFileException): return False
            if identifier in existing: return False
    return True
phones.sort(key=lambda d:(d['name']!='iPhone 17',d['state']!='Shutdown'))
match=next((d for d in phones if empty_slot(d)),None)
if match is None: sys.exit('기존 설치와 자료를 보존할 수 있는 빈 iPhone 시뮬레이터가 없습니다.')
print(match['udid'])
PYTHON
)"
if [[ "${NASFINDER_MOVIE_TEST_LOCK:-}" != "$udid" ]]; then
    export NASFINDER_MOVIE_TEST_LOCK="$udid"
    exec /usr/bin/lockf -t 0 -k "${TMPDIR:-/tmp}/nasfinder-movie-test-$udid.lock" "$PWD/scripts/test_movie_studio_simulator.sh" "$udid"
fi
run_dir="$(mktemp -d "${TMPDIR:-/tmp}/nasfinder-movie-studio.XXXXXX")"
derived="${NASFINDER_SIM_DERIVED_DATA:-$PWD/.build/movie-studio-sim}"
fixtures=NasFinderUITests/Fixtures
mode="${NASFINDER_STUDIO_TEST_MODE:-editing}"
case "$mode" in
    scene-default|scene-default-wide) methods=(testProjectAndSceneTimeFromFirstEditorScreen) ;;
    duration-layout-wide) methods=(testAccessibleMovieTimeEntryAndMediaChoice) ;;
    duration|duration-wide) methods=(testProposedMovieTimingAndHighlights) ;;
    editing) methods=(testAiShotCaptureToSavedMovie testMediaSelectionEditAndPlay) ;;
    capture-exit) methods=(testAiShotExitReturnsToMovieAndCandidatesStayInStudio) ;;
    chrome|chrome-wide) methods=(testHomeChromeAppearance) ;;
    home-modes|home-wide) methods=(testHomeModesBuildMoviesAndStartCamera) ;;
    product-flow) methods=(testFindFilePreviewAndSaveMovie) ;;
    product-wide) methods=(testWideHomeFinderAndMovie) ;;
    long-still) methods=(testOnePhotoPlaysForOneMinuteAfterReopening testOwnShortcutsOpenCaptureAndReturnToHome) ;;
    verified-still) methods=(testOnePhotoPlaysForOneMinuteAfterReopening) ;;
    deep-links) methods=(testOwnShortcutsOpenCaptureAndReturnToHome) ;;
    time-logo) methods=(testMovieTimeAndPersonalImageSurviveExportAndReopen) ;;
    project-tools) methods=(testOpenNamedProjectGroupAndApplyTextMark) ;;
    *) echo "검사 종류: editing, capture-exit, project-tools, time-logo, long-still, verified-still 또는 deep-links" >&2; exit 2 ;;
esac
selectors=()
for method in "${methods[@]}"; do selectors+=("-only-testing:NasFinderUITests/MovieStudioFlowTests/$method"); done
state="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; print(next(d["state"] for ds in json.load(sys.stdin)["devices"].values() for d in ds if d["udid"]==sys.argv[1]))' "$udid")"
started=0
owns_install=0
cleanup() {
    result=$?
    trap - EXIT
    if [[ "$owns_install" == 1 ]]; then
        xcrun simctl uninstall "$udid" com.armsone.nasfinder.uitests.xctrunner >/dev/null 2>&1 || true
        xcrun simctl uninstall "$udid" com.armsone.nasfinder >/dev/null 2>&1 || true
    fi
    if [[ "$owns_install" == 1 ]]; then
        for container in app data group.com.armsone.nasfinder; do
            remaining="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder "$container" 2>/dev/null || true)"
            if [[ -n "$remaining" && -e "$remaining" ]]; then
                echo "검사용 설치 자료가 남았습니다: $remaining" >&2
                result=1
            fi
        done
    fi
    if [[ "$started" == 1 ]]; then xcrun simctl shutdown "$udid" >/dev/null; fi
    echo "결과 폴더 $run_dir"
    exit "$result"
}
trap cleanup EXIT
if [[ "$state" == Shutdown ]]; then
    xcrun simctl boot "$udid"; started=1
fi
xcrun simctl bootstatus "$udid" -b >/dev/null
# CoreSimulator can keep a deleted app's path in LaunchServices until it is installed again.
registered="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder app 2>/dev/null || true)"
if [[ -n "$registered" && -e "$registered" ]]; then
    echo "시뮬레이터에 기존 NasFinder가 등록되어 있어 보존합니다: $udid" >&2
    exit 1
fi
args=(-project NasFinder.xcodeproj -scheme NasFinderUITests -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" -parallel-testing-enabled NO -maximum-parallel-testing-workers 1)
./scripts/xcodebuild_project.sh "${args[@]}" build-for-testing > "$run_dir/build.log" 2>&1 || { tail -40 "$run_dir/build.log"; exit 1; }
owns_install=1
xcrun simctl install "$udid" "$derived/Build/Products/Debug-iphonesimulator/NasFinder.app"
data="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder data)"
group="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder group.com.armsone.nasfinder)"
mkdir -p "$data/Documents" "$group/SharedInbox"
cp "$fixtures/NF2430-AiShot-control.mp4" "$data/Documents/"
cp "$fixtures/NF2430-photo.jpg" "$group/SharedInbox/000-NF2430-A.jpg"
cp "$fixtures/NF2430-AiShot-control.mp4" "$group/SharedInbox/000-NF2430-B.mp4"
if [[ "$mode" == time-logo ]]; then
    ffmpeg -v error -f lavfi -i color=c=magenta:s=128x64 -frames:v 1 "$group/SharedInbox/NF2450-logo.png"
fi
if [[ "$mode" == scene-default || "$mode" == scene-default-wide || "$mode" == duration || "$mode" == duration-wide || "$mode" == duration-layout-wide ]]; then
    python3 "$fixtures/movie_timing_project.py" seed "$data" "$run_dir"
fi
echo "iPhone 검사 $run_dir"
./scripts/xcodebuild_project.sh "${args[@]}" -resultBundlePath "$run_dir/Flow.xcresult" "${selectors[@]}" test-without-building > "$run_dir/ui.log" 2>&1 || { rg 'error:|failed|실패' "$run_dir/ui.log" | tail -12; exit 1; }
if [[ "$mode" == scene-default || "$mode" == scene-default-wide || "$mode" == duration || "$mode" == duration-wide || "$mode" == duration-layout-wide || "$mode" == chrome || "$mode" == chrome-wide || "$mode" == home-modes || "$mode" == home-wide || "$mode" == verified-still || "$mode" == capture-exit || "$mode" == product-flow || "$mode" == product-wide ]]; then
    xcrun xcresulttool get test-results summary --path "$run_dir/Flow.xcresult" | python3 -c '
import json, sys
result = json.load(sys.stdin)
if result["result"] != "Passed" or result["totalTestCount"] != 1 or result["passedTests"] != 1:
    sys.exit("선택한 UI 검사 한 건의 실제 통과 결과가 없습니다.")
'
    if [[ "$mode" == verified-still ]]; then mode=long-still; fi
fi
xcrun xcresulttool export attachments --filter '*.png' --path "$run_dir/Flow.xcresult" --output-path "$run_dir/screens" >/dev/null
if [[ "$mode" == duration ]]; then
    data="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder data)"
    group="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder group.com.armsone.nasfinder)"
    python3 "$fixtures/movie_timing_project.py" check "$data" "$run_dir" "$group"
    exit 0
fi
if [[ "$mode" == scene-default || "$mode" == scene-default-wide || "$mode" == duration-wide || "$mode" == duration-layout-wide || "$mode" == deep-links ]]; then exit 0; fi
if [[ "$mode" == product-wide || "$mode" == chrome || "$mode" == chrome-wide ]]; then exit 0; fi
if [[ "$mode" == capture-exit ]]; then
    data="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder data)"
    python3 - "$data" <<'PYTHON'
import json, sys
from pathlib import Path
projects = [json.loads(p.read_bytes()) for p in Path(sys.argv[1]).rglob('project.json')]
if len(projects) != 1 or len(projects[0]['sources']) != 2 or len(projects[0]['scenes']) != 2:
    sys.exit('후보 없는 초안 또는 중복·누락된 촬영 구간이 있습니다.')
print('빈 초안 0개, 같은 작품에 감지 후보 2개 · 장면 2개 보존')
PYTHON
    exit 0
fi
# Resolve the current containers after XCTest has installed its build. APFS may
# return decomposed Korean names; the manifest ties the display name to its file.
group="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder group.com.armsone.nasfinder)"
data="$(xcrun simctl get_app_container "$udid" com.armsone.nasfinder data)"
python3 - "$group/SharedInbox" "$data" "$run_dir" "$mode" <<'PYTHON'
from pathlib import Path
import hashlib,json,shutil,sys,unicodedata
inbox,data,out=map(Path,sys.argv[1:4])
mode=sys.argv[4]
records=json.loads((inbox/'.nasfinder-manifest.json').read_text())
files={}
for r in records:
    name=unicodedata.normalize('NFC',r['originalFilename'])
    if name.startswith('000-NF2430-') or not name.lower().endswith('.mp4'): continue
    f=(inbox/r['storedFilename']).resolve()
    if inbox.resolve() not in f.parents or not f.is_file(): raise SystemExit('폰하드 출력 경로 오류')
    files[hashlib.sha256(f.read_bytes()).digest()]=f
found=set()
for item in data.rglob('project.json'):
    project=json.loads(item.read_text())
    if not project.get('outputFile'): continue
    rendered=(item.parent/project['outputFile']).resolve()
    if item.parent.resolve() not in rendered.parents or not rendered.is_file(): continue
    digest=hashlib.sha256(rendered.read_bytes()).digest()
    if digest not in files: continue
    shot=any(s['name']=='AiShot 1.mov' for s in project['sources'])
    stem='AiShot' if shot else '편집'
    if mode in ('home-modes','home-wide'):
        import subprocess
        music=(project.get('music') or {}).get('name')
        requirements={None:('일상',2), '골프치러 가자':('골프',4), '여행의 설렘':('여행',1)}
        if music not in requirements: raise SystemExit('새 초안 음악 불일치')
        stem,seconds=requirements[music]
        scenes=[c for c in project.get('scenes',[]) if not c.get('excluded')]
        if len(scenes)!=1 or abs(scenes[0]['length']-seconds)>1e-4:
            raise SystemExit('실제 저장 장면 길이 불일치: '+stem)
        ending=project.get('outroCard') or {}
        if stem=='여행' and (not ending.get('isEnabled') or (ending.get('travelEnding') or {}).get('endingInfoCardTheme')!='treasureMap'):
            raise SystemExit('여행 엔딩 불일치')
        caption=scenes[0].get('caption') or {}
        if caption.get('column')!=2 or caption.get('row')!=1 or caption.get('fontName')!=('gowun_batang' if stem=='여행' else 'poppins'):
            raise SystemExit('자막 서체·위치 불일치: '+stem)
        if stem!='여행' and not caption.get('text'):
            raise SystemExit('날짜 자막 누락: '+stem)
        duration=float(subprocess.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_entries','stream=duration','-of','default=nw=1:nk=1',str(rendered)]))
        if abs(duration-(seconds+(ending.get('duration',0) if ending.get('isEnabled') else 0)))>1/30:
            raise SystemExit(f'{stem} 총 출력 시간 불일치: {duration}')
        print(f'{stem}: 장면 {seconds}초, 폰하드 MP4 {duration:.3f}초, 음악 {music or "없음"}')
    if mode in ('product-flow','product-wide'):
        if len(project['sources']) != 1 or not project['sources'][0]['isImage']: continue
        stem='영화저장'
    if mode=='long-still':
        import subprocess
        rows=project.get('scenes') or []
        if len(rows)!=1 or abs(rows[0]['length']-60)>1e-5 or len(project['sources'])!=1: continue
        info=json.loads(subprocess.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_entries','stream=duration,nb_frames','-of','json',str(rendered)]))['streams'][0]
        if abs(float(info['duration'])-60)>1/60 or int(info['nb_frames'])!=1800:
            raise SystemExit(f'60초 저장 영상 불일치 {info}')
        print('정지 사진 1장, 편집/다시열기 60초, H.264 ' + info['duration'] + '초, ' + info['nb_frames'] + '프레임')
        stem='한장60초'
    if mode=='time-logo':
        import base64,subprocess
        logo=(project.get('textMark') or {}).get('logo') or {}
        if not (logo.get('enabled') and logo.get('platform')=='custom' and logo.get('png')): continue
        if not base64.b64decode(logo['png']).startswith(b'\x89PNG'): raise SystemExit('로고 사본 오류')
        duration=float(subprocess.check_output(['ffprobe','-v','error','-show_entries','format=duration','-of','csv=p=0',str(rendered)]))
        if abs(duration-15.1)>0.075: raise SystemExit(f'표시 15.1초, 실제 {duration}초 불일치')
        raw=subprocess.check_output(['ffmpeg','-v','error','-ss','0.4','-i',str(rendered),'-vf','scale=320:180','-frames:v','1','-f','rawvideo','-pix_fmt','rgb24','-'])
        colored=sum(1 for y in range(134,180) for x in range(240,320)
                    if (lambda rgb:rgb[0]>170 and rgb[1]<90 and rgb[2]>140)(raw[(y*320+x)*3:(y*320+x)*3+3]))
        if colored < 15: raise SystemExit(f'오른쪽 아래 로고 색 일치 픽셀 {colored}개')
        print(f'출력 {duration:.3f}초, 오른쪽 아래 로고 {colored}픽셀, 편집본 {len(project["scenes"])}개 장면')
        stem='시간과로고'
    if mode=='project-tools':
        mark=project.get('textMark') or {}
        if not (mark.get('enabled') and mark.get('text')=='MY FILM' and mark.get('row')==0 and mark.get('column')==4): continue
        groups=json.loads(next(data.rglob('MovieProjectGroups.json')).read_text())
        if not any(g['name']=='Family' and project['id'] in g['projectIDs'] for g in groups):
            raise SystemExit('작품 모음의 편집본 참조가 일치하지 않습니다.')
        stem='작품표시문구'
    if shot:
        source=project['sources'][0]
        scene=next(s for s in project['scenes'] if s['sourceID']==source['id'])
        if not (scene['actionStart']<=source['peakTime']<=scene['actionEnd'] and scene['manual']&1):
            raise SystemExit('촬영 기준 시각과 보호 범위 불일치')
    target=out/(stem+'.mp4')
    shutil.copyfile(files[digest],target)
    if target.stat().st_size<=0: raise SystemExit('빈 영상')
    found.add(stem)
expected={'project-tools':{'작품표시문구'}, 'time-logo':{'시간과로고'}, 'long-still':{'한장60초'},
          'product-flow':{'영화저장'}, 'product-wide':{'영화저장'}, 'home-modes':{'일상','골프','여행'}, 'home-wide':{'일상','골프','여행'}}.get(mode, {'AiShot','편집'})
if found != expected: raise SystemExit(f'초안과 같은 폰하드 저장본이 필요합니다. 실제 확인 {sorted(found)}, 폰하드 MP4 {len(files)}개')
PYTHON
