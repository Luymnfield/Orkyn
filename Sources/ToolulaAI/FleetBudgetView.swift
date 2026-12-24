import SwiftUI
import ToolulaCore

struct FleetBudgetView: View {
    let plan: FleetPlan
    let meter: FleetMeter
    let save: ((FleetBudget) -> Void)?
    @State private var editing = false

    private static func amount(_ value: Double) -> String {
        "$" + value.formatted(.number.precision(.fractionLength(2...8)))
    }

    static func summary(_ spend: FleetSpend, limits: FleetBudget? = nil) -> String {
        var tokens = (spend.estimatedTokens > 0 ? "≈ " : "") + spend.tokens.formatted()
        if let cap = limits?.tokens { tokens += " / " + cap.formatted() }
        var cost = (spend.estimatedUSD > 0 ? "≈ " : "") + amount(spend.usd)
        if spend.unpricedTokens > 0 { cost = String(localized: "费用不完整") }
        if let cap = limits?.usd { cost += " / " + amount(cap) }
        return tokens + " Tokens   ·   " + cost
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        if meter.planning.requests > 0 {
                            Text("主管规划") + Text(verbatim: "   " + Self.summary(meter.planning))
                        }
                        ForEach(plan.proposal.tasks) { task in
                            let id = plan.workerId(task.id)
                            if let usage = meter.workers[id] {
                                Text(verbatim: task.role + "   " + Self.summary(usage))
                            }
                            if let review = meter.reviews[id] {
                                Text(verbatim: task.role + " · ") + Text("模型审查") + Text(verbatim: "   " + Self.summary(review))
                            }
                        }
                        Text("≈ 表示按可见文本或自定义单价估算。未提供单价的用量可能缺少费用。")
                            .foregroundStyle(.secondary)
                    }.padding(.vertical, 6).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("用量与预算").font(.callout.weight(.medium))
                    Text(verbatim: Self.summary(meter.total, limits: meter.budget)).foregroundStyle(.secondary).font(.callout)
                }
                if let save {
                    Button("调整预算") { editing = true }
                        .buttonStyle(.studioSoft).controlSize(.small)
                        .sheet(isPresented: $editing) { FleetBudgetEditor(plan: plan, save: save) }
                }
            }
            if meter.paused {
                Label("已达预算，暂停新请求。请调整预算后继续。", systemImage: "pause.circle.fill")
                    .foregroundStyle(PelorusTheme.amber).font(.callout)
            }
        }.monospacedDigit().padding(12).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct FleetBudgetEditor: View {
    @Environment(\.dismiss) private var dismiss
    let plan: FleetPlan
    let save: (FleetBudget) -> Void
    @State private var tokens = ""
    @State private var usd = ""
    @State private var rate = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("调整预算").font(.title2.bold())
            Text("留空表示不限。达到任一上限后暂停新请求，正在运行的请求仍可能产生费用。")
            if let suggestion = plan.proposal.suggestedTokens {
                HStack {
                    Text("主管建议") + Text(verbatim: "  " + suggestion.formatted() + " Tokens")
                    Spacer()
                    Button("采用建议") { tokens = String(suggestion) }.buttonStyle(.studioSoft).controlSize(.small)
                }.foregroundStyle(PelorusTheme.accentText)
            }
            Grid(alignment: .leading, verticalSpacing: 12) {
                GridRow { Text("Token 上限"); TextField("不限", text: $tokens) }
                GridRow { Text("费用上限（美元）"); TextField("不限", text: $usd) }
                GridRow { Text("每百万 Token 估算单价（美元）"); TextField("可选", text: $rate) }
            }
            Text("优先使用执行器返回的费用。单价用于整份计划中缺少报价的请求，包括已完成的请求。")
                .font(.callout).foregroundStyle(.secondary)
            if let error { Text(verbatim: error).foregroundStyle(PelorusTheme.danger) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存预算") {
                    do {
                        func number(_ s: String) throws -> Double? {
                            if s.isEmpty { return nil }
                            guard let n = Double(s.replacingOccurrences(of: ",", with: ".")) else { throw FleetBudgetError.invalid }
                            return n
                        }
                        let budget = FleetBudget(tokens: tokens.isEmpty ? nil : (Int(tokens) ?? 0),
                                                 usd: try number(usd), usdPerMillion: try number(rate))
                        try budget.validate()
                        save(budget)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 480).onAppear {
            tokens = plan.budget?.tokens.map { String($0) } ?? ""
            usd = plan.budget?.usd.map { String($0) } ?? ""
            rate = plan.budget?.usdPerMillion.map { String($0) } ?? ""
        }
    }
}
