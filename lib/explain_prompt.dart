// "Explain with AI" — the prompt a student copies from a Learn card and pastes
// into any AI chat when the card itself (translation, definitions, examples)
// still hasn't made the word click. The prompt lists everything the student
// already saw so the AI diagnoses the gap instead of repeating it, then quizzes
// them. Uzbek-UI users get answers in Uzbek, everyone else in simple English.
// Same text as lexivo-web lib/explain-prompt.ts — keep in sync.

import 'data/word_data.dart';

const _uzLang = 'Answer in simple, natural Uzbek, the way a good teacher talks to a student. Keep English words and example sentences in English.';
const _enLang = 'Answer in simple B1-level English, so the explanation is easier than the word itself.';

String _seenBlock(WordItem w) {
  final lines = <String>[];
  if (w.translation.trim().isNotEmpty) lines.add('Translation: ${w.translation.trim()}');
  if (w.definition.trim().isNotEmpty) lines.add('Definition: ${w.definition.trim()}');
  if (w.definitionUz.trim().isNotEmpty) lines.add('Explanation in my language: ${w.definitionUz.trim()}');
  final pairs = <List<String>>[
    [w.example1, w.example1Translation],
    [w.example2, w.example2Translation],
    [w.example3, w.example3Translation],
    for (var i = 0; i < w.extraExamples.length; i++)
      [w.extraExamples[i], i < w.extraExampleTranslations.length ? w.extraExampleTranslations[i] : ''],
  ];
  final examples = <String>[];
  for (final p in pairs) {
    final s = p[0].trim();
    if (s.isEmpty) continue;
    final t = p[1].trim();
    examples.add('${examples.length + 1}. $s${t.isNotEmpty ? ' — $t' : ''}');
  }
  if (examples.isNotEmpty) lines.add('Examples:\n${examples.join('\n')}');
  return lines.join('\n');
}

String buildExplainPrompt(WordItem w, String lang) {
  return '''I'm learning the English word/phrase "${w.word}". In my learning app I have already seen this:

${_seenBlock(w)}

…and I still don't really get it. Please don't repeat the definition or give me more random examples. Help me find what I'm missing.

${lang == 'uz' ? _uzLang : _enLang}

1. The core idea: the one picture behind this word, in one or two sentences. What do all my examples have in common?
2. The translation: where the translation fits and where it can mislead me.
3. Similar words: how it differs from 1–2 English words I could confuse it with.
4. Its feel: positive or negative, formal or casual, who says it and where.
5. Its pattern: what usually comes before and after it.
6. My examples: pick 2–3 of the examples above and show what the word is doing in each one.

Keep it short — no long stories. Then ask me 2 quick questions to check I understood, and wait for my answers. If I get one wrong, explain why.''';
}
