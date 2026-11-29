import Foundation
#if canImport(FoundationModels)
    import FoundationModels
#endif

/// Turns the dashboard's computed facts into a short plain-language summary.
///
/// Uses Apple's on-device model when it is available (nothing leaves the phone);
/// otherwise builds the same summary from a template. The model only rephrases the
/// facts it is given: it is told not to add numbers, doses or advice of its own.
enum DuoInsightNarrator {
    struct Facts: Sendable {
        var rangeName: String
        var timeInRangePct: Double
        var belowPct: Double
        var veryLowPct: Double
        var abovePct: Double
        var cvPct: Double?
        var gmiPct: Double?
        var patterns: [String]
    }

    static func summary(for facts: Facts) async -> (text: String, usedModel: Bool) {
        #if canImport(FoundationModels)
            if #available(iOS 26.0, *), let text = await modelSummary(for: facts) {
                return (text, true)
            }
        #endif
        return (templateSummary(for: facts), false)
    }

    static func templateSummary(for facts: Facts) -> String {
        var parts: [String] = []
        let tir = Int(facts.timeInRangePct.rounded())
        if facts.timeInRangePct >= 70 {
            parts.append(String(localized: "\(tir)% in range \(facts.rangeName), at or above the 70% goal."))
        } else {
            parts.append(String(localized: "\(tir)% in range \(facts.rangeName), below the 70% goal."))
        }
        if facts.belowPct > 4 || facts.veryLowPct > 1 {
            parts.append(String(localized: "Time low is above the 4% goal, so lows come first."))
        } else if facts.abovePct > 25 {
            parts.append(String(localized: "Most time out of range is high rather than low."))
        }
        if let cv = facts.cvPct, cv > 36 {
            parts.append(String(localized: "Glucose has been variable (CV \(Int(cv.rounded()))%)."))
        }
        if let first = facts.patterns.first {
            parts.append(first)
        }
        return parts.joined(separator: " ")
    }

    #if canImport(FoundationModels)
        @available(iOS 26.0, *)
        private static func modelSummary(for facts: Facts) async -> String? {
            guard case .available = SystemLanguageModel.default.availability else { return nil }

            var prompt = """
            Period: \(facts.rangeName)
            Time in range (70–180 mg/dL): \(Int(facts.timeInRangePct.rounded()))% (goal: over 70%)
            Time below range: \(String(format: "%.1f", facts.belowPct))% (goal: under 4%)
            Time very low: \(String(format: "%.1f", facts.veryLowPct))% (goal: under 1%)
            Time above range: \(Int(facts.abovePct.rounded()))% (goal: under 25%)
            """
            if let cv = facts.cvPct { prompt += "\nCoefficient of variation: \(Int(cv.rounded()))% (goal: 36% or less)" }
            if let gmi = facts.gmiPct { prompt += "\nGMI: \(String(format: "%.1f", gmi))%" }
            if !facts.patterns.isEmpty {
                prompt += "\nRepeating patterns found:\n" + facts.patterns.map { "- \($0)" }.joined(separator: "\n")
            }

            do {
                let session = LanguageModelSession(instructions: """
            You summarize diabetes CGM statistics for the person who wears the CGM. \
            Write two or three short, plain sentences. Use only the facts provided; \
            do not invent numbers, do not mention doses, insulin amounts or medication, \
            and do not give medical advice. Be calm and neutral. No greeting, no lists.
            """)
                let response = try await session.respond(to: prompt)
                let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            } catch {
                debug(.ui, "On-device insight summary unavailable: \(error)")
                return nil
            }
        }
    #endif
}
