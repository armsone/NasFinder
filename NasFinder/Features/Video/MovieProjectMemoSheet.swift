import SwiftUI

struct MovieProjectMemoSheet: View {
    let projectID: UUID
    @ObservedObject private var projects = TrailerProjectStore.shared
    @ObservedObject private var privacy = PrivacyMode.shared
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var failed = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            if let record = projects.records[projectID], PrivacyMode.isVisible(record.isPrivate) {
                TextEditor(text: $text)
                    .accessibilityLabel("작품 메모").padding()
                    .onAppear { text = record.movieMemo ?? "" }
                    .navigationTitle("작품 메모")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("저장") {
                                saving = true
                                Task {
                                    if await projects.setMovieMemo(projectID, to: text) { dismiss() }
                                    else { failed = true }
                                    saving = false
                                }
                            }.disabled(saving)
                        }
                    }
            }
        }
        .onChange(of: privacy.epoch) { _, _ in text = ""; dismiss() }
        .alert("메모를 저장하지 못했습니다.", isPresented: $failed) { Button("확인") {} }
    }
}
