#ifndef RUNNER_HANDWRITING_RECOGNIZER_H_
#define RUNNER_HANDWRITING_RECOGNIZER_H_

#include <string>
#include <vector>

// One recognized segment (word / character group) with its ranked candidates.
using RecognitionSegments = std::vector<std::vector<std::string>>;

// Recognizes ink strokes with the Windows ink recognizer. Each stroke is a
// flat list of (x, y, pressure) triples. A recognizer whose language matches
// |language| ("ja", "en", ...) is preferred. Must run on a worker thread
// because it blocks on the WinRT asynchronous operation. Returns false and
// fills |error| (UTF-8) on failure.
bool RecognizeHandwriting(const std::vector<std::vector<double>>& strokes,
                          const std::string& language,
                          RecognitionSegments* segments, std::string* error);

#endif  // RUNNER_HANDWRITING_RECOGNIZER_H_
