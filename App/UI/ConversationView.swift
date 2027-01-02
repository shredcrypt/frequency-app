import AVFoundation
import ImageIO
import SwiftUI

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    var overrideMessages: [MessageRow]? = nil
    var isSecondarySplit = false

    @State private var topFollower = TopFollower()

    /// The parts under the chat's name. They keep their identity when the message box moves, so the text you
    /// typed, the cursor and the keyboard stay where they are.
    private enum Part { case messages, typing, box }

    var body: some View {
        let boxAtTop = MessageBoxPlace.shared.atTop
        VStack(spacing: 0) {
            if StudioMode.shared.showChrome || model.tabsMode || chat.network == "fanvue" || chat.network == "whatsapp" { ChatHeaderBar(chat: chat); Divider() }
            ForEach(boxAtTop ? [Part.box, .typing, .messages] : [.messages, .typing, .box], id: \.self) { part in
                switch part {
                case .messages: messageList(newestFirst: boxAtTop)
                case .typing: ConversationTypingBar(chat: chat, underBox: boxAtTop)
                case .box:
                    VStack(spacing: 0) {
                        if !boxAtTop { Divider() }
                        ComposerView(chat: chat, isSecondarySplit: isSecondarySplit)
                        if boxAtTop { Divider() }
                    }
                }
            }
        }
        .modifier(FileDropModifier(chatID: chat.id))
        .navigationTitle(Snooper.windowTitle(chat.title))
        .navigationSubtitle(Snooper.shared.on ? "" : Networks.name(chat.network) + (chat.space == "work" ? " · Work" : ""))
    }

    private func messageList(newestFirst: Bool) -> some View {
        let activeMessages = overrideMessages ?? model.messages
        return ScrollViewReader { proxy in
            if newestFirst {
                ScrollView {
                    rows(activeMessages, newestFirst: true)
                        .padding(.horizontal, 14).padding(.bottom, 10)
                        .background(NewestAtTop.Watcher(follower: topFollower))
                }
                .modifier(NewestAtTop(proxy: proxy, newest: activeMessages.last?.id, follower: topFollower))
            } else {
                ScrollView {
                    rows(activeMessages, newestFirst: false)
                        .padding(.horizontal, 14).padding(.top, 10)
                        .background(NewestInView.Watcher())
                }
                // The draft bar, "typing…" and the box below shrink this list; the newest message stays in view.
                .modifier(NewestInView(proxy: proxy, messages: activeMessages))
            }
        }
    }

    /// Shown while older messages load: above the oldest message, wherever that is.
    @ViewBuilder private var olderSpinner: some View {
        if overrideMessages == nil && model.hasOlderMessages {
            ProgressView().controlSize(.small).padding(8)
                .onAppear { model.loadOlder() }
        }
    }

    private func rows(_ activeMessages: [MessageRow], newestFirst: Bool) -> some View {
        let studioChrome = StudioMode.shared.showChrome
        let drawn = ChatOrder.drawn(activeMessages, newestFirst: newestFirst)
        let layout = overrideMessages == nil ? model.messageLayout : ConversationLayoutSnapshot.build(from: activeMessages)
        let lastMine = layout.lastMineID
        let inListByRemote = layout.inListByRemote
        return LazyVStack(spacing: studioChrome ? 1 : 2) {
            if !newestFirst { olderSpinner }
            ForEach(Array(drawn.enumerated()), id: \.element.id) { i, m in
                let above = i > 0 ? drawn[i - 1] : nil
                let showHeader = ChatOrder.startsBlock(m.ts, above: above?.ts)
                let sameSenderTight = studioChrome && !showHeader && above?.isFromMe == m.isFromMe && abs(m.ts - (above?.ts ?? 0)) < 180_000
                let preResolvedQuote: MessageRow? = {
                    guard let r = m.replyTo, !r.isEmpty else { return nil }
                    return inListByRemote[r] ?? model.quotedByRemote[r]
                }()
                if showHeader {
                    Text(TimeFormat.header(m.ts))
                        .font(.app(11)).foregroundStyle(.secondary).padding(.top, newestFirst && i == 0 ? 0 : 10).padding(.bottom, 4)
                }
                MessageBubble(message: m, chat: chat, showSender: chat.kind == "group" && !m.isFromMe && above?.senderName != m.senderName,
                              isLastMine: m.id == lastMine, resolvedQuote: preResolvedQuote)
                    .padding(.top, studioChrome && !showHeader ? (sameSenderTight ? 0 : 6) : 0)
                    .messageRow(m.id, newest: !newestFirst && i == drawn.count - 1, space: 10)
            }
            if newestFirst { olderSpinner }
        }
    }
}

/// Isolated typing bar so `model.typing` updates never re-evaluate the entire message list.
private struct ConversationTypingBar: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    /// Between the box at the top and the newest message: its line is always kept free, so the messages you are
    /// reading don't go down and up each time somebody starts and stops typing.
    let underBox: Bool

    var body: some View {
        if underBox {
            ZStack { typing; preparing }
                .frame(height: 22)
        } else {
            preparing.padding(.bottom, 4)
            typing.padding(.bottom, 4)
        }
    }

    @ViewBuilder private var preparing: some View {
        if let name = model.preparingFile[chat.id] {
            HStack(spacing: 6) {
                Spacer()
                ProgressView().controlSize(.mini)
                Text("Getting \(name) ready…").font(.app(11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 18)
        }
    }

    @ViewBuilder private var typing: some View {
        if let who = model.typing[chat.id] {
            HStack(spacing: 6) {
                TypingDots()
                Text(chat.kind == "group" && !who.isEmpty ? "\(who) is typing…" : "typing…")
                    .font(.app(11)).foregroundStyle(.secondary).snooped(9)
                Spacer()
            }
            .padding(.horizontal, 18)
            .transition(.opacity)
        }
    }
}

struct MessageBubble: View {
    @Environment(AppModel.self) private var model
    let message: MessageRow
    let chat: ChatRow
    let showSender: Bool
    var isLastMine = false
    var resolvedQuote: MessageRow? = nil
    @State private var hovering = false
    @State private var remoteQuote: MessageRow?

    private var canInteract: Bool { MessageActions.interactive(chat.network) && !message.deleted && message.remoteID != nil && !message.remoteID!.isEmpty }

    private var canCopy: Bool { MessageCopy.canCopyText(message) || MessageCopy.canCopyFiles(message) }

    /// The free room next to the bubble. The buttons and "Copied" always have their place here, so a long message
    /// doesn't get narrower (and jump) when the pointer comes near.
    private var beside: some View {
        Spacer(minLength: CGFloat(92).z)
            .overlay(alignment: message.isFromMe ? .trailing : .leading) {
                if let now = MessageCopy.shared.shown, now.message == message.id {
                    MessageCopiedLabel(phase: now.phase)
                } else if hovering {
                    MessageHoverActions(message: message, chatID: chat.id, canInteract: canInteract)
                }
            }
    }

    var body: some View {
        let r = message.replyTo
        let quoted: MessageRow? = resolvedQuote ?? remoteQuote

        HStack(alignment: .center, spacing: 6) {
            if message.isFromMe { beside }
            MessageBubbleCard(
                message: message,
                chat: chat,
                showSender: showSender,
                isLastMine: isLastMine,
                canInteract: canInteract,
                quoted: quoted
            )
            if !message.isFromMe { beside }
        }
        .padding(.vertical, StudioMode.shared.showChrome ? 0.5 : 1)
        .modifier(BubbleInteractionModifier(hover: canInteract || canCopy, doubleTap: canInteract, hovering: $hovering) {
            model.react(message.id, "❤️")
        })
        .background {
            if let r, !r.isEmpty, resolvedQuote == nil {
                Color.clear.task(id: r) {
                    guard remoteQuote?.remoteID != r, let db = model.db else { return }
                    let chatID = chat.id
                    remoteQuote = await db.read { $0.messageByRemote(chatID: chatID, remoteID: r) }
                }
            }
        }
    }
}

private struct BubbleInteractionModifier: ViewModifier {
    let hover: Bool
    let doubleTap: Bool
    @Binding var hovering: Bool
    let onDoubleTap: () -> Void

    func body(content: Content) -> some View {
        if doubleTap {
            content
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .onTapGesture(count: 2, perform: onDoubleTap)
        } else if hover {
            content
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        } else {
            content
        }
    }
}

/// Hover bar: copy on every message, react and reply where the app has them.
private struct MessageHoverActions: View {
    @Environment(AppModel.self) private var model
    let message: MessageRow
    let chatID: Int64
    let canInteract: Bool

    var body: some View {
        HStack(spacing: 2) {
            MessageCopyButton(message: message)
            if canInteract { interact }
        }
        .padding(.horizontal, 3)
        .background(.regularMaterial, in: Capsule())
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    @ViewBuilder private var interact: some View {
        Menu {
            ForEach(["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥", "🎉"], id: \.self) { e in Button(e) { model.react(message.id, e) } }
            if message.reactions.contains(where: { $0.from_me }) { Divider(); Button("Remove My Reaction") { model.react(message.id, "") } }
        } label: { Image(systemName: "face.smiling").font(.app(13)) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("React (or double-click the message for ❤️)")
        Button { model.replyingTo[chatID] = message } label: { Image(systemName: "arrowshape.turn.up.left").font(.app(13)).modifier(HoverTarget()) }
            .buttonStyle(.borderless).help("Reply")
    }
}

/// Isolated bubble body so pointer hover in `MessageBubble` never re-runs `BubbleText`,
/// `LinkPreviewView`, or attachments.
private struct MessageBubbleCard: View {
    @Environment(AppModel.self) private var model
    let message: MessageRow
    let chat: ChatRow
    let showSender: Bool
    let isLastMine: Bool
    let canInteract: Bool
    let quoted: MessageRow?

    @State private var editing = false
    @State private var editText = ""
    @State private var confirmUnsend = false

    private var canEdit: Bool { canInteract && message.isFromMe && message.attachments.isEmpty && MessageActions.canEdit(chat.network, sentAt: message.ts) }
    /// Unsend does not need replies or reactions to exist on the network (Fanvue has neither).
    private var canUnsend: Bool {
        message.isFromMe && !message.deleted && !(message.remoteID ?? "").isEmpty
            && MessageActions.canUnsend(chat.network, sentAt: message.ts)
    }

    private var goingUp: Bool { !message.attachments.isEmpty && (message.status == "sending" || message.status == "queued") }

    var body: some View {
        VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 2) {
            if showSender {
                Text(message.senderName).font(.app(11, weight: .medium)).foregroundStyle(.secondary).padding(.leading, 10).snooped(9)
            }
            if let q = quoted { QuoteView(quote: q, tint: Networks.color(chat.network)).snooped(9) }
            ForEach(message.attachments, id: \.id) { a in
                if a.mime.hasPrefix("audio/") { VoiceNoteView(attachment: a, tint: Networks.color(chat.network)).snooped() }
                else if message.kind == "gif" || a.mime == "image/gif" { GIFView(attachment: a).snooped() }
                else if a.mime.hasPrefix("video/") { InlineVideoView(attachment: a).snooped() }
                else { AttachmentView(attachment: a).snooped() }
            }
            if message.deleted {
                Label(message.isFromMe ? "You deleted this message" : "This message was deleted", systemImage: "nosign")
                    .font(.app(12).italic()).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary.opacity(0.3)))
            } else if !message.body.isEmpty {
                BubbleText(message: message, tint: Networks.color(chat.network))
                LinkPreviewView(text: message.body, messageID: message.id)
            }
            if message.edited && !message.deleted {
                Text("Edited").font(.app(10)).foregroundStyle(.secondary).padding(.horizontal, 10)
            }
            if !message.reactions.isEmpty { reactionsView.padding(.top, -4) }
            if message.isFromMe {
                if message.status == "failed" { FailedSendLine(message: message, network: chat.network) }
                else if goingUp { SendingFileLine(message: message, network: chat.network) }
                else { StatusLine(message: message, chat: chat, isLastMine: isLastMine) }
            }
        }
        .contextMenu { menu }
        .alert("Edit Message", isPresented: $editing) {
            TextField("Message", text: $editText)
            Button("Save") { model.editMessage(message.id, editText) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Unsend this message for everyone?", isPresented: $confirmUnsend) {
            Button("Unsend", role: .destructive) { model.unsendMessage(message.id) }
        } message: {
            Text(chat.network == "fanvue"
                 ? "It will be removed for \(chat.title) too. Fanvue doesn't allow this for messages a fan has paid for."
                 : "It will be removed from \(chat.title)'s phone too.")
        }
    }

    @ViewBuilder private var reactionsView: some View {
        HStack(spacing: 1) {
            ForEach(Array(Set(message.reactions.map(\.key))).sorted(), id: \.self) { k in Text(k).font(.app(12)) }
            if message.reactions.count > 1 { Text("\(message.reactions.count)").font(.app(10)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(.regularMaterial, in: Capsule())
        .onTapGesture { if canInteract { model.react(message.id, message.reactions.contains(where: { $0.from_me }) ? "" : (message.reactions.first?.key ?? "❤️")) } }
    }

    @ViewBuilder private var menu: some View {
        if message.status == "failed" {
            Button("Try Again") { model.retryMessage(message.id) }
            Button("Remove", role: .destructive) { model.stopSending(message.id) }
            Divider()
        }
        if message.status == "sending", goingUp {
            Button("Stop Sending", role: .destructive) { model.stopSending(message.id) }
            Divider()
        }
        if message.status == "queued" {
            Button("Send Now") { model.sendNow(message.id) }
            Button("Cancel Message", role: .destructive) { model.cancelQueued(message.id) }
            Divider()
        }
        if canInteract {
            Button("Reply") { model.replyingTo[chat.id] = message }
            Menu("React") {
                ForEach(["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥", "🎉"], id: \.self) { e in Button(e) { model.react(message.id, e) } }
                if message.reactions.contains(where: { $0.from_me }) { Divider(); Button("Remove My Reaction") { model.react(message.id, "") } }
            }
            if canEdit { Button("Edit…") { editText = message.body; editing = true } }
        }
        if canUnsend { Button("Unsend…", role: .destructive) { confirmUnsend = true } }
        if canInteract || canUnsend { Divider() }
        MessageCopyItems(message: message)
    }
}

struct BubbleText: View {
    let message: MessageRow
    let tint: Color
    var body: some View {
        let studioChrome = StudioMode.shared.showChrome
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Text(LinkifiedText.make(message.body))
            .font(.app(13))
            .textSelection(.enabled)
            .overlay { MessageMenuOnText() }
            .tint(message.isFromMe ? .white : .accentColor)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .foregroundStyle(message.isFromMe ? .white : .primary)
            .background {
                if studioChrome {
                    if message.isFromMe {
                        shape.fill(LinearGradient(colors: [tint, tint.opacity(0.86)], startPoint: .top, endPoint: .bottom))
                    } else {
                        shape.fill(Color(nsColor: .controlBackgroundColor))
                    }
                } else {
                    shape.fill(message.isFromMe ? tint : Color(nsColor: .controlBackgroundColor))
                }
            }
            .overlay {
                if studioChrome {
                    if message.isFromMe {
                        shape.strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.26), .clear], startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.75
                        )
                    } else {
                        shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    }
                }
            }
            .snooped()
    }
}

/// The message being replied to, shown above the reply.
struct QuoteView: View {
    let quote: MessageRow
    let tint: Color
    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5).fill(tint).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(quote.isFromMe ? "You" : (quote.senderName.isEmpty ? "Them" : quote.senderName)).font(.app(11, weight: .semibold)).foregroundStyle(tint)
                Text(quote.body.isEmpty ? "Attachment" : quote.body).font(.app(11)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: 280, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Under your own bubbles: delivery state drawn the way each app draws it.
/// Rate-limited messages show a tiny clock (they already look sent on your side) until they go out.
/// A message that didn't go out: the reason in full, in plain words, right under the bubble,
/// with the one next step. (It used to be a tooltip on a small red icon.)
struct FailedSendLine: View {
    @Environment(AppModel.self) private var model
    let message: MessageRow
    let network: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill").font(.app(10)).foregroundStyle(.red)
            Text("Not sent. " + SendErrorText.plain(message.error, network: network))
                .font(.app(11)).foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Button("Try Again") { model.retryMessage(message.id) }
                .buttonStyle(.link).font(.app(11, weight: .semibold)).fixedSize()
            Button("Remove") { model.stopSending(message.id) }
                .buttonStyle(.link).font(.app(11)).fixedSize().help("Take this unsent message out of the chat")
        }
        .frame(maxWidth: 420, alignment: .trailing)
        .padding(.trailing, 4).padding(.top, 1)
    }
}

struct StatusLine: View {
    let message: MessageRow
    let chat: ChatRow
    var isLastMine = false

    var body: some View {
        HStack(spacing: 3) {
            switch message.status {
            case "queued":
                if !message.error.isEmpty {
                    Image(systemName: "clock").font(.app(9))
                        .help(message.error + " — it goes out by itself as soon as it can.")
                } else if Double(message.queuedUntil) / 1000 > Date().timeIntervalSince1970 {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let left = max(0, Double(message.queuedUntil) / 1000 - ctx.date.timeIntervalSince1970)
                        Image(systemName: "clock").font(.app(9))
                            .help(left > 0 ? "Sending in \(Int(left.rounded(.up)))s to stay within safe limits. Right-click → Send Now." : "Sending…")
                    }
                } else {
                    Image(systemName: "clock").font(.app(9)).help("Sending…")
                }
            case "sending":
                Image(systemName: "clock").font(.app(9)).opacity(0.5)
            case "failed":
                Image(systemName: "exclamationmark.circle.fill").font(.app(10)).foregroundStyle(.red)
                    .help(message.error)
            default:
                NativeTicks(network: chat.network, status: message.status, isLast: isLastMine, chat: chat)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.trailing, 4)
    }
}

/// WhatsApp ✓ ✓✓ blue✓✓ · Signal ◯✓ ◯◯ ●● · Telegram ✓ ✓✓ · iMessage "Delivered"/"Read" under the last one ·
/// Messenger ◯✓ ●✓ then their photo · LinkedIn their photo when seen.
struct NativeTicks: View {
    let network: String
    let status: String
    let isLast: Bool
    let chat: ChatRow

    var body: some View {
        switch network {
        case "whatsapp":
            switch status {
            case "read": double("checkmark").foregroundStyle(Color(red: 0.33, green: 0.74, blue: 0.92)).help("Read")
            case "delivered": double("checkmark").help("Delivered")
            default: single("checkmark").help("Sent")
            }
        case "signal":
            switch status {
            case "read": pair("checkmark.circle.fill").help("Read")
            case "delivered": pair("checkmark.circle").help("Delivered")
            default: Image(systemName: "checkmark.circle").font(.app(10)).help("Sent")
            }
        case "telegram":
            if status == "read" { double("checkmark").foregroundStyle(Networks.color("telegram")).help("Read") }
            else { single("checkmark").foregroundStyle(Networks.color("telegram")).help("Sent") }
        case "imessage":
            if isLast && (status == "read" || status == "delivered") {
                Text(status == "read" ? "Read" : "Delivered").font(.app(10, weight: .medium))
            }
        case "messenger":
            if status == "read" {
                if isLast { face }
            } else if status == "delivered" {
                Image(systemName: "checkmark.circle.fill").font(.app(10)).help("Delivered")
            } else {
                Image(systemName: "checkmark.circle").font(.app(10)).help("Sent")
            }
        case "linkedin":
            if status == "read" && isLast { face }
        case "fanvue":
            if status == "read" { double("checkmark").foregroundStyle(Networks.color("fanvue")).help("Seen") }
            else { single("checkmark").help("Sent") }
        default:
            single("checkmark")
        }
    }

    private func single(_ s: String) -> some View { Image(systemName: s).font(.app(8, weight: .bold)) }

    private func double(_ s: String) -> some View {
        ZStack(alignment: .leading) {
            Image(systemName: s).font(.app(8, weight: .bold))
            Image(systemName: s).font(.app(8, weight: .bold)).offset(x: CGFloat(4).z)
        }
        .padding(.trailing, CGFloat(4).z)
    }

    private func pair(_ s: String) -> some View {
        ZStack(alignment: .leading) {
            Image(systemName: s).font(.app(10))
            Image(systemName: s).font(.app(10)).offset(x: CGFloat(6).z)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)).offset(x: CGFloat(6).z))
        }
        .padding(.trailing, CGFloat(6).z)
    }

    /// The tiny photo of who read it (Messenger / LinkedIn style).
    private var face: some View {
        Avatar(title: chat.title, network: chat.network, size: 14, imagePath: chat.avatarPath, badge: false).help("Seen")
    }
}

struct AttachmentView: View {
    @Environment(AppModel.self) private var model
    let attachment: AttachmentRow
    @State private var image: NSImage?
    @State private var localPath: String?
    @State private var downloading = false
    /// Why the photo couldn't be shown (nil while loading or when it's fine).
    @State private var loadError: String?
    /// The problem isn't fixed by trying again (too large to fetch on its own, or macOS can't draw it):
    /// a click opens the photo in Preview instead.
    @State private var openOnTap = false
    @State private var attempt = 0

    private var isPicture: Bool { attachment.mime.hasPrefix("image/") || (attachment.mime.hasPrefix("video/") && attachment.thumbPath != nil) }

    var body: some View {
        Group {
            if isPicture {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .frame(maxWidth: CGFloat(240).z, maxHeight: CGFloat(240).z)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay { if attachment.mime.hasPrefix("video/") { Image(systemName: "play.circle.fill").font(.app(34)).foregroundStyle(.white.opacity(0.9)) } }
                        .onTapGesture { open() }
                } else {
                    placeholder
                }
            } else {
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let image {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                                .frame(width: CGFloat(220).z, height: CGFloat(130).z, alignment: .top).clipped()
                        }
                        HStack(spacing: 6) {
                            Image(systemName: icon)
                            Text(attachment.name.isEmpty ? "Attachment" : attachment.name).lineLimit(2).multilineTextAlignment(.leading)
                            if attachment.size > 0 {
                                Text(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file)).font(.app(11)).foregroundStyle(.secondary).fixedSize()
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .frame(maxWidth: image == nil ? CGFloat(300).z : CGFloat(220).z, alignment: .leading)
                        .fixedSize(horizontal: image == nil, vertical: true)
                    }
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain)
            }
        }
        .overlay { if downloading && image != nil { ProgressView().controlSize(.small) } }
        .task(id: "\(attachment.id)|\(attachment.localPath ?? "")|\(attempt)") { await load() }
        .onDisappear {
            if isPicture || (!attachment.mime.hasPrefix("video/") && attachment.localPath != nil) {
                image = nil
            }
        }
    }

    /// Grey box while the photo loads; if it can't load, says why with a Try Again button. Clicking it always works.
    private var placeholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.quaternary)
            if let message = loadError {
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark").font(.app(20)).foregroundStyle(.secondary)
                    Text(message).font(.app(11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(openOnTap ? "Open" : "Try Again") { retryOrOpen() }.controlSize(.small)
                }
                .padding(10)
            } else {
                VStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading photo…").font(.app(10)).foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: CGFloat(200).z, height: CGFloat(150).z)
        .contentShape(Rectangle())
        .onTapGesture { retryOrOpen() }
    }

    private func retryOrOpen() {
        if loadError == nil || openOnTap { open() } else { loadError = nil; attempt += 1 }
    }

    private func load() async {
        localPath = attachment.localPath
        loadError = nil
        openOnTap = false
        // A document already on this Mac shows its first page.
        if !attachment.mime.hasPrefix("image/"), !attachment.mime.hasPrefix("video/"), attachment.id > 0, let p = attachment.localPath {
            image = await Thumbnails.shared.documentCard(path: p, maxPixel: 440)
            return
        }
        guard isPicture || attachment.thumbPath != nil else { return }
        // 1. The full photo if it's on this Mac, else the small preview the sender included.
        if attachment.mime.hasPrefix("image/"), let p = attachment.localPath, let img = await Thumbnails.shared.thumbnail(path: p, maxPixel: 480) {
            image = img
            return
        }
        if let t = attachment.thumbPath, let img = await Thumbnails.shared.thumbnail(path: t, maxPixel: 480) {
            image = img
        }
        if image == nil, !attachment.mime.hasPrefix("image/") || attachment.id <= 0 {
            // A video whose preview can't be drawn, or a photo that isn't saved anywhere yet.
            openOnTap = true
            loadError = attachment.mime.hasPrefix("video/") ? "The preview of this video can't be shown. Click to play it." : "This photo can't be shown here. Click to open it."
            AppLog.write("attachment: no preview to show attachment=\(attachment.id) mime=\(attachment.mime)")
            return
        }
        // 2. Photos: download the full one now (many apps, Signal included, send no preview at all,
        //    so waiting for a click left a grey box). Videos keep their preview until you open them.
        guard attachment.mime.hasPrefix("image/"), attachment.id > 0 else { return }
        guard attachment.size < 25_000_000 else {
            if image == nil {
                openOnTap = true
                loadError = "This photo is large (\(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file))). Click to download and open it."
            }
            return
        }
        downloading = true
        defer { downloading = false }
        do {
            let r = try await model.core.call("attachment.open", ["attachment_id": attachment.id]) as? [String: Any]
            guard let full = r?["path"] as? String, !full.isEmpty else {
                throw NSError(domain: "Frequency", code: 1, userInfo: [NSLocalizedDescriptionKey: "the app didn't get a file back"])
            }
            localPath = full
            if let img = await Thumbnails.shared.thumbnail(path: full, maxPixel: 480) {
                image = img
            } else if image == nil {
                openOnTap = true
                loadError = "This photo downloaded but can't be shown here. Click to open it in Preview."
                AppLog.write("photo: attachment=\(attachment.id) mime=\(attachment.mime) downloaded but couldn't be decoded")
            }
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            if image == nil { loadError = "Couldn't download this photo: \(error.localizedDescription)" }
            AppLog.write("photo: attachment=\(attachment.id) mime=\(attachment.mime) download failed: \(error.localizedDescription)")
        }
    }

    private var icon: String {
        if attachment.mime.hasPrefix("video/") { return "film" }
        if attachment.mime.hasPrefix("audio/") { return "waveform" }
        return "doc"
    }

    /// Videos play in Frequency; everything else opens in its normal app (Preview, etc.).
    private func show(_ url: URL) {
        if attachment.mime.hasPrefix("video/") { model.playingVideo = url } else { NSWorkspace.shared.open(url) }
    }

    private func open() {
        guard attachment.id > 0 else {
            if let p = localPath { show(URL(fileURLWithPath: p)) }
            return
        }
        guard !downloading else { return }
        downloading = true
        Task {
            defer { downloading = false }
            do {
                let r = try await model.core.call("attachment.open", ["attachment_id": attachment.id]) as? [String: Any]
                if let p = r?["path"] as? String {
                    localPath = p
                    if attachment.mime.hasPrefix("image/") { image = await Thumbnails.shared.thumbnail(path: p, maxPixel: 480) }
                    show(URL(fileURLWithPath: p))
                }
            } catch {
                model.notice = "Couldn't download: \(error.localizedDescription)"
                AppLog.write("attachment: open failed attachment=\(attachment.id) mime=\(attachment.mime): \(error.localizedDescription)")
            }
        }
    }
}

/// Decodes images at display size with ImageIO (never the full bitmap) into a 32 MB-capped cache.
actor Thumbnails {
    static let shared = Thumbnails()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 16 << 20
        return c
    }()

    /// Empties the cache (used when you switch to another app; images re-decode in a few ms when you're back).
    func clear() { cache.removeAllObjects() }

    /// Keep Everything Loaded raises this; normal mode gives the memory back.
    func setBudget(megabytes: Int) {
        cache.totalCostLimit = max(4, megabytes) << 20
    }

    func cached(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }
    func keep(_ img: NSImage, _ key: String, bytes: Int) { cache.setObject(img, forKey: key as NSString, cost: bytes) }

    /// First frame of a video, decoded small and cached.
    func videoFrame(path: String, maxPixel: Int) async -> NSImage? {
        let key = "\(path)#v\(maxPixel)" as NSString
        if let img = cache.object(forKey: key) { return img }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let (cg, _) = try? await gen.image(at: .zero) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
        cache.setObject(img, forKey: key, cost: cg.bytesPerRow * cg.height)
        return img
    }

    func thumbnail(path: String, maxPixel: Int) -> NSImage? {
        let key = "\(path)#\(maxPixel)" as NSString
        if let img = cache.object(forKey: key) { return img }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
        cache.setObject(img, forKey: key, cost: cg.bytesPerRow * cg.height)
        return img
    }
}

/// What each network lets you do with a message, with the same time limits as its phone app.
enum MessageActions {
    static func interactive(_ network: String) -> Bool { ["whatsapp", "signal", "telegram"].contains(network) }
    static func canEdit(_ network: String, sentAt ts: Int64) -> Bool {
        let age = Date().timeIntervalSince1970 * 1000 - Double(ts)
        switch network {
        case "whatsapp": return age < 15 * 60_000
        case "signal": return age < 24 * 3_600_000
        case "telegram": return age < 48 * 3_600_000
        default: return false
        }
    }
    static func canUnsend(_ network: String, sentAt ts: Int64) -> Bool {
        let age = Date().timeIntervalSince1970 * 1000 - Double(ts)
        switch network {
        case "whatsapp": return age < 2 * 86_400_000
        case "signal": return age < 86_400_000
        case "telegram": return true
        case "fanvue": return true // Fanvue itself refuses for paid-for and mass messages, and says so
        default: return false
        }
    }
}

/// Three dots that pulse, like the phone apps' typing bubble. Animates only while visible.
struct TypingDots: View {
    @State private var on = false
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3) { i in
                Circle().frame(width: 5, height: 5).foregroundStyle(.secondary)
                    .opacity(on ? 1 : 0.3)
                    .animation(.easeInOut(duration: 0.5).repeatForever().delay(Double(i) * 0.15), value: on)
            }
        }
        .onAppear { on = true }
    }
}

/// Tabs mode & Studio Mode: the person's name and quick actions sit at the top of the chat.
struct ChatHeaderBar: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    var body: some View {
        let studio = StudioMode.shared
        let studioChrome = studio.showChrome
        HStack(spacing: 10) {
            Avatar(title: chat.title, network: chat.network, size: 28, imagePath: chat.avatarPath, badge: false)
                .snooped(9)
            VStack(alignment: .leading, spacing: 1) {
                Text(chat.title)
                    .font(.app(14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(Networks.name(chat.network) + (chat.space == "work" ? " · Work" : ""))
                    .font(.app(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 0, alignment: .leading)
            .snooped(9)
            if chat.network == "fanvue" {
                FanvueChatInfo(chat: chat).padding(.leading, 8)
                    .snooped(9, keepsState: true)
            }
            Spacer(minLength: 8)
            if chat.network == "whatsapp" {
                HStack(spacing: 6) {
                    Button {
                        WhatsAppCalls.shared.startCall(chat: chat, video: false)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "phone.fill").font(.system(size: 11, weight: .semibold))
                            Text("Call").font(.system(size: 11, weight: .medium)).lineLimit(1)
                        }
                        .fixedSize()
                    }
                    .buttonStyle(StudioHoverPillStyle(active: false, tint: Networks.color("whatsapp")))
                    .help("Voice call on WhatsApp inside Frequency")
                    .contextMenu {
                        Button("Voice Call in Frequency") { WhatsAppCalls.shared.startCall(chat: chat, video: false) }
                        if WhatsAppCalls.desktopAppAvailable {
                            Button("Voice Call in WhatsApp Desktop") { WhatsAppCalls.shared.startCall(chat: chat, video: false, useDesktop: true) }
                        }
                    }

                    Button {
                        WhatsAppCalls.shared.startCall(chat: chat, video: true)
                    } label: {
                        Image(systemName: "video.fill").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(StudioHoverPillStyle(active: false, tint: Networks.color("whatsapp")))
                    .help("Video call on WhatsApp inside Frequency")
                    .contextMenu {
                        Button("Video Call in Frequency") { WhatsAppCalls.shared.startCall(chat: chat, video: true) }
                        if WhatsAppCalls.desktopAppAvailable {
                            Button("Video Call in WhatsApp Desktop") { WhatsAppCalls.shared.startCall(chat: chat, video: true, useDesktop: true) }
                        }
                    }
                }
                .fixedSize()
                .layoutPriority(1)
            }
            if studioChrome {
                HStack(spacing: 6) {
                    if chat.network == "fanvue" {
                        Button {
                            FanvueSchedulerWindow.show()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "calendar.badge.plus").font(.system(size: 11, weight: .semibold))
                                Text("Schedule").font(.system(size: 11, weight: .medium)).lineLimit(1)
                            }
                            .fixedSize()
                        }
                        .buttonStyle(StudioHoverPillStyle(active: false, tint: Networks.color("fanvue")))
                        .help("Open Fanvue Post Scheduler")
                    }

                    Button {
                        model.setFlags(chat.id, ["pinned": !chat.pinned])
                    } label: {
                        Image(systemName: chat.pinned ? "pin.fill" : "pin")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(StudioHoverPillStyle(active: chat.pinned, tint: .accentColor))
                    .help(chat.pinned ? "Unpin chat" : "Pin chat")

                    Button {
                        model.setFlags(chat.id, ["space_override": chat.space == "work" ? "personal" : "work"])
                    } label: {
                        Image(systemName: chat.space == "work" ? "briefcase.fill" : "briefcase")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(StudioHoverPillStyle(active: chat.space == "work", tint: .blue))
                    .help(chat.space == "work" ? "Move to Personal" : "Move to Work")

                    if studio.allowSplit {
                        Button {
                            studio.toggleSmartSplit(primary: model.filter)
                        } label: {
                            Image(systemName: "rectangle.split.2x1")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(StudioHoverPillStyle(active: studio.splitFilter != nil, tint: .accentColor))
                        .help(studio.splitFilter != nil ? "Close Split View (⌘\\)" : "Split Beside (⌘\\)")
                    }
                }
                .fixedSize()
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background {
            if studioChrome {
                Rectangle().fill(.ultraThinMaterial)
            }
        }
        .snoopArea()
    }
}
