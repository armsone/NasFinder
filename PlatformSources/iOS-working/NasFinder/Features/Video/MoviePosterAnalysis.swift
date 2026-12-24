import AVFoundation
import UIKit
@preconcurrency import Vision

private struct AnalyzedPosterFrame {
    let data: Data
    let timeSeconds: Double
    let deviceScore: Double
    let hanClipScore: Double
    let featurePrint: VNFeaturePrintObservation?
}

/// 한클립의 두 로컬 점수와 Vision 특징 거리로 중복 장면을 피한다.
enum PosterCandidateGenerator {
    static func candidates(url: URL, duration: Double, generation: Int, count: Int,
                           excluding previous: [PosterCandidate] = [], currentPoster: Data? = nil) async -> [PosterCandidate] {
        guard count > 0 else { return [] }
        let handle = url.startAccessingSecurityScopedResource()
        defer { if handle { url.stopAccessingSecurityScopedResource() } }
        let frames = await analyzePosterFrames(from: AVURLAsset(url: url), duration: duration,
            excludedPosterData: previous.map(\.data) + [currentPoster].compactMap { $0 },
            excludedTimes: previous.map(\.time), generation: generation)
        let device = selectDiverseFrames(from: frames, count: (count + 1) / 2, score: \.deviceScore, alreadySelected: [])
        let selectedTimes = Set(device.map(\.timeSeconds))
        let local = selectDiverseFrames(from: frames.filter { !selectedTimes.contains($0.timeSeconds) },
            count: count - device.count, score: \.hanClipScore, alreadySelected: device)
        return device.map { PosterCandidate(data: $0.data, time: $0.timeSeconds, score: $0.deviceScore, engine: "기기 추천") }
            + local.map { PosterCandidate(data: $0.data, time: $0.timeSeconds, score: $0.hanClipScore, engine: "한클립 추천") }
    }

    private nonisolated static func analyzePosterFrames(
        from asset: AVAsset,
        duration: Double,
        excludedPosterData: [Data],
        excludedTimes: [Double],
        generation: Int
    ) async -> [AnalyzedPosterFrame] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 1_080)
        generator.requestedTimeToleranceBefore = CMTime(
            seconds: 0.35,
            preferredTimescale: 600
        )
        generator.requestedTimeToleranceAfter = CMTime(
            seconds: 0.35,
            preferredTimescale: 600
        )

        let safeDuration = max(duration, 0)
        let sampleCount = 36
        let phase = Double(max(0, generation % 17)) * 0.011
        let samplingPositions = (0..<sampleCount).map { index in
            let base = (Double(index) + 0.5) / Double(sampleCount)
            return 0.02 + (base + phase).truncatingRemainder(
                dividingBy: 1
            ) * 0.96
        }.sorted()
        let rawCandidates = safeDuration > 0
            ? samplingPositions.map { safeDuration * $0 }
            : [0]
        var visitedTimes: Set<Int64> = []
        var candidates: [AnalyzedPosterFrame] = []
        let excludedFeaturePrints: [VNFeaturePrintObservation] =
            excludedPosterData.compactMap { data in
            guard let image = UIImage(data: data)?.cgImage else { return nil }
            return featurePrint(for: image)
        }
        let excludedTimeDistance = max(0.35, safeDuration * 0.012)

        for seconds in rawCandidates {
            if Task.isCancelled { return [] }
            let time = CMTime(
                seconds: max(0, seconds),
                preferredTimescale: 600
            )
            guard visitedTimes.insert(time.value).inserted,
                  let cgImage = try? await generator.image(at: time).image,
                  let data = UIImage(cgImage: cgImage)
                    .jpegData(compressionQuality: 0.84)
            else { continue }

            let scores = posterAIScores(for: cgImage)
            let candidateFeaturePrint = featurePrint(for: cgImage)
            let isExcludedTime = excludedTimes.contains {
                abs($0 - seconds) < excludedTimeDistance
            }
            let closestExcludedDistance = candidateFeaturePrint.flatMap {
                minimumFeatureDistance(
                    from: $0,
                    to: excludedFeaturePrints
                )
            }
            guard !isExcludedTime else { continue }
            let featureDistance = closestExcludedDistance ?? 0.35
            let exclusionBonus = min(featureDistance, 0.8) * 90
            let similarityPenalty = featureDistance < 0.075 ? 210.0 : 0
            candidates.append(
                AnalyzedPosterFrame(
                    data: data,
                    timeSeconds: seconds,
                    deviceScore: scores.device
                        + exclusionBonus - similarityPenalty,
                    hanClipScore: scores.hanClip
                        + exclusionBonus - similarityPenalty,
                    featurePrint: candidateFeaturePrint
                )
            )
        }
        return candidates
    }

    private nonisolated static func selectDiverseFrames(
        from candidates: [AnalyzedPosterFrame],
        count: Int,
        score: KeyPath<AnalyzedPosterFrame, Double>,
        alreadySelected: [AnalyzedPosterFrame]
    ) -> [AnalyzedPosterFrame] {
        var remaining = candidates.sorted { $0[keyPath: score] > $1[keyPath: score] }
        var selected: [AnalyzedPosterFrame] = []
        while selected.count < max(1, count), !remaining.isEmpty {
            let selectedIndex: Int
            if selected.isEmpty {
                selectedIndex = 0
            } else {
                selectedIndex = remaining.indices.max { lhs, rhs in
                    diverseCandidateScore(
                        remaining[lhs],
                        score: score,
                        selected: alreadySelected + selected
                    ) < diverseCandidateScore(
                        remaining[rhs],
                        score: score,
                        selected: alreadySelected + selected
                    )
                } ?? 0
            }
            selected.append(remaining.remove(at: selectedIndex))
        }
        return selected
    }

    private nonisolated static func diverseCandidateScore(
        _ candidate: AnalyzedPosterFrame,
        score: KeyPath<AnalyzedPosterFrame, Double>,
        selected: [AnalyzedPosterFrame]
    ) -> Double {
        guard let featurePrint = candidate.featurePrint else {
            return candidate[keyPath: score]
        }
        let selectedPrints = selected.compactMap(\.featurePrint)
        let minimumDistance = minimumFeatureDistance(
            from: featurePrint,
            to: selectedPrints
        ) ?? 0
        let diversityBonus = min(max(minimumDistance, 0), 0.8) * 220
        let similarityPenalty = minimumDistance < 0.08 ? 160.0 : 0
        return candidate[keyPath: score] + diversityBonus - similarityPenalty
    }

    private nonisolated static func minimumFeatureDistance(
        from featurePrint: VNFeaturePrintObservation,
        to comparisonPrints: [VNFeaturePrintObservation]
    ) -> Double? {
        comparisonPrints.compactMap { comparison -> Double? in
            var distance: Float = 0
            guard (try? featurePrint.computeDistance(
                &distance,
                to: comparison
            )) != nil else { return nil }
            return Double(distance)
        }.min()
    }

    private nonisolated static func posterAIScores(
        for cgImage: CGImage
    ) -> (device: Double, hanClip: Double) {
        let metrics = imageQualityMetrics(for: cgImage)
        var deviceScore = 0.0
        var hanClipScore = 0.0

        let exposureQuality = max(0, 1 - abs(metrics.mean - 128) / 128)
        deviceScore += exposureQuality * 22
        deviceScore += min(metrics.deviation / 58, 1) * 18
        deviceScore += min(metrics.edgeStrength / 42, 1) * 28
        hanClipScore += exposureQuality * 16
        hanClipScore += min(metrics.deviation / 58, 1) * 24
        hanClipScore += min(metrics.edgeStrength / 42, 1) * 22
        if metrics.mean < 16 {
            deviceScore -= 90
            hanClipScore -= 100
        }
        if metrics.mean > 244 {
            deviceScore -= 55
            hanClipScore -= 65
        }

        let faceRequest = VNDetectFaceLandmarksRequest()
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([faceRequest, saliencyRequest])

        let faces = faceRequest.results ?? []
        hanClipScore += Double(min(faces.count, 4)) * 13
        for (index, face) in faces.enumerated() {
            let box = face.boundingBox
            let area = box.width * box.height
            let center = CGPoint(x: box.midX, y: box.midY)
            let centerDistance = hypot(center.x - 0.5, center.y - 0.5)
            let prominence = min(sqrt(area) / 0.45, 1)
            let centered = max(0, 1 - centerDistance / 0.68)
            let faceWeight = index == 0 ? 1.0 : 0.58
            deviceScore += prominence * 72 * faceWeight
            deviceScore += centered * 18 * faceWeight
            deviceScore += Double(face.confidence) * 10 * faceWeight

            let thirdsPoints = [
                CGPoint(x: 1.0 / 3.0, y: 1.0 / 3.0),
                CGPoint(x: 2.0 / 3.0, y: 1.0 / 3.0),
                CGPoint(x: 1.0 / 3.0, y: 2.0 / 3.0),
                CGPoint(x: 2.0 / 3.0, y: 2.0 / 3.0)
            ]
            let thirdsDistance = thirdsPoints.map {
                hypot(center.x - $0.x, center.y - $0.y)
            }.min() ?? 1
            let thirdsQuality = max(0, 1 - thirdsDistance / 0.48)
            hanClipScore += prominence * 54 * faceWeight
            hanClipScore += thirdsQuality * 30 * faceWeight
            hanClipScore += Double(face.confidence) * 12 * faceWeight
            if face.landmarks?.leftEye != nil,
               face.landmarks?.rightEye != nil,
               face.landmarks?.outerLips != nil {
                deviceScore += 12 * faceWeight
                hanClipScore += 20 * faceWeight
            }
            if box.minX < 0.015 || box.maxX > 0.985
                || box.minY < 0.015 || box.maxY > 0.985 {
                deviceScore -= 20 * faceWeight
                hanClipScore -= 34 * faceWeight
            }
        }

        if let salientObjects = saliencyRequest.results?.first?.salientObjects {
            for (index, object) in salientObjects.prefix(3).enumerated() {
                let box = object.boundingBox
                let centerDistance = hypot(box.midX - 0.5, box.midY - 0.5)
                let centered = max(0, 1 - centerDistance / 0.7)
                deviceScore += Double(object.confidence) * 12
                deviceScore += centered * 6
                let objectWeight = index == 0 ? 1.0 : 0.62
                hanClipScore += Double(object.confidence) * 15 * objectWeight
                hanClipScore += min(box.width * box.height / 0.34, 1)
                    * 12 * objectWeight
            }
        }
        return (deviceScore, hanClipScore)
    }

    private nonisolated static func featurePrint(
        for cgImage: CGImage
    ) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil else { return nil }
        return request.results?.first
    }

    private nonisolated static func imageQualityMetrics(
        for cgImage: CGImage
    ) -> (mean: Double, deviation: Double, edgeStrength: Double) {
        let width = 24
        let height = 24
        let bytesPerPixel = 4
        var pixels = [UInt8](
            repeating: 0,
            count: width * height * bytesPerPixel
        )
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * bytesPerPixel,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(
                cgImage,
                in: CGRect(x: 0, y: 0, width: width, height: height)
            )
            return true
        }
        guard rendered else { return (0, 0, 0) }

        var luminances: [Double] = []
        luminances.reserveCapacity(width * height)
        for index in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let red = Double(pixels[index])
            let green = Double(pixels[index + 1])
            let blue = Double(pixels[index + 2])
            luminances.append(0.2126 * red + 0.7152 * green + 0.0722 * blue)
        }
        let mean = luminances.reduce(0, +) / Double(luminances.count)
        let variance = luminances.reduce(0) {
            $0 + pow($1 - mean, 2)
        } / Double(luminances.count)
        var edgeTotal = 0.0
        var edgeCount = 0
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                if x + 1 < width {
                    edgeTotal += abs(luminances[index] - luminances[index + 1])
                    edgeCount += 1
                }
                if y + 1 < height {
                    edgeTotal += abs(
                        luminances[index] - luminances[index + width]
                    )
                    edgeCount += 1
                }
            }
        }
        let edgeStrength = edgeCount > 0
            ? edgeTotal / Double(edgeCount)
            : 0
        return (mean, sqrt(variance), edgeStrength)
    }

}
