#include "handwriting_recognizer.h"

#include <windows.h>

// windows.h defines GetCurrentTime, which collides with C++/WinRT headers.
#undef GetCurrentTime

#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.Numerics.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.UI.Input.Inking.h>

namespace {

namespace inking = winrt::Windows::UI::Input::Inking;

bool MatchesLanguage(const std::wstring& name, const std::string& language) {
  if (language == "ja") {
    // "Nihongo" (Japanese, written in kanji) or "Japanese"
    return name.find(L"\u65E5\u672C\u8A9E") != std::wstring::npos ||
           name.find(L"Japanese") != std::wstring::npos;
  }
  if (language == "en") {
    return name.find(L"English") != std::wstring::npos ||
           name.find(L"\u82F1\u8A9E") != std::wstring::npos;
  }
  return false;
}

}  // namespace

bool RecognizeHandwriting(const std::vector<std::vector<double>>& strokes,
                          const std::string& language,
                          RecognitionSegments* segments, std::string* error) {
  winrt::init_apartment(winrt::apartment_type::multi_threaded);
  bool ok = false;
  try {
    inking::InkStrokeBuilder builder;
    inking::InkStrokeContainer container;
    size_t added = 0;
    for (const auto& stroke : strokes) {
      if (stroke.size() < 3) continue;
      std::vector<inking::InkPoint> points;
      points.reserve(stroke.size() / 3);
      for (size_t i = 0; i + 2 < stroke.size(); i += 3) {
        points.emplace_back(
            winrt::Windows::Foundation::Point(static_cast<float>(stroke[i]),
                                              static_cast<float>(stroke[i + 1])),
            static_cast<float>(stroke[i + 2]));
      }
      container.AddStroke(builder.CreateStrokeFromInkPoints(
          winrt::single_threaded_vector(std::move(points)),
          winrt::Windows::Foundation::Numerics::float3x2::identity()));
      added++;
    }
    if (added == 0) {
      *error = "no strokes";
    } else {
      inking::InkRecognizerContainer recognizers;
      bool found = false;
      for (const auto& recognizer : recognizers.GetRecognizers()) {
        if (MatchesLanguage(std::wstring(recognizer.Name()), language)) {
          recognizers.SetDefaultRecognizer(recognizer);
          found = true;
          break;
        }
      }
      if (!found && recognizers.GetRecognizers().Size() == 0) {
        *error = "no handwriting recognizer is installed";
      } else {
        const auto results =
            recognizers
                .RecognizeAsync(container, inking::InkRecognitionTarget::All)
                .get();
        for (const auto& result : results) {
          std::vector<std::string> candidates;
          for (const auto& candidate : result.GetTextCandidates()) {
            candidates.push_back(winrt::to_string(candidate));
          }
          if (!candidates.empty()) segments->push_back(std::move(candidates));
        }
        ok = true;
      }
    }
  } catch (const winrt::hresult_error& e) {
    *error = winrt::to_string(e.message());
  } catch (...) {
    *error = "handwriting recognition failed";
  }
  winrt::uninit_apartment();
  return ok;
}
