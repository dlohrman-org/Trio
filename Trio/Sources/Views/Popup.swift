import SwiftUI

struct Popup<T: View>: ViewModifier {
    let popup: T
    let isPresented: Bool
    let alignment: Alignment
    let direction: Direction

    init(isPresented: Bool, alignment: Alignment, direction: Direction, @ViewBuilder content: () -> T) {
        self.isPresented = isPresented
        self.alignment = alignment
        self.direction = direction
        popup = content()
    }

    func body(content: Content) -> some View {
        content
            .overlay(popupContent())
    }

    @ViewBuilder private func popupContent() -> some View {
        GeometryReader { geometry in
            if isPresented {
                popup
                    .animation(.spring())
                    .transition(.offset(x: 0, y: direction.offset(in: geometry)))
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: alignment)
            }
        }
    }
}

extension Popup {
    enum Direction {
        case top
        case bottom

        /// Distance needed to move the popup fully outside its container (plus the
        /// safe area), measured from the live geometry so it stays correct as the
        /// window resizes on iPhone Duo or in iPhone Mirroring.
        func offset(in geometry: GeometryProxy) -> CGFloat {
            switch self {
            case .top:
                return -(geometry.size.height + geometry.safeAreaInsets.top)
            case .bottom:
                return geometry.size.height + geometry.safeAreaInsets.bottom
            }
        }
    }
}

extension View {
    func popup<T: View>(
        isPresented: Bool,
        alignment: Alignment = .center,
        direction: Popup<T>.Direction = .bottom,
        @ViewBuilder content: () -> T
    ) -> some View {
        modifier(Popup(isPresented: isPresented, alignment: alignment, direction: direction, content: content))
    }
}
