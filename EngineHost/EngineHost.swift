import Foundation

/// The framework `StowEngine.xpc` sits in, so the app and its Quick Look extension share one engine.
/// An extension looks for services in its own bundle and in the frameworks it has loaded, never in the
/// app's `Contents/XPCServices` (ARCHITECTURE.md › One engine for the app and Quick Look).
public enum EngineHost {
    /// Who connects needs this, and so loads the framework: without it, macOS finds no engine.
    public static let serviceName = "app.stow.Stow.Engine"
}
