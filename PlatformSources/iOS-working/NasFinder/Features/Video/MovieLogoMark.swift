import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum MovieMarkPlatform: String, Codable, CaseIterable, Identifiable, Sendable {
    case custom, hanclip, instagram, facebook, youtube, blog, kakaoTalk, x, phone, homepage
    var id: Self { self }
    var title: String {
        switch self {
        case .custom: "내 로고"
        case .hanclip: "HanClip"
        case .instagram: "Instagram"
        case .facebook: "Facebook"
        case .youtube: "YouTube"
        case .blog: "블로그"
        case .kakaoTalk: "카카오톡"
        case .x: "X"
        case .phone: "전화"
        case .homepage: "홈페이지"
        }
    }
    var imageName: String? {
        switch self {
        case .custom: nil
        case .hanclip: "MovieHanClipLogo"
        case .instagram: "CopyrightInstagram"
        case .facebook: "CopyrightFacebook"
        case .youtube: "CopyrightYouTube"
        case .blog: "CopyrightBlog"
        case .kakaoTalk: "CopyrightKakaoTalk"
        case .x: "CopyrightX"
        case .phone: "CopyrightTelephone"
        case .homepage: "CopyrightHomepage"
        }
    }
}

struct MovieLogoMark: Codable, Equatable, Sendable {
    enum ColorMode: String, Codable, CaseIterable { case original = "원래 색", gray = "회색", tint = "지정 색" }
    var enabled = false
    var platform = MovieMarkPlatform.custom
    var addresses: [String: String] = [:]
    var showsIcon: Bool?
    var showsAddress: Bool?
    var png: Data?
    var imageID: UUID?
    var column = 4
    var row = 4
    var scale = 1.0
    var colorMode = ColorMode.original
    var iconColor = "#FFFFFF"
    var textColor = "#FFFFFF"
    var shadowColor = "#000000"
    var shadowOpacity = 0.65

    var address: String {
        get { addresses[platform.rawValue] ?? "" }
        set { addresses[platform.rawValue] = String(newValue.prefix(200)) }
    }
    var isVisible: Bool {
        enabled && ((showsIcon != false && (platform != .custom || png != nil)) || (showsAddress != false && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
    }
    var previewKey: String {
        [platform.rawValue, String(showsIcon != false), String(showsAddress != false), address, imageID?.uuidString ?? "", String(column), String(row), String(scale),
         colorMode.rawValue, iconColor, textColor, shadowColor, String(shadowOpacity)].joined(separator: "|")
    }

    /// Both AVPlayer and the saved movie use this one bitmap in the same output coordinates.
    @MainActor
    func bitmap(in canvas: CGSize) -> (image: CGImage, frame: CGRect)? {
        guard isVisible, canvas.width > 0, canvas.height > 0 else { return nil }
        let unit = min(canvas.width, canvas.height) / 390 * min(2.5, max(0.5, scale))
        let icon: UIImage?
        if showsIcon == false { icon = nil }
        else if platform == .custom { icon = png.flatMap { UIImage(data: $0) } }
        else if let name = platform.imageName { icon = UIImage(named: name) }
        else { icon = UIImage(systemName: "movieclapper.fill") }
        let label = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (showsAddress == false ? "" : label) as NSString
        let font = UIFont.systemFont(ofSize: 14 * unit, weight: .semibold)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor(CaptionColorUtil.color(fromHex: shadowColor)).withAlphaComponent(min(1, max(0, shadowOpacity)))
        shadow.shadowBlurRadius = 2 * unit
        shadow.shadowOffset = CGSize(width: 0, height: unit)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(CaptionColorUtil.color(fromHex: textColor)), .shadow: shadow]
        let pad = ceil(3 * unit)
        let iconHeight: CGFloat = icon == nil ? 0 : 26 * unit
        let iconWidth = icon.map { min(100 * unit, iconHeight * $0.size.width / max(1, $0.size.height)) } ?? 0
        let gap: CGFloat = icon != nil && title.length > 0 ? 5 * unit : 0
        let inset = min(canvas.width, canvas.height) * 0.035
        let textLimit = max(1, canvas.width - 2 * inset - iconWidth - gap - pad * 2)
        let textSize = title.boundingRect(with: CGSize(width: textLimit, height: 2 * font.lineHeight),
                                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs, context: nil).integral.size
        let size = CGSize(width: ceil(pad * 2 + iconWidth + gap + textSize.width),
                          height: ceil(pad * 2 + max(iconHeight, textSize.height)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            if let icon {
                let original = icon.size
                let fit = min(iconWidth / max(1, original.width), iconHeight / max(1, original.height))
                let target = CGSize(width: original.width * fit, height: original.height * fit)
                let rect = CGRect(x: pad + (iconWidth - target.width) / 2, y: (size.height - target.height) / 2,
                                  width: target.width, height: target.height)
                switch colorMode {
                case .original: icon.draw(in: rect)
                case .gray: icon.withTintColor(.systemGray, renderingMode: .alwaysOriginal).draw(in: rect)
                case .tint: icon.withTintColor(UIColor(CaptionColorUtil.color(fromHex: iconColor)), renderingMode: .alwaysOriginal).draw(in: rect)
                }
            }
            title.draw(with: CGRect(x: pad + iconWidth + gap, y: (size.height - textSize.height) / 2,
                                    width: textSize.width, height: textSize.height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                       attributes: attrs, context: nil)
        }
        guard let pixels = image.cgImage else { return nil }
        let x = inset + max(0, canvas.width - 2 * inset - size.width) * CGFloat(min(4, max(0, column))) / 4
        let y = inset + max(0, canvas.height - 2 * inset - size.height) * CGFloat(min(4, max(0, row))) / 4
        return (pixels, CGRect(origin: CGPoint(x: x, y: y), size: size))
    }
}

struct MovieLogoImage: Transferable, Sendable {
    let png: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { item in try Self(reading: item.file) }
    }

    init(reading url: URL) throws {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: 512, kCGImageSourceShouldCacheImmediately: true]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CFDataCreateMutable(nil, 0),
              let encoder = CGImageDestinationCreateWithData(destination, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else { throw CocoaError(.fileWriteUnknown) }
        png = destination as Data
    }
}

struct MovieMarkPositionGrid: View {
    @Binding var column: Int
    @Binding var row: Int
    var body: some View {
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            ForEach(0..<5, id: \.self) { r in
                GridRow {
                    ForEach(0..<5, id: \.self) { c in
                        let selected = row == r && column == c
                        Button { row = r; column = c } label: {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle").frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(selected ? MoviePalette.teal : .secondary).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel("위에서 " + String(r + 1) + "번째, 왼쪽에서 " + String(c + 1) + "번째")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
        }
    }
}

private struct MoviePrivateOwner: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var moviePrivateOwner: Bool {
        get { self[MoviePrivateOwner.self] }
        set { self[MoviePrivateOwner.self] = newValue }
    }
}

struct MovieLogoOptions: View {
    @EnvironmentObject private var inbox: SharedInboxStore
    @Environment(\.moviePrivateOwner) private var privateProject


    private var localImages: [SharedInboxRecord] {
        let privateFiles = PrivateScope(records: inbox.allRecords)
        return inbox.records.filter {
            !$0.isDirectory && (privateProject && PrivacyMode.currentlyActive || !privateFiles.contains($0))
                && (UTType(filenameExtension: ($0.originalFilename as NSString).pathExtension)?.conforms(to: .image) == true)
        }
    }

    @Binding var logo: MovieLogoMark
    @Binding var loading: Bool
    @State private var photo: PhotosPickerItem?
    @State private var pickingFile = false
    @State private var issue: String?
    @State private var adjustingPosition = false

    var body: some View {
        Section {
            Toggle("로고·주소 표시", isOn: $logo.enabled)
            if logo.enabled {
                Toggle("아이콘 표시", isOn: Binding(get: { logo.showsIcon != false }, set: { logo.showsIcon = $0 }))
                Toggle("주소 표시", isOn: Binding(get: { logo.showsAddress != false }, set: { logo.showsAddress = $0 }))
                Picker("플랫폼", selection: $logo.platform) { ForEach(MovieMarkPlatform.allCases) { Text($0.title).tag($0) } }
                if logo.platform == .custom {
                    if let data = logo.png, let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 66).accessibilityLabel("선택한 로고")
                    }
                    PhotosPicker(selection: $photo, matching: .images) { Label("사진에서 로고 선택", systemImage: "photo") }
                    NavigationLink {
                        MovieLocalLogoPicker(images: localImages) { row in
                            guard localImages.contains(where: { $0.id == row.id }) else { return }
                            do { accept(try MovieLogoImage(reading: SharedInbox.fileURL(for: row))) }
                            catch { issue = "폰하드 이미지를 읽을 수 없습니다." }
                        }
                    } label: { Label("폰하드에서 로고 선택", systemImage: "internaldrive") }
                    Button("파일에서 로고 선택", systemImage: "folder") { pickingFile = true }
                    if logo.png != nil { Button("로고 이미지 제거", role: .destructive) { logo.png = nil; logo.imageID = nil } }
                }
                TextField("표시할 주소 또는 이름", text: $logo.address).textInputAutocapitalization(.never).autocorrectionDisabled()
                LabeledContent("크기", value: logo.scale.formatted(.percent))
                Slider(value: $logo.scale, in: 0.5...2.5, step: 0.1).accessibilityLabel("로고 크기")
                DisclosureGroup("로고 위치", isExpanded: $adjustingPosition) { MovieMarkPositionGrid(column: $logo.column, row: $logo.row) }
                DisclosureGroup("색상과 그림자") {
                    Picker("아이콘 색", selection: $logo.colorMode) { ForEach([MovieLogoMark.ColorMode.original, .gray, .tint], id: \.self) { Text($0.rawValue).tag($0) } }
                    if logo.colorMode == .tint { InlineColorPickerView(hexColor: $logo.iconColor) }
                    DisclosureGroup("주소 글자색") { InlineColorPickerView(hexColor: $logo.textColor) }
                    DisclosureGroup("그림자 색") { InlineColorPickerView(hexColor: $logo.shadowColor) }
                    Slider(value: $logo.shadowOpacity, in: 0...1).accessibilityLabel("그림자 진하기")
                }
                if loading { ProgressView("로고 준비 중") }
                if let issue { Text(issue).foregroundStyle(.secondary).font(.footnote) }
            }
        } header: { Text("로고와 주소") }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                var coordinationError: NSError?
                var normalized: Result<MovieLogoImage, Error>?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { item in
                    normalized = Result { try MovieLogoImage(reading: item) }
                }
                if let coordinationError { throw coordinationError }
                guard let normalized else { throw CocoaError(.fileReadUnknown) }
                accept(try normalized.get())
            } catch { issue = "선택한 이미지 파일을 읽을 수 없습니다." }
        }
        .task(id: photo) {
            guard let item = photo else { return }
            loading = true
            defer { if photo == item { loading = false } }
            do {
                guard let data = try await item.loadTransferable(type: MovieLogoImage.self) else { throw CocoaError(.fileReadCorruptFile) }
                try Task.checkCancellation()
                accept(data)
            } catch { if !Task.isCancelled { issue = "선택한 사진을 불러올 수 없습니다." } }
        }
    }

    private func accept(_ image: MovieLogoImage) {
        logo.png = image.png
        logo.imageID = UUID()
        issue = nil
    }
}

private struct MovieLocalLogoPicker: View {
    let images: [SharedInboxRecord]
    let selected: (SharedInboxRecord) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List(images) { row in
            Button(row.originalFilename) { selected(row); dismiss() }
                .accessibilityIdentifier("movieLogo-" + row.originalFilename)
        }
        .overlay { if images.isEmpty { ContentUnavailableView("선택할 이미지가 없습니다", systemImage: "photo") } }
        .navigationTitle("로고 이미지 선택").navigationBarTitleDisplayMode(.inline)
    }
}
