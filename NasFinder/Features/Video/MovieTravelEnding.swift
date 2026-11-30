import CoreLocation
import Foundation
import ImageIO
import SwiftUI
import UIKit

enum EndingInfoCardTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case caption
    case treasureMap
    case itinerary
    case landmark
    case office

    var id: String { rawValue }

    var title: String {
        switch self {
        case .caption: "자막"
        case .treasureMap: "보물지도"
        case .itinerary: "여행일정"
        case .landmark: "랜드마크"
        case .office: "오피스"
        }
    }

    var systemImage: String {
        switch self {
        case .caption: "captions.bubble.fill"
        case .treasureMap: "map.fill"
        case .itinerary: "point.topleft.down.to.point.bottomright.curvepath.fill"
        case .landmark: "building.columns.fill"
        case .office: "doc.text.fill"
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        if value == "codex" {
            self = .caption
        } else {
            self = Self(rawValue: value) ?? .caption
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

@MainActor
private final class MovieTravelGeocodeRequest {
    private let geocoder = CLGeocoder()

    func start(_ coordinate: CLLocation, completion: @escaping CLGeocodeCompletionHandler) {
        geocoder.reverseGeocodeLocation(coordinate, preferredLocale: Locale(identifier: "ko_KR"), completionHandler: completion)
    }

    func cancel() { geocoder.cancelGeocode() }
}

struct MovieTravelPoint: Codable, Hashable, Sendable {
    var latitude: Double
    var longitude: Double

    @MainActor func city() async throws -> (label: String, country: String)? {
        guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        let request = MovieTravelGeocodeRequest()
        let coordinate = CLLocation(latitude: latitude, longitude: longitude)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                request.start(coordinate) { places, error in
                    if let error { continuation.resume(throwing: error); return }
                    guard let place = places?.first else { continuation.resume(returning: nil); return }
                    let city = [place.locality, place.subAdministrativeArea, place.administrativeArea, place.subLocality, place.name]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                    guard let city else { continuation.resume(returning: nil); return }
                    let code = place.isoCountryCode ?? ""
                    let label = code == "KR" ? city : [place.country, city].compactMap { $0 }.joined(separator: " ")
                    continuation.resume(returning: (label, code))
                }
            }
        } onCancel: {
            Task { @MainActor [request] in request.cancel() }
        }
    }
}

struct EndingInfoRouteStop: Codable, Equatable, Sendable {
    var countryCode: String
    var label: String
    var dateText: String
    var lookupPoint: MovieTravelPoint? = nil
    var photoCount: Int? = nil
}

struct EndingInfoPreviewData: Codable, Equatable, Sendable {
    var dateText: String
    var stops: [EndingInfoRouteStop]
    var topLocations: [String]? = nil

    var unresolvedPoints: [MovieTravelPoint] {
        var seen = Set<MovieTravelPoint>()
        return stops.compactMap(\.lookupPoint).filter { seen.insert($0).inserted }
    }

    mutating func applyPlaces(_ places: [MovieTravelPoint: (label: String, country: String)]) {
        for index in stops.indices {
            guard let coordinate = stops[index].lookupPoint, let match = places[coordinate] else { continue }
            stops[index].label = match.label
            stops[index].countryCode = match.country
            stops[index].lookupPoint = nil
        }
        var counts: [String: (count: Int, order: Int)] = [:]
        for stop in stops where !stop.label.isEmpty {
            let existing = counts[stop.label]
            counts[stop.label] = ((existing?.count ?? 0) + (stop.photoCount ?? 1), existing?.order ?? counts.count)
        }
        topLocations = counts.sorted {
            $0.value.count == $1.value.count ? $0.value.order < $1.value.order : $0.value.count > $1.value.count
        }.prefix(2).map(\.key)
    }
}

struct MovieTravelEnding: Codable, Equatable, Sendable {
    var endingInfoCardTheme: EndingInfoCardTheme
    var info: EndingInfoPreviewData
    var endingInfoCardVariation = 0
    var isDisplayed: Bool? = nil

    static func make(theme: EndingInfoCardTheme, sources: [VideoTrailerSource]) -> Self {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "yyyy. M. d."
        let timestamps = sources.compactMap(\.captureDate)
        let dates = [timestamps.min(), timestamps.max()].compactMap { $0 }.map(formatter.string(from:))
        var stops: [EndingInfoRouteStop] = []
        var sourceIDs = Set<Int>()
        for source in sources where source.isImage && source.url.isFileURL && sourceIDs.insert(source.id).inserted {
            guard let image = CGImageSourceCreateWithURL(source.url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any] else { continue }
            let iptc = properties[kCGImagePropertyIPTCDictionary] as? [String: Any] ?? [:]
            let country = iptc["Country/PrimaryLocationCode"] as? String ?? ""
            var location = [iptc["City"], iptc["SubLocation"], iptc["Province/State"], iptc["Country/PrimaryLocationName"]]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            var lookupPoint: MovieTravelPoint?
            if location == nil, let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any],
               let latitude = gps[kCGImagePropertyGPSLatitude] as? NSNumber,
               let longitude = gps[kCGImagePropertyGPSLongitude] as? NSNumber {
                let lat = latitude.doubleValue * ((gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -1 : 1)
                let lon = longitude.doubleValue * ((gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -1 : 1)
                if abs(lat) <= 90, abs(lon) <= 180 {
                    let point = MovieTravelPoint(latitude: (lat * 100).rounded() / 100, longitude: (lon * 100).rounded() / 100)
                    lookupPoint = point
                    location = String(format: "%.2f°, %.2f°", point.latitude, point.longitude)
                }
            }
            guard let location else { continue }
            let stop = EndingInfoRouteStop(countryCode: country, label: location,
                                           dateText: source.captureDate.map(formatter.string(from:)) ?? "", lookupPoint: lookupPoint)
            if let previous = stops.last, previous.label == stop.label, previous.countryCode == stop.countryCode,
               previous.dateText == stop.dateText, previous.lookupPoint == stop.lookupPoint {
                stops[stops.count - 1].photoCount = (previous.photoCount ?? 1) + 1
            } else { stops.append(stop) }
        }
        let dateText = dates.first == dates.last ? (dates.first ?? "") : dates.joined(separator: " – ")
        var info = EndingInfoPreviewData(dateText: dateText, stops: stops)
        info.applyPlaces([:])
        return Self(endingInfoCardTheme: theme, info: info)
    }

    var fontName: String { "pretendard_bold" }
    var textColorHex: String { "#FFFFFF" }
    var shadowColorHex: String { "#111111" }
    var shadowOpacity: Double { 0.7 }
}

struct MovieTravelEndingControl: View {
    @Binding var card: TrailerTitleCard
    let sources: [VideoTrailerSource]
    @ObservedObject private var privacy = PrivacyMode.shared
    @State private var confirmsLookup = false
    @State private var lookup: Task<Void, Never>?
    @State private var lookupNotice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("마지막 화면 구성", selection: Binding(
                get: { card.travelEnding?.isDisplayed == false ? nil : card.travelEnding?.endingInfoCardTheme },
                set: { theme in
                    guard let theme else { card.travelEnding?.isDisplayed = false; return }
                    if card.travelEnding != nil {
                        card.travelEnding?.endingInfoCardTheme = theme
                        card.travelEnding?.isDisplayed = true
                    }
                    else { card.travelEnding = .make(theme: theme, sources: sources) }
                })) {
                Text("제목·부제목").tag(Optional<EndingInfoCardTheme>.none)
                ForEach(EndingInfoCardTheme.allCases) { theme in
                    Label(theme.title, systemImage: theme.systemImage).tag(Optional(theme))
                }
            }
            if let travel = card.travelEnding, travel.isDisplayed != false {
                TextField("여행 날짜", text: Binding(get: { card.travelEnding?.info.dateText ?? "" },
                                                set: { card.travelEnding?.info.dateText = $0 }))
                    .textFieldStyle(.roundedBorder)
                if !travel.info.unresolvedPoints.isEmpty {
                    HStack {
                        if lookup == nil {
                            Button("장소명 찾기") { confirmsLookup = true }
                        } else {
                            ProgressView()
                            Button("찾기 중단") { lookup?.cancel() }
                        }
                    }.confirmationDialog("Apple 지도 서비스에서 장소명을 찾을까요?", isPresented: $confirmsLookup) {
                        Button("\(travel.info.unresolvedPoints.count)곳의 좌표 보내기") { findPlaces(travel.info.unresolvedPoints) }
                        Button("취소", role: .cancel) {}
                    } message: {
                        Text("이 영화에 표시된 두 자리 좌표만 Apple에 보내 도시명을 받습니다. 사진 파일과 직접 쓴 장소명은 전송하지 않습니다.")
                    }
                }
                if let lookupNotice { Text(lookupNotice).font(.caption).foregroundStyle(.secondary) }
                ForEach(travel.info.stops.indices, id: \.self) { index in
                    HStack {
                        TextField("방문 장소", text: Binding(
                            get: {
                                guard let stops = card.travelEnding?.info.stops, stops.indices.contains(index) else { return "" }
                                return stops[index].label
                            },
                            set: { text in
                                guard card.travelEnding?.info.stops.indices.contains(index) == true else { return }
                                card.travelEnding?.info.stops[index].lookupPoint = nil
                                card.travelEnding?.info.stops[index].label = text
                                card.travelEnding?.info.applyPlaces([:])
                            }))
                            .textFieldStyle(.roundedBorder)
                        Button {
                            if card.travelEnding?.info.stops.indices.contains(index) == true { card.travelEnding?.info.stops.remove(at: index) }
                        } label: {
                            Image(systemName: "minus.circle")
                        }.accessibilityLabel("방문 장소 지우기")
                    }
                }
                HStack {
                    Button("방문 장소 추가") {
                        card.travelEnding?.info.stops.append(.init(countryCode: "", label: "", dateText: ""))
                    }
                    if travel.endingInfoCardTheme == .treasureMap {
                        Button("다른 지도 모양") {
                            card.travelEnding?.endingInfoCardVariation = (travel.endingInfoCardVariation + 1) % 18
                        }
                    }
                }
            }
        }
        .onDisappear { lookup?.cancel() }
        .onChange(of: privacy.epoch) { _, _ in lookup?.cancel() }
    }

    private func findPlaces(_ points: [MovieTravelPoint]) {
        guard lookup == nil else { return }
        lookupNotice = nil
        lookup = Task { @MainActor in
            defer { lookup = nil }
            var matches: [MovieTravelPoint: (label: String, country: String)] = [:]
            for point in points {
                guard !Task.isCancelled else { return }
                if let place = try? await point.city() { matches[point] = place }
            }
            guard !Task.isCancelled, card.travelEnding?.isDisplayed != false else { return }
            card.travelEnding?.info.applyPlaces(matches)
            lookupNotice = matches.count == points.count ? "장소명을 반영했습니다." :
                "확인한 장소 \(matches.count)곳을 반영했습니다. 나머지는 기존 표시를 유지합니다."
        }
    }
}

enum MovieTravelEndingRenderer {
    private static func font(for name: String, size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        if name.isEmpty { return .systemFont(ofSize: size, weight: weight) }
        return TrailerCaptionFontStore.uiFont(fontName: name, size: size)
    }

    static func renderEndingInfoCard(
        _ data: EndingInfoPreviewData,
        backgroundImage: UIImage?,
        size: CGSize,
        settings: MovieTravelEnding
    ) -> UIImage {
        let safeSize = CGSize(width: max(2, size.width), height: max(2, size.height))
        let captionTextColor = Self.endingInfoUIColor(
            hexString: settings.textColorHex
        )
            ?? UIColor.white
        let captionShadowColor = Self.endingInfoUIColor(
            hexString: settings.shadowColorHex
        )
            ?? UIColor.black
        let backgroundColors: [UIColor]
        let panelColor: UIColor
        let textColor: UIColor
        let accentColor: UIColor
        let secondaryColor: UIColor
        let showsBackgroundImage: Bool
        let titleFontName: String?
        switch settings.endingInfoCardTheme {
        case .caption:
            backgroundColors = [
                UIColor.black.withAlphaComponent(0.56),
                captionShadowColor.withAlphaComponent(0.48)
            ]
            panelColor = UIColor.black
                .withAlphaComponent(0.38)
            textColor = captionTextColor
            accentColor = captionTextColor
            secondaryColor = captionShadowColor
            showsBackgroundImage = true
            titleFontName = settings.fontName
        case .itinerary:
            backgroundColors = [
                UIColor(red: 0.99, green: 0.96, blue: 0.94, alpha: 1),
                UIColor(red: 1.00, green: 0.99, blue: 0.98, alpha: 1)
            ]
            panelColor = UIColor.white.withAlphaComponent(0.96)
            textColor = UIColor(red: 0.22, green: 0.20, blue: 0.21, alpha: 1)
            accentColor = UIColor(red: 0.84, green: 0.28, blue: 0.38, alpha: 1)
            secondaryColor = UIColor(red: 0.94, green: 0.55, blue: 0.49, alpha: 1)
            showsBackgroundImage = false
            titleFontName = nil
        case .landmark:
            backgroundColors = [
                UIColor(red: 0.96, green: 0.90, blue: 0.87, alpha: 1),
                UIColor(red: 1.00, green: 0.98, blue: 0.94, alpha: 1)
            ]
            panelColor = UIColor(red: 1.00, green: 0.97, blue: 0.92, alpha: 0.97)
            textColor = UIColor(red: 0.27, green: 0.19, blue: 0.17, alpha: 1)
            accentColor = UIColor(red: 0.56, green: 0.29, blue: 0.28, alpha: 1)
            secondaryColor = UIColor(red: 0.69, green: 0.48, blue: 0.42, alpha: 1)
            showsBackgroundImage = false
            titleFontName = "maruburi"
        case .office:
            backgroundColors = [
                UIColor(red: 0.95, green: 0.95, blue: 0.92, alpha: 1),
                .white
            ]
            panelColor = UIColor.white.withAlphaComponent(0.90)
            textColor = UIColor(red: 0.14, green: 0.16, blue: 0.20, alpha: 1)
            accentColor = UIColor(red: 0.13, green: 0.24, blue: 0.40, alpha: 1)
            secondaryColor = UIColor(red: 0.43, green: 0.48, blue: 0.54, alpha: 1)
            showsBackgroundImage = false
            titleFontName = nil
        case .treasureMap:
            backgroundColors = [
                UIColor(red: 0.48, green: 0.29, blue: 0.12, alpha: 1),
                UIColor(red: 0.91, green: 0.76, blue: 0.48, alpha: 1)
            ]
            panelColor = UIColor(red: 0.95, green: 0.84, blue: 0.61, alpha: 0.92)
            textColor = UIColor(red: 0.24, green: 0.12, blue: 0.055, alpha: 1)
            accentColor = UIColor(red: 0.48, green: 0.18, blue: 0.06, alpha: 1)
            secondaryColor = UIColor(red: 0.38, green: 0.25, blue: 0.12, alpha: 1)
            showsBackgroundImage = false
            titleFontName = "gowun_batang"
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: safeSize, format: format).image {
            context in
            let bounds = CGRect(origin: .zero, size: safeSize)
            let cg = context.cgContext
            backgroundColors[0].setFill()
            cg.fill(bounds)

            if showsBackgroundImage, let backgroundImage {
                let sourceRatio = backgroundImage.size.width
                    / max(1, backgroundImage.size.height)
                let targetRatio = safeSize.width / safeSize.height
                let drawSize: CGSize
                if sourceRatio > targetRatio {
                    drawSize = CGSize(
                        width: safeSize.height * sourceRatio,
                        height: safeSize.height
                    )
                } else {
                    drawSize = CGSize(
                        width: safeSize.width,
                        height: safeSize.width / sourceRatio
                    )
                }
                backgroundImage.draw(
                    in: CGRect(
                        x: (safeSize.width - drawSize.width) / 2,
                        y: (safeSize.height - drawSize.height) / 2,
                        width: drawSize.width,
                        height: drawSize.height
                    ),
                    blendMode: .normal,
                    alpha: settings.endingInfoCardTheme == .caption ? 0.46 : 0.16
                )
            }

            let colors = backgroundColors.map(\.cgColor) as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0, 1]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: safeSize.width, y: safeSize.height),
                    options: []
                )
            }

            let scale = min(safeSize.width, safeSize.height) / 390
            let panelInset = 30 * scale
            let panel = bounds.insetBy(dx: panelInset, dy: panelInset * 1.25)
            let panelPath = UIBezierPath(
                roundedRect: panel,
                cornerRadius: 26 * scale
            )
            panelColor.setFill()
            panelPath.fill()
            secondaryColor.withAlphaComponent(0.62).setStroke()
            panelPath.lineWidth = max(1, 1.2 * scale)
            panelPath.stroke()

            if settings.endingInfoCardTheme == .treasureMap {
                cg.saveGState()
                cg.setStrokeColor(accentColor.withAlphaComponent(0.55).cgColor)
                cg.setLineWidth(max(1, 1.4 * scale))
                cg.setLineDash(phase: 0, lengths: [6 * scale, 5 * scale])
                cg.stroke(panel.insetBy(dx: 12 * scale, dy: 12 * scale))
                cg.restoreGState()
                UIImage(systemName: "safari.fill")?
                    .withTintColor(accentColor, renderingMode: .alwaysOriginal)
                    .draw(
                        in: CGRect(
                            x: panel.maxX - 54 * scale,
                            y: panel.minY + 22 * scale,
                            width: 28 * scale,
                            height: 28 * scale
                        )
                    )
            } else if settings.endingInfoCardTheme == .office {
                cg.setFillColor(accentColor.cgColor)
                cg.fill(
                    CGRect(
                        x: panel.minX,
                        y: panel.minY,
                        width: 7 * scale,
                        height: panel.height
                    )
                )
            }

            if settings.endingInfoCardTheme == .itinerary {
                Self.drawTravelItinerary(
                    data,
                    in: panel,
                    scale: scale,
                    textColor: textColor,
                    accentColor: accentColor,
                    secondaryColor: secondaryColor,
                    context: cg
                )
                return
            }
            if settings.endingInfoCardTheme == .landmark {
                Self.drawLandmarkJourney(
                    data,
                    in: panel,
                    scale: scale,
                    textColor: textColor,
                    accentColor: accentColor,
                    secondaryColor: secondaryColor,
                    context: cg
                )
                return
            }
            if settings.endingInfoCardTheme == .office {
                Self.drawOfficeReport(
                    data,
                    in: panel,
                    scale: scale,
                    textColor: textColor,
                    accentColor: accentColor,
                    secondaryColor: secondaryColor,
                    context: cg
                )
                return
            }

            let captionShadow: NSShadow? = {
                guard settings.endingInfoCardTheme == .caption else {
                    return nil
                }
                let shadow = NSShadow()
                shadow.shadowColor = captionShadowColor.withAlphaComponent(
                    CGFloat(settings.shadowOpacity)
                )
                shadow.shadowBlurRadius = 6 * scale
                shadow.shadowOffset = CGSize(width: 1.5 * scale, height: 2 * scale)
                return shadow
            }()

            let titleFont = titleFontName.map {
                Self.font(for: $0, size: 17 * scale)
            } ?? UIFont.systemFont(ofSize: 17 * scale, weight: .semibold)
            let title = "여행 기록" as NSString
            title.draw(
                at: CGPoint(x: panel.minX + 24 * scale, y: panel.minY + 25 * scale),
                withAttributes: [
                    .font: titleFont,
                    .foregroundColor: settings.endingInfoCardTheme == .caption
                        ? accentColor
                        : secondaryColor.withAlphaComponent(0.82),
                    .shadow: captionShadow ?? NSShadow()
                ]
            )

            let dateParagraph = NSMutableParagraphStyle()
            dateParagraph.alignment = .center
            (data.dateText as NSString).draw(
                in: CGRect(
                    x: panel.minX + 24 * scale,
                    y: panel.minY
                        + (settings.endingInfoCardTheme == .office ? 88 : 65)
                        * scale,
                    width: panel.width - 48 * scale,
                    height: 48 * scale
                ),
                withAttributes: [
                    .font: titleFontName.map {
                        Self.font(for: $0, size: 24 * scale)
                    } ?? UIFont.systemFont(ofSize: 24 * scale, weight: .bold),
                    .foregroundColor: accentColor,
                    .paragraphStyle: dateParagraph,
                    .shadow: captionShadow ?? NSShadow()
                ]
            )

            let routeRect = CGRect(
                x: panel.minX + 32 * scale,
                y: panel.minY
                    + (settings.endingInfoCardTheme == .office ? 154 : 126)
                    * scale,
                width: panel.width - 64 * scale,
                height: panel.height
                    - (settings.endingInfoCardTheme == .office ? 190 : 170)
                    * scale
            )
            if settings.endingInfoCardTheme == .treasureMap {
                Self.drawTreasureMapRoute(
                    data.stops,
                    in: routeRect,
                    scale: scale,
                    variation: settings.endingInfoCardVariation,
                    textColor: textColor,
                    accentColor: accentColor,
                    secondaryColor: secondaryColor,
                    context: cg
                )
                return
            }
            let route = NSMutableAttributedString()
            for (index, stop) in data.stops.enumerated() {
                if index > 0 {
                    let previous = data.stops[index - 1]
                    let symbolName = previous.countryCode == stop.countryCode
                        ? "car.fill"
                        : "airplane"
                    let attachment = NSTextAttachment()
                    attachment.image = UIImage(systemName: symbolName)?
                        .withTintColor(
                            secondaryColor,
                            renderingMode: .alwaysOriginal
                        )
                    attachment.bounds = CGRect(
                        x: 0,
                        y: -3 * scale,
                        width: 18 * scale,
                        height: 18 * scale
                    )
                    route.append(NSAttributedString(string: "  "))
                    route.append(NSAttributedString(attachment: attachment))
                    route.append(
                        NSAttributedString(
                            string: "\u{2060}\u{00A0}\u{2060}"
                        )
                    )
                }
                route.append(
                    NSAttributedString(
                        string: Self.unbreakableEndingInfoLabel(stop.label)
                    )
                )
            }

            var routeFontSize = 23 * scale
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.lineSpacing = 12 * scale
            while routeFontSize > 5 * scale {
                let routeFont = settings.endingInfoCardTheme == .caption
                    ? Self.font(
                        for: settings.fontName,
                        size: routeFontSize
                    )
                    : UIFont.systemFont(
                        ofSize: routeFontSize,
                        weight: .semibold
                    )
                route.addAttributes(
                    [
                        .font: routeFont,
                        .foregroundColor: textColor,
                        .paragraphStyle: paragraph,
                        .shadow: captionShadow ?? NSShadow()
                    ],
                    range: NSRange(location: 0, length: route.length)
                )
                let measured = route.boundingRect(
                    with: routeRect.size,
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                )
                let widestLabel = data.stops.enumerated().map { index, stop in
                    let labelWidth = (
                        Self.unbreakableEndingInfoLabel(stop.label) as NSString
                    )
                        .size(withAttributes: [.font: routeFont])
                        .width
                    return labelWidth + (index == 0 ? 0 : 24 * scale)
                }.max() ?? 0
                if measured.height <= routeRect.height,
                   widestLabel <= routeRect.width {
                    break
                }
                routeFontSize -= 1.5 * scale
            }
            route.draw(
                with: routeRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
        }
    }

    private static func endingInfoUIColor(hexString: String) -> UIColor? {
        var hex = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = Int(hex, radix: 16) else {
            return nil
        }
        return UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    private static func unbreakableEndingInfoLabel(_ label: String) -> String {
        let nonBreaking = label.replacingOccurrences(of: " ", with: "\u{00A0}")
        return nonBreaking.map(String.init).joined(separator: "\u{2060}")
    }

    private static func drawOfficeReport(
        _ data: EndingInfoPreviewData,
        in panel: CGRect,
        scale: CGFloat,
        textColor: UIColor,
        accentColor: UIColor,
        secondaryColor: UIColor,
        context: CGContext
    ) {
        let content = panel.insetBy(dx: 24 * scale, dy: 20 * scale)
        context.setFillColor(accentColor.cgColor)
        context.fill(
            CGRect(x: content.minX, y: content.minY, width: 5 * scale, height: 48 * scale)
        )
        Self.drawSingleLineText(
            "여행 기록 보고서",
            in: CGRect(
                x: content.minX + 14 * scale,
                y: content.minY,
                width: content.width * 0.62,
                height: 26 * scale
            ),
            fontSize: 19 * scale,
            minimumFontSize: 10 * scale,
            weight: .bold,
            color: accentColor,
            alignment: .left
        )
        Self.drawSingleLineText(
            "HANCLIP TRAVEL REPORT",
            in: CGRect(
                x: content.minX + 14 * scale,
                y: content.minY + 26 * scale,
                width: content.width * 0.62,
                height: 14 * scale
            ),
            fontSize: 7.5 * scale,
            minimumFontSize: 5 * scale,
            weight: .semibold,
            color: secondaryColor,
            alignment: .left
        )
        let documentNumber = String(
            abs(data.dateText.hashValue) % 100_000
        )
        Self.drawSingleLineText(
            "DOCUMENT  #\(documentNumber)",
            in: CGRect(
                x: content.midX,
                y: content.minY + 4 * scale,
                width: content.width / 2,
                height: 16 * scale
            ),
            fontSize: 7.5 * scale,
            minimumFontSize: 5 * scale,
            weight: .semibold,
            color: secondaryColor,
            alignment: .right
        )
        Self.drawSingleLineText(
            "PERIOD  \(data.dateText)",
            in: CGRect(
                x: content.midX,
                y: content.minY + 23 * scale,
                width: content.width / 2,
                height: 16 * scale
            ),
            fontSize: 8 * scale,
            minimumFontSize: 5 * scale,
            weight: .bold,
            color: textColor,
            alignment: .right
        )

        let summaryY = content.minY + 58 * scale
        context.setFillColor(accentColor.withAlphaComponent(0.08).cgColor)
        context.fill(
            CGRect(x: content.minX, y: summaryY, width: content.width, height: 30 * scale)
        )
        Self.drawSingleLineText(
            "방문 지역  \(data.stops.count)곳",
            in: CGRect(
                x: content.minX + 10 * scale,
                y: summaryY + 7 * scale,
                width: content.width * 0.45,
                height: 16 * scale
            ),
            fontSize: 9 * scale,
            minimumFontSize: 6 * scale,
            weight: .bold,
            color: accentColor,
            alignment: .left
        )
        Self.drawSingleLineText(
            "작성  HANCLIP",
            in: CGRect(
                x: content.midX,
                y: summaryY + 7 * scale,
                width: content.width / 2 - 10 * scale,
                height: 16 * scale
            ),
            fontSize: 8 * scale,
            minimumFontSize: 5 * scale,
            weight: .medium,
            color: secondaryColor,
            alignment: .right
        )

        let tableY = summaryY + 42 * scale
        let tableHeight = max(40 * scale, content.maxY - tableY)
        let headerHeight = min(22 * scale, tableHeight * 0.13)
        let numberWidth = content.width * 0.10
        let dateWidth = content.width * 0.22
        let transferWidth = content.width * 0.18
        let columns = [
            content.minX,
            content.minX + numberWidth,
            content.minX + numberWidth + dateWidth,
            content.maxX - transferWidth,
            content.maxX
        ]
        context.setFillColor(accentColor.cgColor)
        context.fill(
            CGRect(x: content.minX, y: tableY, width: content.width, height: headerHeight)
        )
        let headers = ["NO.", "DATE", "REGION", "MOVE"]
        for index in headers.indices {
            Self.drawSingleLineText(
                headers[index],
                in: CGRect(
                    x: columns[index] + 3 * scale,
                    y: tableY + 4 * scale,
                    width: columns[index + 1] - columns[index] - 6 * scale,
                    height: headerHeight - 6 * scale
                ),
                fontSize: 7.5 * scale,
                minimumFontSize: 5 * scale,
                weight: .bold,
                color: .white,
                alignment: index == 2 ? .left : .center
            )
        }

        let stops = data.stops
        let rowHeight = (tableHeight - headerHeight) / CGFloat(max(1, stops.count))
        for (index, stop) in stops.enumerated() {
            let y = tableY + headerHeight + CGFloat(index) * rowHeight
            if index.isMultiple(of: 2) {
                context.setFillColor(secondaryColor.withAlphaComponent(0.07).cgColor)
                context.fill(CGRect(x: content.minX, y: y, width: content.width, height: rowHeight))
            }
            context.setStrokeColor(secondaryColor.withAlphaComponent(0.22).cgColor)
            context.setLineWidth(max(0.5, 0.7 * scale))
            context.stroke(
                CGRect(x: content.minX, y: y, width: content.width, height: rowHeight)
            )
            let values = [
                String(format: "%02d", index + 1),
                stop.dateText,
                stop.label,
                index == 0
                    ? "시작"
                    : (stops[index - 1].countryCode == stop.countryCode ? "차량" : "항공")
            ]
            for column in values.indices {
                Self.drawSingleLineText(
                    values[column],
                    in: CGRect(
                        x: columns[column] + 4 * scale,
                        y: y + rowHeight * 0.28,
                        width: columns[column + 1] - columns[column] - 8 * scale,
                        height: rowHeight * 0.50
                    ),
                    fontSize: min(9.5 * scale, rowHeight * 0.32),
                    minimumFontSize: min(4.8 * scale, rowHeight * 0.22),
                    weight: column == 2 ? .semibold : .medium,
                    color: column == 2 ? textColor : secondaryColor,
                    alignment: column == 2 ? .left : .center
                )
            }
        }
    }

    private static func drawTravelItinerary(
        _ data: EndingInfoPreviewData,
        in panel: CGRect,
        scale: CGFloat,
        textColor: UIColor,
        accentColor: UIColor,
        secondaryColor: UIColor,
        context: CGContext
    ) {
        let headerHeight = min(panel.height * 0.23, 92 * scale)
        let headerRect = CGRect(
            x: panel.minX,
            y: panel.minY,
            width: panel.width,
            height: headerHeight
        )
        context.setFillColor(
            UIColor(red: 0.99, green: 0.91, blue: 0.90, alpha: 1).cgColor
        )
        context.fill(headerRect)

        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        centered.lineBreakMode = .byClipping
        ("여행 일정표" as NSString).draw(
            in: CGRect(
                x: panel.minX + 16 * scale,
                y: panel.minY + 14 * scale,
                width: panel.width - 32 * scale,
                height: 32 * scale
            ),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 23 * scale, weight: .bold),
                .foregroundColor: accentColor,
                .paragraphStyle: centered
            ]
        )
        ("TRAVEL SCHEDULE" as NSString).draw(
            in: CGRect(
                x: panel.minX + 16 * scale,
                y: panel.minY + 42 * scale,
                width: panel.width - 32 * scale,
                height: 16 * scale
            ),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 7.5 * scale, weight: .semibold),
                .foregroundColor: secondaryColor,
                .kern: 2.2 * scale,
                .paragraphStyle: centered
            ]
        )
        Self.drawSingleLineText(
            data.dateText,
            in: CGRect(
                x: panel.minX + 18 * scale,
                y: panel.minY + 61 * scale,
                width: panel.width - 36 * scale,
                height: 20 * scale
            ),
            fontSize: 10.5 * scale,
            minimumFontSize: 6.5 * scale,
            weight: .medium,
            color: textColor.withAlphaComponent(0.72),
            alignment: .center
        )

        let stops = data.stops
        guard !stops.isEmpty else { return }
        let routeRect = CGRect(
            x: panel.minX + 28 * scale,
            y: headerRect.maxY + 18 * scale,
            width: panel.width - 56 * scale,
            height: panel.maxY - headerRect.maxY - 40 * scale
        )
        let wide = routeRect.width > routeRect.height * 1.15
        let columnCount = min(stops.count, wide ? 5 : 3)
        let rowCount = Int(ceil(Double(stops.count) / Double(max(1, columnCount))))
        let columnWidth = routeRect.width / CGFloat(max(1, columnCount))
        let rowHeight = routeRect.height / CGFloat(max(1, rowCount))

        let points: [CGPoint] = stops.indices.map { index in
            let row = index / columnCount
            let position = index % columnCount
            let column = row.isMultiple(of: 2)
                ? position
                : columnCount - position - 1
            return CGPoint(
                x: routeRect.minX + columnWidth * (CGFloat(column) + 0.5),
                y: routeRect.minY + rowHeight * (CGFloat(row) + 0.45)
            )
        }

        if points.count > 1 {
            context.saveGState()
            context.setStrokeColor(secondaryColor.withAlphaComponent(0.82).cgColor)
            context.setLineWidth(max(5 * scale, min(12 * scale, rowHeight * 0.15)))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            let path = UIBezierPath()
            path.move(to: points[0])
            for point in points.dropFirst() { path.addLine(to: point) }
            path.stroke()
            context.restoreGState()
        }

        let badgeWidth = min(38 * scale, columnWidth * 0.62)
        let badgeHeight = min(16 * scale, rowHeight * 0.23)
        let labelHeight = min(25 * scale, rowHeight * 0.32)
        let iconNames = [
            "mappin.and.ellipse", "building.2.fill", "beach.umbrella.fill",
            "fork.knife", "camera.fill", "airplane.departure"
        ]
        for (index, stop) in stops.enumerated() {
            let point = points[index]
            let badge = CGRect(
                x: point.x - badgeWidth / 2,
                y: point.y - badgeHeight / 2,
                width: badgeWidth,
                height: badgeHeight
            )
            let badgePath = UIBezierPath(
                roundedRect: badge,
                cornerRadius: badgeHeight / 2
            )
            accentColor.setFill()
            badgePath.fill()
            Self.drawSingleLineText(
                stop.dateText,
                in: badge,
                fontSize: min(7.5 * scale, badgeHeight * 0.48),
                minimumFontSize: 5 * scale,
                weight: .bold,
                color: .white,
                alignment: .center
            )

            let iconSide = min(18 * scale, rowHeight * 0.23)
            UIImage(systemName: iconNames[index % iconNames.count])?
                .withTintColor(textColor.withAlphaComponent(0.78), renderingMode: .alwaysOriginal)
                .draw(
                    in: CGRect(
                        x: point.x - iconSide / 2,
                        y: badge.minY - iconSide - 4 * scale,
                        width: iconSide,
                        height: iconSide
                    )
                )

            Self.drawSingleLineText(
                stop.label,
                in: CGRect(
                    x: point.x - columnWidth * 0.47,
                    y: badge.maxY + 3 * scale,
                    width: columnWidth * 0.94,
                    height: labelHeight
                ),
                fontSize: min(11 * scale, labelHeight * 0.55),
                minimumFontSize: 5.5 * scale,
                weight: .semibold,
                color: textColor,
                alignment: .center
            )

            if index > 0,
               stops[index - 1].countryCode != stop.countryCode {
                let previous = points[index - 1]
                let midpoint = CGPoint(
                    x: (previous.x + point.x) / 2,
                    y: (previous.y + point.y) / 2
                )
                let side = min(14 * scale, rowHeight * 0.19)
                UIImage(systemName: "airplane")?
                    .withTintColor(accentColor, renderingMode: .alwaysOriginal)
                    .draw(
                        in: CGRect(
                            x: midpoint.x - side / 2,
                            y: midpoint.y - side / 2,
                            width: side,
                            height: side
                        )
                    )
            }
        }
    }

    private static func drawLandmarkJourney(
        _ data: EndingInfoPreviewData,
        in panel: CGRect,
        scale: CGFloat,
        textColor: UIColor,
        accentColor: UIColor,
        secondaryColor: UIColor,
        context: CGContext
    ) {
        let border = panel.insetBy(dx: 10 * scale, dy: 10 * scale)
        let borderPath = UIBezierPath(
            roundedRect: border,
            cornerRadius: 18 * scale
        )
        secondaryColor.withAlphaComponent(0.62).setStroke()
        borderPath.lineWidth = max(1, 1.4 * scale)
        borderPath.stroke()

        let stops = data.stops
        guard !stops.isEmpty else { return }
        let first = stops.first?.label ?? "여행"
        let last = stops.last?.label ?? first
        let title = first == last
            ? "\(first) 여행"
            : "\(first) · \(last) 여행"
        Self.drawSingleLineText(
            title,
            in: CGRect(
                x: panel.minX + 28 * scale,
                y: panel.minY + 18 * scale,
                width: panel.width - 56 * scale,
                height: 34 * scale
            ),
            fontSize: 23 * scale,
            minimumFontSize: 10 * scale,
            weight: .bold,
            color: accentColor,
            alignment: .center
        )
        Self.drawSingleLineText(
            data.dateText,
            in: CGRect(
                x: panel.minX + 30 * scale,
                y: panel.minY + 49 * scale,
                width: panel.width - 60 * scale,
                height: 18 * scale
            ),
            fontSize: 9.5 * scale,
            minimumFontSize: 6 * scale,
            weight: .medium,
            color: secondaryColor,
            alignment: .center
        )

        let ornamentSide = 18 * scale
        for x in [panel.minX + 24 * scale, panel.maxX - 24 * scale - ornamentSide] {
            UIImage(systemName: "light.beacon.max.fill")?
                .withTintColor(secondaryColor, renderingMode: .alwaysOriginal)
                .draw(
                    in: CGRect(
                        x: x,
                        y: panel.minY + 22 * scale,
                        width: ornamentSide,
                        height: ornamentSide
                    )
                )
        }

        let routeRect = CGRect(
            x: panel.minX + 30 * scale,
            y: panel.minY + 82 * scale,
            width: panel.width - 60 * scale,
            height: panel.height - 112 * scale
        )
        let wide = routeRect.width > routeRect.height * 1.12
        let columnCount = min(stops.count, wide ? 4 : 3)
        let rowCount = Int(ceil(Double(stops.count) / Double(max(1, columnCount))))
        let columnWidth = routeRect.width / CGFloat(max(1, columnCount))
        let rowHeight = routeRect.height / CGFloat(max(1, rowCount))
        let points: [CGPoint] = stops.indices.map { index in
            let row = index / columnCount
            let position = index % columnCount
            let column = row.isMultiple(of: 2)
                ? position
                : columnCount - position - 1
            return CGPoint(
                x: routeRect.minX + columnWidth * (CGFloat(column) + 0.5),
                y: routeRect.minY + rowHeight * (CGFloat(row) + 0.48)
            )
        }

        if points.count > 1 {
            context.saveGState()
            context.setStrokeColor(secondaryColor.withAlphaComponent(0.68).cgColor)
            context.setLineWidth(max(1.3, 2.1 * scale))
            context.setLineCap(.round)
            context.setLineDash(phase: 0, lengths: [4 * scale, 5.5 * scale])
            let path = UIBezierPath()
            path.move(to: points[0])
            for point in points.dropFirst() { path.addLine(to: point) }
            path.stroke()
            context.restoreGState()
        }

        for (index, stop) in stops.enumerated() {
            let point = points[index]
            let landmark = Self.landmarkDescriptor(for: stop.label)
            let iconSide = min(34 * scale, rowHeight * 0.38, columnWidth * 0.42)
            let iconRect = CGRect(
                x: point.x - iconSide / 2,
                y: point.y - iconSide * 0.82,
                width: iconSide,
                height: iconSide
            )
            context.setFillColor(
                UIColor(red: 1, green: 0.97, blue: 0.91, alpha: 0.96).cgColor
            )
            context.fillEllipse(in: iconRect.insetBy(dx: -5 * scale, dy: -5 * scale))
            if let emoji = landmark.emoji {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                (emoji as NSString).draw(
                    in: iconRect,
                    withAttributes: [
                        .font: UIFont.systemFont(ofSize: iconSide * 0.78),
                        .paragraphStyle: paragraph
                    ]
                )
            } else {
                UIImage(systemName: landmark.symbol)?
                    .withTintColor(accentColor, renderingMode: .alwaysOriginal)
                    .draw(in: iconRect)
            }

            let labelWidth = columnWidth * 0.92
            Self.drawSingleLineText(
                stop.label,
                in: CGRect(
                    x: point.x - labelWidth / 2,
                    y: iconRect.maxY + 4 * scale,
                    width: labelWidth,
                    height: 17 * scale
                ),
                fontSize: min(10.5 * scale, rowHeight * 0.15),
                minimumFontSize: 5.2 * scale,
                weight: .bold,
                color: textColor,
                alignment: .center
            )
            Self.drawSingleLineText(
                landmark.name,
                in: CGRect(
                    x: point.x - labelWidth / 2,
                    y: iconRect.maxY + 18 * scale,
                    width: labelWidth,
                    height: 15 * scale
                ),
                fontSize: min(7.5 * scale, rowHeight * 0.105),
                minimumFontSize: 4.5 * scale,
                weight: .medium,
                color: secondaryColor,
                alignment: .center
            )

            let markerSide = 9 * scale
            context.setFillColor(accentColor.cgColor)
            context.fillEllipse(
                in: CGRect(
                    x: point.x - markerSide / 2,
                    y: point.y - markerSide / 2,
                    width: markerSide,
                    height: markerSide
                )
            )
        }
    }

    private static func landmarkDescriptor(
        for label: String
    ) -> (symbol: String, name: String, emoji: String?) {
        let value = label.lowercased()
        let matches: [(
            keys: [String], symbol: String, name: String, emoji: String?
        )] = [
            (["서울", "seoul"], "antenna.radiowaves.left.and.right", "남산서울타워", "🗼"),
            (["제주", "jeju"], "mountain.2.fill", "한라산·성산일출봉", "🌋"),
            (["부산", "busan"], "water.waves", "광안대교·해동용궁사", "🌉"),
            (["인천", "incheon"], "airplane", "인천대교·송도", "🌉"),
            (["경주", "gyeongju"], "building.columns.fill", "불국사·첨성대", "🏯"),
            (["전주", "jeonju"], "house.lodge.fill", "전주한옥마을", "🏘️"),
            (["강릉", "gangneung"], "water.waves", "경포대", "🌊"),
            (["속초", "sokcho"], "mountain.2.fill", "설악산", "⛰️"),
            (["수원", "suwon"], "shield.lefthalf.filled", "수원화성", "🏰"),
            (["여수", "yeosu"], "water.waves", "여수해상케이블카", "🚠"),
            (["안동", "andong"], "house.lodge.fill", "하회마을", "🏘️"),
            (["대구", "daegu"], "mountain.2.fill", "팔공산", "⛰️"),
            (["대전", "daejeon"], "atom", "엑스포과학공원", "🔭"),
            (["광주", "gwangju"], "building.columns.fill", "국립아시아문화전당", "🏛️"),
            (["파리", "paris"], "building.columns.fill", "Eiffel Tower", "🗼"),
            (["런던", "london"], "clock.fill", "Big Ben·Tower Bridge", "🕰️"),
            (["뉴욕", "new york"], "person.fill", "Statue of Liberty", "🗽"),
            (["도쿄", "tokyo"], "antenna.radiowaves.left.and.right", "Tokyo Tower·Sensoji", "🗼"),
            (["교토", "kyoto"], "torii.gate", "Fushimi Inari", "⛩️"),
            (["오사카", "osaka"], "building.columns.fill", "Osaka Castle", "🏯"),
            (["나라", "nara"], "leaf.fill", "Todaiji·Nara Park", "🦌"),
            (["삿포로", "sapporo"], "snowflake", "Sapporo Clock Tower", "❄️"),
            (["후쿠오카", "fukuoka"], "building.2.fill", "Fukuoka Tower", "🗼"),
            (["오키나와", "okinawa"], "water.waves", "Shurijo·Blue Cave", "🏝️"),
            (["로마", "rome", "roma"], "building.columns.fill", "Colosseum", "🏛️"),
            (["베네치아", "venice", "venezia"], "ferry.fill", "Grand Canal", "🚤"),
            (["피렌체", "florence", "firenze"], "building.columns.fill", "Florence Cathedral", "⛪"),
            (["바르셀로나", "barcelona"], "building.columns.fill", "Sagrada Familia", "⛪"),
            (["마드리드", "madrid"], "crown.fill", "Royal Palace", "🏰"),
            (["리스본", "lisbon"], "tram.fill", "Belém Tower", "🚋"),
            (["암스테르담", "amsterdam"], "bicycle", "Canals·Windmills", "🚲"),
            (["베를린", "berlin"], "building.columns.fill", "Brandenburg Gate", "🏛️"),
            (["프라하", "prague", "praha"], "clock.fill", "Charles Bridge", "🏰"),
            (["비엔나", "vienna", "wien"], "music.note", "Schönbrunn Palace", "🎼"),
            (["아테네", "athens"], "building.columns.fill", "Acropolis", "🏛️"),
            (["이스탄불", "istanbul"], "moon.stars.fill", "Hagia Sophia", "🕌"),
            (["취리히", "zurich"], "mountain.2.fill", "Lake Zurich·Alps", "🏔️"),
            (["클락", "clark"], "airplane", "Clark International Airport", "✈️"),
            (["마닐라", "manila"], "building.columns.fill", "Intramuros", "🏰"),
            (["세부", "cebu"], "water.waves", "Magellan's Cross", "🏝️"),
            (["보라카이", "boracay"], "beach.umbrella.fill", "White Beach", "🏖️"),
            (["방콕", "bangkok"], "building.columns.fill", "Grand Palace", "🛕"),
            (["푸껫", "phuket"], "water.waves", "Phang Nga Bay", "🏝️"),
            (["치앙마이", "chiang mai"], "building.columns.fill", "Doi Suthep", "🛕"),
            (["싱가포르", "singapore"], "water.waves", "Marina Bay·Merlion", "🌆"),
            (["쿠알라룸푸르", "kuala lumpur"], "building.2.fill", "Petronas Towers", "🏙️"),
            (["발리", "bali"], "water.waves", "Uluwatu·Tanah Lot", "🏝️"),
            (["하노이", "hanoi"], "building.columns.fill", "Hoan Kiem Lake", "🏯"),
            (["호찌민", "ho chi minh", "saigon"], "building.2.fill", "Central Post Office", "🏛️"),
            (["다낭", "da nang", "danang"], "water.waves", "Dragon Bridge", "🐉"),
            (["홍콩", "hong kong"], "building.2.fill", "Victoria Harbour", "🌃"),
            (["타이베이", "taipei"], "building.2.fill", "Taipei 101", "🏙️"),
            (["시드니", "sydney"], "theatermasks.fill", "Sydney Opera House", "🎭"),
            (["멜버른", "melbourne"], "tram.fill", "Flinders Street", "🚋"),
            (["오클랜드", "auckland"], "antenna.radiowaves.left.and.right", "Sky Tower", "🗼"),
            (["로스앤젤레스", "los angeles"], "film.fill", "Hollywood Sign", "🎬"),
            (["샌프란시스코", "san francisco"], "water.waves", "Golden Gate Bridge", "🌉"),
            (["라스베이거스", "las vegas"], "sparkles", "The Strip", "🎰"),
            (["워싱턴", "washington"], "building.columns.fill", "U.S. Capitol", "🏛️"),
            (["시카고", "chicago"], "building.2.fill", "Cloud Gate", "🌆"),
            (["밴쿠버", "vancouver"], "mountain.2.fill", "Canada Place", "🏔️"),
            (["토론토", "toronto"], "antenna.radiowaves.left.and.right", "CN Tower", "🗼"),
            (["리우", "rio de janeiro", "rio"], "figure.arms.open", "Christ the Redeemer", "⛰️"),
            (["칸쿤", "cancun"], "water.waves", "Caribbean Beach", "🏖️"),
            (["두바이", "dubai"], "building.2.fill", "Burj Khalifa", "🏙️"),
            (["아부다비", "abu dhabi"], "moon.stars.fill", "Sheikh Zayed Mosque", "🕌"),
            (["카이로", "cairo"], "triangle.fill", "Pyramids of Giza", "🔺")
        ]
        if let match = matches.first(where: { item in
            item.keys.contains(where: value.contains)
        }) {
            return (match.symbol, match.name, match.emoji)
        }
        return ("building.2.fill", "Local Landmark", "📍")
    }

    private static func drawSingleLineText(
        _ text: String,
        in rect: CGRect,
        fontSize: CGFloat,
        minimumFontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        alignment: NSTextAlignment,
        fontName: String? = nil
    ) {
        let value = text.replacingOccurrences(of: " ", with: "\u{00A0}") as NSString
        var size = fontSize
        var font = fontName.map {
            Self.font(for: $0, size: size, weight: weight)
        } ?? UIFont.systemFont(ofSize: size, weight: weight)
        while size > minimumFontSize,
              value.size(withAttributes: [.font: font]).width > rect.width {
            size -= max(0.5, fontSize * 0.04)
            font = fontName.map {
                Self.font(for: $0, size: size, weight: weight)
            } ?? UIFont.systemFont(ofSize: size, weight: weight)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byClipping
        value.draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
        )
    }

    private static func drawTreasureMapRoute(
        _ stops: [EndingInfoRouteStop],
        in rect: CGRect,
        scale: CGFloat,
        variation: Int,
        textColor: UIColor,
        accentColor: UIColor,
        secondaryColor: UIColor,
        context: CGContext
    ) {
        guard !stops.isEmpty, rect.width > 0, rect.height > 0 else { return }
        let count = stops.count
        let usableHeight = rect.height * 0.78
        let top = rect.minY + rect.height * 0.10
        let points: [CGPoint] = stops.indices.map { index in
            let progress = count == 1
                ? 0.5
                : CGFloat(index) / CGFloat(count - 1)
            let phase = CGFloat(variation % 9) * 0.42
            let direction: CGFloat = variation.isMultiple(of: 2) ? 1 : -1
            let wave = sin(progress * .pi * 2.4 - .pi / 2 + phase)
            return CGPoint(
                x: rect.midX + wave * rect.width * 0.28 * direction,
                y: top + progress * usableHeight
            )
        }

        if points.count > 1 {
            context.saveGState()
            context.setStrokeColor(secondaryColor.withAlphaComponent(0.82).cgColor)
            context.setLineWidth(max(1.4, 2.2 * scale))
            context.setLineCap(.round)
            context.setLineDash(
                phase: 0,
                lengths: [4.5 * scale, 6.5 * scale]
            )
            for index in 0..<(points.count - 1) {
                let start = points[index]
                let end = points[index + 1]
                let vertical = (end.y - start.y) * 0.50
                let path = UIBezierPath()
                path.move(to: start)
                path.addCurve(
                    to: end,
                    controlPoint1: CGPoint(x: start.x, y: start.y + vertical),
                    controlPoint2: CGPoint(x: end.x, y: end.y - vertical)
                )
                path.stroke()

                let midpoint = CGPoint(
                    x: (start.x + end.x) / 2,
                    y: (start.y + end.y) / 2
                )
                let symbolName = stops[index].countryCode
                    == stops[index + 1].countryCode
                    ? "car.fill"
                    : "airplane"
                let symbolSize = 14 * scale
                UIImage(systemName: symbolName)?
                    .withTintColor(accentColor, renderingMode: .alwaysOriginal)
                    .draw(
                        in: CGRect(
                            x: midpoint.x - symbolSize / 2,
                            y: midpoint.y - symbolSize / 2,
                            width: symbolSize,
                            height: symbolSize
                        )
                    )
            }
            context.restoreGState()
        }

        let fontSize = max(8 * scale, min(15 * scale, 34 * scale / sqrt(CGFloat(count))))
        for (index, stop) in stops.enumerated() {
            let point = points[index]
            let markerSize = index == 0 ? 18 * scale : 11 * scale
            if index == 0 {
                let xFont = UIFont.systemFont(
                    ofSize: markerSize,
                    weight: .black
                )
                ("×" as NSString).draw(
                    at: CGPoint(
                        x: point.x - markerSize * 0.36,
                        y: point.y - markerSize * 0.68
                    ),
                    withAttributes: [
                        .font: xFont,
                        .foregroundColor: accentColor
                    ]
                )
            } else {
                context.setFillColor(accentColor.cgColor)
                context.fillEllipse(
                    in: CGRect(
                        x: point.x - markerSize / 2,
                        y: point.y - markerSize / 2,
                        width: markerSize,
                        height: markerSize
                    )
                )
                context.setFillColor(panelColorForTreasureMarker.cgColor)
                context.fillEllipse(
                    in: CGRect(
                        x: point.x - markerSize * 0.20,
                        y: point.y - markerSize * 0.20,
                        width: markerSize * 0.40,
                        height: markerSize * 0.40
                    )
                )
            }

            let labelWidth = rect.width * 0.45
            let prefersRight = point.x <= rect.midX
            let labelX = prefersRight
                ? min(rect.maxX - labelWidth, point.x + 9 * scale)
                : max(rect.minX, point.x - labelWidth - 9 * scale)
            let labelRect = CGRect(
                x: labelX,
                y: point.y - 11 * scale,
                width: labelWidth,
                height: 28 * scale
            )
            Self.drawSingleLineText(
                stop.label,
                in: labelRect,
                fontSize: fontSize,
                minimumFontSize: max(4.5 * scale, fontSize * 0.55),
                weight: .semibold,
                color: textColor,
                alignment: .center,
                fontName: "maruburi"
            )
        }
    }

    private static var panelColorForTreasureMarker: UIColor {
        UIColor(red: 0.95, green: 0.84, blue: 0.61, alpha: 1)
    }

}
