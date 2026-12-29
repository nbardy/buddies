import FluidAudio
import Foundation

/// Configures FluidAudio's model registry to pull CoreML weights through the
/// Buddies Cloudflare R2 CDN mirror by default, while honoring explicit
/// environment overrides (`REGISTRY_URL` / `MODEL_REGISTRY_URL`).
public enum VoiceModelRegistry {
    /// Production Cloudflare Worker custom domain + R2 Global CDN mirror for allowlisted models.
    /// (`*.workers.dev` remains live for older builds; custom domain enables Cloudflare edge caching.)
    public static let defaultMirrorBaseURL = "https://models.nicholasbardy.com"

    /// Ensures `ModelRegistry.baseURL` points at the fast R2 mirror unless the
    /// caller explicitly configured an environment override. Safe to call repeatedly.
    public static func configureDefaultMirrorIfNeeded(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        if let explicit = environment["REGISTRY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return
        }
        if let explicit = environment["MODEL_REGISTRY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return
        }
        if ModelRegistry.baseURL == "https://huggingface.co" {
            ModelRegistry.baseURL = defaultMirrorBaseURL
        }
    }
}
