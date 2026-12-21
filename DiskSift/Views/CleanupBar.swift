import SwiftUI

/// The bar at the bottom of the Clean Up screen. It shows one of four things:
/// what is checked, the question before deleting, the delete as it runs, and its result.
struct CleanupBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if let run = model.run {
                CleanupRunStatus(run: run)
            } else if let review = model.review, !model.isMenuBarCleanupReview {
                CleanupConfirmation(review: review)
            } else {
                selection
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.snappy(duration: 0.2), value: model.run?.phase)
        .animation(.snappy(duration: 0.2), value: model.review != nil)
    }

    private var selection: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if model.selectedCount == 0 {
                    Text("Nothing checked").font(.callout.weight(.semibold))
                    Text("Check what you can do without. Builds and installs bring it back.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("\(model.selectedCount) checked · \(ByteText.compact(model.selectedBytes))")
                        .font(.callout.weight(.semibold)).monospacedDigit()
                    Text(model.selectedLeftovers.count == model.selectedCount
                        ? "The programs that made these files have exited."
                        : "A build that runs now will fail, and the next build takes longer.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if model.selectedCount > 0 {
                Button("Uncheck All") { model.deselectAll() }
            }
            Button(model.selectedCount == 0 ? "Free Space…" : "Free \(ByteText.compact(model.selectedBytes))…") {
                model.requestCleanupOfSelection()
            }
            .buttonStyle(HemdiffButtonStyle(emphasis: .primary))
            .disabled(model.selectedCount == 0 || model.isCleanupBlocked)
            .keyboardShortcut(.delete, modifiers: .command)
        }
    }
}

/// The question before anything is deleted. It lists every folder.
struct CleanupConfirmation: View {
    let review: CleanupReview
    @EnvironmentObject private var model: AppModel

    private var bytes: Int64 { review.bytes }

    private var title: String {
        let folders = review.artifacts.count
        let worktrees = review.worktrees.count
        let leftovers = review.leftovers.items
        var deleted: [String] = []
        if folders > 0 { deleted.append("\(folders) \(folders == 1 ? "folder" : "folders")") }
        if leftovers > 0 { deleted.append("\(leftovers.formatted()) \(leftovers == 1 ? "leftover" : "leftovers")") }
        let worktreeText = "\(worktrees) \(worktrees == 1 ? "worktree" : "worktrees")"
        if worktrees == 0 { return "Delete \(deleted.joined(separator: " and "))?" }
        if deleted.isEmpty { return "Remove \(worktreeText)?" }
        return "Delete \(deleted.joined(separator: " and ")) and remove \(worktreeText)?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                Text("about \(ByteText.compact(bytes))").font(.headline).monospacedDigit()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(review.artifacts) { artifact in path(artifact.path, artifact.allocatedBytes) }
                    ForEach(review.worktrees) { worktree in path(worktree.path, worktree.allocatedBytes) }
                    ForEach(review.leftovers, id: \.kind) { leftover in
                        path("\(leftover.title) in the temp folder (\(LeftoverText.items(leftover.items)))",
                             leftover.allocatedBytes)
                    }
                }
            }
            .frame(height: min(112, CGFloat(review.count) * 21))

            VStack(alignment: .leading, spacing: 3) {
                if !review.artifacts.isEmpty {
                    Text("Deleted folders do not go to the Trash. The next build or install creates them again.")
                }
                if !review.worktrees.isEmpty {
                    Text("Worktrees are removed with git worktree remove. Branches and commits stay in the repository.")
                }
                if !review.leftovers.isEmpty {
                    Text("Leftovers are temp files of programs that have exited. They do not go to the Trash.")
                }
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(2)

            HStack(spacing: 10) {
                Spacer()
                Button("Cancel") { model.cancelCleanupReview() }
                    .keyboardShortcut(.cancelAction)
                Button("Delete Permanently", role: .destructive) {
                    let review = review
                    let clickedAt = ClickTime.current
                    Task { await model.delete(review, clickedAt: clickedAt) }
                }
                .buttonStyle(HemdiffButtonStyle(emphasis: .destructive))
                .disabled(model.isCleanupBlocked)
            }
        }
    }

    private func path(_ path: String, _ bytes: Int64) -> some View {
        HStack(spacing: 8) {
            Text(path.abbreviatingHome).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(ByteText.compact(bytes)).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.caption)
        .help(path)
    }
}

/// The button that deletes unused build output, caches and leftovers at once, without a
/// review. The line under it says what goes.
struct FreeSpaceNowButton: View {
    let plan: ImmediateCleanup
    var showsCaption = true
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                let clickedAt = ClickTime.current
                Task { await model.freeSpaceNow(clickedAt: clickedAt) }
            } label: {
                Text("Free \(ByteText.compact(plan.expectedBytes)) Now")
                    .monospacedDigit()
                    .frame(maxWidth: showsCaption ? .infinity : nil)
            }
            .buttonStyle(HemdiffButtonStyle(emphasis: .primary))
            .disabled(model.isCleanupBlocked || model.isShowingSetup)
            .help(caption)
            if showsCaption {
                Text(caption).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var caption: String {
        let folders = "Starts at once and does not ask. Deletes build output and caches \(AgeText.condition(plan.minimumAge))"
        return plan.leftovers.isEmpty ? folders + "." : folders + ", and what exited programs left in the temp folder."
    }
}

/// A cleanup as it runs, and its result when it is done.
struct CleanupRunStatus: View {
    let run: CleanupRun
    @EnvironmentObject private var model: AppModel

    var body: some View {
        switch run.phase {
        case .deleting: deleting
        case .finished: finished
        }
    }

    private var deleting: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Freeing space…").font(.headline)
                    Spacer()
                    Text("\(ByteText.compact(run.removedBytes)) of \(ByteText.compact(run.expectedBytes)) · \(min(run.removedCount, run.itemCount)) of \(run.itemCount)")
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                ProgressView(value: run.fraction).tint(DiskSiftTheme.accent)
                Text(run.currentPath?.abbreviatingHome ?? "Starting…")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Button("Stop") { model.stopCleanup() }
                .help("Stop deleting. Folders that are already gone stay gone.")
        }
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: run.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(run.failures.isEmpty ? DiskSiftTheme.accent : DiskSiftTheme.amber)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline).font(.headline).monospacedDigit()
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                if !run.failures.isEmpty {
                    Button("Try Again") { model.retryFailures() }
                }
                Button("Done") { model.dismissRun() }
                    .buttonStyle(HemdiffButtonStyle(emphasis: .primary))
                    .keyboardShortcut(.defaultAction)
            }
            if !run.failures.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(run.failures) { failure in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(failure.path.abbreviatingHome).font(.caption.weight(.medium))
                                    .lineLimit(1).truncationMode(.middle)
                                Text(failure.message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            .help(failure.path)
                            .textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(104, CGFloat(run.failures.count) * 38))
            }
        }
    }

    private var headline: String {
        if run.removedCount == 0, run.removedBytes == 0 {
            return run.wasStopped ? "Stopped before anything was deleted" : "Nothing was deleted"
        }
        let deleted = "Deleted \(ByteText.compact(run.removedBytes))"
        return run.wasStopped ? "Stopped. \(deleted)" : deleted
    }

    private var detail: String {
        var parts: [String] = []
        if let before = run.freeBytesBefore, let after = run.freeBytesAfter {
            parts.append("\(ByteText.compact(before)) → \(ByteText.compact(after)) free")
            if run.removedBytes > 1_000_000_000, after - before < run.removedBytes / 2 {
                parts.append("macOS can take a few minutes to hand the space back")
            }
        }
        if let delay = run.startDelay {
            parts.append("started \(max(1, Int((delay * 1000).rounded()))) ms after the click")
        }
        if !run.failures.isEmpty {
            parts.append("\(run.failures.count) of \(run.itemCount) could not be deleted")
        }
        if run.leftInUse > 0 {
            let age = AgeText.long(model.minimumAge)
            parts.append(run.leftInUse == 1
                ? "kept 1 folder that was written to less than \(age) ago"
                : "kept \(run.leftInUse) folders that were written to less than \(age) ago")
        }
        if run.leftChanged > 0 {
            parts.append(run.leftChanged == 1
                ? "1 file stayed, because a build wrote it during the delete"
                : "\(run.leftChanged) files stayed, because a build wrote them during the delete")
        }
        if run.leftoversInUse > 0 {
            parts.append(run.leftoversInUse == 1
                ? "kept 1 leftover, because its program runs again"
                : "kept \(run.leftoversInUse.formatted()) leftovers, because their program runs again")
        }
        if run.leftLocked > 0 {
            parts.append(run.leftLocked == 1
                ? "1 file is locked or belongs to another user"
                : "\(run.leftLocked) files are locked or belong to another user")
        }
        if run.keptRepositories > 0 {
            parts.append(run.keptRepositories == 1
                ? "kept 1 Git repository found inside"
                : "kept \(run.keptRepositories) Git repositories found inside")
        }
        if run.keptSpecialFiles > 0 {
            parts.append(run.keptSpecialFiles == 1
                ? "left 1 socket or pipe in place"
                : "left \(run.keptSpecialFiles) sockets or pipes in place")
        }
        return parts.joined(separator: " · ")
    }
}
