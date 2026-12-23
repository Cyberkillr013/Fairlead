import SwiftUI

/// SwiftUI's `State` property wrapper by another name.
///
/// In the macOS 27 SDK `@State` resolves to a macro whose plugin ships only with
/// full Xcode. Naming the type directly keeps the app buildable with just the
/// Command Line Tools, and behaves the same.
typealias ViewState = SwiftUI.State
