package com.example.ideaboard

import android.content.Context
import android.icu.text.BreakIterator
import android.icu.util.ULocale
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.textservice.SentenceSuggestionsInfo
import android.view.textservice.SpellCheckerSession
import android.view.textservice.SpellCheckerSession.SpellCheckerSessionParams
import android.view.textservice.SuggestionsInfo
import android.view.textservice.TextInfo
import android.view.textservice.TextServicesManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * Rates handwriting readings by how word-like they are (lower is better), the
 * Android counterpart of windows/runner/word_checker.cpp. Japanese is split
 * with ICU's dictionary; English words go to the system spell checker.
 */
object WordChecker {
    // Each word costs 1 so that readings forming fewer, longer dictionary
    // words win; a word the dictionary does not know costs much more.
    private const val WORD = 1
    private const val NON_WORD = 10
    private const val SPELL_CHECK_TIMEOUT_MS = 1500L

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "ideaboard/handwriting").setMethodCallHandler { call, result ->
            if (call.method != "scoreWords") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val texts = (call.arguments as? List<*>)?.map { it as? String ?: "" }
            if (texts == null) {
                result.error("args", "a list of texts is required", null)
                return@setMethodCallHandler
            }
            val runs = texts.map(::latinRuns)
            val spelled = runs.flatten().filter(::needsSpellCheck).map(::spellingForm).distinct()
            findTypos(context.applicationContext, spelled) { typos ->
                result.success(texts.indices.map { i -> scoreJapanese(texts[i]) + runs[i].sumOf { scoreLatin(it, typos) } })
            }
        }
    }

    private fun isLatin(c: Char) = c in 'A'..'Z' || c in 'a'..'z'

    private fun isDigit(c: Char) = c in '0'..'9'

    private fun latinRuns(text: String) = Regex("[A-Za-z0-9]+").findAll(text).map { it.value }.toList()

    private fun needsSpellCheck(word: String) = word.any(::isLatin) && !word.any(::isDigit)

    // The spell checker ignores all-caps words, but capitals are common in
    // handwriting ("HELLO" / "NELLO").
    private fun spellingForm(word: String) =
        if (word.length > 1 && word.all { it in 'A'..'Z' }) word.lowercase(Locale.ROOT) else word

    /** [typos] is null when no spell checker is available. */
    private fun scoreLatin(word: String, typos: Set<String>?): Int = when {
        !word.any(::isLatin) -> 0
        // Digits inside a word are usually misread letters ("p1an").
        word.any(::isDigit) -> NON_WORD
        typos == null -> 0
        spellingForm(word) in typos -> NON_WORD
        else -> WORD
    }

    private fun isHan(c: Int) = Character.UnicodeScript.of(c) == Character.UnicodeScript.HAN

    /**
     * ICU splits text it finds in its dictionary into words and falls back to
     * single characters elsewhere, so a kanji standing alone next to other
     * kanji is most likely a broken (misread) compound.
     */
    private fun scoreJapanese(text: String): Int {
        // ASCII letters, digits, spaces and punctuation are not judged here.
        val words = mutableListOf<Pair<Int, String>>()
        val breaker = BreakIterator.getWordInstance(ULocale.JAPANESE)
        var start = 0
        while (start < text.length) {
            if (text[start].code < 0x80) {
                start++
                continue
            }
            var end = start
            while (end < text.length && text[end].code >= 0x80) end++
            val run = text.substring(start, end)
            breaker.setText(run)
            var from = breaker.first()
            var to = breaker.next()
            while (to != BreakIterator.DONE) {
                if (breaker.ruleStatus >= BreakIterator.WORD_NONE_LIMIT) {
                    words.add(start + from to run.substring(from, to))
                }
                from = to
                to = breaker.next()
            }
            start = end
        }
        var score = 0
        for ((i, entry) in words.withIndex()) {
            val (offset, word) = entry
            val loneKanji = word.codePointCount(0, word.length) == 1 && isHan(word.codePointAt(0))
            val previous = words.getOrNull(i - 1)
            val next = words.getOrNull(i + 1)
            val kanjiNeighbour =
                (previous != null && previous.first + previous.second.length == offset &&
                    isHan(previous.second.codePointBefore(previous.second.length))) ||
                    (next != null && next.first == offset + word.length && isHan(next.second.codePointAt(0)))
            score += if (loneKanji && kanjiNeighbour) NON_WORD else WORD
        }
        return score
    }

    /** Calls [done] on the main thread with the misspelled [words], or null. */
    private fun findTypos(context: Context, words: List<String>, done: (Set<String>?) -> Unit) {
        if (words.isEmpty()) return done(emptySet())
        val manager = context.getSystemService(Context.TEXT_SERVICES_MANAGER_SERVICE) as? TextServicesManager
            ?: return done(null)
        val handler = Handler(Looper.getMainLooper())
        var session: SpellCheckerSession? = null
        var finished = false
        lateinit var timeout: Runnable
        fun finish(typos: Set<String>?) {
            if (finished) return
            finished = true
            handler.removeCallbacks(timeout)
            session?.close()
            done(typos)
        }
        timeout = Runnable { finish(null) }

        // One sentence: the checker reports each word's offset within it.
        val sentence = words.joinToString(" ")
        val listener = object : SpellCheckerSession.SpellCheckerSessionListener {
            override fun onGetSuggestions(results: Array<out SuggestionsInfo>?) {}

            override fun onGetSentenceSuggestions(results: Array<out SentenceSuggestionsInfo>?) {
                val info = results?.firstOrNull() ?: return finish(null)
                val typos = mutableSetOf<String>()
                for (i in 0 until info.suggestionsCount) {
                    val offset = info.getOffsetAt(i)
                    val length = info.getLengthAt(i)
                    if (offset < 0 || length <= 0 || offset + length > sentence.length) continue
                    val attributes = info.getSuggestionsInfoAt(i).suggestionsAttributes
                    if (attributes and SuggestionsInfo.RESULT_ATTR_LOOKS_LIKE_TYPO != 0) {
                        typos.add(sentence.substring(offset, offset + length))
                    }
                }
                finish(typos)
            }
        }
        session = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val params = SpellCheckerSessionParams.Builder()
                    .setLocale(Locale.US)
                    .setSupportedAttributes(
                        SuggestionsInfo.RESULT_ATTR_LOOKS_LIKE_TYPO or
                            SuggestionsInfo.RESULT_ATTR_IN_THE_DICTIONARY,
                    )
                    .build()
                manager.newSpellCheckerSession(params, context.mainExecutor, listener)
            } else {
                @Suppress("DEPRECATION")
                manager.newSpellCheckerSession(null, Locale.US, listener, false)
            }
        } catch (e: Exception) {
            null
        }
        if (session == null) return done(null)
        handler.postDelayed(timeout, SPELL_CHECK_TIMEOUT_MS)
        try {
            session?.getSentenceSuggestions(arrayOf(TextInfo(sentence)), 1)
        } catch (e: Exception) {
            finish(null)
        }
    }
}
