import AuthenticationServices
import SwiftUI

/// What the Fish Pocket service sees, shown wherever signing in to it starts.
struct FishPocketPrivacyNote: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "lock.fill").font(.caption)
            Text("登录信息只发给 Fish Pocket 服务器，用来识别账号和记录积分。对话、提示词和声音经服务器转给所用模型的服务商和火山引擎，你发出的消息文字还会送阿里云、腾讯云做内容安全审核。按安全评估的规定，服务器保存你发出的消息文字、生图提示词和访问日志 6 个月；模型的回复、图片、文件和录音不保存。详见隐私政策。")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Palette.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// 探索 → 模型设置 → Fish Pocket 账号, and the sheet a conversation opens. One page on both sides of
/// signing in: before, what credits are spent on and what they cost, with signing in at the
/// bottom; after, the balance, the subscriptions and packs with one button that buys the chosen
/// one, what credits are spent on, and the account. One balance pays for chat, images and speech.
/// A subscription the account holds takes the place of the subscriptions on sale, with a way to
/// manage it through the App Store.
struct FishPocketPage: View {
    /// Opened because a conversation ran out of credits: the page is then about buying more.
    var topUp = false
    @Environment(AppModel.self) private var app
    @Environment(\.systemLists) private var systemLists
    @State private var selected: String?
    @State private var phoneSheet = false
    @State private var confirmingSignOut = false
    @State private var confirmingDelete = false
    @State private var failure: String?
    @State private var recordsOpen = false
    @State private var managingSubscription = false

    private var account: FishPocketAccount { app.fishPocket }

    /// What the button at the bottom buys.
    private enum Choice {
        case pack(FishPocketPack)
        case plan(FishPocketPlan)
    }

    /// The cheapest subscription on sale (Go) starts chosen; the first pack when none is on sale.
    private var chosen: Choice? {
        let id = selected ?? FishPocketPricing.initialChoice(
            plans: plansOnSale.map { ($0.id, $0.product.price) }, packs: account.packs.map(\.id))
        if let plan = plansOnSale.first(where: { $0.id == id }) { return .plan(plan) }
        return (account.packs.first { $0.id == id } ?? account.packs.first).map(Choice.pack)
    }

    private var chosenID: String? {
        switch chosen {
        case .pack(let pack): pack.id
        case .plan(let plan): plan.id
        case nil: nil
        }
    }

    /// Subscriptions are sold or held: the rules then say how their credits are spent and kept.
    private var subscriptionsInPlay: Bool { !account.plans.isEmpty || account.subscription?.current == true }

    /// Subscriptions to offer: none while the account holds one (the App Store's own page
    /// switches between them).
    private var plansOnSale: [FishPocketPlan] {
        account.subscription?.current == true ? [] : account.plans
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                if account.signedIn {
                    VStack(spacing: 10) {
                        FishPocketBalance(balance: account.balance, expiring: account.expiring, depleted: topUp, sells: account.canPurchase)
                        if !topUp { recordsLink }
                    }
                    // Bought credits and looking for where to use them: everything at once.
                    if !topUp, !FishPocketEverywhere.applied(app) { FishPocketEverywhereCard() }
                    if let subscription = account.subscription, subscription.current {
                        subscriptionCard(subscription)
                    }
                    if account.canPurchase {
                        plans
                        packs
                    } else {
                        FishPocketNoPurchaseNote()
                    }
                    if !topUp, let invites = account.invites { FishPocketInviteRow(invites: invites, entersCode: account.canEnterInviteCode) }
                    // Opened to buy more: the switch comes after what is for sale, there for
                    // whoever has just bought and wants the credits used everywhere.
                    if topUp, !FishPocketEverywhere.applied(app) { FishPocketEverywhereCard() }
                    FishPocketUses(models: account.chatRates)
                    FishPocketRules(subscriptions: subscriptionsInPlay)
                    if !topUp { accountCard }
                    if account.canPurchase { subscriptionTerms }
                } else {
                    FishPocketIntro()
                    FishPocketUses(models: account.chatRates)
                    plans
                    packs
                    FishPocketRules(subscriptions: subscriptionsInPlay)
                    FishPocketPrivacyNote().padding(.horizontal, 4)
                    subscriptionTerms
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        // Under 设置 the page continues the grey of the lists it was opened from.
        .background(systemLists ? Color(.systemGroupedBackground) : Palette.grouped)
        .actionTray(shown: !account.signedIn || (account.canPurchase && chosen != nil)) {
            if account.signedIn { buyBar } else { signInBar }
        }
        .animation(.snappy, value: account.signedIn)
        // Signed out, the page's own heading is the title.
        .navigationTitle(account.signedIn ? Text(topUp && account.canPurchase ? "购买积分" : "Fish Pocket 账号") : Text(verbatim: ""))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $recordsOpen) { FishPocketRecordsPage() }
        .modifier(ManageSubscriptions(isPresented: $managingSubscription, group: account.plans.first?.product.subscription?.subscriptionGroupID))
        // Back from the App Store's page: the plan may have changed or been cancelled.
        .onChange(of: managingSubscription) { _, open in
            account.toastHeld = open
            if !open { Task { await account.refresh() } }
        }
        .onDisappear { account.toastHeld = false }
        .task { await account.refresh() }
        #if DEBUG
        .task { if UserDefaults.standard.string(forKey: "dshOpen") == "credits", account.signedIn, !topUp { recordsOpen = true } }
        #endif
        .task { if account.packs.isEmpty { await account.loadPacks() } }
        // Signed out, the ways to sign in; signed in (after signing in too), the invites.
        .task(id: account.signedIn) {
            if account.signedIn { await account.loadInvites() } else { await account.loadSignInOptions() }
        }
        .refreshable { await account.refresh() }
        .sheet(isPresented: $phoneSheet) { PhoneSignInSheet().environment(app) }
        .alert("退出登录", isPresented: $confirmingSignOut) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) { Task { await account.signOut() } }
        } message: {
            Text("退出后剩余积分仍保留在账号里，重新登录即可继续使用。")
        }
        .alert("注销账号", isPresented: $confirmingDelete) {
            Button("取消", role: .cancel) {}
            Button("注销", role: .destructive) { Task { await deleteAccount() } }
        } message: {
            Text("注销后账号无法恢复，剩余积分将作废。")
        }
    }

    /// 积分明细: usage by day and the credits that came in.
    private var recordsLink: some View {
        Button {
            Haptics.tap()
            recordsOpen = true
        } label: {
            HStack(spacing: 4) {
                Text("积分明细")
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Palette.faint)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Palette.ink)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(Palette.control, in: Capsule())
            .hitTarget()
        }
        .buttonStyle(.plain)
    }

    // MARK: Packs

    private var packs: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("积分包")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.secondary)
                .padding(.horizontal, 4)
            if account.packs.isEmpty {
                Group {
                    if account.packsFailed {
                        Button("暂时无法获取积分包，轻点重试") { Task { await account.loadPacks() } }
                            .font(.subheadline)
                            .foregroundStyle(Palette.secondary)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 132)
                .cardSurface()
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
                    ForEach(account.packs) { pack in
                        FishPocketPackTile(
                            pack: pack,
                            selected: account.signedIn ? chosenID == pack.id : nil
                        ) {
                            Haptics.tap()
                            withAnimation(.snappy) { selected = pack.id }
                        }
                    }
                }
            }
        }
    }

    // MARK: Subscriptions

    /// The subscriptions on sale, above the packs. Nothing when the service sells none.
    @ViewBuilder
    private var plans: some View {
        if !plansOnSale.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("订阅")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.secondary)
                    .padding(.horizontal, 4)
                VStack(spacing: 12) {
                    ForEach(plansOnSale) { plan in
                        FishPocketPlanTile(
                            plan: plan,
                            selected: account.signedIn ? chosenID == plan.id : nil
                        ) {
                            Haptics.tap()
                            withAnimation(.snappy) { selected = plan.id }
                        }
                    }
                }
            }
        }
    }

    /// What App Review asks to be spelt out where subscriptions are sold: that they renew by
    /// themselves, how to cancel, and the privacy policy and terms. At the end of the page, in
    /// full, whenever subscriptions are on sale; the price and period are on each tier.
    @ViewBuilder
    private var subscriptionTerms: some View {
        if !plansOnSale.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                FishPocketSubscriptionTerms()
                legalLinks
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The account's subscription: which tier, how much it grants, when it renews or ends, and the
    /// App Store's page to change tier or cancel.
    private func subscriptionCard(_ subscription: FishPocketSubscription) -> some View {
        let plan = account.plans.first { $0.offer.productCode == subscription.productCode }
        let name = plan?.name ?? FishPocketPlanOffer.tierName(subscription.productCode)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("当前订阅")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.secondary)
                    Text(verbatim: name)
                        .font(.headline)
                        .foregroundStyle(Palette.ink)
                    if let plan {
                        Text("每月 \(plan.monthlyAllowance.formatted()) 积分，当月有效")
                            .font(.footnote)
                            .foregroundStyle(Palette.secondary)
                    }
                    subscriptionState(subscription)
                        .font(.footnote)
                        .foregroundStyle(subscription.status == .grace ? Palette.removed : Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // A tier change waiting for the renewal (a downgrade); nothing when it will not renew.
                    if let next = subscription.nextProductCode, subscription.autoRenew != false {
                        let nextName = account.plans.first { $0.offer.productCode == next }?.name
                            ?? FishPocketPlanOffer.tierName(next)
                        Text("下次续费起改为 \(nextName)")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    Haptics.tap()
                    managingSubscription = true
                } label: {
                    Text("管理订阅")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Palette.control, in: Capsule())
                        .hitTarget()
                }
                .buttonStyle(.plain)
            }
            Divider()
            Text("在「管理订阅」里可以换档：升级立即生效，降级从下次续费开始。")
                .font(.caption)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func subscriptionState(_ subscription: FishPocketSubscription) -> Text {
        guard let end = subscription.periodEnd else {
            return subscription.status == .grace ? Text("续费未成功，请在 App Store 更新付款方式。") : Text("订阅中")
        }
        let date = end.formatted(date: .long, time: .omitted)
        if subscription.status == .grace {
            return Text("续费未成功，请在 App Store 更新付款方式。额度可用到 \(date)。")
        }
        if subscription.autoRenew == false {
            return Text("已取消自动续费，\(date) 到期。")
        }
        return Text("下次续费：\(date)")
    }

    /// Restoring purchases (signed in only: they are credited to the account), the privacy
    /// policy and the terms of use.
    private var legalLinks: some View {
        HStack(spacing: 6) {
            if account.signedIn {
                Button {
                    Task { await account.restorePurchases() }
                } label: {
                    if account.restoring { ProgressView().controlSize(.mini) } else { Text("恢复购买") }
                }
                .disabled(account.restoring)
                Text(verbatim: "·").foregroundStyle(Palette.faint)
            }
            Link("隐私政策", destination: AppLinks.privacyPolicy)
            Text(verbatim: "·").foregroundStyle(Palette.faint)
            Link("用户协议（EULA）", destination: AppLinks.termsOfUse)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(Palette.ink)
        .buttonStyle(.plain)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    // MARK: The action at the bottom

    @ViewBuilder
    private var buyBar: some View {
        switch chosen {
        case .pack(let pack):
            VStack(spacing: 8) {
                Button { Task { await account.purchase(pack) } } label: {
                    if account.purchasing != nil {
                        ProgressView().tint(Palette.onInk)
                    } else {
                        Text("购买 \(pack.credits) 积分 · \(pack.product.displayPrice)")
                    }
                }
                .buttonStyle(.capsule())
                .disabled(account.purchasing != nil)
                Text("一次性购买，不会自动续费。")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .padding(.bottom, 2)
            }
        case .plan(let plan):
            VStack(spacing: 8) {
                Button { Task { await account.subscribe(plan) } } label: {
                    if account.purchasing != nil {
                        ProgressView().tint(Palette.onInk)
                    } else {
                        Text("订阅 \(plan.name) · \(FishPocketPlanTile.price(plan))")
                    }
                }
                .buttonStyle(.capsule())
                .disabled(account.purchasing != nil)
                Text("每月自动续费，可随时在 App Store 取消。")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 2)
            }
        case nil:
            EmptyView()
        }
    }

    private var signInBar: some View {
        VStack(spacing: 10) {
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(Palette.removed).multilineTextAlignment(.center)
            }
            AppleSignInButton { failure = $0 }
            if account.phoneSignIn {
                Button { phoneSheet = true } label: {
                    Label("手机号登录", systemImage: "iphone")
                        .font(.system(size: 19, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 16)
                        .foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Capsule().strokeBorder(Palette.stroke))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            if account.offersInviteAtSignIn { SignInInviteCode() }
        }
    }

    // MARK: Account

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("账号").foregroundStyle(Palette.ink)
                    Spacer(minLength: 0)
                    Text(account.user?.label ?? "").foregroundStyle(Palette.secondary).lineLimit(1)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                Divider().padding(.leading, 16)
                accountAction("恢复购买", color: Palette.ink) { Task { await account.restorePurchases() } }
                Divider().padding(.leading, 16)
                accountAction("退出登录", color: Palette.ink) { confirmingSignOut = true }
                Divider().padding(.leading, 16)
                accountAction("注销账号", color: Palette.removed) { confirmingDelete = true }
            }
            .cardSurface()
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(Palette.removed).padding(.horizontal, 4)
            }
        }
    }

    private func accountAction(_ title: LocalizedStringKey, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(color)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func deleteAccount() async {
        failure = nil
        do {
            try await account.deleteAccount()
        } catch {
            failure = error.localizedDescription
            Haptics.error()
        }
    }
}

extension View {
    /// A surface on the grouped page: white, and in the dark a step up from the near-black page.
    func cardSurface(selected: Bool = false) -> some View { modifier(CardSurface(selected: selected)) }

    /// The page's one action, in a tray that floats over the end of its scroll: the system's
    /// glass from iOS 26, the page colour with an outline before. Nothing to do, no tray.
    @ViewBuilder
    func actionTray(shown: Bool, @ViewBuilder _ actions: () -> some View) -> some View {
        let shape = RoundedRectangle(cornerRadius: 34, style: .continuous)
        let tray = actions()
            .padding(12)
            .frame(maxWidth: 464)
        if !shown {
            self
        } else if #available(iOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0) {
                tray.glassEffect(.regular, in: shape).padding(.horizontal, 12).padding(.bottom, 4)
            }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) {
                tray.background(Palette.background, in: shape)
                    .overlay(shape.strokeBorder(Palette.stroke))
                    .shadow(color: .black.opacity(0.1), radius: 16, y: 6)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
        }
    }
}

struct CardSurface: ViewModifier {
    var selected = false
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        content
            .background(colorScheme == .dark ? Palette.field : Palette.background, in: shape)
            .overlay { shape.strokeBorder(selected ? Palette.ink : Palette.stroke.opacity(0.6), lineWidth: selected ? 2 : 1) }
    }
}

/// 有邀请码？ under the ways to sign in: a friend's code, optional, entered for the account once
/// it is in. Folded until asked for, or while a code is already typed.
struct SignInInviteCode: View {
    @Environment(AppModel.self) private var app
    @State private var unfolded = false
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var account = app.fishPocket
        if unfolded || !account.signInInviteCode.isEmpty {
            HStack(spacing: 8) {
                TextField("邀请码（选填）", text: $account.signInInviteCode)
                    .font(.system(.body, design: .monospaced).weight(.semibold))
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focused)
                    .onAppear { if unfolded { focused = true } }
                Button {
                    account.signInInviteCode = ""
                    unfolded = false
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.faint)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除")
            }
            .padding(.leading, 18)
            .padding(.trailing, 12)
            .frame(minHeight: 44)
            .background(Capsule().strokeBorder(Palette.stroke))
        } else {
            Button("有邀请码？") { unfolded = true }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Palette.secondary)
                .buttonStyle(.plain)
                .frame(minHeight: 28)
        }
    }
}

/// Sign in with Apple, finishing with the Fish Pocket server.
struct AppleSignInButton: View {
    /// A failure to show; nil clears it.
    let report: (String?) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    @State private var nonce = FishPocketAccount.appleNonce()
    @State private var busy = false

    var body: some View {
        SignInWithAppleButton(.signIn) { request in
            nonce = FishPocketAccount.appleNonce()
            request.requestedScopes = [.fullName, .email]
            request.nonce = nonce.hashed
        } onCompletion: { result in
            switch result {
            case .success(let authorization):
                guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else { return }
                let raw = nonce.raw
                Task {
                    busy = true
                    defer { busy = false }
                    do {
                        try await app.fishPocket.signInWithApple(credential, rawNonce: raw)
                        report(nil)
                        Haptics.success()
                    } catch {
                        report(error.localizedDescription)
                        Haptics.error()
                    }
                }
            case .failure(let error):
                if (error as? ASAuthorizationError)?.code != .canceled { report(String(localized: "Apple 登录未完成，请重试。")) }
            }
        }
        .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
        // The style is read once: rebuild on an appearance change.
        .id(colorScheme)
        .frame(height: 50)
        .clipShape(Capsule())
        .disabled(busy)
        .overlay { if busy { ProgressView() } }
    }
}

/// Phone number and SMS code (mainland China numbers).
struct PhoneSignInSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var phone = ""
    @State private var code = ""
    @State private var resendAt: Date?
    @State private var sending = false
    @State private var signingIn = false
    @State private var failure: String?
    @State private var inviteUnfolded = false
    @FocusState private var focus: Field?

    enum Field { case phone, code, invite }

    /// The optional invite code row: asked for, or a code already typed under the page.
    private var showsInvite: Bool {
        app.fishPocket.offersInviteAtSignIn && (inviteUnfolded || !app.fishPocket.signInInviteCode.isEmpty)
    }

    /// E.164 for an 11-digit mainland number, as typed with or without +86.
    private var e164: String? {
        let digits = phone.filter(\.isNumber)
        let local = digits.hasPrefix("86") && digits.count == 13 ? String(digits.dropFirst(2)) : digits
        return local.count == 11 && local.hasPrefix("1") ? "+86\(local)" : nil
    }

    private var canSignIn: Bool { e164 != nil && code.count >= 4 }

    var body: some View {
        @Bindable var account = app.fishPocket
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text(verbatim: "+86").foregroundStyle(Palette.secondary)
                        TextField("手机号", text: $phone)
                            .keyboardType(.phonePad)
                            .textContentType(.telephoneNumber)
                            .focused($focus, equals: .phone)
                    }
                    HStack {
                        TextField("验证码", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .focused($focus, equals: .code)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let wait = resendAt.map { Int($0.timeIntervalSince(context.date).rounded(.up)) } ?? 0
                            Button(wait > 0 ? String(localized: "\(wait) 秒后重发") : String(localized: "获取验证码")) { Task { await send() } }
                                .buttonStyle(.borderless)
                                .disabled(e164 == nil || sending || wait > 0)
                        }
                    }
                    // The line under it starts at the row's edge, not at the button's title.
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    if showsInvite {
                        TextField("邀请码（选填）", text: $account.signInInviteCode)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .invite)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        if let failure { Text(failure).foregroundStyle(Palette.removed) } else { Text("目前只支持中国大陆手机号。") }
                        if account.offersInviteAtSignIn, !showsInvite {
                            Button("有邀请码？") {
                                inviteUnfolded = true
                                Task { focus = .invite }
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Palette.ink)
                            .buttonStyle(.plain)
                        }
                    }
                }
                .groupedRow()
                Section {
                    Button { Task { await signIn() } } label: {
                        if signingIn { ProgressView().tint(Palette.onInk) } else { Text("登录") }
                    }
                    .buttonStyle(.capsule())
                    .disabled(!canSignIn || signingIn)
                    .opacity(canSignIn ? 1 : 0.35)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                } footer: {
                    FishPocketPrivacyNote().padding(.top, 12)
                }
            }
            .groupedList()
            .navigationTitle("手机号登录")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
            .onAppear { focus = .phone }
        }
        .presentationDetents([.medium, .large])
    }

    private func send() async {
        guard let e164 else { return }
        sending = true
        failure = nil
        defer { sending = false }
        do {
            resendAt = try await app.fishPocket.sendPhoneCode(e164)
            focus = .code
        } catch let error as FishPocketError {
            failure = error.message
            if let next = error.resendAt { resendAt = next }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func signIn() async {
        guard let e164 else { return }
        signingIn = true
        failure = nil
        defer { signingIn = false }
        do {
            try await app.fishPocket.signInWithPhone(e164, code: code)
            Haptics.success()
            dismiss()
        } catch {
            failure = error.localizedDescription
            Haptics.error()
        }
    }
}

/// Before signing in: what this is, under the app's own icon.
struct FishPocketIntro: View {
    var body: some View {
        VStack(spacing: 0) {
            AppIconMark(size: 72)
                .shadow(color: .black.opacity(0.14), radius: 20, y: 10)
            Text("Fish Pocket 账号")
                .font(.largeTitle.bold())
                .foregroundStyle(Palette.ink)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 16)
            Text("不用 API Key，也不用别家的账号。一份积分，对话、生图、语音都能用。")
                .font(.subheadline)
                .foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
    }
}

/// The balance, as the page's heading: the number is what the account holds.
struct FishPocketBalance: View {
    let balance: Int?
    /// The part that expires soonest (invite rewards, a subscription month).
    var expiring: (credits: Int, date: Date)?
    /// The conversation that opened the page ran out.
    var depleted = false
    /// Packs are sold on this page: running out says to buy one.
    var sells = true

    var body: some View {
        VStack(spacing: 2) {
            Text(depleted ? "额度已用完" : "剩余积分")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Palette.secondary)
            Group {
                if let balance { Text(balance, format: .number) } else { Text(verbatim: "—") }
            }
            .font(.system(size: 64, weight: .bold, design: .rounded).monospacedDigit())
            .foregroundStyle(Palette.ink)
            .contentTransition(.numericText())
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            if let expiring, !depleted {
                Text("其中 \(expiring.credits) 积分将在 \(expiring.date.formatted(date: .abbreviated, time: .omitted)) 过期")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
            }
            if depleted, sells {
                Text("购买额度后，把刚才的消息重新发送一次。")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .animation(.snappy, value: balance)
        .accessibilityElement(children: .combine)
    }
}

/// What credits are spent on: chat, images and speech, each with its model and how it is charged.
/// Speech lists its features: input, reading aloud (when it is set to Volcengine), voice messages, calls.
/// Chat follows the models the service offers this app: one is named with its rate; several are
/// summed up in a line (how many, the first two names), not listed model by model.
struct FishPocketUses: View {
    /// The chat models on offer and what one credit buys of each, once the server has said.
    var models: [FishPocketChatRate] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("积分能用来")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                use(.chat, Text("对话"), model: chatLabel) {
                    note(chatNote)
                }
                Divider().padding(.leading, 64)
                use(.imageGen, Text("生图"), model: "Seedream 5.5") {
                    note(Text("按生成的张数扣，图越大、参考图越多扣得越多；没生成出来的不扣。"))
                }
                Divider().padding(.leading, 64)
                use(.voice, Text("语音"), model: String(localized: "火山引擎")) {
                    VStack(alignment: .leading, spacing: 6) {
                        feature(Text("语音输入"), Text("说话转成文字，按说话时长扣。"))
                        feature(Text("朗读"), Text("用火山引擎的声音念回复，按字数扣。"))
                        feature(Text("语音消息"), Text("AI 回一条语音，按念的字数扣。"))
                        feature(Text("语音通话"), Text("和 AI 打电话，听你说按时长扣，念回答按字数扣。"))
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
        }
    }

    /// Beside 对话: the model's name, or how many there are.
    private var chatLabel: String? {
        switch models.count {
        case 0: nil
        case 1: models[0].name
        default: String(localized: "\(models.count) 个模型")
        }
    }

    private var chatNote: Text {
        if models.count == 1, let rate = models.first {
            return Text("支持深度思考和工具调用。1 积分约 \(rate.inputTokensPerCredit) 个输入 Token 或 \(rate.outputTokensPerCredit) 个输出 Token。")
        }
        if models.count == 2 {
            return Text("\(models[0].name) 和 \(models[1].name) 随时切换，支持深度思考和工具调用，按 Token 扣积分。")
        }
        if models.count > 2 {
            return Text("\(models[0].name)、\(models[1].name) 等模型随时切换，支持深度思考和工具调用，按 Token 扣积分。")
        }
        return Text("支持深度思考和工具调用，按 Token 扣积分。")
    }

    private func use(_ icon: ExploreGlyph.Kind, _ title: Text, model: String?, @ViewBuilder _ detail: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ExploreGlyph(kind: icon, size: 34)
                .padding(.top, -5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    title.font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                    if let model {
                        Text(verbatim: model)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                detail()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: Text) -> some View {
        text
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// One of the speech features: its name, then what it does and how it is charged. The names
    /// share one column, as wide as the widest of them in this language, so the details line up.
    private func feature(_ name: Text, _ detail: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            ZStack(alignment: .leading) {
                Group { Text("语音输入"); Text("朗读"); Text("语音消息"); Text("语音通话") }.hidden()
                name.foregroundStyle(Palette.ink)
            }
            .fontWeight(.medium)
            .fixedSize()
            detail
                .foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
    }
}

/// How credits are charged and kept, the same whatever they are spent on.
struct FishPocketRules: View {
    /// Subscriptions are on sale: their monthly credits expire, the packs' do not.
    var subscriptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if subscriptions {
                rule("gauge.with.dots.needle.33percent", Text("用多少扣多少"), Text("订阅的额度先扣，用完再扣积分包。"))
                rule("infinity", Text("积分包不会过期"), Text("积分包没有有效期；订阅每月的额度当月有效，不结转到下个月。"))
            } else {
                rule("gauge.with.dots.needle.33percent", Text("用多少扣多少"), Text("不用不扣，没有月费。"))
                rule("infinity", Text("购买的积分不会过期"), Text("没有有效期，什么时候用完都可以。"))
            }
            // Images and speech go through Fish Pocket only when chosen (no automatic switching).
            rule("arrow.triangle.branch", Text("一个余额，处处通用"), Text("生图和语音在各自的设置里选「Fish Pocket 账号」后，从同一个余额里扣。"))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func rule(_ icon: String, _ title: Text, _ detail: Text) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Palette.ink)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title.font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                detail
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Where the packs would be in a TestFlight build, which does not sell them (`FishPocketAccount.canPurchase`).
private struct FishPocketNoPurchaseNote: View {
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "info.circle")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Palette.ink)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("TestFlight 版本不能购买额度").font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                Text("请在 App Store 版本里购买，额度在两个版本里通用。")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .accessibilityElement(children: .combine)
    }
}

/// One pack: the credits, large, over the App Store's price.
struct FishPocketPackTile: View {
    let pack: FishPocketPack
    /// nil before signing in: the tile is then on show only.
    var selected: Bool?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(pack.credits, format: .number)
                        .font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                        .minimumScaleFactor(0.6)
                    Spacer(minLength: 0)
                    if let selected {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selected ? Palette.ink : Palette.faint)
                    }
                }
                Text("积分")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                Text(pack.product.displayPrice)
                    .font(.headline.monospacedDigit())
                    .minimumScaleFactor(0.7)
                    .padding(.top, 16)
            }
            .lineLimit(1)
            .foregroundStyle(Palette.ink)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(selected: selected == true)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(PressableCardStyle())
        .disabled(selected == nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected == true ? .isSelected : [])
    }
}

/// The App Store's page for the account's subscription. Given the group, it opens on Fish
/// Pocket's tiers, where Go and Plus switch; without it (the tiers not loaded) it lists every
/// subscription of the Apple Account.
private struct ManageSubscriptions: ViewModifier {
    @Binding var isPresented: Bool
    let group: String?

    func body(content: Content) -> some View {
        if let group {
            content.manageSubscriptionsSheet(isPresented: $isPresented, subscriptionGroupID: group)
        } else {
            content.manageSubscriptionsSheet(isPresented: $isPresented)
        }
    }
}

/// One subscription tier: its name and what it grants each month, beside its monthly price.
struct FishPocketPlanTile: View {
    let plan: FishPocketPlan
    /// nil before signing in: the tile is then on show only.
    var selected: Bool?
    let action: () -> Void

    /// "¥48/月", the App Store's price for this storefront.
    static func price(_ plan: FishPocketPlan) -> String {
        String(localized: "\(plan.product.displayPrice)/月")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let selected {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? Palette.ink : Palette.faint)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: plan.name)
                        .font(.headline)
                    Text("每月 \(plan.monthlyAllowance.formatted()) 积分")
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 8)
                Text(Self.price(plan))
                    .font(.headline.monospacedDigit())
                    .minimumScaleFactor(0.7)
            }
            .lineLimit(1)
            .foregroundStyle(Palette.ink)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(selected: selected == true)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(PressableCardStyle())
        .disabled(selected == nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected == true ? .isSelected : [])
    }
}

/// The terms of a subscription, as App Review asks them to be spelt out where one is sold.
struct FishPocketSubscriptionTerms: View {
    var body: some View {
        Text("订阅自动续费：确认购买后从 Apple 账户扣款，每期结束前 24 小时内未取消的，按当时的价格续订下一期。可随时在「设置」中轻点 Apple 账户，再到「订阅」里管理或取消，取消后当期仍然有效。每月的订阅额度当月有效，不结转到下个月。")
            .font(.caption)
            .foregroundStyle(Palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A conversation on Fish Pocket credits ran out: the same page, about buying more.
struct FishPocketTopUpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FishPocketPage(topUp: true).closeButton(dismiss)
        }
        .presentationDetents([.large])
    }
}

/// The Fish Pocket toast line (purchases credited, sign-in lost).
struct FishPocketNotices: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack {
            if let toast = app.fishPocket.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Palette.onInk)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Palette.ink, in: Capsule())
                    .transition(.move(edge: .top).combined(with: .opacity))
                    // Counts down only once nothing covers it: a purchase made on the App Store's
                    // subscription page is credited while that page is still up.
                    .task(id: app.fishPocket.toastHeld ? nil : toast) {
                        guard !app.fishPocket.toastHeld else { return }
                        // Cancelled by a newer toast: leave that one up.
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        withAnimation { app.fishPocket.toast = nil }
                    }
            }
        }
        .animation(.snappy, value: app.fishPocket.toast)
    }
}
