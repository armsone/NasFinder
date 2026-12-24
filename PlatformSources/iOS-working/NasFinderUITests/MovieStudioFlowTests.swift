import XCTest

/// The simulator runner seeds only its own synthetic media. No photo-library or camera access is needed.
@MainActor
final class MovieStudioFlowTests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.armsone.nasfinder")

    private func startOnHome(contentSize: String? = nil, theme: String = "light") throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("확인용 자료로 구성한 iPhone 시뮬레이터에서 실행합니다.")
        #endif
        continueAfterFailure = false
        app.launchArguments = ["-NasFinderUITestKeepAwake", "-NasFinderAiShotFixture", "-app.theme.preference.v1", theme]
        if let contentSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize] }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let alert = app.alerts["파인더 알림"].firstMatch
        if alert.exists { alert.buttons["확인"].tap() }
        if !button("영화 만들기").isHittable { try tap("홈") }
    }

    private func button(_ name: String) -> XCUIElement { app.buttons[name].firstMatch }
    private func tap(_ name: String, contains: Bool = false) throws {
        let pred = contains ? NSPredicate(format: "label CONTAINS %@", name) : NSPredicate(format: "label == %@", name)
        let query = app.buttons.matching(pred)
        _ = query.firstMatch.waitForExistence(timeout: 4)
        guard let element = query.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
            throw NSError(domain: "MovieStudioFlow", code: 1, userInfo: [NSLocalizedDescriptionKey: name + " 단추를 찾지 못했습니다."])
        }
        element.tap()
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func readyDraft() {
        let save = button("폰하드에 저장")
        XCTAssertTrue(save.waitForExistence(timeout: 30))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: save)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
    }

    private func saveAndPlay(_ prefix: String) throws {
        let save = button("폰하드에 저장")
        let scroll = app.scrollViews["movieDraftScroll"].firstMatch
        for _ in 0..<6 where !save.isHittable { scroll.swipeDown() }
        try tap("폰하드에 저장")
        XCTAssertTrue(button("저장됨").waitForExistence(timeout: 90))
        try tap("완성 영상 보기")
        let play = button("재생")
        let pause = button("일시 정지")
        if play.waitForExistence(timeout: 1), play.isHittable { play.tap() }
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        capture(prefix + "-저장재생")
        try tap("닫기")
    }

    func testOwnShortcutsOpenCaptureAndReturnToHome() throws {
        try startOnHome()
        let captureURL = try XCTUnwrap(URL(string: "nasfinder://aishot"))
        app.open(captureURL)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let confirm = system.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["열기", "Open"])).firstMatch
        if confirm.waitForExistence(timeout: 1) { confirm.tap() }
        XCTAssertTrue(app.staticTexts["촬영 후보"].firstMatch.waitForExistence(timeout: 8))
        capture("17-외부주소-AiShot")
        app.open(try XCTUnwrap(URL(string: "nasfinder://open")))
        if confirm.waitForExistence(timeout: 1) { confirm.tap() }
        XCTAssertTrue(button("파일 찾기").waitForExistence(timeout: 8))
        XCTAssertTrue(button("파일 찾기").isHittable)
    }

    func testAiShotCaptureToSavedMovie() throws {
        try startOnHome()
        capture("01-통합홈")
        try tap("영화 만들기")
        capture("02-영화만들기")
        try tap("AiShot 촬영")
        try tap("확인용 촬영 재생")
        let choose = button("선택한 장면으로 초안 열기")
        XCTAssertTrue(choose.waitForExistence(timeout: 45), app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " "))
        XCTAssertTrue(button("AiShot 1.mov 채택 해제").exists)
        capture("03-AiShot-감지후보")
        try tap("AiShot 1.mov 채택 해제")
        XCTAssertFalse(choose.isEnabled)
        try tap("AiShot 1.mov 채택")
        XCTAssertTrue(choose.isEnabled)
        choose.tap()
        readyDraft()
        let play = button("재생")
        XCTAssertTrue(play.waitForExistence(timeout: 8))
        play.tap()
        let pause = button("일시 정지")
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        capture("04-AiShot-보호초안")
        try saveAndPlay("05-AiShot")
    }

    func testAiShotExitReturnsToMovieAndCandidatesStayInStudio() throws {
        try startOnHome()
        try tap("영화 만들기")
        try tap("AiShot 촬영")
        try tap("촬영 시작")
        let leave = button("AiShot 나가기"), candidates = button("후보 보기")
        XCTAssertTrue(leave.waitForExistence(timeout: 4))
        XCTAssertLessThan(leave.frame.midX, candidates.frame.midX)
        capture("21-AiShot-나가기와후보보기")
        try tap("후보 보기")
        XCTAssertTrue(app.staticTexts["촬영 후보"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(button("선택한 장면으로 초안 열기").exists)
        try tap("촬영 시작")
        try tap("확인용 장면 감지")
        try tap("후보 보기")
        XCTAssertTrue(button("AiShot 1.mov 채택 해제").waitForExistence(timeout: 30))
        capture("22-AiShot-후보보기")
        try tap("촬영 시작")
        try tap("확인용 장면 감지")
        try tap("AiShot 나가기")
        XCTAssertTrue(button("AiShot 촬영").waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["촬영 후보"].firstMatch.exists)
        capture("23-AiShot-나간뒤영화")
        try tap("AiShot 촬영")
        try tap("이전 촬영 후보 열기")
        XCTAssertTrue(button("AiShot 2.mov 채택 해제").waitForExistence(timeout: 30))
        XCTAssertTrue(button("AiShot 1.mov 채택 해제").exists)
        capture("24-AiShot-이전후보2개")
    }

    // These checks run against an installed app only. No launch arguments,
    // screen captures or fixture cleanup are applied to the user's container.
    private func requireInstalledDeviceCheck() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NASFINDER_INSTALLED_DEVICE_CHECK"] == "1")
        continueAfterFailure = false
    }

    func testPrepareVisibleIdleHomeForUpdate() throws {
        try requireInstalledDeviceCheck()
        guard app.state == .runningForeground || app.state == .notRunning else {
            XCTFail("열려 있던 편집 화면의 임시 입력을 확인할 수 없어 앱을 보존합니다.")
            return
        }
        try testPrepareIdleInstalledAppForUpdate()
    }

    func testPrepareIdleInstalledAppForUpdate() throws {
        try requireInstalledDeviceCheck()
        if app.state == .notRunning {
            print("설치 전 확인 · 앱 종료 상태")
            return
        }
        if app.state == .runningForeground {
            let home = button("홈 더 보기")
            guard home.exists && home.isHittable,
                  !app.staticTexts["진행 중인 작업"].exists,
                  !app.alerts.firstMatch.exists,
                  !app.progressIndicators.firstMatch.exists,
                  !app.scrollViews["movieDraftScroll"].exists,
                  !button("후보 보기").exists else {
                XCTFail("촬영·편집·저장 작업이 없는 홈을 확인할 수 없어 기존 화면을 유지합니다.")
                return
            }
            XCUIDevice.shared.press(.home)
        }
        if app.state != .notRunning {
            XCTAssertTrue(app.wait(for: .runningBackgroundSuspended, timeout: 18),
                          "배경에서 앱의 실행이 정지될 때까지 교체를 보류합니다.")
            // The idle app has finished background execution. Close this old
            // version through XCTest so the installer can recheck it at install time.
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
        }
        print("설치 전 확인 · 배경 실행 정지 확인 후 앱 정상 종료")
    }

    func testInstalledHomeMovieButtons() throws {
        try requireInstalledDeviceCheck()
        if app.state != .runningForeground { app.activate() }
        let names = ["일상", "골프", "여행", "AI샷"]
        // A restored Finder connection can surface an informational alert.
        // Only dismiss its acknowledgement. No permissions or content actions.
        for title in ["파인더 알림", "파일 가져오기 오류"] {
            let alert = app.alerts[title].firstMatch
            let acknowledgement = alert.buttons["확인"].firstMatch
            if alert.exists && acknowledgement.exists && acknowledgement.isHittable { acknowledgement.tap() }
        }
        if !button(names[0]).waitForExistence(timeout: 3) {
            let home = [button("shell.tab.홈"), button("홈")].first { $0.exists && $0.isHittable }
            if let home { home.tap() }
        }
        if !button(names[0]).exists {
            let known = ["홈 더 보기", "홈", "파일 찾기", "영화 만들기", "닫기", "AiShot 나가기", "취소", "확인"]
            print("진단 · 알림 \(app.alerts.count) · 시트 \(app.sheets.count) · 고정 내비게이션 단추 \(known.filter { button($0).exists && button($0).isHittable })")
        }
        let tiles = names.map(button)
        for tile in tiles {
            XCTAssertTrue(tile.waitForExistence(timeout: 5) && tile.isHittable)
            XCTAssertGreaterThanOrEqual(tile.frame.height, 44)
        }
        print("실물 홈 접근성 확인 · 일상 · 골프 · 여행 · AI샷")
    }

    func testProposedMovieTimingAndHighlights() throws {
        try startOnHome()
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { if pad { XCUIDevice.shared.orientation = .portrait } }
        try tap("시간 확인용 155장면", contains: true)
        let total = app.buttons["movieTotalTime"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 20))
        XCTAssertTrue(total.label.contains("27분 27.3초"), total.label)
        total.tap()
        let apply = app.navigationBars["영화 전체 길이"].buttons["적용"]
        XCTAssertFalse(apply.isEnabled)
        try tap("30초")
        XCTAssertTrue(app.staticTexts["movieTimeCount"].firstMatch.label.contains("포함 155장면"))
        let count = app.staticTexts["movieTimeCount"].firstMatch
        XCTAssertTrue(count.label.contains("포함 155장면 / 155장면"), count.label)
        XCTAssertFalse(button("하이라이트").exists)
        capture("51-전체시간-바로적용")
        try tap("예상 영상 미리보기")
        let play = button("movieTimePreviewPlayback")
        XCTAssertTrue(play.waitForExistence(timeout: 25))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: play)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 60), .completed)
        play.tap()
        let clock = app.staticTexts["movieTimePreviewClock"].firstMatch
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@ AND label CONTAINS %@", "0초 / 30초", " / 30초"), object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 30), .completed)
        XCTAssertEqual(play.label, "일시 정지")
        play.tap()
        XCTAssertEqual(play.label, "재생")
        let stopped = clock.label
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { clock.label == stopped }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 3), .completed)
        capture("52-적용전-실제재생")
        app.navigationBars["예상 영상"].buttons.element(boundBy: 0).tap()
        try tap("취소")
        XCTAssertTrue(total.label.contains("27분 27.3초"), total.label)
        total.tap()
        try tap("5초")
        XCTAssertTrue(app.staticTexts["movieTimeResult"].firstMatch.label.hasSuffix("→ 5초"))
        XCTAssertTrue(count.label.contains("포함 150장면 / 155장면"))
        if pad {
            let field = app.textFields["movieTimeInput"].firstMatch
            field.tap()
            field.typeText(XCUIKeyboardKey.delete.rawValue + "8")
            XCTAssertTrue(count.label.contains("포함 155장면"), count.label)
            if button("입력 완료").isHittable { button("입력 완료").tap() }
        }
        try tap("30초")
        apply.tap()
        XCTAssertTrue(total.label.contains("30초"), total.label)
        let undo = button("되돌리기")
        let scroll = app.scrollViews["movieDraftScroll"].firstMatch
        try tap("편집 더 보기")
        XCTAssertTrue(undo.exists && undo.isHittable)
        undo.tap()
        XCTAssertTrue(total.label.contains("27분 27.3초"), total.label)
        let redo = button("다시 실행")
        try tap("편집 더 보기")
        XCTAssertTrue(redo.isHittable)
        redo.tap()
        XCTAssertTrue(total.label.contains("30초"), total.label)
        total.tap()
        try tap("1분")
        XCTAssertTrue(count.label.contains("포함 155장면"), count.label)
        try tap("취소")
        if pad {
            app.terminate()
            try startOnHome(contentSize: UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue)
            try tap("시간 확인용 155장면", contains: true)
            XCTAssertTrue(total.waitForExistence(timeout: 15))
            total.tap()
            let input = app.textFields["movieTimeInput"].firstMatch
            input.tap()
            let start = try XCTUnwrap(input.value as? String)
            input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: start.count) + "3:75")
            XCTAssertTrue(app.staticTexts["콜론 다음의 분·초는 60보다 작게 입력하세요."].firstMatch.exists)
            XCTAssertFalse(apply.isEnabled)
            capture("54-큰글자-직접입력")
            try tap("취소")
            return
        }
        for _ in 0..<5 where !button("폰하드에 저장").isHittable { scroll.swipeDown() }
        try saveAndPlay("53-전체시간-저장본")
        app.terminate()
        try startOnHome()
        try tap("시간 확인용 155장면", contains: true)
        XCTAssertTrue(total.waitForExistence(timeout: 15))
        XCTAssertTrue(total.label.contains("30초"), total.label)
    }

    private func selectFirstTimelineScene() throws {
        let first = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "movieTimelineScene.")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10) && first.isHittable)
        first.tap()
    }

    func testProjectAndSceneTimeFromFirstEditorScreen() throws {
        try startOnHome()
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            let window = app.windows.firstMatch
            let wide = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { window.frame.width > 850 && window.frame.width > window.frame.height }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [wide], timeout: 8), .completed)
        }
        defer { if pad { XCUIDevice.shared.orientation = .portrait } }
        try tap("시간 확인용 155장면", contains: true)
        let movie = button("movieTotalTime"), common = button("movieSceneDefaultTime"), individual = button("movieClipTime")
        XCTAssertTrue(movie.waitForExistence(timeout: 20))
        let play = button("재생")
        XCTAssertTrue(play.exists && play.isHittable && movie.isHittable && common.isHittable)
        XCTAssertTrue(common.label.contains("자동"))
        XCTAssertFalse(individual.exists)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: play)], timeout: 60), .completed)
        play.tap()
        let pause = button("일시 정지")
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 0.8)
        pause.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 10) && play.isEnabled)
        Thread.sleep(forTimeInterval: 0.45)
        capture("61-영화초안-첫화면")
        common.tap()
        try tap("2초")
        let result = app.staticTexts["movieSceneDefaultResult"].firstMatch
        XCTAssertTrue(result.label.contains("5분 21.72초"), result.label)
        capture("62-자동장면-기본길이")
        app.navigationBars["장면 기본 길이"].buttons["적용"].tap()
        XCTAssertTrue(movie.label.contains("5분 21.72초") && common.label.contains("2초"))
        let selected = app.descendants(matching: .any).matching(identifier: "movieTimelineScene.1").firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
        selected.tap()
        XCTAssertTrue(individual.label.contains("2번") && individual.label.contains("4초"), individual.label)
        let plus = button("이 장면 0.1초 늘리기")
        XCTAssertTrue(plus.isHittable)
        plus.tap()
        XCTAssertTrue(individual.label.contains("4.1초"))
        individual.tap()
        try tap("6초")
        app.navigationBars["이 장면만 · 2번"].buttons["적용"].tap()
        XCTAssertTrue(movie.label.contains("5분 23.72초") && common.label.contains("2초"))
        capture("63-선택한-장면만")
        try tap("닫기")
        app.terminate()
        try startOnHome()
        try tap("시간 확인용 155장면", contains: true)
        XCTAssertTrue(common.waitForExistence(timeout: 20) && common.label.contains("2초"))
        XCTAssertTrue(movie.label.contains("5분 23.72초"))
    }

    func testAccessibleMovieTimeEntryAndMediaChoice() throws {
        try startOnHome()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try tap("일상")
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let files = app.buttons["media.source.폰하드"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 8))
        XCTAssertFalse(system.alerts.firstMatch.exists, "재료 출처 선택만으로 사진 권한을 묻지 않습니다.")
        files.tap()
        let localPhoto = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "000-NF2430-A.jpg")).firstMatch
        XCTAssertTrue(localPhoto.waitForExistence(timeout: 6))
        app.terminate()
        try startOnHome(contentSize: UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue)
        try tap("시간 확인용 155장면", contains: true)
        let total = app.buttons["movieTotalTime"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 20))
        total.tap()
        XCTAssertFalse(button("모든 장면 유지").exists || button("하이라이트").exists)
        let input = app.textFields["movieTimeInput"].firstMatch
        input.tap()
        let start = try XCTUnwrap(input.value as? String)
        input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: start.count) + "3:75")
        let issue = app.staticTexts["콜론 다음의 분·초는 60보다 작게 입력하세요."].firstMatch
        XCTAssertTrue(issue.exists)
        XCTAssertLessThanOrEqual(issue.frame.maxY, input.frame.minY)
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists { XCTAssertLessThanOrEqual(input.frame.maxY + 4, keyboard.frame.minY) }
        XCTAssertFalse(app.navigationBars["영화 전체 길이"].buttons["적용"].isEnabled)
        capture("54-큰글자-직접입력")
        try tap("취소")
    }

    func testHomeChromeAppearance() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        defer { if pad { XCUIDevice.shared.orientation = .portrait } }
        for theme in ["light", "dark"] {
            try startOnHome(theme: theme)
            if pad {
                XCUIDevice.shared.orientation = .landscapeLeft
                let window = app.windows.firstMatch
                let wide = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    MainActor.assumeIsolated { window.frame.width > 850 && window.frame.width > window.frame.height }
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [wide], timeout: 8), .completed)
            }
            let tiles = ["일상", "골프", "여행", "AI샷"].map(button)
            XCTAssertTrue(tiles.allSatisfy { $0.isHittable && $0.frame.height >= 44 })
            let first = tiles[0].frame
            for tile in tiles.dropFirst() {
                XCTAssertEqual(tile.frame.minY, first.minY, accuracy: 1)
                XCTAssertEqual(tile.frame.maxY, first.maxY, accuracy: 1)
            }
            let bounds = tiles.reduce(CGRect.null) { $0.union($1.frame) }
            print("홈 네 버튼 영역 \(theme) \(bounds) · 앱 창 \(app.windows.firstMatch.frame)")
            capture(theme == "light" ? "43-크롬-밝은홈" : "44-크롬-어두운홈")
            app.terminate()
        }
        try startOnHome(contentSize: UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue)
        let first = button("일상"), last = button("AI샷")
        XCTAssertTrue(first.isHittable && last.isHittable)
        XCTAssertGreaterThan(last.frame.midY, first.frame.midY)
        capture("45-크롬-큰글자홈")
    }

    func testHomeModesBuildMoviesAndStartCamera() throws {
        try startOnHome()
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            let window = app.windows.firstMatch
            let wide = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { window.frame.width > 850 && window.frame.width > window.frame.height }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [wide], timeout: 8), .completed)
        }
        defer { if pad { XCUIDevice.shared.orientation = .portrait } }
        let modes = ["일상", "골프", "여행", "AI샷"]
        let choices = modes.map(button)
        XCTAssertTrue(choices.allSatisfy { $0.isHittable && $0.frame.height >= 44 })
        XCTAssertEqual(choices.map { $0.frame.midX }, choices.map { $0.frame.midX }.sorted())
        let first = choices[0].frame
        for control in choices.dropFirst() {
            XCTAssertEqual(control.frame.minY, first.minY, accuracy: 1)
            XCTAssertEqual(control.frame.maxY, first.maxY, accuracy: 1)
        }
        capture("39-홈-일상골프여행AI샷")
        for (mode, length) in [("일상", "2초"), ("골프", "4초"), ("여행", "1초")] {
            try tap(mode)
            let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
            if prompt.waitForExistence(timeout: 1) {
                let deny = prompt.buttons.matching(NSPredicate(format: "label IN %@", ["허용 안 함", "Don’t Allow", "Don't Allow"])).firstMatch
                if deny.exists { deny.tap() }
            }
            XCTAssertTrue(app.staticTexts[mode + " 영화에 넣을 미디어"].firstMatch.waitForExistence(timeout: 5))
            let localFiles = app.buttons["media.source.폰하드"].firstMatch
            XCTAssertTrue(localFiles.waitForExistence(timeout: 5))
            localFiles.tap()
            try tap("000-NF2430-A.jpg", contains: true)
            try tap("영상 만들기에 담기")
            try tap("초안 보기")
            readyDraft()
            try selectFirstTimelineScene()
            let clip = app.buttons["movieClipTime"].firstMatch
            XCTAssertTrue(clip.waitForExistence(timeout: 8))
            XCTAssertTrue(clip.label.contains(length), clip.label)
            XCTAssertTrue(app.buttons["movieTotalTime"].firstMatch.isHittable)
            capture("40-" + mode + "-실제초안")
            try tap("폰하드에 저장")
            XCTAssertTrue(button("저장됨").waitForExistence(timeout: 60))
            try tap("닫기")
            XCTAssertTrue(app.staticTexts[mode + " 영화에 넣을 미디어"].firstMatch.waitForExistence(timeout: 6))
            try tap("뒤로")
            XCTAssertTrue(button("홈 더 보기").waitForExistence(timeout: 6))
        }
        try tap("AI샷")
        XCTAssertTrue(button("AiShot 나가기").waitForExistence(timeout: 10))
        capture("41-홈에서-AI샷촬영")
        try tap("후보 보기")
        XCTAssertTrue(button("촬영 시작").waitForExistence(timeout: 5))
        try tap("촬영 시작")
        try tap("AiShot 나가기")
        XCTAssertTrue(button("홈 더 보기").waitForExistence(timeout: 6))
        XCTAssertTrue(choices.allSatisfy { $0.isHittable })
        if pad {
            app.terminate()
            try startOnHome(contentSize: UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue)
            XCTAssertTrue(choices.allSatisfy { $0.isHittable && $0.frame.height >= 44 })
            XCTAssertGreaterThan(button("AI샷").frame.midY, button("일상").frame.midY)
            capture("42-iPad-큰글자-홈")
        }
    }

    func testWideHomeFinderAndMovie() throws {
        try startOnHome()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let window = app.windows.firstMatch
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { window.frame.width > 850 && window.frame.width > window.frame.height }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 8), .completed, "실제 앱 창 \(window.frame)")
        XCTAssertTrue(button("파일 찾기").isHittable)
        capture("36-iPad-넓은홈")
        try tap("파일 찾기")
        try tap("폰하드", contains: true)
        let media = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "000-NF2430-A.jpg")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 6))
        XCTAssertTrue(media.isHittable)
        capture("37-iPad-폰하드")
        media.tap()
        let close = button("미리보기 닫기")
        if !close.waitForExistence(timeout: 2) { window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(media.isHittable)
        try tap("영화 만들기")
        XCTAssertTrue(button("AiShot 촬영").waitForExistence(timeout: 8))
        capture("38-iPad-영화만들기")
    }

    func testFindFilePreviewAndSaveMovie() throws {
        try startOnHome()
        capture("25-홈-두가지시작")
        try tap("파일 찾기")
        try tap("폰하드", contains: true)
        let media = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "000-NF2430-A.jpg")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 10))
        capture("26-폰하드-파일목록")
        try tap("폰하드, 검색")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("nf-no-match-2460")
        XCTAssertTrue(button("이 폴더의 전체 파일 보기").waitForExistence(timeout: 6))
        capture("31-검색결과-전체파일복귀")
        try tap("이 폴더의 전체 파일 보기")
        XCTAssertTrue(media.waitForExistence(timeout: 5))
        media.tap()
        let close = button("미리보기 닫기")
        if !close.waitForExistence(timeout: 3) { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        capture("27-파일미리보기-닫기")
        close.tap()
        XCTAssertTrue(media.waitForExistence(timeout: 5))
        try tap("영화 만들기")
        try tap("미디어 고르기")
        let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if prompt.waitForExistence(timeout: 1) {
            let deny = prompt.buttons.matching(NSPredicate(format: "label IN %@", ["허용 안 함", "Don’t Allow", "Don't Allow"])).firstMatch
            if deny.exists { deny.tap() }
        }
        try tap("폰하드")
        try tap("000-NF2430-A.jpg", contains: true)
        try tap("영상 만들기에 담기")
        try tap("초안 보기")
        readyDraft()
        capture("28-영화-시간과저장")
        try tap("폰하드에 저장")
        XCTAssertTrue(button("저장됨").waitForExistence(timeout: 90))
        try tap("완성 영상 보기")
        XCTAssertTrue(button("폰하드에서 보기").waitForExistence(timeout: 8))
        capture("29-영화-저장위치열기")
        try tap("폰하드에서 보기")
        let output = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "-영화.mp4")).firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 10))
        XCTAssertTrue(button("편집으로 돌아가기").exists)
        XCTAssertTrue(button("폰하드, 검색").isHittable)
        XCTAssertTrue(button("저장한 영상 재생").isHittable)
        capture("30-실제폰하드-저장위치")
        try tap("저장한 영상 재생")
        let movieClose = button("미리보기 닫기")
        if !movieClose.waitForExistence(timeout: 3) { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(movieClose.waitForExistence(timeout: 5))
        let play = button("재생"), pause = button("일시 정지")
        if play.isHittable { play.tap() }
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        capture("33-저장파일-재생")
        if !movieClose.isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        try tap("미리보기 닫기")
        try tap("편집으로 돌아가기")
        XCTAssertTrue(button("폰하드에서 보기").waitForExistence(timeout: 5))
        try tap("닫기")
        XCTAssertTrue(app.staticTexts["영화에 담긴 재료 1개"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(media.exists)
        capture("32-재료선택-폴더와영화구분")
        app.open(try XCTUnwrap(URL(string: "nasfinder://aishot")))
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let confirm = system.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["열기", "Open"])).firstMatch
        if confirm.waitForExistence(timeout: 1) { confirm.tap() }
        try tap("촬영 시작")
        XCTAssertTrue(button("AiShot 나가기").waitForExistence(timeout: 4))
        XCTAssertLessThan(button("AiShot 나가기").frame.midX, button("후보 보기").frame.midX)
        capture("35-AiShot-촬영조작")
        try tap("AiShot 나가기")
        XCTAssertTrue(button("AiShot 촬영").waitForExistence(timeout: 6))
    }

    func testOpenNamedProjectGroupAndApplyTextMark() throws {
        try startOnHome()
        try tap("영화 만들기")
        try tap("미디어 고르기")
        let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if prompt.waitForExistence(timeout: 1) {
            let deny = prompt.buttons.matching(NSPredicate(format: "label IN %@", ["허용 안 함", "Don’t Allow", "Don't Allow"])).firstMatch
            if deny.exists { deny.tap() }
        }
        try tap("폰하드")
        try tap("000-NF2430-A.jpg", contains: true)
        try tap("영상 만들기에 담기")
        try tap("초안 보기")
        readyDraft()
        let scroll = app.scrollViews["movieDraftScroll"].firstMatch
        let caption = button("자막·구간")
        for _ in 0..<5 where !caption.isHittable { scroll.swipeUp() }
        try tap("자막·구간")
        let mark = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "작품 표시 문구")).firstMatch
        for _ in 0..<5 where !mark.isHittable || mark.frame.midY > scroll.frame.maxY - 65 { scroll.swipeUp() }
        try tap("작품 표시 문구", contains: true)
        let toggle = app.switches["표시 문구 사용"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.87, dy: 0.5)).tap()
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == %@", "표시할 문구")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        field.tap()
        field.typeText("MY FILM")
        try tap("위에서 1번째, 왼쪽에서 5번째")
        capture("09-작품표시문구")
        app.navigationBars["작품 표시 문구"].buttons["적용"].tap()
        readyDraft()
        try saveAndPlay("10-작품표시문구")
        app.terminate()
        try startOnHome()
        try tap("영화 만들기")
        try tap("작품 모음")
        try tap("새 모음")
        let name = app.alerts.textFields.firstMatch
        name.tap()
        name.typeText("Family")
        app.alerts.buttons["저장"].firstMatch.tap()
        try tap("Family", contains: true)
        try tap("작품 담기·빼기")
        try tap("000-NF2430-A", contains: true)
        try tap("선택 마치기")
        capture("11-작품모음")
        try tap("000-NF2430-A", contains: true)
        XCTAssertTrue(app.scrollViews["movieDraftScroll"].firstMatch.waitForExistence(timeout: 15))
        capture("12-모음에서다시편집")
    }

    func testOnePhotoPlaysForOneMinuteAfterReopening() throws {
        try startOnHome()
        try tap("영화 만들기")
        try tap("미디어 고르기")
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let prompt = system.alerts.firstMatch
        if prompt.waitForExistence(timeout: 2) {
            let deny = prompt.buttons.matching(NSPredicate(format: "label IN %@", ["허용 안 함", "Don’t Allow", "Don't Allow"])).firstMatch
            if deny.exists { deny.tap() }
        }
        try tap("폰하드")
        try tap("000-NF2430-A.jpg", contains: true)
        try tap("영상 만들기에 담기")
        XCTAssertTrue(app.staticTexts["영화에 담긴 재료 1개"].firstMatch.waitForExistence(timeout: 5))
        try tap("초안 보기")
        readyDraft()
        func enter(_ seconds: String, in control: String, sheet: String) throws {
            let timing = app.buttons[control].firstMatch
            XCTAssertTrue(timing.waitForExistence(timeout: 10))
            timing.tap()
            let input = app.textFields["movieTimeInput"].firstMatch
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            input.tap()
            let text = try XCTUnwrap(input.value as? String)
            input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count) + seconds)
            XCTAssertEqual(input.value as? String, seconds)
            app.navigationBars[sheet].buttons["적용"].tap()
        }
        try enter("45", in: "movieTotalTime", sheet: "영화 전체 길이")
        let total = app.buttons["movieTotalTime"].firstMatch
        try selectFirstTimelineScene()
        let clip = app.buttons["movieClipTime"].firstMatch
        XCTAssertTrue(clip.label.contains("45초"), clip.label)
        try enter("60", in: "movieClipTime", sheet: "이 장면만 · 1번")
        XCTAssertTrue(clip.label.contains("60초"), clip.label)
        XCTAssertTrue(total.label.contains("1분"), total.label)
        capture("18-사진한장60초")
        try saveAndPlay("19-사진한장60초")
        app.terminate()
        try startOnHome()
        try tap("000-NF2430-A", contains: true)
        try selectFirstTimelineScene()
        XCTAssertTrue(clip.waitForExistence(timeout: 20))
        XCTAssertTrue(clip.label.contains("60초"), clip.label)
        XCTAssertTrue(total.label.contains("1분"), total.label)
        capture("20-사진한장60초-다시열기")
    }

    func testMovieTimeAndPersonalImageSurviveExportAndReopen() throws {
        try startOnHome()
        try tap("영화 만들기")
        try tap("미디어 고르기")
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let prompt = system.alerts.firstMatch
        if prompt.waitForExistence(timeout: 2) {
            let deny = prompt.buttons.matching(NSPredicate(format: "label IN %@", ["허용 안 함", "Don’t Allow", "Don't Allow"])).firstMatch
            if deny.exists { deny.tap() }
        }
        try tap("폰하드")
        try tap("000-NF2430-A.jpg", contains: true)
        try tap("000-NF2430-B.mp4", contains: true)
        try tap("영상 만들기에 담기")
        XCTAssertTrue(app.staticTexts["영화에 담긴 재료 2개"].firstMatch.waitForExistence(timeout: 5))
        try tap("초안 보기")
        readyDraft()
        let scroll = app.scrollViews["movieDraftScroll"].firstMatch

        let total = app.buttons["movieTotalTime"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 15))
        if !total.isHittable { scroll.swipeDown() }
        total.tap()
        try tap("15초")
        app.navigationBars["영화 전체 길이"].buttons["적용"].tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "15초"), object: total)], timeout: 3), .completed, total.label)
        try selectFirstTimelineScene()
        let one = app.buttons["movieClipTime"].firstMatch
        let before = one.frame.midY
        let seconds = try XCTUnwrap(Double(one.label.components(separatedBy: ", ").last!.replacingOccurrences(of: "초", with: "")))
        one.tap()
        let field = app.textFields["movieTimeInput"].firstMatch
        field.tap()
        let value = try XCTUnwrap(field.value as? String)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count) + String(format: "%.2f", seconds + 0.1))
        app.navigationBars.buttons["적용"].firstMatch.tap()
        XCTAssertTrue(total.label.contains("15.1초"), total.label)
        XCTAssertEqual(one.frame.midY, before, accuracy: 2)
        capture("10-전체와-클립시간")

        try tap("자막·구간")
        let mark = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "작품 표시 문구")).firstMatch
        for _ in 0..<5 where !mark.isHittable || mark.frame.midY > scroll.frame.maxY - 65 { scroll.swipeUp() }
        try tap("작품 표시 문구", contains: true)

        let logo = app.switches["로고·주소 표시"].firstMatch
        XCTAssertTrue(logo.waitForExistence(timeout: 5))
        logo.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        try tap("폰하드에서 로고 선택")
        let imageChoice = app.buttons["movieLogo-NF2450-logo.png"].firstMatch
        XCTAssertTrue(imageChoice.waitForExistence(timeout: 5))
        imageChoice.tap()
        XCTAssertTrue(app.images["선택한 로고"].firstMatch.waitForExistence(timeout: 4))
        capture("14-개인로고")
        app.navigationBars["작품 표시 문구"].buttons["적용"].tap()
        readyDraft()
        try saveAndPlay("15-시간과로고")
        app.terminate()
        try startOnHome()
        try tap("000-NF2430-", contains: true)
        readyDraft()
        XCTAssertTrue(total.label.contains("15.1초"), total.label)
        capture("16-다시열기")
    }

    func testMediaSelectionEditAndPlay() throws {
        try startOnHome()
        try tap("영화 만들기")
        try tap("미디어 고르기")
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let prompt = system.alerts.firstMatch
        if prompt.waitForExistence(timeout: 2) {
            let deny = prompt.buttons.matching(NSPredicate(format: "label IN %@", ["허용 안 함", "Don’t Allow", "Don't Allow"])).firstMatch
            if deny.exists { deny.tap() }
        }
        try tap("폰하드")
        try tap("000-NF2430-A.jpg", contains: true)
        try tap("000-NF2430-B.mp4", contains: true)
        try tap("영상 만들기에 담기")
        XCTAssertTrue(app.staticTexts["영화에 담긴 재료 2개"].firstMatch.waitForExistence(timeout: 5))
        try tap("초안 보기")
        readyDraft()
        let scroll = app.scrollViews["movieDraftScroll"].firstMatch
        let adjust = button("장면 정밀 조정")
        if !adjust.isHittable { scroll.swipeUp() }
        adjust.tap()
        let stepper = app.steppers["photoDurationStepper"].firstMatch
        let plus = stepper.buttons.element(boundBy: 1)
        for _ in 0..<5 where !plus.isHittable { scroll.swipeUp() }
        XCTAssertTrue(plus.isHittable)
        let duration = app.sliders["사진 표시 시간"].firstMatch
        let old = String(describing: duration.value)
        let y = stepper.frame.midY
        plus.tap()
        XCTAssertNotEqual(old, String(describing: duration.value))
        XCTAssertEqual(y, stepper.frame.midY, accuracy: 1)
        capture("06-장면정밀조정")
        try saveAndPlay("07-편집")
        app.terminate()
        try startOnHome()
        XCTAssertTrue(app.staticTexts["최근 작품"].firstMatch.waitForExistence(timeout: 8))
        capture("08-최근작품")
    }
}
