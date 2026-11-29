import SwiftUI
import UIKit
#if canImport(FoundationModels)
    import FoundationModels
#endif

/// One food the photo estimate found; the user edits these before anything is used.
struct FoodPhotoItem: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var portion: String
    var carbs: Int
    var fat: Int
    var protein: Int
    var included = true
}

enum FoodPhotoSettings {
    /// Percent applied to the estimated carb total; set in Meal Settings.
    static let adjustmentKey = "foodPhotoCarbAdjustmentPercent"
    static let defaultAdjustment = 100
    static let adjustmentRange = 50 ... 150
}

enum FoodPhotoEstimatorError: LocalizedError {
    case unavailable
    case unreadableImage
    case nothingFound

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return String(localized: "Photo estimates need iOS 27 with Apple Intelligence turned on.")
        case .unreadableImage:
            return String(localized: "That photo couldn't be read. Try another.")
        case .nothingFound:
            return String(localized: "No food was recognized. Try a closer, well-lit photo from above.")
        }
    }
}

/// Estimates carbs (and fat/protein) from a meal photo with Apple's on-device model.
/// The photo never leaves the phone.
enum FoodPhotoEstimator {
    static var isSupported: Bool {
        #if canImport(FoundationModels)
            if #available(iOS 27.0, *) {
                if case .available = SystemLanguageModel.default.availability { return true }
            }
        #endif
        return false
    }

    static func estimate(_ image: UIImage) async throws -> [FoodPhotoItem] {
        guard let cgImage = normalized(image) else { throw FoodPhotoEstimatorError.unreadableImage }
        #if canImport(FoundationModels)
            if #available(iOS 27.0, *), isSupported {
                let items = try await modelEstimate(cgImage)
                guard !items.isEmpty else { throw FoodPhotoEstimatorError.nothingFound }
                return items
            }
        #endif
        throw FoodPhotoEstimatorError.unavailable
    }

    /// Upright, at most 1600 px on the long side (the framework scales further as needed).
    private static func normalized(_ image: UIImage) -> CGImage? {
        let longSide = max(image.size.width, image.size.height)
        guard longSide > 0 else { return nil }
        let scale = min(1, 1600 / longSide)
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return rendered.cgImage
    }

    #if canImport(FoundationModels)
        @available(iOS 27.0, *)
        private static func modelEstimate(_ image: CGImage) async throws -> [FoodPhotoItem] {
            let session = LanguageModelSession(instructions: """
            You estimate nutrition from meal photos for a person with diabetes who counts carbs. \
            List each distinct food or drink you can see. Estimate the portion that is visible \
            in household units, then the grams of carbohydrate, fat and protein in that portion, \
            using typical nutrition values. Count only what is on the plate or in the glass. \
            If unsure about a portion, give your best single estimate rather than a range.
            """)
            let response = try await session.respond(
                generating: FoodPhotoGuess.self,
                options: GenerationOptions(samplingMode: .greedy)
            ) {
                "List every food and drink in this photo with its visible portion and estimated grams of carbohydrate, fat and protein."
                Attachment(image)
            }
            return response.content.items.compactMap { guess in
                let name = guess.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                return FoodPhotoItem(
                    name: name,
                    portion: guess.portion,
                    carbs: min(max(guess.carbs, 0), 400),
                    fat: min(max(guess.fat, 0), 200),
                    protein: min(max(guess.protein, 0), 200)
                )
            }
        }
    #endif
}

#if canImport(FoundationModels)
    @available(iOS 27.0, *)
    @Generable
    struct FoodPhotoGuess {
        @Guide(description: "Every distinct food or drink visible in the photo, one entry each")
        var items: [FoodPhotoGuessItem]
    }

    @available(iOS 27.0, *)
    @Generable
    struct FoodPhotoGuessItem {
        @Guide(description: "Short name of the food, for example 'white rice' or 'orange juice'")
        var name: String
        @Guide(description: "Visible portion in household units, for example '1 cup' or '2 slices'")
        var portion: String
        @Guide(description: "Estimated grams of carbohydrate in the visible portion")
        var carbs: Int
        @Guide(description: "Estimated grams of fat in the visible portion")
        var fat: Int
        @Guide(description: "Estimated grams of protein in the visible portion")
        var protein: Int
    }
#endif
