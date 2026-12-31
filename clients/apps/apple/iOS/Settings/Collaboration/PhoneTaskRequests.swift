import SwiftUI
import UIKit
import Observation
import CommaCore

@MainActor @Observable final class PhoneTaskRequestsModel {
    let feed: WorkspaceTopic
    var scope: WorkspaceSettingsScope { feed.scope }
    var invite: URL?
    var link = ""
    private(set) var linkPreview = CoreJSON(value: nil)
    private var previewedLink = ""
    private(set) var invitePreview = CoreJSON(value: nil)
    private var previewedInvite = ""
    private var invitePreviewToken = 0
    init(store: CommaStore, workspace: Workspace) {
        feed = WorkspaceTopic(store: store, workspace: workspace, topic: "taskRequests", parameters: ["prefer": workspace.id], workspaceField: true)
    }
    func rows(_ key: String) -> [NSDictionary] { feed.value.object?.objects(key) ?? [] }
    func refresh() async { _ = await scope.perform("taskRequests.refresh", workspaceParameter: false) }
    var hasMoreIncoming: Bool { feed.value.object?.string("incomingNextCursor") != nil }
    func moreIncoming() async { _ = await scope.perform("taskRequests.moreIncoming") }
    func getIncoming(_ id: String) async throws -> NSDictionary? {
        try await scope.call("taskRequests.getIncoming", ["request": id]).object
    }
    func invitePerson() async {
        let result = await scope.perform("taskRequests.createInvite", ["mode": "review"])
        invite = result?.object?.string("inviteUrl").flatMap(URL.init(string:))
    }
    func setMode(grant: String, mode: String) async {
        _ = await scope.perform("taskRequests.setMode", ["grant": grant, "mode": mode])
    }
    func setOwnAutoAccept(_ enabled: Bool) async {
        _ = await scope.perform("taskRequests.setOwnMode", ["mode": enabled ? "auto_accept" : "review"])
    }
    /// What accepting [invitation] in this workspace gives the inviter.
    func previewInvitation(_ invitation: String) async {
        let trimmed = invitation.trimmingCharacters(in: .whitespacesAndNewlines)
        invitePreviewToken += 1
        let token = invitePreviewToken
        let value = await scope.perform("taskRequests.invitePreview", ["invite": trimmed])
        guard token == invitePreviewToken else { return }
        previewedInvite = trimmed; invitePreview = value ?? CoreJSON(value: nil)
    }
    func invalidateInvitePreview() { invitePreviewToken += 1; invitePreview = CoreJSON(value: nil); previewedInvite = "" }
    /// Accepted only as previewed, in this workspace: the inviter may send requests back to it.
    func acceptInvitation(_ invitation: String) async -> Bool {
        let trimmed = invitation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard previewedInvite == trimmed, let preview = invitePreview.object, !preview.bool("own") else { return false }
        return await scope.perform("taskRequests.acceptInvite", ["invite": trimmed]) != nil
    }
    func previewLink() async {
        let requested = link
        let value = await scope.perform("taskRequests.linkPreview", ["link": requested], workspaceParameter: false)
        guard requested == link else { return }
        previewedLink = requested; linkPreview = value ?? CoreJSON(value: nil)
    }
    func invalidatePreview() { linkPreview = CoreJSON(value: nil); previewedLink = "" }
    func acceptLink() async {
        guard previewedLink == link, linkPreview.object != nil else { return }
        if await scope.perform("taskRequests.acceptLink", ["link": link], workspaceParameter: false) != nil { link = ""; linkPreview = CoreJSON(value: nil) }
    }
}

struct PhoneTaskRequestsView: View {
    private struct PendingCftUnlink {
        let id: String
        let name: String
    }

    @State var model: PhoneTaskRequestsModel
    @State private var revoking: String?
    @State private var removingLink: String?
    @State private var deletingSent: String?
    @State private var removingCftLink: PendingCftUnlink?
    @State private var acceptingInvitation = false

    var body: some View {
        SettingsPage {
            if !model.feed.loaded { ProgressView().frame(maxWidth: .infinity) }
            incoming
            access
            targets
            sent
            linkedAccounts
            cftLinks
            if let error = model.scope.error { InlineError(message: error, retry: { Task { await model.refresh() } }) }
        }
        .pageTitle("Task requests")
        .task { await model.feed.follow() }
        .refreshable { await model.refresh() }
        .navigationDestination(isPresented: $acceptingInvitation) { PhoneAcceptRequestInvitationView(model: model) }
        .confirmationDialog("Revoke this access?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), titleVisibility: .visible) {
            if let grant = revoking { Button("Revoke access", role: .destructive) { Task { _ = await model.scope.perform("taskRequests.revokeGrant", ["grant": grant]) }; revoking = nil } }
        } message: { Text("Waiting requests from this person will be declined.") }
        .confirmationDialog("Unlink this account?", isPresented: Binding(get: { removingLink != nil }, set: { if !$0 { removingLink = nil } }), titleVisibility: .visible) {
            if let id = removingLink { Button("Unlink account", role: .destructive) { Task { _ = await model.scope.perform("taskRequests.removeLink", ["id": id], workspaceParameter: false) }; removingLink = nil } }
        }
        .confirmationDialog(
            removingCftLink.map { !$0.name.isEmpty ? String(localized: "Unlink “\($0.name)”?") : String(localized: "cft_link_remove_title") }
                ?? String(localized: "cft_link_remove_title"),
            isPresented: Binding(get: { removingCftLink != nil }, set: { if !$0 { removingCftLink = nil } }),
            titleVisibility: .visible
        ) {
            if let org = removingCftLink {
                Button("Unlink organization", role: .destructive) {
                    Task { _ = await model.scope.perform("taskRequests.unlinkCft", ["org": org.id], workspaceParameter: false) }
                    removingCftLink = nil
                }
                Button("Keep link", role: .cancel) { removingCftLink = nil }
            }
        }
        .confirmationDialog("Remove request from your list?", isPresented: Binding(get: { deletingSent != nil }, set: { if !$0 { deletingSent = nil } }), titleVisibility: .visible) {
            if let id = deletingSent {
                Button("Remove request", role: .destructive) {
                    deletingSent = nil
                    Task { _ = await model.scope.perform("taskRequests.hide", ["request": id]) }
                }
                Button("Keep in list", role: .cancel) { deletingSent = nil }
            }
        } message: { Text("It will be removed from your lists across devices. The recipient's task is not affected.") }
        .disabled(model.scope.busy || !model.scope.current)
    }

    private var incoming: some View {
        SettingsSection(Text("task_requests_incoming")) {
            ForEach(model.rows("incoming"), id: \.self) { request in
                NavigationLink { PhoneRequestDetail(model: model, request: request, incoming: true) } label: {
                    HStack(spacing: GroupedSurface.groupSpacing) {
                        description(request.string("title") ?? String(localized: "Task request"),
                                    detail: [personName(request.object("sender")), date(request.int("created_at"))].filter { !$0.isEmpty }.joined(separator: " · "))
                        Text("task_requests_review").font(.subheadline).foregroundStyle(CommaTheme.brandSolid)
                    }.surfaceRowFrame()
                }.buttonStyle(SurfaceRowButtonStyle())
            }
            if model.feed.loaded, model.rows("incoming").isEmpty { SettingsRow(Text("task_requests_incoming_empty")) }
        }
    }

    private var isTeamWorkspace: Bool { model.scope.workspace.kind == "team" }

    private var access: some View {
        section("task_requests_senders", action: {
            if !isTeamWorkspace {
                Button {
                    Task {
                        await model.invitePerson()
                        if let invite = model.invite { copy(invite.absoluteString) }
                    }
                } label: { Label { Text("task_requests_create_invite") } icon: { CentralIcon("central-plus-small", size: 16) } }
                    .buttonStyle(CommaButtonStyle(hierarchy: .secondary, compact: true))
            }
        }) {
            ForEach(model.rows("grants").filter { $0.string("status") != "revoked" }, id: \.self) { grant in
                HStack(spacing: GroupedSurface.groupSpacing) {
                    description(grant.string("status") == "invited" ? String(localized: "task_requests_open_invite") : personName(grant.object("grantee")),
                                detail: grantDescription(grant))
                    Menu {
                        if isTeamWorkspace {
                            if let userID = grant.object("grantee")?.string("id") {
                                Button("Block \(personName(grant.object("grantee")))", role: .destructive) {
                                    Task { _ = await model.scope.perform("taskRequests.block", ["user": userID]) }
                                }
                            }
                        } else {
                            if grant.string("status") == "invited" {
                                if let link = grant.string("invite_url") { Button("task_requests_copy_link") { copy(link) } }
                            } else {
                                let mode = grant.string("mode") == "auto_accept" ? "review" : "auto_accept"
                                Button(mode == "auto_accept" ? "task_requests_switch_auto" : "task_requests_switch_review") {
                                    if let id = grant.string("id") { Task { await model.setMode(grant: id, mode: mode) } }
                                }
                            }
                            Divider()
                            Button("Revoke access", role: .destructive) { revoking = grant.string("id") }
                        }
                    } label: {
                        CentralIcon("inbox-actions", size: 20, relativeTo: .body)
                            .foregroundStyle(CommaTheme.textSecondary)
                            .frame(width: GroupedSurface.rowHeight, height: GroupedSurface.rowHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("Manage access for \(grant.string("status") == "invited" ? String(localized: "task_requests_open_invite") : personName(grant.object("grantee")))"))
                    .accessibilityIdentifier("requestAccessMenu-" + (grant.string("id") ?? ""))
                }.surfaceRowFrame()
            }
            if model.feed.loaded, model.rows("grants").filter({ $0.string("status") != "revoked" }).isEmpty {
                SettingsRow(Text("task_requests_senders_empty"))
            }
            if let invite = model.invite {
                ShareLink(item: invite) { SettingsRow(Text("Share invitation"), role: .action) }.buttonStyle(SurfaceRowButtonStyle())
            }
        }
    }

    private var targets: some View {
        section("task_requests_targets", action: {
            if !isTeamWorkspace {
                Button { acceptingInvitation = true } label: {
                    Label { Text("task_requests_enter_invite") } icon: { CentralIcon("central-plus-small", size: 16) }
                }.buttonStyle(CommaButtonStyle(hierarchy: .secondary, compact: true))
            }
        }) {
            ForEach(model.rows("targets"), id: \.self) { target in
                NavigationLink { PhoneSendRequestView(model: model, target: target) } label: {
                    HStack(spacing: GroupedSurface.groupSpacing) {
                        description([personName(target.object("workspace")?.object("owner")), target.object("workspace")?.string("name") ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                                    detail: String(localized: "\(target.int("sent_today") ?? 0) of \(target.int("daily_limit") ?? 0) sent today"))
                        Text("task_requests_send").font(.subheadline).foregroundStyle(CommaTheme.brandSolid)
                    }.surfaceRowFrame()
                }.buttonStyle(SurfaceRowButtonStyle())
            }
            ForEach(model.rows("swarmTargets"), id: \.self) { org in
                let orgName = org.string("org_name") ?? ""
                Text("cft_swarm_group_organization \(orgName)").font(.footnote).foregroundStyle(CommaTheme.textTertiary).surfaceRowFrame()
                ForEach(org.objects("swarms"), id: \.self) { swarm in
                    NavigationLink {
                        PhoneSendRequestView(model: model, target: swarm, org: org)
                    } label: {
                        description(swarm.string("name") ?? "", detail: String(localized: "cft_swarm_org_pays"))
                            .surfaceRowFrame()
                    }.buttonStyle(SurfaceRowButtonStyle())
                }
            }
            if model.feed.loaded, model.rows("targets").isEmpty, model.rows("swarmTargets").isEmpty {
                SettingsRow(Text("task_requests_targets_empty"))
            }
        }
    }

    private var sent: some View {
        SettingsSection(Text("task_requests_sent")) {
            ForEach(model.rows("sent"), id: \.self) { request in
                HStack(spacing: GroupedSurface.groupSpacing) {
                    NavigationLink { PhoneRequestDetail(model: model, request: request, incoming: false) } label: {
                        description(request.string("title") ?? String(localized: "Task request"),
                                    detail: [personName(request.object("workspace")?.object("owner")), requestStatusName(request.string("status"), taskStatus: request.string("task_status")), request.string("decline_reason") ?? "", request.string("reply") ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    }.buttonStyle(.plain)
                    if request.string("status") == "pending", let id = request.string("id") {
                        Button("Withdraw request", role: .destructive) {
                            Task { _ = await model.scope.perform("taskRequests.withdraw", ["request": id]) }
                        }.font(.subheadline)
                    } else if let id = request.string("id") {
                        Button("Remove from list", role: .destructive) { deletingSent = id }.font(.subheadline)
                    }
                }.surfaceRowFrame()
            }
            let swarmRequests = model.feed.value.object?.object("swarmSent")?.objects("data") ?? []
            ForEach(swarmRequests, id: \.self) { request in
                NavigationLink {
                    PhoneSwarmRequestDetail(model: model, initial: request)
                } label: {
                    description(request.string("title") ?? "", detail: phoneSwarmSummary(request))
                        .surfaceRowFrame()
                }.buttonStyle(SurfaceRowButtonStyle())
            }
            if model.feed.loaded, model.rows("sent").isEmpty, swarmRequests.isEmpty {
                SettingsRow(Text("task_requests_sent_empty"))
            }
        }
    }

    @ViewBuilder private var cftLinks: some View {
        if let links = model.feed.value.object?["cftPersonalLinks"] as? [NSDictionary] {
            SettingsSection(Text("cft_link_organizations")) {
                ForEach(links, id: \.self) { link in
                    HStack {
                        description(link.string("org_name") ?? "", detail: String(localized: "cft_link_linked"))
                        Spacer()
                        Button("Unlink", role: .destructive) {
                            if let id = link.string("org_id") {
                                removingCftLink = PendingCftUnlink(
                                    id: id,
                                    name: link.string("org_name")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                )
                            }
                        }
                    }.surfaceRowFrame()
                }
                if links.isEmpty { SettingsRow(Text("cft_link_empty")) }
                if let host = MiniAppSharedLink.webHost(apiOrigin: model.scope.store.configuration.baseURL),
                   let url = URL(string: "https://" + host + "/#/settings?category=task-requests") {
                    Link(destination: url) {
                        SettingsRow(Text("cft_link_browser"), role: .action) { SettingsChevron() }
                    }.buttonStyle(SurfaceRowButtonStyle())
                }
            }
        }
    }

    private var linkedAccounts: some View {
        SettingsSection(Text("task_requests_links")) {
            ForEach(model.rows("links"), id: \.self) { account in
                HStack(spacing: GroupedSurface.groupSpacing) {
                    description(account.string("name") ?? account.string("provider") ?? "",
                                detail: [account.string("provider") ?? "", account.string("email") ?? "", account.string("workspace") ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    Button("Unlink", role: .destructive) { removingLink = account.string("id") }.font(.subheadline)
                }.surfaceRowFrame()
            }
            if model.feed.loaded, model.rows("links").isEmpty { SettingsRow(Text("task_requests_links_empty")) }
            if let own = model.feed.value.object?.string("own") {
                VStack(alignment: .leading, spacing: GroupedSurface.groupSpacing / 2) {
                    Toggle("task_requests_own_auto", isOn: Binding(get: { own == "auto_accept" }, set: { enabled in
                        Task { await model.setOwnAutoAccept(enabled) }
                    })).tint(CommaTheme.brandSolid)
                    Text("task_requests_own_auto_description").font(.footnote).foregroundStyle(CommaTheme.textTertiary)
                }.surfaceRowFrame()
            }
            NavigationLink { PhoneLinkChatAccountView(model: model) } label: {
                SettingsRow(Text("Link a chat account"), role: .action) { SettingsChevron() }
            }.buttonStyle(SurfaceRowButtonStyle())
        }
    }

    private func section<Action: View, Rows: View>(_ title: LocalizedStringKey, @ViewBuilder action: () -> Action,
                                                   @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: GroupedSurface.groupSpacing) {
            SurfaceCaption(title: Text(title)) { action() }
            SurfaceGroup { rows() }
        }
    }

    private func description(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: GroupedSurface.groupSpacing / 2) {
            Text(verbatim: title).font(.body).foregroundStyle(CommaTheme.textPrimary)
            if !detail.isEmpty { Text(verbatim: detail).font(.footnote).foregroundStyle(CommaTheme.textTertiary) }
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func grantDescription(_ grant: NSDictionary) -> String {
        if grant.string("status") == "invited" {
            let expiry = date(grant.int("invite_expires_at"))
            return expiry.isEmpty ? "" : String(localized: "Expires \(expiry)")
        }
        let mode = grant.string("mode") == "auto_accept" ? String(localized: "task_requests_mode_auto") : String(localized: "task_requests_mode_review")
        return String(localized: "\(mode) · up to \(grant.int("daily_limit") ?? 0) a day")
    }

    private func personName(_ person: NSDictionary?) -> String { person?.string("name") ?? person?.string("email") ?? "" }
    private func date(_ seconds: Int?) -> String {
        seconds.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .shortened) } ?? ""
    }
    private func copy(_ text: String) {
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
    }
}

private struct PhoneAcceptRequestInvitationView: View {
    let model: PhoneTaskRequestsModel
    @State private var invitation = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SettingsPage {
            SettingsSection(Text("Accept an invitation"), footer: Text("An invitation can be used once and expires after seven days.")) {
                TextField("Invitation link", text: $invitation).textInputAutocapitalization(.never).autocorrectionDisabled().surfaceRowFrame()
                Button("Preview invitation") { Task { await model.previewInvitation(invitation) } }
                    .surfaceRowFrame().disabled(invitation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let preview = model.invitePreview.object {
                    summary(preview).surfaceRowFrame()
                    if !preview.bool("own") {
                        Button("Accept invitation") { Task { if await model.acceptInvitation(invitation) { model.invalidateInvitePreview(); dismiss() } } }.surfaceRowFrame()
                    }
                }
            }
            if let error = model.scope.error { InlineError(message: error, dismiss: { model.scope.error = nil }) }
        }.pageTitle("Accept an invitation")
            .onChange(of: invitation) { _, _ in model.invalidateInvitePreview() }
            .disabled(model.scope.busy || !model.scope.current)
    }

    /// What accepting gives each side, as the server said for this workspace.
    private func summary(_ preview: NSDictionary) -> Text {
        let workspace = preview.object("workspace")
        let owner = workspace?.object("owner")
        let name = owner?.string("name") ?? owner?.string("email") ?? workspace?.string("name") ?? ""
        let theirs = workspace?.string("name") ?? name
        if preview.bool("own") { return Text("This is your own invitation link. Give it to the person you want to work with.") }
        guard let back = preview.object("back") else { return Text("\(name) invites you to send requests to \(theirs). \(name) won't be able to send requests to you.") }
        let ours = back.object("workspace")?.string("name") ?? ""
        return back.string("mode") == "auto_accept"
            ? Text("\(name) invites you to send each other requests. You can then send requests to \(theirs), and \(name) can send requests to \(ours). You already let \(name)'s requests run there without your approval, and that stays.")
            : Text("\(name) invites you to send each other requests. You can then send requests to \(theirs), and \(name) can send requests to \(ours). Requests from \(name) wait for your approval.")
    }
}

private struct PhoneLinkChatAccountView: View {
    @Bindable var model: PhoneTaskRequestsModel
    var body: some View {
        SettingsPage {
            SettingsSection {
                TextField("Account link", text: $model.link).textInputAutocapitalization(.never).autocorrectionDisabled().surfaceRowFrame()
                Button("Preview account") { Task { await model.previewLink() } }.surfaceRowFrame().disabled(model.link.isEmpty)
                if let preview = model.linkPreview.object {
                    Text(verbatim: (preview.string("provider") ?? "") + " · " + (preview.string("name") ?? "")).surfaceRowFrame()
                    Button("Link this account") { Task { await model.acceptLink() } }.surfaceRowFrame()
                }
            }
            if let error = model.scope.error { InlineError(message: error, dismiss: { model.scope.error = nil }) }
        }.pageTitle("Link a chat account")
            .onChange(of: model.link) { _, _ in model.invalidatePreview() }
            .disabled(model.scope.busy || !model.scope.current)
    }
}

struct PhoneRequestDetail: View {
    static let maxDeclineReasonBytes = 1_000

    /// Truncates `text` to at most `maxBytes` UTF-8 bytes without splitting an extended grapheme cluster.
    static func clampUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let step = text[end..<next].utf8.count
            if bytes + step > maxBytes { break }
            bytes += step
            end = next
        }
        return String(text[..<end])
    }

    let model: PhoneTaskRequestsModel
    let request: NSDictionary
    let incoming: Bool
    @State private var reason = ""
    @State private var declining = false
    @State private var editedCftReply: String?
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss
    private var id: String { request.string("id") ?? "" }
    var current: NSDictionary {
        if incoming {
            return model.rows("received").first { $0.string("id") == id }
                ?? model.rows("incoming").first { $0.string("id") == id }
                ?? request
        }
        return model.rows("sent").first { $0.string("id") == id } ?? request
    }
    var body: some View {
        let pendingIncoming = incoming && current.string("status") == "pending"
        Group {
            if pendingIncoming {
                pendingIncomingBody
            } else {
                conversationBody
            }
        }
        .toolbar {
            if !pendingIncoming {
                ToolbarItem(placement: .principal) {
                    conversationTitleBar
                }
            }
            if !incoming, !id.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if current.string("status") == "pending" {
                            Button(role: .destructive) {
                                Task { _ = await model.scope.perform("taskRequests.withdraw", ["request": id]) }
                            } label: {
                                Label { Text("Withdraw request") } icon: { MenuIcon.destructive("icon-close") }
                            }
                        } else {
                            Button(role: .destructive) { deleting = true } label: {
                                Label { Text("Remove from list") } icon: { MenuIcon.destructive("central-trash-can") }
                            }
                        }
                    } label: {
                        Label("Request actions", image: "icon-more")
                    }
                    .accessibilityIdentifier("requestDetailMore")
                }
            }
        }
        .alert("Decline this request?", isPresented: $declining) {
            TextField("Reason (optional)", text: $reason)
                .onChange(of: reason) { _, value in
                    let clamped = Self.clampUTF8(value, maxBytes: Self.maxDeclineReasonBytes)
                    if clamped != value { reason = clamped }
                }
            Button("Cancel", role: .cancel) {}
            Button("Decline", role: .destructive) {
                let note = Self.clampUTF8(reason.trimmingCharacters(in: .whitespacesAndNewlines), maxBytes: Self.maxDeclineReasonBytes)
                Task { _ = await model.scope.perform("taskRequests.decline", ["request": id, "reason": note]) }
            }
        } message: {
            Text("The sender will see your reason if you add one.")
        }
        .confirmationDialog("Remove request from your list?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Remove request", role: .destructive) {
                Task {
                    if await model.scope.perform("taskRequests.hide", ["request": id]) != nil {
                        dismiss()
                    }
                }
            }
            Button("Keep in list", role: .cancel) {}
        } message: { Text("It will be removed from your lists across devices. The recipient's task is not affected.") }
        .disabled(model.scope.busy || !model.scope.current)
    }

    @ViewBuilder private var cftReview: some View {
        if let source = current.object("cft") {
            VStack(alignment: .leading, spacing: GroupedSurface.groupSpacing) {
                Text("cft_review_source").font(.footnote).foregroundStyle(CommaTheme.textTertiary)
                Text([source.string("org_name"), source.string("swarm_name")].compactMap { $0 }.joined(separator: " / "))
                    .font(.subheadline.weight(.medium))
                if let destination = source.object("destination"),
                   let provider = destination.string("provider"),
                   let chat = destination.string("chat_id"), let thread = destination.string("thread_id") {
                    Text("cft_review_destination_ids \(provider) \(chat) \(thread)").font(.footnote)
                        .foregroundStyle(CommaTheme.textTertiary)
                }
                if let reply = source.object("reply"), let status = reply.string("status") {
                    cftReplyBody(reply, status: status)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func cftReplyBody(_ reply: NSDictionary, status: String) -> some View {
        let pending = status == "pending_review"
        let frozen = reply.text("published_content")
        let draft = editedCftReply ?? reply.text("draft") ?? ""
        let editable = pending && frozen == nil
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let statusKeys = [
            "pending_review": "cft_review_visibility",
            "publishing": "cft_review_publishing",
            "published": "cft_review_published",
            "published_confirmed": "cft_review_published",
            "suppressed": "cft_review_suppressed",
            "publish_uncertain": "cft_review_uncertain",
        ]
        Text("cft_review_draft").font(.subheadline.weight(.medium))
        if let statusKey = statusKeys[status] {
            Text(LocalizedStringKey(statusKey)).font(.footnote).foregroundStyle(CommaTheme.textTertiary)
        }
        if let seconds = reply.double("published_at") {
            Text(Date(timeIntervalSince1970: seconds).formatted(date: .abbreviated, time: .shortened)).font(.footnote)
        }
        if editable {
            TextEditor(text: Binding(get: { draft }, set: { editedCftReply = $0 }))
                .frame(minHeight: GroupedSurface.rowHeight * 3)
                .accessibilityLabel(Text("cft_review_draft"))
            if trimmed.count > 4_000 { Text("cft_review_limit").font(.footnote) }
        } else if let text = frozen ?? reply.text("draft") {
            Text(verbatim: text).font(.subheadline)
        }
        if pending {
            Button("cft_review_publish") { sendCftReply("publish", content: editable ? draft : nil) }
                .disabled(editable && (trimmed.isEmpty || trimmed.count > 4_000))
            Button("cft_review_keep") { sendCftReply("suppress") }
        } else if status == "publishing" {
            Button("cft_review_retry") { sendCftReply("publish") }
        } else if status == "publish_uncertain" {
            Button("cft_review_confirm") { sendCftReply("confirm") }
        }
    }

    private func sendCftReply(_ action: String, content: String? = nil) {
        Task {
            var params = ["request": id, "action": action]
            if let content { params["content"] = content }
            _ = await model.scope.perform("taskRequests.cftReply", params, handled: { error in
                guard error.code == "cft_reply_in_flight" else { return false }
                model.scope.error = String(localized: "cft_review_inflight")
                return true
            })
        }
    }

    private var statusBucket: TaskBucket? {
        let status = current.string("status")
        let taskStatus = incoming ? nil : current.string("task_status")
        return switch status {
        case "pending": nil
        case "accepted":
            taskStatus.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : TaskBucket(status: $0) } ?? .inProgress
        default: .cancelled
        }
    }

    private var statusQuiet: Bool {
        !["pending", "accepted"].contains(current.string("status") ?? "")
    }

    private var statusLabel: String {
        requestStatusName(current.string("status"), taskStatus: incoming ? nil : current.string("task_status"))
    }

    private var headingText: String {
        let raw = current.string("title") ?? ""
        return raw.isEmpty ? String(localized: "Task request") : raw
    }

    /// Two-line navigation title matching `TaskDockHeader`: title over status glyph and label.
    private var conversationTitleBar: some View {
        let bucket = statusBucket
        return VStack(spacing: 1) {
            Text(verbatim: headingText)
                .font(.body.weight(.medium))
                .foregroundStyle(CommaTheme.textPrimary)
                .lineLimit(1)
            HStack(spacing: 4) {
                if let bucket, !statusQuiet {
                    TaskStatusIcon(bucket: bucket, size: 11)
                } else {
                    Image(bucket?.iconName ?? TaskBucket.neutralIconName)
                        .renderingMode(.template).resizable().interpolation(.high)
                        .frame(width: 11, height: 11)
                        .foregroundStyle(CommaTheme.sidebarIcon)
                        .accessibilityHidden(true)
                }
                if bucket == .inProgress, !statusQuiet {
                    ShimmerText(text: statusLabel, font: .footnote.weight(.medium))
                } else {
                    Text(verbatim: statusLabel)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(CommaTheme.textQuaternary)
                        .lineLimit(1)
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityElement(children: .combine)
    }

    /// Incoming pending request review: sender metadata, a labeled read-only request card, and a pinned Decline / Create task footer.
    private var pendingIncomingBody: some View {
        let sender = current.object("sender")
        let senderID = sender?.string("id")
        let senderName = sender?.string("name") ?? sender?.string("email") ?? ""
        let avatarSource = senderID.flatMap { pid in model.rows("people").first { $0.string("id") == pid }?.object("avatar") }
        let timestamp = current.int("created_at").map {
            Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .shortened)
        } ?? ""
        let requestTitle = current.text("title") ?? ""
        let requestContent = current.text("content") ?? ""
        let canAccept = !requestContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                cftReview

                if !senderName.isEmpty || !timestamp.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        if !senderName.isEmpty {
                            recipientChip(name: senderName, source: avatarSource, label: String(localized: "From \(senderName)"))
                        }
                        if !timestamp.isEmpty {
                            Text(verbatim: timestamp)
                                .font(.footnote)
                                .foregroundStyle(CommaTheme.textTertiary)
                        }
                    }
                    .padding(.top, 8)
                }

                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Title")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(CommaTheme.textTertiary)
                        Text(verbatim: requestTitle)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(CommaTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("incomingRequestTitle")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)

                    Divider()
                        .padding(.leading, 16)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Request content")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(CommaTheme.textTertiary)
                        Text(verbatim: requestContent)
                            .font(.body)
                            .foregroundStyle(CommaTheme.textSecondary)
                            .frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
                            .textSelection(.enabled)
                            .accessibilityLabel("Request content")
                            .accessibilityIdentifier("incomingRequestContent")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .background(
                    GroupedSurface.surface,
                    in: RoundedRectangle(cornerRadius: GroupedSurface.radius, style: .continuous)
                )

                Text("Creates a new task in your workspace.")
                    .font(.footnote)
                    .foregroundStyle(CommaTheme.textTertiary)
                    .padding(.horizontal, 4)

                if let error = model.scope.error {
                    InlineError(message: error, dismiss: { model.scope.error = nil })
                }
            }
            .padding(.horizontal, GroupedSurface.margin)
            .padding(.bottom, 20)
            .frame(maxWidth: 600).frame(maxWidth: .infinity)
        }
        .background(CommaTheme.bgPrimary)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Button("Decline", role: .destructive) {
                        reason = ""
                        declining = true
                    }
                    .buttonStyle(RequestActionButtonStyle(tone: .destructive))
                    .accessibilityIdentifier("incomingRequestDecline")
                    Button("Create task") {
                        Task {
                            guard let answer = await model.scope.perform(
                                "taskRequests.accept",
                                ["request": id]
                            ) else { return }
                            dismiss()
                            if let task = answer.object?.object("task")?.string("id") {
                                await model.scope.store.openTask(id: task)
                            }
                        }
                    }
                    .buttonStyle(RequestActionButtonStyle(tone: .primary))
                    .disabled(!canAccept)
                    .accessibilityIdentifier("incomingRequestAccept")
                }
                .padding(.horizontal, GroupedSurface.margin)
                .padding(.top, 12)
                .padding(.bottom, 12)
                .frame(maxWidth: 600).frame(maxWidth: .infinity)
            }
            .background(CommaTheme.bgPrimary)
        }
        .pageTitle("Task request")
        .toolbar(.hidden, for: .tabBar)
    }

    private func recipientChip(name: String, source: NSDictionary?, label: String) -> some View {
        HStack(spacing: 6) {
            PersonAvatar(store: model.scope.store, name: name, source: source, size: 22)
            Text(verbatim: label)
                .font(.subheadline)
                .foregroundStyle(CommaTheme.textPrimary)
                .lineLimit(1)
        }
        .padding(.leading, 3).padding(.trailing, 10).padding(.vertical, 3)
        .background(GroupedSurface.ink, in: Capsule())
    }

    private var conversationBody: some View {
        let status = current.string("status")
        let person = incoming ? current.object("sender") : current.object("workspace")?.object("owner")
        let personID = person?.string("id")
        let counterparty = person?.string("name") ?? person?.string("email") ?? current.object("workspace")?.string("name") ?? ""
        let avatarSource = personID.flatMap { pid in model.rows("people").first { $0.string("id") == pid }?.object("avatar") }
        let timestamp = current.int("created_at").map {
            Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .shortened)
        } ?? ""
        let declined = status == "declined"
        let requestText = (current.text("content") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = (current.string("reply") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                cftReview.padding(.bottom, current.object("cft") == nil ? 0 : GroupedSurface.groupSpacing)

                if !counterparty.isEmpty || !timestamp.isEmpty {
                    VStack(spacing: 6) {
                        if !counterparty.isEmpty {
                            HStack(spacing: 6) {
                                if !incoming {
                                    Text("To:").font(.subheadline).foregroundStyle(CommaTheme.textTertiary)
                                }
                                recipientChip(
                                    name: counterparty,
                                    source: avatarSource,
                                    label: incoming
                                        ? String(localized: "From \(counterparty)")
                                        : String(localized: "\(counterparty)’s Comma")
                                )
                            }
                        }
                        if !timestamp.isEmpty {
                            Text(verbatim: timestamp)
                                .font(.caption)
                                .foregroundStyle(CommaTheme.textTertiary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 12)
                    .padding(.bottom, 22)
                }

                if !requestText.isEmpty {
                    if !incoming {
                        HStack {
                            Spacer(minLength: 48)
                            ChatBubbleSurface(
                                fill: declined ? CommaTheme.bgTertiary : CommaTheme.brandSolid,
                                tail: .trailing
                            ) {
                                Text(MessageBubbles.inline(requestText))
                                    .font(CommaTheme.messageFont)
                                    .foregroundStyle(declined ? CommaTheme.textTertiary : Color.white)
                                    .tint(declined ? CommaTheme.textTertiary : Color.white)
                                    .padding(CommaTheme.bubblePadding)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    } else {
                        incomingRow(counterparty: counterparty, avatarSource: avatarSource, isComma: false, caption: counterparty, body: requestText, muted: declined)
                    }
                }

                if !reply.isEmpty {
                    incomingRow(
                        counterparty: counterparty,
                        avatarSource: avatarSource,
                        isComma: true,
                        caption: (!incoming && !counterparty.isEmpty) ? String(localized: "\(counterparty)’s Comma") : "",
                        body: reply
                    )
                    .padding(.top, 22)
                } else if declined {
                    declinedNotice(
                        title: incoming
                            ? String(localized: "You declined this request")
                            : counterparty.isEmpty
                                ? String(localized: "Someone declined your request")
                                : String(localized: "\(counterparty) declined your request")
                    )
                    .padding(.top, 26)
                } else if !incoming, !["declined", "withdrawn", "expired"].contains(status ?? "") {
                    Text("No result yet.")
                        .font(.footnote)
                        .foregroundStyle(CommaTheme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 24)
                }

                if let task = current.object("task")?.string("id") {
                    Button("Open task") { Task { await model.scope.store.openTask(id: task) } }
                        .buttonStyle(RequestActionButtonStyle(tone: .primary))
                        .padding(.top, 28)
                }
                if let error = model.scope.error {
                    InlineError(message: error, dismiss: { model.scope.error = nil })
                        .padding(.top, 16)
                }
            }
            .padding(.horizontal, GroupedSurface.margin).padding(.top, 4).padding(.bottom, 28)
            .frame(maxWidth: 600).frame(maxWidth: .infinity)
        }
        .background(CommaTheme.bgPrimary)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }

    private func declinedNotice(title: String) -> some View {
        VStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                TaskStatusIcon(bucket: .cancelled, size: 14)
                    .alignmentGuide(.firstTextBaseline) {
                        $0[VerticalAlignment.center] + UIFont.preferredFont(forTextStyle: .subheadline).capHeight / 2
                    }
                Text(verbatim: title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CommaTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("No task was created.")
                .font(.footnote)
                .foregroundStyle(CommaTheme.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("requestDetailDeclinedNotice")
    }

    private func incomingRow(counterparty: String, avatarSource: NSDictionary?, isComma: Bool, caption: String, body: String, muted: Bool = false) -> some View {
        HStack(alignment: .bottom, spacing: 0) {
            if isComma || !counterparty.isEmpty {
                ZStack(alignment: .bottomLeading) {
                    Color.clear
                    if isComma {
                        AgentAvatar(role: .router)
                    } else {
                        PersonAvatar(store: model.scope.store, name: counterparty, source: avatarSource, size: 24)
                    }
                }
                .frame(width: CommaTheme.avatarGutter)
            }
            VStack(alignment: .leading, spacing: 5) {
                if !caption.isEmpty {
                    Text(verbatim: caption)
                        .font(.footnote)
                        .foregroundStyle(CommaTheme.textTertiary)
                        .padding(.leading, 13)
                }
                ChatBubbleSurface(
                    fill: muted ? CommaTheme.bgTertiary : CommaTheme.bubbleAssistant,
                    tail: .leading
                ) {
                    Text(MessageBubbles.inline(body))
                        .font(CommaTheme.messageFont)
                        .foregroundStyle(muted ? CommaTheme.textTertiary : CommaTheme.textPrimary)
                        .padding(CommaTheme.bubblePadding)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 42)
        }
    }
}

private func phoneSwarmStatus(_ status: String?) -> String {
    switch status {
    case "queued": String(localized: "cft_swarm_queued")
    case "running": String(localized: "cft_swarm_running")
    case "completed": String(localized: "cft_swarm_completed")
    case "failed": String(localized: "cft_swarm_failed")
    case "cancelled": String(localized: "cft_swarm_cancelled")
    case "dispatch_uncertain": String(localized: "cft_swarm_uncertain")
    default: String(localized: "Pending")
    }
}

private func phoneSwarmSummary(_ request: NSDictionary) -> String {
    let target = request.object("recipient")
    return [target?.string("org_name"), target?.string("swarm_name"), phoneSwarmStatus(request.string("status"))]
        .compactMap { $0 }.joined(separator: " / ")
}

private struct PhoneSwarmRequestDetail: View {
    let model: PhoneTaskRequestsModel
    let initial: NSDictionary
    @State private var fresh: CoreJSON?
    private var request: NSDictionary { fresh?.object ?? initial }
    var body: some View {
        SettingsPage {
            SettingsSection(Text(verbatim: phoneSwarmSummary(request))) {
                Text(verbatim: request.text("content") ?? "").surfaceRowFrame()
                if request.string("status") == "dispatch_uncertain" {
                    Text("cft_swarm_uncertain_detail").surfaceRowFrame()
                }
                if let raw = request.object("recipient")?.string("dashboard_url"),
                   let url = URL(string: raw), url.scheme == "https" {
                    Link("cft_swarm_open", destination: url).surfaceRowFrame()
                }
            }
            if let report = request.text("report_content") {
                SettingsSection(Text("cft_swarm_report")) {
                    Text(verbatim: report).surfaceRowFrame()
                }
            }
        }
        .pageTitle(verbatim: request.string("title") ?? "")
        .task {
            if let id = initial.string("id") {
                fresh = try? await model.scope.call("taskRequests.swarmDetail", ["request": id])
            }
        }
    }
}

struct PhoneSendRequestView: View {
    let model: PhoneTaskRequestsModel
    let target: NSDictionary
    var org: NSDictionary? = nil
    @State private var title = ""
    @State private var content = ""
    @State private var key = UUID().uuidString
    @State private var sent = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        SettingsPage {
            SettingsSection(Text(verbatim: org != nil ? [org?.string("org_name"), target.string("name")].compactMap { $0 }.joined(separator: " / ") : target.object("workspace")?.string("name") ?? String(localized: "Workspace"))) {
                TextField("Title", text: $title).surfaceRowFrame()
                TextEditor(text: $content).frame(minHeight: GroupedSurface.rowHeight * 4).surfaceRowFrame().accessibilityLabel("Request content")
                if org != nil { Text("cft_swarm_org_pays").font(.footnote).surfaceRowFrame() }
                else { Text("\(target.int("sent_today") ?? 0) of \(target.int("daily_limit") ?? 0) sent today").font(.footnote).foregroundStyle(CommaTheme.textTertiary).surfaceRowFrame() }
                Button("Send request") {
                    Task {
                        var fields = ["title": title, "content": content, "key": key]
                        let action: String
                        if let orgID = org?.string("org_id"), let swarmID = target.string("swarm_id") {
                            action = "taskRequests.sendSwarm"
                            fields["org"] = orgID
                            fields["swarm"] = swarmID
                        } else if let grant = target.string("grant_id") {
                            action = "taskRequests.send"
                            fields["grant"] = grant
                        } else { return }
                        let swarm = org != nil
                        let done = await model.scope.perform(action, fields, handled: { refusal in
                            guard swarm, let words = Self.swarmRefusal(refusal) else { return false }
                            model.scope.error = words
                            return true
                        })
                        if done != nil { sent = true; dismiss() }
                    }
                }.surfaceRowFrame().disabled(sent || content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (org == nil ? full : title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
            if let error = model.scope.error { InlineError(message: error, dismiss: { model.scope.error = nil }) }
        }.pageTitle("Send a request").disabled(model.scope.busy || !model.scope.current)
    }
    private var full: Bool { (target.int("sent_today") ?? 0) >= (target.int("daily_limit") ?? 0) || (target.int("pending") ?? 0) >= (target.int("pending_limit") ?? 0) }

    /// Why a company Swarm refused a request, in the app's words. Nil for a refusal it does not know: the page then shows
    /// the core's message.
    static func swarmRefusal(_ error: CoreError) -> String? {
        switch error.code {
        case "inbound_whitelist_denied": String(localized: "cft_swarm_request_whitelist_denied")
        case "forbidden", "not_found": String(localized: "cft_swarm_request_forbidden")
        default: nil
        }
    }
}

/// Full-capsule action button for request review and detail actions, unified across iOS and Android.
private struct RequestActionButtonStyle: ButtonStyle {
    enum Tone { case primary, destructive }
    var tone: Tone = .primary
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = Capsule()
        configuration.label
            .font(.body.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(foreground)
            .background(background, in: shape)
            .contentShape(shape)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.05) : CommaMotion.release, value: configuration.isPressed)
    }

    private var foreground: Color {
        switch tone {
        case .primary: isEnabled ? .white : CommaTheme.textPlaceholder
        case .destructive: isEnabled ? CommaTheme.errorPrimary : CommaTheme.textPlaceholder
        }
    }

    private var background: Color {
        switch tone {
        case .primary: isEnabled ? CommaTheme.brandSolid : CommaTheme.bgDisabled
        case .destructive: GroupedSurface.surface
        }
    }
}
