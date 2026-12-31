// lib/config/app_config.dart
// App-level constants injected at build time via --dart-define.
// Never hardcode keys here — pass them at build time.

/// The Spartan AI coach (Gemini) is OFF unless a build turns it on:
///   flutter run --dart-define=ENABLE_AI_COACH=true --dart-define=GEMINI_API_KEY=AIza...
/// Off means no Gemini calls, no Spartan buttons, and no key needed. Keep it
/// off for demo and shared builds: the official F3 app plan (Convergence)
/// rules out AI-generated beatdowns.
const kAiCoachEnabled = bool.fromEnvironment('ENABLE_AI_COACH');

const kGeminiApiKey = String.fromEnvironment('GEMINI_API_KEY');
