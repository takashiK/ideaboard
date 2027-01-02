#include "word_checker.h"

#include <windows.h>
#include <msime.h>
#include <spellcheck.h>
#include <wrl/client.h>

namespace {

using Microsoft::WRL::ComPtr;

// Each word costs 1 so that readings forming fewer, longer dictionary words
// win; a word the dictionary does not know costs much more.
constexpr int kWord = 1;
constexpr int kNonWord = 10;

// IID_IFELanguage is declared by msime.h but not exported by any import lib.
constexpr IID kIFELanguage = {
    0x019f7152, 0xe6db, 0x11d0, {0x83, 0xc3, 0x00, 0xc0, 0x4f, 0xdd, 0xb8, 0x2e}};

std::wstring Widen(const std::string& text) {
  if (text.empty()) return {};
  const int size = MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                       static_cast<int>(text.size()), nullptr, 0);
  std::wstring result(size, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                      result.data(), size);
  return result;
}

bool IsLatin(wchar_t c) {
  return (c >= L'A' && c <= L'Z') || (c >= L'a' && c <= L'z');
}

bool IsDigit(wchar_t c) { return c >= L'0' && c <= L'9'; }

enum class Run { kSeparator, kLatin, kJapanese };

// ASCII punctuation and spaces separate words but are not judged.
Run Classify(wchar_t c) {
  if (IsLatin(c) || IsDigit(c)) return Run::kLatin;
  return c < 0x80 ? Run::kSeparator : Run::kJapanese;
}

bool IsBadPartOfSpeech(const WDD& word) {
  switch (word.nPos) {
    case JPOS_UNDEFINED:
    case JPOS_TANKANJI:
    case JPOS_TANKANJI_KAO:
    case JPOS_FUTEIGO:
      return true;
    default:
      return word.fUnknown != 0;
  }
}

class Checker {
 public:
  Checker() {
    CLSID clsid;
    if (SUCCEEDED(CLSIDFromProgID(L"MSIME.Japan", &clsid)) &&
        SUCCEEDED(CoCreateInstance(clsid, nullptr, CLSCTX_SERVER, kIFELanguage,
                                   reinterpret_cast<void**>(ime_.GetAddressOf())))) {
      if (FAILED(ime_->Open())) ime_.Reset();
    }
    ComPtr<ISpellCheckerFactory> factory;
    BOOL supported = FALSE;
    if (SUCCEEDED(CoCreateInstance(__uuidof(SpellCheckerFactory), nullptr,
                                   CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(&factory))) &&
        SUCCEEDED(factory->IsSupported(L"en-US", &supported)) && supported) {
      factory->CreateSpellChecker(L"en-US", &spelling_);
    }
  }

  ~Checker() {
    if (ime_) ime_->Close();
  }

  int Score(const std::wstring& text) {
    int score = 0;
    size_t i = 0;
    while (i < text.size()) {
      const Run kind = Classify(text[i]);
      size_t end = i;
      while (end < text.size() && Classify(text[end]) == kind) end++;
      const std::wstring run = text.substr(i, end - i);
      if (kind == Run::kLatin) score += ScoreLatin(run);
      if (kind == Run::kJapanese) score += ScoreJapanese(run);
      i = end;
    }
    return score;
  }

 private:
  int ScoreLatin(std::wstring word) {
    bool letters = false, digits = false;
    for (const wchar_t c : word) {
      letters = letters || IsLatin(c);
      digits = digits || IsDigit(c);
    }
    if (!letters) return 0;
    // Digits inside a word are usually misread letters ("p1an").
    if (digits) return kNonWord;
    if (!spelling_) return 0;
    // The spell checker ignores all-caps words, but capitals are common in
    // handwriting ("HELLO" / "NELLO").
    bool upper = word.size() > 1;
    for (const wchar_t c : word) upper = upper && c >= L'A' && c <= L'Z';
    if (upper) {
      for (auto& c : word) c = static_cast<wchar_t>(c - L'A' + L'a');
    }
    ComPtr<IEnumSpellingError> errors;
    if (FAILED(spelling_->Check(word.c_str(), &errors))) return 0;
    ComPtr<ISpellingError> error;
    return errors->Next(&error) == S_OK ? kNonWord : kWord;
  }

  int ScoreJapanese(const std::wstring& run) {
    if (!ime_) return 0;
    MORRSLT* result = nullptr;
    if (FAILED(ime_->GetJMorphResult(
            FELANG_REQ_REV,
            FELANG_CMODE_PRECONV | FELANG_CMODE_NOINVISIBLECHAR,
            static_cast<INT>(run.size()), run.c_str(), nullptr, &result)) ||
        result == nullptr) {
      return 0;
    }
    int score = 0;
    for (int i = 0; i < result->cWDD; i++) {
      score += IsBadPartOfSpeech(result->pWDD[i]) ? kNonWord : kWord;
    }
    CoTaskMemFree(result);
    return score;
  }

  ComPtr<IFELanguage> ime_;
  ComPtr<ISpellChecker> spelling_;
};

}  // namespace

std::vector<int> ScoreWords(const std::vector<std::string>& texts) {
  // The Japanese IME object is only available to single-threaded apartments.
  const HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  std::vector<int> scores;
  {
    Checker checker;
    for (const auto& text : texts) scores.push_back(checker.Score(Widen(text)));
  }
  if (SUCCEEDED(init)) CoUninitialize();
  return scores;
}
