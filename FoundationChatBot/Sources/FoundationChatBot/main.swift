import Foundation
import FoundationModels
import AVFoundation

// Ensure the code runs on macOS 16 or later
@available(macOS 16.0, *)
final class TextToSpeech: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) async {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            synthesizer.speak(utterance)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        continuation?.resume()
        continuation = nil
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        continuation?.resume()
        continuation = nil
    }
}

@available(macOS 16.0, *)
func runChatbot() async {
    print("Welcome to Apple Intelligence Chatbot!")
    print("Initializing FoundationModels Session...")
    
    do {
        // Initialize LanguageModelSession
        // This connects to the on-device language models that power Siri and Apple Intelligence
        let session = LanguageModelSession()
        let tts = TextToSpeech()

        print("Chatbot goes live! Type 'exit' to quit.\n")
        await tts.speak("Hi. How can I help you?")
        
        while true {
            print("You> ", terminator: "")
            guard let input = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty else { continue }

            if input.lowercased() == "exit" {
                await tts.speak("Goodbye")
                break
            }

            let response = try await session.respond(to: input)
            var reply = String(describing: response.rawContent).trimmingCharacters(in: .whitespacesAndNewlines)
            if reply.hasPrefix("\"") && reply.hasSuffix("\"") && reply.count >= 2 {
                reply = String(reply.dropFirst().dropLast())
            }
            print("Siri> \(reply)\n")
            await tts.speak(reply)
        }
        
    } catch {
        print("Error connecting to Foundation Models: \(error)")
    }
}

if #available(macOS 16.0, *) {
    Task {
        await runChatbot()
        exit(0)
    }
    // Block main thread until the async loop completes or exits
    RunLoop.main.run()
} else {
    print("This requires macOS 16.0 or later to run FoundationModels framework.")
}
