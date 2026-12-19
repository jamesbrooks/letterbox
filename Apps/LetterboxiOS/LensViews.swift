import LetterboxCore
import SwiftUI
import UIKit

/// A lens item's state above its emails: pill, where it lives, title, task or order details, a timeline from the emails, and its actions.
struct LensCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    let item: LensItem
    let model: AppModel
    let archiveAll: () -> Void

    var body: some View {
        let item = model.mail.current(self.item)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                LensPill(item: item)
                Text(place(item))
                    .font(.footnote)
                    .foregroundStyle(theme.color(.secondaryText))
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            Text(item.lens == .builds || item.lens == .orders ? item.detailLine : item.provider == .asana ? item.heading : item.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if item.lens == .tasks, !item.isDigest {
                VStack(alignment: .leading, spacing: 4) {
                    Label(item.assigneeLine ?? "Assignee not in the emails", systemImage: "person")
                    if let due = item.dueLine {
                        Label(due, systemImage: "calendar")
                    }
                }
                .font(.footnote)
                .foregroundStyle(theme.color(.secondaryText))
            }
            if item.lens == .orders {
                let lines = [item.arrivalLine(now: .now), item.order?.carrier.map { "With \($0)" }].compactMap { $0 }
                if !lines.isEmpty {
                    Label(lines.joined(separator: " · "), systemImage: item.state == .delivered ? "checkmark.circle" : "calendar")
                        .font(.footnote)
                        .foregroundStyle(theme.color(.secondaryText))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(item.timeline) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle()
                            .fill(entry.isUnread ? theme.color(.accent) : theme.color(.divider))
                            .frame(width: 6, height: 6)
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.text)
                                .font(.subheadline.weight(entry.isUnread ? .semibold : .regular))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(entry.date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                                .font(.caption)
                                .foregroundStyle(theme.color(.secondaryText))
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions(item) }
                VStack(alignment: .leading, spacing: 0) { actions(item) }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color(.searchField).opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lensCard")
    }

    @ViewBuilder private func actions(_ item: LensItem) -> some View {
        if item.lens == .orders {
            if let url = item.order?.trackingURL.flatMap(URL.init(string:)) {
                BarButton(title: "Track Package", systemImage: "shippingbox") { openURL(url) }
            }
            if let url = item.order?.orderURL.flatMap(URL.init(string:)) {
                BarButton(title: "Open Order", systemImage: "arrow.up.right.square") { openURL(url) }
            }
        } else if let url = item.url {
            BarButton(title: "Open in \(item.provider.name)", systemImage: "arrow.up.right.square") { openURL(url) }
        }
        BarButton(title: "Archive All", systemImage: "archivebox", action: archiveAll)
            .accessibilityHint("Archives all \(item.emailCount) emails about this \(item.noun)")
            .accessibilityIdentifier("archiveAll")
    }

    /// "team/repo #12", "team/repo · main on Bitbucket", "HB-12 · example.atlassian.net", "Asana · Website".
    private func place(_ item: LensItem) -> String {
        switch item.lens {
        case .pullRequests: "\(item.repo) #\(item.number)"
        case .builds: "\(item.repo) · \(item.branch ?? "") on \(item.provider.name)"
        case .tasks: item.provider == .asana ? ["Asana", item.task?.project].compactMap { $0 }.joined(separator: " · ") : "\(item.issue ?? "") · \(item.repo)"
        case .orders: [item.heading, item.order?.numberLine].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// A code or sign-in link found in the message, ready to copy.
struct CodeBar: View {
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    let banners: MessageBanners
    @State private var copied = false

    var body: some View {
        BannerStrip {
            Image(systemName: banners.code == nil ? "link" : "key")
                .foregroundStyle(theme.color(.secondaryText))
            if let code = banners.code {
                Text("Code")
                    .foregroundStyle(theme.color(.secondaryText))
                Text(CodeDetector.display(code))
                    .font(.body.weight(.semibold).monospacedDigit())
                    .textSelection(.enabled)
            } else {
                Text("Sign-in link")
                    .foregroundStyle(theme.color(.secondaryText))
            }
            Spacer(minLength: 0)
            BarButton(title: copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = banners.code ?? banners.signInLink?.absoluteString ?? ""
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            .accessibilityIdentifier("copyCode")
            if banners.code == nil, let link = banners.signInLink {
                BarButton(title: "Open", systemImage: "safari") { openURL(link) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("codeBar")
    }
}

/// A calendar invite in the message: when, where, who, whether it changed, what it clashes with, and the .ics to add or answer it.
struct InviteBar: View {
    @Environment(\.theme) private var theme
    let invite: Invite
    let clashes: [Invite]
    let message: CachedMessage
    let reader: ReaderStore
    @Binding var preview: URL?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: invite.isCancelled ? "calendar.badge.minus" : "calendar")
                    .foregroundStyle(theme.color(.secondaryText))
                if let badge {
                    Text(badge)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .foregroundStyle(.white)
                        .background(invite.isCancelled ? LensPill.colour(.declined) : theme.color(.accent), in: Capsule())
                }
                Text(invite.summary.isEmpty ? "Event" : invite.summary)
                    .font(.subheadline.weight(.semibold))
                    .strikethrough(invite.isCancelled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(invite.when())
                .textSelection(.enabled)
            if let location = invite.location {
                Text(location)
                    .foregroundStyle(theme.color(.secondaryText))
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            if let people {
                Text(people)
                    .foregroundStyle(theme.color(.secondaryText))
            }
            ForEach(clashes, id: \.self) { clash in
                Label("Clashes with \(clash.summary.isEmpty ? "another event" : clash.summary), \(clash.when())", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.orange)
            }
            if let problem {
                Text(problem).foregroundStyle(.red)
            }
            BarButton(title: "Open in Calendar", systemImage: "calendar.badge.plus") { open() }
                .accessibilityHint("Shows the invite to add it to Calendar or answer it")
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color(.toolbar), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inviteBar")
    }

    private var badge: String? {
        if invite.isCancelled { return "Cancelled" }
        if invite.isReply { return "Reply" }
        if invite.isUpdate { return "Updated" }
        return nil
    }

    /// "Organised by Mia Torres · 4 people invited · Repeats weekly", or for a reply who answered.
    private var people: String? {
        if invite.isReply, let attendee = invite.attendees.first {
            let answer = switch attendee.status {
            case "ACCEPTED": "accepted"
            case "DECLINED": "declined"
            case "TENTATIVE": "said maybe"
            default: "replied"
            }
            return "\(attendee.displayName) \(answer)"
        }
        var parts: [String] = []
        if let organizer = invite.organizer { parts.append("Organised by \(organizer.displayName)") }
        if !invite.attendees.isEmpty { parts.append(invite.attendees.count == 1 ? "1 person invited" : "\(invite.attendees.count) people invited") }
        if let repeats = invite.repeats { parts.append(repeats == "YES" ? "Repeats" : "Repeats \(repeats.lowercased())") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func open() {
        problem = nil
        Task {
            do {
                preview = try await reader.inviteFile(for: message)
            } catch {
                problem = "Couldn't open the invite: \(error.localizedDescription)"
            }
        }
    }
}

/// "This message is from a mailing list." with Unsubscribe, then Archive N Messages once left.
struct ListBar: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let banners: MessageBanners
    let model: AppModel
    @State private var confirming = false
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        BannerStrip {
            Image(systemName: "envelope.badge")
                .foregroundStyle(theme.color(.secondaryText))
            Text(problem ?? status)
                .foregroundStyle(problem == nil ? theme.color(.secondaryText) : .red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if working {
                ProgressView()
                    .frame(minHeight: 44)
            } else if justLeft {
                let count = model.mail.listConversations(banners.listKey).count
                if count > 0 {
                    BarButton(title: count == 1 ? "Archive 1 Message" : "Archive \(count) Messages", systemImage: "archivebox") {
                        model.archiveList(banners.listKey)
                    }
                    .accessibilityHint("Archives the conversations from \(banners.listName) in your Inbox")
                }
            } else {
                BarButton(title: "Unsubscribe", systemImage: nil) {
                    if banners.unsubscribe?.needsConfirmation == true { confirming = true } else { run() }
                }
                .accessibilityIdentifier("unsubscribe")
            }
        }
        .confirmationDialog("Unsubscribe from \(banners.listName)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Unsubscribe") { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmation)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("listBar")
    }

    private var justLeft: Bool { model.reader.unsubscribedThisSession(banners.listKey) }

    private var status: String {
        guard let record = banners.unsubscribed else { return "This message is from a mailing list." }
        if justLeft { return record.method == .web ? "Opened the unsubscribe page." : "Unsubscribed." }
        return "You unsubscribed on \(record.date.formatted(.dateTime.day().month(.abbreviated)))."
    }

    private var confirmation: String {
        if case .mail(let mail) = banners.unsubscribe?.method {
            return "Letterbox will send an unsubscribe message to \(mail.to.joined(separator: ", "))."
        }
        return "Letterbox will ask the list to stop sending you mail."
    }

    private func run() {
        working = true
        problem = nil
        Task {
            problem = await model.unsubscribe(from: message)
            working = false
        }
    }
}

/// The rounded strip the code and list bars share.
private struct BannerStrip<Content: View>: View {
    @Environment(\.theme) private var theme
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) { content }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .background(theme.color(.toolbar), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A compact bar button with a full 44 pt tap target.
struct BarButton: View {
    @Environment(\.theme) private var theme
    let title: String
    let systemImage: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) }
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 8))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.color(.accent))
    }
}
