import PhotosUI
import SwiftUI
import UIKit

/// Take or pick a meal photo, review the estimated items, and send the total to the carb field.
struct FoodPhotoView: View {
    /// Fills in fat and protein too when the user logs them.
    let includeFatProtein: Bool
    /// (carbs, fat, protein, note) after the adjustment.
    let onUse: (Int, Int, Int, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(FoodPhotoSettings.adjustmentKey) private var adjustmentPercent = FoodPhotoSettings.defaultAdjustment

    private enum Phase: Equatable {
        case start
        case analyzing
        case review
        case failed(String)
    }

    @State private var phase: Phase = .start
    @State private var image: UIImage?
    @State private var items: [FoodPhotoItem] = []
    @State private var pickerItem: PhotosPickerItem?
    @State private var showCamera = false

    private var cameraAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    private var included: [FoodPhotoItem] { items.filter(\.included) }
    private var rawCarbs: Int { included.reduce(0) { $0 + $1.carbs } }
    private var adjustedCarbs: Int { Int((Double(rawCarbs) * Double(adjustmentPercent) / 100).rounded()) }
    private var fat: Int { included.reduce(0) { $0 + $1.fat } }
    private var protein: Int { included.reduce(0) { $0 + $1.protein } }

    var body: some View {
        NavigationStack {
            List {
                if let image {
                    Section {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: 220)
                            .clipped()
                            .listRowInsets(EdgeInsets())
                    }
                }

                switch phase {
                case .start:
                    startSection
                case .analyzing:
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Estimating on this iPhone…")
                        }
                    }
                case let .failed(message):
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                    startSection
                case .review:
                    itemsSection
                    totalSection
                }

                Section {
                    Text(
                        "Photo estimates are often off by 20–40%, mostly on portion size. Check each item and fix portions before you use the total. Nothing is dosed from the photo; the bolus calculator still does the math."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Estimate from photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if phase == .review {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use \(adjustedCarbs) g") { use() }
                            .disabled(included.isEmpty)
                    }
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                FoodCameraPicker { picked in analyze(picked) }
                    .ignoresSafeArea()
            }
            .onChange(of: pickerItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self), let picked = UIImage(data: data) {
                        analyze(picked)
                    } else {
                        phase = .failed(FoodPhotoEstimatorError.unreadableImage.localizedDescription)
                    }
                    pickerItem = nil
                }
            }
        }
    }

    // MARK: - Sections

    private var startSection: some View {
        Section {
            if cameraAvailable {
                Button {
                    showCamera = true
                } label: {
                    Label("Take photo", systemImage: "camera")
                }
            }
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label("Choose from library", systemImage: "photo.on.rectangle")
            }
        } footer: {
            Text("Shoot from above with the whole plate in frame and good light. The photo stays on this iPhone.")
        }
    }

    private var itemsSection: some View {
        Section {
            ForEach($items) { $item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle(isOn: $item.included) {
                            TextField("Food", text: $item.name)
                                .font(.body.weight(.medium))
                        }
                    }
                    HStack(spacing: 12) {
                        TextField("Portion", text: $item.portion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        gramsField(String(localized: "Carbs"), value: $item.carbs)
                        if includeFatProtein {
                            gramsField(String(localized: "Fat"), value: $item.fat)
                            gramsField(String(localized: "Prot."), value: $item.protein)
                        }
                    }
                }
                .opacity(item.included ? 1 : 0.5)
            }
            .onDelete { items.remove(atOffsets: $0) }

            Button {
                items.append(FoodPhotoItem(name: "", portion: "", carbs: 0, fat: 0, protein: 0))
            } label: {
                Label("Add item", systemImage: "plus")
            }
        } header: {
            Text("Found")
        } footer: {
            Text("Tap a number to change it. Swipe to delete. Switch off anything you won't eat.")
        }
    }

    private func gramsField(_ label: String, value: Binding<Int>) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 2) {
                TextField("0", value: value, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 44)
                    .font(.body.monospacedDigit())
                Text("g").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var totalSection: some View {
        Section {
            HStack {
                Text("Estimated carbs")
                Spacer()
                Text("\(rawCarbs) g").monospacedDigit()
            }
            if adjustmentPercent != 100 {
                HStack {
                    Text("Your adjustment")
                    Spacer()
                    Text("\(adjustmentPercent)%").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Carbs to use").fontWeight(.semibold)
                Spacer()
                Text("\(adjustedCarbs) g").fontWeight(.semibold).monospacedDigit()
            }
            if includeFatProtein {
                HStack {
                    Text("Fat / protein")
                    Spacer()
                    Text("\(fat) g / \(protein) g").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Button {
                use()
            } label: {
                Text("Use \(adjustedCarbs) g carbs").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(included.isEmpty)
        } footer: {
            Text("The adjustment is set in Settings › Meal Settings › Food Photo Estimates.")
        }
    }

    // MARK: - Actions

    private func analyze(_ picked: UIImage) {
        image = picked
        phase = .analyzing
        Task {
            do {
                items = try await FoodPhotoEstimator.estimate(picked)
                phase = .review
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func use() {
        let note = included.map(\.name).filter { !$0.isEmpty }.joined(separator: ", ")
        onUse(adjustedCarbs, includeFatProtein ? fat : 0, includeFatProtein ? protein : 0, note)
        dismiss()
    }
}

/// System camera for a single still photo.
struct FoodCameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: FoodCameraPicker

        init(_ parent: FoodCameraPicker) {
            self.parent = parent
        }

        func imagePickerController(_: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onImage(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

/// Meal Settings row: how much to scale photo carb estimates.
struct FoodPhotoSettingsSection: View {
    @AppStorage(FoodPhotoSettings.adjustmentKey) private var adjustmentPercent = FoodPhotoSettings.defaultAdjustment

    var body: some View {
        Section {
            Stepper(value: $adjustmentPercent, in: FoodPhotoSettings.adjustmentRange, step: 5) {
                HStack {
                    Text("Carb adjustment")
                    Spacer()
                    Text("\(adjustmentPercent)%").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if adjustmentPercent != FoodPhotoSettings.defaultAdjustment {
                Button("Reset to 100%") { adjustmentPercent = FoodPhotoSettings.defaultAdjustment }
            }
        } header: {
            Text("Food Photo Estimates")
        } footer: {
            Text(
                "Scales the carb total from photo estimates before it goes into the carb field. If estimates are usually low, raise it (for example 115%); if usually high, lower it. Change it in small steps."
            )
        }
    }
}
