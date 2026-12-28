import FluidAudio
import Foundation

/// Configures FluidAudio's model registry to pull CoreML weights through the
/// Buddies Cloudflare R2 CDN mirror by default, while honoring explicit
/// environment overrides (`REGISTRY_URL` / `MODEL_REGISTRY_URL`).
public enum VoiceModelRegistry {
    /// Production Cloudflare Worker + R2 mirror for allowlisted `FluidInference/*` models.
    public static let defaultMirrorBaseURL = "https://buddies-voice-models.nicholasbardy.workers.dev"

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
