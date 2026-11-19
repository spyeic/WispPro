import SwiftUI

/// Secondary information placed after the answer: date, model, where it ran, delivery state.
struct AnswerFooter: View {
    let task: WispTask
    let style: AnswerStyle

    var body: some View {
        let state = DisplayState.of(task)
        VStack(alignment: .leading, spacing: 3) {
            Label(state.label, systemImage: state.symbol)
            if let date = task.finishedAt ?? task.createdAt {
                Text(date.formatted(date: .abbreviated, time: .shortened))
            }
            if let model = task.answer?.model, !model.isEmpty {
                Text(verbatim: model)
            }
            if let mode = task.answer?.inferenceMode {
                Text(verbatim: Self.modeDescription(mode))
            }
            if let watchAt = task.delivery?.watchReceivedAt, !style.isWatch {
                Text("On watch since \(watchAt.formatted(date: .omitted, time: .shortened))")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func modeDescription(_ mode: String) -> String {
        switch mode {
        case "codex_chatgpt": return "Cloud model via your Mac"
        case "local_model": return "Local model on your Mac"
        case "fake": return "Sample answer (fake runner)"
        default: return mode
        }
    }
}
