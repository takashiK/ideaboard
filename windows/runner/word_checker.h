#ifndef RUNNER_WORD_CHECKER_H_
#define RUNNER_WORD_CHECKER_H_

#include <string>
#include <vector>

// Scores how word-like each UTF-8 text is; lower is better. Japanese runs are
// analysed with the system Japanese IME (unknown words and stray single kanji
// are penalised), Latin words with the Windows spell checker. Texts can only
// be compared with other readings of the same ink. Missing components simply
// contribute nothing. Blocks; call it from a worker thread.
std::vector<int> ScoreWords(const std::vector<std::string>& texts);

#endif  // RUNNER_WORD_CHECKER_H_
