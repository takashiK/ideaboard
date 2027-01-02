#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <functional>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "handwriting_recognizer.h"
#include "word_checker.h"

namespace {

constexpr UINT kRecognitionDone = WM_APP + 0x31;

// Work done on a worker thread whose reply is sent on the platform thread.
struct RecognitionJob {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  flutter::EncodableValue value;
  std::string error;
  bool ok = false;
};

void RunJob(HWND hwnd,
            std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                result,
            std::function<void(RecognitionJob*)> work) {
  auto* job = new RecognitionJob();
  job->result = std::move(result);
  std::thread([job, hwnd, work = std::move(work)]() {
    work(job);
    if (!PostMessage(hwnd, kRecognitionDone, 0,
                     reinterpret_cast<LPARAM>(job))) {
      // The window is gone (app exiting): the engine may already be
      // destroyed, so the reply must not be sent or destructed.
      job->result.release();
      delete job;
    }
  }).detach();
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  handwriting_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "ideaboard/handwriting",
          &flutter::StandardMethodCodec::GetInstance());
  handwriting_channel_->SetMethodCallHandler(
      [hwnd = GetHandle()](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
              result) {
        if (call.method_name() == "scoreWords") {
          std::vector<std::string> texts;
          if (const auto* list =
                  std::get_if<flutter::EncodableList>(call.arguments())) {
            for (const auto& item : *list) {
              if (const auto* text = std::get_if<std::string>(&item)) {
                texts.push_back(*text);
              }
            }
          }
          RunJob(hwnd, std::move(result),
                 [texts = std::move(texts)](RecognitionJob* job) {
                   flutter::EncodableList scores;
                   for (const int score : ScoreWords(texts)) {
                     scores.emplace_back(score);
                   }
                   job->value = flutter::EncodableValue(std::move(scores));
                   job->ok = true;
                 });
          return;
        }
        if (call.method_name() != "recognize") {
          result->NotImplemented();
          return;
        }
        const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        std::vector<std::vector<double>> strokes;
        std::string language = "ja";
        if (args) {
          auto found = args->find(flutter::EncodableValue("strokes"));
          if (found != args->end()) {
            if (const auto* list =
                    std::get_if<flutter::EncodableList>(&found->second)) {
              for (const auto& item : *list) {
                if (const auto* values =
                        std::get_if<std::vector<double>>(&item)) {
                  strokes.push_back(*values);
                }
              }
            }
          }
          auto lang = args->find(flutter::EncodableValue("language"));
          if (lang != args->end()) {
            if (const auto* value = std::get_if<std::string>(&lang->second)) {
              language = *value;
            }
          }
        }
        if (strokes.empty()) {
          result->Error("bad_args", "strokes are required");
          return;
        }
        RunJob(hwnd, std::move(result),
               [strokes = std::move(strokes), language](RecognitionJob* job) {
                 RecognitionSegments segments;
                 job->ok = RecognizeHandwriting(strokes, language, &segments,
                                                &job->error);
                 flutter::EncodableList values;
                 for (const auto& candidates : segments) {
                   flutter::EncodableList segment;
                   for (const auto& candidate : candidates) {
                     segment.emplace_back(candidate);
                   }
                   values.emplace_back(std::move(segment));
                 }
                 job->value = flutter::EncodableValue(std::move(values));
               });
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  handwriting_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kRecognitionDone) {
    std::unique_ptr<RecognitionJob> job(
        reinterpret_cast<RecognitionJob*>(lparam));
    if (!flutter_controller_) {
      // The engine is shut down; replying would touch a dead messenger.
      job->result.release();
    } else if (!job->ok) {
      job->result->Error("recognition_failed", job->error);
    } else {
      job->result->Success(job->value);
    }
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
