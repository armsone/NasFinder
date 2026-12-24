"""Build or check the owned 155-scene timing fixture in an empty QA simulator."""
import json
import math
import shutil
import subprocess
import sys
from pathlib import Path

command, container, output, *group = sys.argv[1:]
project_id = "01000000-0000-4000-8000-000000000247"
project = Path(container) / "Library/Application Support/NasFinderProjects" / project_id
record = project / "project.json"
fixture = Path(__file__).resolve().parent

if command == "seed":
    media = project / "media"
    media.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(fixture / "NF2430-photo.jpg", media / "still.jpg")
    shutil.copyfile(fixture / "NF2430-AiShot-control.mp4", media / "swing.mp4")
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=260:duration=30",
                    "-c:a", "aac", str(media / "music.m4a")], check=True)
    shutil.copyfile(media / "music.m4a", media / "voice.m4a")
    sources = []
    for i, name in enumerate(["still.jpg", "swing.mp4"]):
        sources.append(dict(id=i, name=name, file="media/" + name, isImage=i == 0, duration=5,
                            imageDurationRatio=0.6, imageDurationPolicyVersion=2, waveform=[0.1, 0.8, 0.1],
                            peakTime=1, peakTimes=[1], highlightSource="audio", audioAvailability="available",
                            highlightAnalyzed=True, verifiedPeakTimes=[1], transientTimes=[1]))
    scenes = [dict(id=i, sourceID=0, start=0, length=(1647.3 - 7) / 153, manual=0, automationProtected=False) for i in range(155)]
    scenes[0].update(sourceID=1, length=3, actionStart=0.5, actionEnd=2.5, automationProtected=True, volume=0.5)
    scenes[1].update(length=4, manual=9, caption={"text": "기록한 장면", "fontSize": 34})
    scenes.append(dict(id=155, sourceID=0, start=0, length=2, excluded=True, manual=32))
    music = dict(recordID="02000000-0000-4000-8000-000000000247", name="합성 음원", file="media/music.m4a",
                 duration=30, policy="fitMusic", fitCount=2, autoDuck=True)
    voice = dict(stableID="03000000-0000-4000-8000-000000000247", relativeFile="media/voice.m4a",
                 outputStart=6, sourceIn=0, sourceOut=2, volume=0.75)
    data = dict(schema=1, id=project_id, customTitle="시간 확인용 155장면", generalMovie=True, mode="trailer",
                createdAt="2026-11-30T00:00:00Z", updatedAt="2026-11-30T00:00:00Z", revision=1,
                sources=sources, nextSourceID=2, removedSourceIDs=[], skippedSourceIDs=[], knownSourceIDs=[0, 1],
                photosAnalyzed=True, total=1647.3, clipLength=2, music=music, scenes=scenes,
                nextSceneID=156, selectedSceneID=0, showedSettings=True, linkedCollectionVideoIDs=[],
                anchorsMigrated=True, voiceovers=[voice])
    record.write_text(json.dumps(data))
elif command == "check":
    data = json.loads(record.read_bytes())
    scenes = data["scenes"]
    kept = [s for s in scenes if not s.get("excluded")]
    assert len(kept) == 155 and len(scenes) == 156
    assert [s["id"] for s in kept] == sorted(s["id"] for s in kept)
    assert scenes[0]["volume"] == 0.5 and 0 < scenes[0]["length"] < 3 and scenes[0]["sourceID"] == 1
    assert 0 < scenes[1]["length"] < 4 and scenes[1]["caption"]["text"] == "기록한 장면"
    assert kept[2]["id"] == 2 and kept[2]["start"] == 0 and kept[2]["length"] > 0
    assert scenes[-1]["excluded"] and not scenes[-1].get("budgetExcluded", False)
    assert data["music"]["policy"] == "fitMusic" and data["music"]["fitCount"] == 2
    assert data["voiceovers"][0]["outputStart"] == 6 and data["voiceovers"][0]["outputStart"] + data["voiceovers"][0]["sourceOut"] == 8
    assert math.isclose(sum(s["length"] for s in kept), 30, abs_tol=0.02)
    inbox = Path(group[0]) / "SharedInbox"
    records = json.loads((inbox / ".nasfinder-manifest.json").read_bytes())
    movies = [inbox / r["storedFilename"] for r in records
              if r["originalFilename"].lower().endswith(".mp4") and not r["originalFilename"].startswith("000-NF2430-")]
    assert len(movies) == 1, "Expected one movie actually saved to PhoneHard"
    movie = movies[0]
    assert movie.resolve().is_relative_to(inbox.resolve()) and movie.is_file()
    details = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries",
              "stream=codec_type,duration,nb_frames", "-of", "json", str(movie)]))["streams"]
    video = next(s for s in details if s["codec_type"] == "video")
    assert any(s["codec_type"] == "audio" for s in details)
    assert abs(float(video["duration"]) - 30) < 0.075
    shutil.copyfile(movie, Path(output) / "155장면-전체시간-30초.mp4")
    print("155장면 전체 포함, 재개한 저장 작품의 실제 30초 출력, 자막·원음·해설 원음·직접제외·기존 음악 설정 보존", video)
else:
    raise SystemExit("seed or check")
