import CoreImage.CIFilterBuiltins
import OpenTuneCore
import SwiftUI
import UIKit

/**
 * Listen Together: start a room or join one by its code, then see who's in it,
 * the code and QR to hand out, and — while the host allows it — the room's
 * own play/pause and skip.
 *
 * Everything here is a view of [TogetherController]; the room's playback
 * happens through the player, so this screen never talks to a socket itself.
 */
struct TogetherView: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var together: TogetherController
    @Environment(\.dismiss) private var dismiss

    @State private var joinText = ""
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if together.code == nil {
                        idle
                    } else {
                        room
                    }
                    if let notice = together.notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
            }
            .background(Theme.background)
            .navigationTitle("Listen Together")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: No room yet

    private var idle: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Same song, same second", systemImage: "person.2.wave.2.fill")
                    .font(.title2.weight(.semibold))
                Text("Start a room and share its code, or join a friend's. Everyone plays their own copy of the song, so it stays in step across Android, iPhone and the desktop.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.subtle)
            }

            Button {
                together.startHosting()
            } label: {
                Label("Start a room", systemImage: "plus.circle.fill")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(together.needsCloudSetup)

            VStack(alignment: .leading, spacing: 10) {
                Text("Join a room").font(.headline)
                HStack(spacing: 10) {
                    TextField("K7QX-M2PA-9DTE or invite link", text: $joinText)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card))
                    Button("Join") {
                        together.join(joinText)
                        joinText = ""
                    }
                    .font(.body.weight(.semibold))
                    .disabled(together.needsCloudSetup || joinText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            if together.needsCloudSetup {
                note("Listen Together runs on the cloud sync server. Add your Supabase URL and key in Settings first.")
            } else {
                note("Or paste an invite shared in a chat.")
            }
        }
    }

    // MARK: In a room

    private var room: some View {
        VStack(alignment: .leading, spacing: 22) {
            status
            codeCard
            if together.isHosting, !together.requests.isEmpty {
                requestsCard
            }
            membersCard
            if together.isHosting {
                hostControls
            }
            transport
            leaveButton
        }
    }

    private var status: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(together.isLive ? Color.green : Theme.subtle)
                .frame(width: 9, height: 9)
            statusText.font(.subheadline)
            Spacer()
            if let track = together.track {
                Text(track.title).font(.caption).foregroundStyle(Theme.subtle).lineLimit(1)
            }
        }
    }

    private var statusText: Text {
        guard let phase = together.phase else { return Text("Connecting…") }
        switch phase {
        case .live:
            return Text(together.isHosting ? "Hosting" : "In \(together.state?.hostName ?? "the host")'s room")
        case .waiting:
            return Text(together.isHosting ? "Waiting for the room" : "Waiting for the host to let you in")
        case .findingHost, .connecting:
            return Text("Connecting…")
        case .lostHost:
            return Text("Lost touch with the host…")
        case .ended:
            return Text(together.endedReason ?? "The room has ended")
        }
    }

    private var codeCard: some View {
        VStack(spacing: 14) {
            if let code = together.code {
                Text(code.pretty)
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityLabel("Room code \(code.pretty)")

                if let image = qr(for: code.link) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 168, height: 168)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white))
                        .accessibilityLabel("Room QR code")
                }

                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = code.link
                        copied = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied" : "Copy invite", systemImage: copied ? "checkmark" : "link")
                    }
                    .buttonStyle(.bordered)

                    if let link = together.inviteLink {
                        ShareLink(item: link) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                    }

                    Menu {
                        Button {
                            UIPasteboard.general.string = code.appLink
                            copied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copied = false
                            }
                        } label: {
                            Label("Copy app link", systemImage: "iphone")
                        }
                        Button {
                            UIPasteboard.general.string = code.pretty
                        } label: {
                            Label("Copy code", systemImage: "number")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body.weight(.semibold))
                            .frame(width: 34, height: 30)
                    }
                    .accessibilityLabel("More invite options")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
    }

    private var requestsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Wants to join").font(.headline)
            ForEach(together.requests, id: \.id) { request in
                HStack {
                    Text(request.name).font(.subheadline)
                    Spacer()
                    Button("Let in") { together.approve(request.id) }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                    Button("No") { together.reject(request.id) }
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
    }

    private var membersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(together.members.count == 1 ? "1 listener" : "\(together.members.count) listeners")
                .font(.headline)
            ForEach(together.members, id: \.id) { member in
                HStack(spacing: 10) {
                    Image(systemName: member.host ? "crown.fill" : "person.fill")
                        .font(.footnote)
                        .foregroundStyle(member.host ? Theme.accent : Theme.subtle)
                        .frame(width: 18)
                    Text(member.name).font(.subheadline)
                    if member.id == together.state?.myId {
                        Text("you").font(.caption).foregroundStyle(Theme.subtle)
                    }
                    Spacer()
                    if together.isHosting, !member.host {
                        Button {
                            together.remove(member.id)
                        } label: {
                            Image(systemName: "xmark.circle").foregroundStyle(Theme.subtle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(member.name)")
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
    }

    private var hostControls: some View {
        Toggle(isOn: Binding(
            get: { together.guestsCanControl },
            set: { together.setGuestsCanControl($0) }
        )) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Let guests control playback")
                Text("They can play, pause, skip and take the room to a song.")
                    .font(.caption)
                    .foregroundStyle(Theme.subtle)
            }
        }
        .tint(Theme.accent)
    }

    /// The room's transport: the host's own, or a guest's when the host allows it.
    private var transport: some View {
        HStack(spacing: 28) {
            Button { together.roomPrevious() } label: {
                Image(systemName: "backward.fill").font(.title2)
            }
            .accessibilityLabel("Previous")
            Button { together.roomToggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 30))
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Button { together.roomNext() } label: {
                Image(systemName: "forward.fill").font(.title2)
            }
            .accessibilityLabel("Next")
        }
        .foregroundStyle(Color.primary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private var leaveButton: some View {
        Button(role: .destructive) {
            together.leave()
            dismiss()
        } label: {
            Text(together.isHosting ? "End room" : "Leave room")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.bordered)
        .tint(.red)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Theme.subtle)
    }

    /// The invite as a QR code, for a friend to point a camera at.
    private func qr(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)) else {
            return nil
        }
        let context = CIContext()
        guard let cg = context.createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
