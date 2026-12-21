import SwiftUI

/// Chooses how long ago a folder must have been written to before Free Now deletes it.
///
/// One column per age. The height of a column is what Free Now deletes at that age, so the
/// scale shows at a glance how much an older or a younger limit costs.
struct AgeScale: View {
    @EnvironmentObject private var model: AppModel
    /// The moment the ages count from. The list next to the scale counts from the same one.
    let now: Date

    var body: some View {
        let amounts = model.ageAmounts(at: now)
        let selected = model.minimumAge
        let largest = max(amounts.map(\.bytes).max() ?? 0, 1)
        let plan = model.immediateCleanup(at: now)

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Build output and caches \(AgeText.condition(selected))")
                        .font(.callout.weight(.medium))
                    Text(summary(plan)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if model.run == nil {
                    if plan.isEmpty {
                        Text("Nothing this old").font(.callout).foregroundStyle(.secondary)
                    } else {
                        FreeSpaceNowButton(plan: plan, showsCaption: false)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(amounts) { amount in
                    column(amount, isSelected: amount.age == selected, largest: largest)
                }
            }
        }
        .padding(14)
        .background(DiskSiftTheme.card, in: RoundedRectangle(cornerRadius: 10))
    }

    private func summary(_ plan: ImmediateCleanup) -> String {
        // Leftovers go at any age, so the scale does not count them. The button does.
        let leftovers = plan.leftovers.isEmpty
            ? "" : " Free Now also deletes \(ByteText.compact(plan.leftovers.bytes)) of leftovers in the temp folder."
        if plan.folders.isEmpty {
            return (plan.minimumAge > 0
                ? "Choose a younger age to delete more. A folder that a build writes to is in use."
                : "There is no build output or cache to delete.") + leftovers
        }
        let folders = plan.folders.count == 1 ? "1 folder" : "\(plan.folders.count) folders"
        let rule = plan.minimumAge > 0
            ? "Free Now leaves what was written to since."
            : "Free Now also deletes what a build is writing to right now."
        return "\(ByteText.compact(plan.folderBytes)) in \(folders). \(rule)" + leftovers
    }

    private func column(_ amount: AgeAmount, isSelected: Bool, largest: Int64) -> some View {
        Button {
            model.minimumAge = amount.age
        } label: {
            VStack(spacing: 4) {
                Text(amount.bytes > 0 ? ByteText.compact(amount.bytes) : "–")
                    .font(.caption2).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                RoundedRectangle(cornerRadius: 3)
                    .fill(isSelected ? DiskSiftTheme.accent : Color.primary.opacity(0.14))
                    .frame(height: max(3, 40 * CGFloat(amount.bytes) / CGFloat(largest)))
                    .frame(height: 40, alignment: .bottom)
                Text(AgeText.short(amount.age))
                    .font(.caption2.weight(isSelected ? .semibold : .regular)).lineLimit(1)
                    .foregroundStyle(isSelected ? AnyShapeStyle(DiskSiftTheme.accent) : AnyShapeStyle(.secondary))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .background(isSelected ? DiskSiftTheme.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isDeleting)
        .accessibilityLabel(amount.age > 0 ? "Older than \(AgeText.long(amount.age))" : "Any age")
        .accessibilityValue(ByteText.compact(amount.bytes))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(amount.age > 0
            ? "Delete what was last written to more than \(AgeText.long(amount.age)) ago: \(ByteText.compact(amount.bytes))"
            : "Delete build output and caches of any age: \(ByteText.compact(amount.bytes))")
    }
}

/// The same choice as `AgeScale`, as a menu. For the menu bar panel, which has no room for the scale.
struct AgeMenu: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Menu {
            ForEach(model.ageAmounts) { amount in
                Button {
                    model.minimumAge = amount.age
                } label: {
                    let label = amount.age > 0 ? "Older than \(AgeText.long(amount.age))" : "Any age"
                    Text("\(label) · \(ByteText.compact(amount.bytes))")
                    if amount.age == model.minimumAge { Image(systemName: "checkmark") }
                }
            }
        } label: {
            Text(model.minimumAge > 0 ? "Older than \(AgeText.long(model.minimumAge))" : "Any age")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isDeleting)
        .help("How long ago a folder must have been written to before Free Now deletes it")
    }
}
