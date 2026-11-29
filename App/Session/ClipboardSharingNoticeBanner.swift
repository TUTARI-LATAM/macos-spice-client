import SwiftUI

/// Inline, dismissible notice for the default-on clipboard sharing.
///
/// It is deliberately not a modal: it sits at the top of the main window at launch (and of a
/// session window while sharing is on), never covers the remote display and never blocks a UI
/// test. Dismissing it records a persisted acknowledgement; "Turn Off Clipboard Sharing"
/// changes the General setting. `ClipboardSharingNotice.reset()` brings it back.
struct ClipboardSharingNoticeBanner: View {
    /// Wording tailored to where the banner appears (launch or a session window).
    let message: LocalizedStringKey
    let dismiss: () -> Void
    let turnOff: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "doc.on.clipboard")
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Clipboard sharing is on")
                    .font(.headline)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack(alignment: .top, spacing: 8) {
                Button("Turn Off Clipboard Sharing") { turnOff() }
                    .help("Stop sharing the Mac clipboard with virtual machines (Settings ▸ General ▸ Clipboard)")
                    .accessibilityIdentifier("turnOffClipboardSharingFromNotice")
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Hide this notice. You can change or restore clipboard sharing in Settings.")
                .accessibilityLabel("Dismiss clipboard sharing notice")
                .accessibilityIdentifier("dismissClipboardSharingNotice")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("clipboardSharingNoticeBanner")
    }
}
