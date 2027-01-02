import Flutter
import NaturalLanguage
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WordChecker") {
      WordChecker.register(with: registrar)
    }
  }
}

/// Rates handwriting readings by how word-like they are (lower is better), the
/// iOS counterpart of windows/runner/word_checker.cpp. Japanese is split with
/// the system tokenizer; English words go to the system spell checker.
enum WordChecker {
  // Each word costs 1 so that readings forming fewer, longer dictionary words
  // win; a word the dictionary does not know costs much more.
  static let wordCost = 1
  static let nonWordCost = 10

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "ideaboard/handwriting", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "scoreWords" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let texts = call.arguments as? [String] else {
        result(FlutterError(code: "args", message: "a list of texts is required", details: nil))
        return
      }
      let spelling = UITextChecker()
      let english = UITextChecker.availableLanguages.first { $0 == "en_US" }
        ?? UITextChecker.availableLanguages.first { $0.hasPrefix("en") }
      result(texts.map { text in
        WordChecker.scoreJapanese(text)
          + WordChecker.latinRuns(text).reduce(0) {
            $0 + WordChecker.scoreLatin($1, spelling, english)
          }
      })
    }
  }

  private static func isLatin(_ c: Character) -> Bool { c.isASCII && c.isLetter }

  private static func isDigit(_ c: Character) -> Bool { c.isASCII && c.isNumber }

  private static func latinRuns(_ text: String) -> [String] {
    var runs: [String] = []
    var current = ""
    for c in text {
      if isLatin(c) || isDigit(c) {
        current.append(c)
      } else if !current.isEmpty {
        runs.append(current)
        current = ""
      }
    }
    if !current.isEmpty { runs.append(current) }
    return runs
  }

  private static func scoreLatin(
    _ word: String, _ spelling: UITextChecker, _ language: String?
  ) -> Int {
    guard word.contains(where: isLatin) else { return 0 }
    // Digits inside a word are usually misread letters ("p1an").
    if word.contains(where: isDigit) { return nonWordCost }
    guard let language = language else { return 0 }
    // Capitals are common in handwriting ("HELLO" / "NELLO"); check them as
    // ordinary words.
    let form = word.count > 1 && word.allSatisfy({ $0.isUppercase }) ? word.lowercased() : word
    let typo = spelling.rangeOfMisspelledWord(
      in: form, range: NSRange(location: 0, length: (form as NSString).length),
      startingAt: 0, wrap: false, language: language)
    return typo.location == NSNotFound ? wordCost : nonWordCost
  }

  private static func isKanji(_ scalar: Unicode.Scalar?) -> Bool {
    scalar?.properties.isIdeographic ?? false
  }

  /// The tokenizer splits text it finds in its dictionary into words and falls
  /// back to shorter pieces elsewhere, so a kanji standing alone next to other
  /// kanji is most likely a broken (misread) compound.
  private static func scoreJapanese(_ text: String) -> Int {
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = text
    tokenizer.setLanguage(.japanese)
    var words: [Range<String.Index>] = []
    // ASCII letters, digits, spaces and punctuation are not judged here.
    var start = text.startIndex
    while start < text.endIndex {
      if text[start].isASCII {
        start = text.index(after: start)
        continue
      }
      var end = start
      while end < text.endIndex && !text[end].isASCII { end = text.index(after: end) }
      tokenizer.enumerateTokens(in: start..<end) { range, _ in
        words.append(range)
        return true
      }
      start = end
    }
    var score = 0
    for (i, range) in words.enumerated() {
      let scalars = text[range].unicodeScalars
      let loneKanji = scalars.count == 1 && isKanji(scalars.first)
      let previous = i > 0 ? words[i - 1] : nil
      let next = i + 1 < words.count ? words[i + 1] : nil
      let kanjiNeighbour =
        (previous.map { $0.upperBound == range.lowerBound && isKanji(text[$0].unicodeScalars.last) }
          ?? false)
        || (next.map { $0.lowerBound == range.upperBound && isKanji(text[$0].unicodeScalars.first) }
          ?? false)
      score += loneKanji && kanjiNeighbour ? nonWordCost : wordCost
    }
    return score
  }
}
