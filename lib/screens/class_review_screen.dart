import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import '../data/word_data.dart' show WordDay, WordItem;
import '../services/supabase_service.dart';
import '../services/class_srs_service.dart';
import '../app_theme.dart';
import '../l10n.dart';
import 'class_models.dart' show xpDisplay;
import 'flashcard.dart' show CardMode, FlashcardSettingsScreen;

// Kahoot-style answer tiles for SRS review — ported from the web review page
// (app/classes/[id]/review/page.tsx). Keep the palette in sync.
const _tilePalette = <(Color, Color, String)>[
  (Color(0xFFE21B3C), Color(0xFFA01328), '▲'),
  (Color(0xFF1368CE), Color(0xFF0D4FA0), '◆'),
  (Color(0xFFD89E00), Color(0xFFA07500), '●'),
  (Color(0xFF26890C), Color(0xFF1C6409), '■'),
];

// "Answer: {word}" isn't in the shared l10n.dart map and this file is not
// allowed to add to it — kept as a small local lookup instead, mirroring
// l10n.dart's own {placeholder} style.
String _answerColon(String word) {
  switch (appLangNotifier.value) {
    case 'uz': return 'Javob: $word';
    case 'ru': return 'Ответ: $word';
    default: return 'Answer: $word';
  }
}

class ClassReviewScreen extends StatefulWidget {
  final String classId;
  final String className;
  final bool dueOnly; // true = SRS review (advances stage), false = all-words flashcard
  final bool embedded; // true = rendered as a shell tab (no own Scaffold/AppBar, no pop-on-finish)

  const ClassReviewScreen({
    super.key,
    required this.classId,
    required this.className,
    this.dueOnly = true,
    this.embedded = false,
  });

  @override
  State<ClassReviewScreen> createState() => _ClassReviewScreenState();
}

class _ClassReviewScreenState extends State<ClassReviewScreen>
    with SingleTickerProviderStateMixin {
  bool _loading = true;
  bool _loadError = false;
  List<_ReviewCard> _cards = [];
  // True count of everything due right now (dueOnly mode only) — always
  // >= _cards.length, since loadClassReview caps never-reviewed words per
  // session. Lets the UI tell the student more is waiting instead of the
  // session's own size quietly looking like the whole picture.
  int _totalDue = 0;
  // Max never-reviewed words per session (0 = all) — the student's own pick,
  // loaded from this device in _load().
  int _newCap = newWordsPerSession;
  int _index = 0;
  bool _flipped = false; // !dueOnly flip-card only
  CardMode _cardMode = CardMode.wordToTranslation; // !dueOnly flip-card only
  int _knew = 0;
  int _didntKnow = 0;
  int _sessionXP = 0; // !dueOnly flashcards only — shown on the finish screen
  bool _practiceXpDone = false; // class practice XP already earned today
  bool _done = false;

  // MCQ state (dueOnly). _distractorPool = every class translation, drawn on
  // for wrong answers. _choices = the current card's shuffled options, or null
  // when there aren't enough distractors (falls back to a Reveal button).
  // _answerShown = the answer is resolved (tile tapped, or Reveal pressed).
  final _tts = FlutterTts();
  List<String> _distractorPool = [];
  List<String>? _choices;
  String? _tappedChoice;
  bool _answerShown = false;
  // dueOnly: example sentences per word (one shown after answering, rotating
  // by stage) and whether the shown one's translation is revealed.
  Map<String, List<ReviewExample>> _examples = {};
  bool _showExTr = false;
  // Guards _answer() against re-entrancy — without it, a double-tap on
  // "Got it"/"Not Yet" before the first call's awaits resolve re-enters
  // with the same _index (it only advances at the very end), double-
  // awarding XP and double-recording class activity for the same card.
  bool _answering = false;

  // Anti-mash gates (SRS mode only): with per-card persistence a student can
  // otherwise clear the whole queue by hammering one grade button without
  // reading anything, which pollutes their SRS scheduling (and, once review XP
  // is gated on stage change, farms XP). _gradeUnlocked: the answer has been
  // shown at least _revealBeat — applies to both the fallback (Reveal button)
  // path and the MCQ path (after a tile is tapped); the student self-grades in
  // both. _cardLocked: input is ignored for _cardLockout after each grade so a
  // queued/double tap can't fall through onto the next card. Keep in sync with
  // the web review page's REVEAL_BEAT_MS / OPTIONS_BEAT_MS / CARD_LOCKOUT_MS.
  static const _revealBeat = Duration(milliseconds: 800);   // answer shown -> grade buttons enable
  static const _optionsBeat = Duration(milliseconds: 450);  // MCQ: tiles visible-but-inert this long after the prompt is tapped
  static const _cardLockout = Duration(milliseconds: 350);
  bool _gradeUnlocked = false;
  bool _cardLocked = false;
  // MCQ recall gate: the option tiles stay hidden until the student taps the
  // prompt (having tried to recall the answer first). _optionsShown once tapped;
  // _optionsUnlocked once _optionsBeat has elapsed after that.
  bool _optionsShown = false;
  bool _optionsUnlocked = false;
  Timer? _beatTimer;
  Timer? _lockTimer;
  // When the current card's answer/options were revealed, for the reveal->grade
  // timing logged to class_review_events. MCQ: set when the option tiles are
  // shown; fallback: when the translation is revealed.
  DateTime? _revealedAt;

  late final AnimationController _ctrl;
  late final Animation<double> _anim;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 350));
    _anim = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut));
    _load();
  }

  @override
  void dispose() {
    _beatTimer?.cancel();
    _lockTimer?.cancel();
    _tts.stop();
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _speak(String text) async {
    try {
      await _tts.stop();
      await _tts.speak(text);
    } catch (_) {/* TTS unavailable on this device — ignore */}
  }

  // Rebuild the current card's options + reset its answer state. Call inside
  // setState after _index or _cards changes.
  void _syncCard() {
    _choices = widget.dueOnly ? _buildChoices(_index) : null;
    _tappedChoice = null;
    _answerShown = false;
    _showExTr = false;
    _optionsShown = false;
    _optionsUnlocked = false;
  }

  // Correct translation + up to 3 distractors, shuffled. Null when fewer than
  // 2 distinct distractors exist. Mirrors buildChoices() in the web page.
  List<String>? _buildChoices(int idx) {
    if (idx < 0 || idx >= _cards.length) return null;
    final correct = _cards[idx].translation;
    if (correct.isEmpty) return null;
    final pool = <String>{};
    for (var i = 0; i < _cards.length; i++) {
      final t = _cards[i].translation;
      if (i != idx && t.isNotEmpty && t != correct) pool.add(t);
    }
    for (final t in _distractorPool) {
      if (pool.length >= 10) break;
      if (t != correct) pool.add(t);
    }
    if (pool.length < 2) return null;
    final wrong = pool.toList()..shuffle();
    final opts = <String>[correct, ...wrong.take(min(3, pool.length))]..shuffle();
    return opts;
  }

  Future<void> _load() async {
    final user = currentUser;
    if (user == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      if (widget.dueOnly) {
        final newCap = await getClassReviewNewCap();
        // Works offline too — see loadClassReview.
        final (:due, :all) = await loadClassReview(userId: user.id, classId: widget.classId, newCap: newCap);
        if (mounted) {
          setState(() {
            _cards = due.map((e) => _ReviewCard(
                  word: e.word, translation: e.translation, isSRS: true, failStreak: e.failStreak, stage: e.stage,
                )).toList();
            _totalDue = countDueClassWords(all);
            _newCap = newCap;
            _distractorPool = all
                .map((e) => e.translation)
                .where((t) => t.isNotEmpty)
                .toList();
            _syncCard();
            _loading = false;
          });
        }
        // After the queue, so the first card isn't held up. Offline it just
        // fails and the sentence doesn't show.
        getClassWordExamples(widget.classId, due.map((e) => e.word).toList())
            .then((m) { if (mounted) setState(() => _examples = m); })
            .catchError((_) {});
      } else {
        final data = await supabase
            .from('class_words')
            .select('word, translation, definition, example1, example1_translation')
            .eq('class_id', widget.classId)
            .order('created_at');
        if (mounted) {
          setState(() {
            // `word` used to be a non-null `as String` cast — a single
            // malformed row (null word) threw out of this whole map(),
            // getting caught by the generic catch below and landing on the
            // exact same empty _cards/loading=false state as a genuinely
            // finished review queue, which then rendered "All caught up!"
            // for what was actually a failed load.
            _cards = (data as List)
                .map((e) => Map<String, dynamic>.from(e as Map))
                .where((m) => m['word'] is String)
                .map((m) => _ReviewCard(
                      word: m['word'] as String,
                      translation: m['translation'] as String? ?? '',
                      definition: m['definition'] as String?,
                      example: m['example1'] as String?,
                      exampleTranslation: m['example1_translation'] as String?,
                    ))
                .toList();
            _loading = false;
            _loadError = false;
          });
        }
      }
    } catch (e) {
      // A bare catch previously gave "load failed" the exact same UI as
      // "genuinely nothing due" (both landed on _cards.isEmpty showing
      // "All caught up!" 🎉) — now distinguished so a real failure shows a
      // retry instead of a misleadingly cheerful success message.
      debugPrint('[ClassReviewScreen] load failed: $e');
      if (mounted) setState(() { _loading = false; _loadError = true; });
    }
  }

  // !dueOnly flashcard flip. SRS review never flips — it uses MCQ tiles.
  void _flip() {
    if (_cardLocked) return;
    final willFlip = !_flipped;
    if (willFlip) {
      _ctrl.forward();
    } else {
      _ctrl.reverse();
    }
    setState(() => _flipped = willFlip);
  }

  Future<void> _openCardSettings() async {
    final mode = await Navigator.push<CardMode>(context, MaterialPageRoute(
      builder: (_) => FlashcardSettingsScreen(
        // Only feeds the "N words • topic" subtitle — opened with
        // currentCardMode, this screen never starts a session from it.
        wordDay: WordDay(
          dayNumber: 0,
          topic: widget.className,
          words: _cards.map((c) => WordItem(
            word: c.word, partOfSpeech: '', pronunciation: '',
            translation: c.translation, definition: c.definition ?? '',
            example1: '', example2: '', example3: '',
          )).toList(),
        ),
        userProfile: '',
        collectionName: widget.className,
        currentCardMode: _cardMode,
      ),
    ));
    if (mode == null || mode == _cardMode || !mounted) return;
    _ctrl.reset();
    setState(() {
      _cardMode = mode;
      _flipped = false;
    });
  }

  // Cards already answered stay where they are, so the progress count holds.
  void _shuffleRemaining() {
    final rest = _cards.sublist(_index)..shuffle();
    _cards.setRange(_index, _cards.length, rest);
    _ctrl.reset();
    setState(() => _flipped = false);
  }

  // Fallback (no-tiles) path only: reveal the translation, then unlock the
  // Not yet / Knew it buttons after the beat.
  void _revealAnswer() {
    if (_cardLocked || _answerShown) return;
    _beatTimer?.cancel();
    setState(() {
      _answerShown = true;
      _gradeUnlocked = false;
      _revealedAt = DateTime.now();
    });
    _beatTimer = Timer(_revealBeat, () {
      if (mounted) setState(() => _gradeUnlocked = true);
    });
  }

  // MCQ path: reveal the option tiles. The student taps the prompt to get here,
  // having tried to recall the answer first. Tiles stay dimmed and untappable
  // for _optionsBeat so a queued tap can't fall straight through onto one.
  void _showOptions() {
    if (_cardLocked || _optionsShown) return;
    _beatTimer?.cancel();
    setState(() {
      _optionsShown = true;
      _optionsUnlocked = false;
      _revealedAt = DateTime.now();
    });
    _beatTimer = Timer(_optionsBeat, () {
      if (mounted) setState(() => _optionsUnlocked = true);
    });
  }

  // MCQ path: the tap reveals whether the pick was right (green/red tiles) and
  // unlocks the Not yet / Knew it buttons after _revealBeat. It does NOT decide
  // the SRS outcome — the student self-grades, same as the fallback path.
  void _onTileTap(String choice) {
    if (_cardLocked || !_optionsUnlocked || _tappedChoice != null) return;
    _beatTimer?.cancel();
    setState(() {
      _tappedChoice = choice;
      _answerShown = true;
      _gradeUnlocked = false;
    });
    _beatTimer = Timer(_revealBeat, () {
      if (mounted) setState(() => _gradeUnlocked = true);
    });
  }

  void _answer(bool knew) {
    // _cardLocked / _gradeUnlocked: see the anti-mash gate fields above. In
    // flashcard mode (!dueOnly) there's no grade to gate, so only the
    // re-entrancy guard applies.
    if (_answering || _cardLocked) return;
    if (widget.dueOnly) {
      // MCQ: a tile must have been tapped first. Both paths: the answer has been
      // shown and the reveal beat has elapsed (so the grade buttons are live).
      if (_choices != null && _tappedChoice == null) return;
      if (!_answerShown || !_gradeUnlocked) return;
    }
    _answering = true;
    try {
      final user = currentUser;
      final card = _cards[_index];
      if (widget.dueOnly && user != null && card.isSRS) {
        // Fired without awaiting — the card advances immediately below.
        // These network calls used to be awaited one after another (up to 3
        // sequential round-trips) before the student could see the next
        // card, which made Class review noticeably slow card-by-card.
        final responseMs = _revealedAt == null
            ? null
            : DateTime.now().difference(_revealedAt!).inMilliseconds;
        _recordAnswer(userId: user.id, word: card.word, knew: knew, responseMs: responseMs);
      }
      setState(() {
        if (knew) { _knew++; } else { _didntKnow++; }
      });

      if (_index + 1 >= _cards.length) {
        // Class Cards (all-words flashcards): 3 per word, once per completed
        // session, class pool only — same as web's flashcards page with
        // source=class. SRS review XP is server-awarded per card instead.
        if (!widget.dueOnly && user != null) {
          _sessionXP = _cards.length * 3;
          // 0 = already earned today (server rule) — show that instead of a fake +N.
          recordClassActivity(user.id, widget.classId, reason: 'Flashcard', xp: _sessionXP).then((awarded) {
            if (awarded == 0 && mounted) setState(() { _sessionXP = 0; _practiceXpDone = true; });
          });
        }
        setState(() => _done = true);
        return;
      }
      _ctrl.reset();
      _beatTimer?.cancel();
      _lockTimer?.cancel();
      _revealedAt = null;
      setState(() {
        _flipped = false;
        _index++;
        _gradeUnlocked = false;
        _cardLocked = true;
        _syncCard();
      });
      _lockTimer = Timer(_cardLockout, () {
        if (mounted) setState(() => _cardLocked = false);
      });
    } finally {
      _answering = false;
    }
  }

  // Class XP for a correct review is awarded server-side by recordClassReview
  // (via record_class_xp), only on a genuine stage advance — see migration
  // 20260827_class_review_xp_server_awarded.sql. This path just advances the
  // SRS row, records the class study day, and flags misses as hard words. Class
  // XP is scoped to the class leaderboard (class_xp_history) and never lands in
  // the personal StorageService pool the Main Lexivo homescreen/level reads from.
  // recordClassReview also logs the class_review_events row and the class
  // study day, server-side in one idempotent call, and queues it offline.
  void _recordAnswer({required String userId, required String word, required bool knew, int? responseMs}) {
    final futures = <Future<void>>[
      recordClassReview(
        userId: userId, classId: widget.classId, word: word, knew: knew, responseMs: responseMs),
    ];
    if (!knew) {
      futures.add(addClassHardWord(userId: userId, classId: widget.classId, word: word));
    }
    // Best-effort — a write failing shouldn't block the student from continuing
    // their review session, which has already moved on by the time any of
    // these resolve.
    Future.wait(futures).catchError((_) => <void>[]);
  }

  // In embedded (tab) mode there's no route to pop — instead reset and
  // re-check for due words, since the tab persists across sessions.
  void _dismiss() {
    if (!widget.embedded) {
      Navigator.pop(context);
      return;
    }
    _resetAndReload();
  }

  // Resets session state and re-fetches due words in place — always (not
  // just embedded), for the "more words waiting" continue action on the
  // finish screen. loadClassReview caps never-reviewed words per session,
  // so this is how a student gets to the next batch the same day instead of
  // waiting for a future day's session, without leaving the screen.
  void _resetAndReload() {
    _beatTimer?.cancel();
    _lockTimer?.cancel();
    _revealedAt = null;
    setState(() {
      _loading = true;
      _index = 0;
      _flipped = false;
      _knew = 0;
      _didntKnow = 0;
      _sessionXP = 0;
      _practiceXpDone = false;
      _done = false;
      _gradeUnlocked = false;
      _cardLocked = false;
      _choices = null;
      _tappedChoice = null;
      _answerShown = false;
      _optionsShown = false;
      _optionsUnlocked = false;
    });
    _load();
  }

  // Changing the cap mid-session is safe: grades are persisted per card, so
  // the reload just re-fetches whatever is still due under the new cap.
  Future<void> _changeNewCap(int cap) async {
    if (cap == _newCap) return;
    await setClassReviewNewCap(cap);
    if (mounted) _resetAndReload();
  }

  // New-words-per-session picker. Only shown when it would change something:
  // words are being held back, or the student already moved off the default.
  bool get _showCapPicker =>
      widget.dueOnly && (_totalDue > _cards.length || _newCap != newWordsPerSession);

  Widget _buildCapPicker() => Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        runSpacing: 6,
        children: [
          Text('${tr('new_words_per_session')}:',
              style: TextStyle(fontSize: 12, color: context.textMuted)),
          for (final cap in newWordsCapOptions)
            GestureDetector(
              onTap: () => _changeNewCap(cap),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                decoration: BoxDecoration(
                  color: cap == _newCap ? context.primary : context.primaryBg,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(cap == 0 ? tr('all_option') : '$cap',
                    style: TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700,
                      color: cap == _newCap ? Colors.white : context.primary,
                    )),
              ),
            ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final body = _buildBody(context);
    if (widget.embedded) return body;
    return Scaffold(
      backgroundColor: context.bg,
      appBar: _appBar(),
      body: body,
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) {
      return Center(child: CircularProgressIndicator(color: context.primary));
    }

    if (_loadError) {
      return Center(child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('⚠️', style: TextStyle(fontSize: 48)),
            const SizedBox(height: 12),
            Text(tr('couldnt_load_review_words'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: context.appText)),
            const SizedBox(height: 16),
            ElevatedButton(onPressed: _load, child: Text(tr('try_again_plain'))),
          ]),
        ));
    }

    if (_cards.isEmpty) {
      return Center(child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('🎉', style: TextStyle(fontSize: 56)),
            const SizedBox(height: 16),
            Text(tr('srs_empty'), style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: context.appText)),
            const SizedBox(height: 8),
            Text(tr('no_words_due_now'), style: TextStyle(fontSize: 14, color: context.textMuted), textAlign: TextAlign.center),
            const SizedBox(height: 24),
            ElevatedButton(
              onPressed: _dismiss,
              style: ElevatedButton.styleFrom(
                backgroundColor: context.primary, foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 14),
              ),
              child: Text(widget.embedded ? tr('refresh') : tr('back'), style: const TextStyle(fontWeight: FontWeight.bold)),
            ),
          ]),
        ));
    }

    if (_done) {
      final total = _knew + _didntKnow;
      final pct = total == 0 ? 0 : (_knew / total * 100).round();
      // Remaining is an estimate off the pre-session snapshot, not a
      // re-fetch — good enough to tell the student more is waiting without
      // an extra round-trip; _resetAndReload() below gets the real number.
      final remaining = widget.dueOnly ? (_totalDue - _cards.length).clamp(0, 1 << 30) : 0;
      return Center(child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(pct >= 80 ? '🏆' : pct >= 50 ? '⭐' : '💪', style: const TextStyle(fontSize: 56)),
            const SizedBox(height: 16),
            Text(tr('session_complete_excl'), style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: context.appText)),
            if (_sessionXP > 0) ...[
              const SizedBox(height: 6),
              Text('+${xpDisplay(_sessionXP)} XP',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: context.primary)),
            ],
            if (_practiceXpDone) ...[
              const SizedBox(height: 6),
              Text(tr('practice_xp_done_today'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: context.textMuted)),
            ],
            if (remaining > 0) ...[
              const SizedBox(height: 6),
              Text(tr('n_more_due').replaceFirst('{n}', '$remaining'),
                  style: TextStyle(fontSize: 13, color: context.textMuted)),
              const SizedBox(height: 10),
              _buildCapPicker(),
            ],
            const SizedBox(height: 20),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              _scoreBox('$_knew', tr('structures_knew_it'), const Color(0xFF10B981)),
              const SizedBox(width: 12),
              _scoreBox('$_didntKnow', tr('didnt_know_short'), const Color(0xFFEF4444)),
              const SizedBox(width: 12),
              _scoreBox('$pct%', tr('score'), context.primary),
            ]),
            const SizedBox(height: 28),
            if (remaining > 0)
              SizedBox(width: double.infinity, child: ElevatedButton(
                onPressed: _resetAndReload,
                style: ElevatedButton.styleFrom(
                  backgroundColor: context.primary, foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  padding: const EdgeInsets.symmetric(vertical: 15),
                ),
                child: Text(tr('continue_reviewing'), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
              )),
            if (remaining > 0) const SizedBox(height: 10),
            SizedBox(width: double.infinity, child: remaining > 0
              ? OutlinedButton(
                  onPressed: _dismiss,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  child: Text(tr('finish'), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                )
              : ElevatedButton(
                  onPressed: _dismiss,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: context.primary, foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    padding: const EdgeInsets.symmetric(vertical: 15),
                  ),
                  child: Text(tr('finish'), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                )),
          ]),
        ));
    }

    final card = _cards[_index];
    return Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
        child: Column(children: [
          // Progress
          Row(children: [
            Expanded(child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: (_index + 1) / _cards.length,
                minHeight: 5,
                backgroundColor: context.surface2,
                color: context.primary,
              ),
            )),
            const SizedBox(width: 10),
            Text(
              widget.dueOnly && _totalDue > _cards.length
                  ? '${_index + 1}/${_cards.length} (${tr('n_more_due').replaceFirst('{n}', '${_totalDue - _cards.length}')})'
                  : '${_index + 1}/${_cards.length}',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: context.textMuted),
            ),
          ]),
          if (_showCapPicker) ...[
            const SizedBox(height: 10),
            _buildCapPicker(),
          ],
          const SizedBox(height: 20),

          // "Struggling with this one" hint — fail_streak climbs on repeated
          // stage-0 misses now that class words are never auto-unlearned.
          if (widget.dueOnly && card.failStreak >= 2) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(tr('keeps_tripping_you_up'),
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFFF59E0B))),
            ),
            const SizedBox(height: 12),
          ],

          if (widget.dueOnly)
            Expanded(child: _buildMcqBody(card))
          else ...[
            // Flip card (all-words flashcard mode)
            Expanded(child: GestureDetector(
              onTap: _flip,
              child: AnimatedBuilder(
                animation: _anim,
                builder: (context, _) {
                  final angle = _anim.value * pi;
                  final isFront = angle <= pi / 2;
                  return Transform(
                    alignment: Alignment.center,
                    transform: Matrix4.identity()
                      ..setEntry(3, 2, 0.001)
                      ..rotateY(angle),
                    child: isFront
                      ? _buildFront(card)
                      : Transform(
                          alignment: Alignment.center,
                          transform: Matrix4.identity()..rotateY(pi),
                          child: _buildBack(card),
                        ),
                  );
                },
              ),
            )),
            const SizedBox(height: 20),
            if (!_flipped)
              Text(tr('tap_card_to_reveal'), style: TextStyle(fontSize: 13, color: context.textMuted))
            else
              SizedBox(width: double.infinity, child: ElevatedButton(
                onPressed: () => _answer(true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: context.primary, foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                child: Text(
                  _index + 1 < _cards.length ? tr('next_arrow') : tr('finish_check'),
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
              )),
          ],
        ]),
      );
  }

  // ── MCQ review body (dueOnly) ──────────────────────────────────────────────
  Widget _buildMcqBody(_ReviewCard card) {
    final choices = _choices;
    // Recall-first: in MCQ mode the option tiles stay hidden until the whole
    // prompt card is tapped, so the student tries to remember the answer first.
    final mcqGate = choices != null && !_optionsShown;
    return SingleChildScrollView(
      child: Column(children: [
        // Prompt (tap to reveal the option tiles in MCQ mode)
        GestureDetector(
          onTap: (mcqGate && !_cardLocked) ? _showOptions : null,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
              boxShadow: context.cardShadow,
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                Text(tr('class_word_label'),
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: context.textMuted)),
                GestureDetector(
                  onTap: () => _speak(card.word),
                  child: Container(
                    width: 34, height: 34,
                    decoration: BoxDecoration(color: context.primaryBg, shape: BoxShape.circle),
                    child: Icon(Icons.volume_up_rounded, size: 18, color: context.primary),
                  ),
                ),
              ]),
              const SizedBox(height: 10),
              Text(card.word,
                  style: TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: context.appText)),
              if (mcqGate) ...[
                const SizedBox(height: 14),
                Row(children: [
                  Icon(Icons.touch_app_outlined, size: 15, color: context.textMuted),
                  const SizedBox(width: 6),
                  Text(tr('tap_to_see_options'),
                      style: TextStyle(fontSize: 12, color: context.textMuted)),
                ]),
              ] else if (_answerShown && choices == null) ...[
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: context.primaryBg, borderRadius: BorderRadius.circular(12)),
                  child: Text(card.translation,
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: context.primary)),
                ),
              ] else if (choices == null) ...[
                const SizedBox(height: 14),
                SizedBox(width: double.infinity, child: OutlinedButton(
                  onPressed: _cardLocked ? null : _revealAnswer,
                  child: Text(tr('reveal')),
                )),
              ],
              if (_answerShown) _buildReviewExample(card),
            ]),
          ),
        ),
        const SizedBox(height: 16),
        if (choices != null && _optionsShown) ...[
          _buildTiles(card, choices),
          if (_tappedChoice != null) ...[
            const SizedBox(height: 12),
            Text(
              _tappedChoice == card.translation ? tr('correct') : _answerColon(card.translation),
              style: TextStyle(fontSize: 12, color: context.textMuted),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            _buildGradeButtons(), // student self-grades — the tile tap only shows if they were right
          ],
        ] else if (_answerShown) ...[
          const SizedBox(height: 16),
          _buildGradeButtons(),
        ],
      ]),
    );
  }

  // One example sentence after answering, a different one each stage. Tap for
  // its translation, like the example cards in Learn. Mirrors the web page.
  Widget _buildReviewExample(_ReviewCard card) {
    final ex = reviewExampleForStage(_examples[card.word], card.stage);
    if (ex == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: GestureDetector(
        onTap: () => setState(() => _showExTr = !_showExTr),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          decoration: BoxDecoration(
            border: Border.all(color: context.border),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Text('"${ex.sentence}"',
                    style: TextStyle(fontSize: 14, fontStyle: FontStyle.italic, color: context.appText)),
              ),
              GestureDetector(
                onTap: () => _speak(ex.sentence),
                child: Container(
                  width: 30, height: 30,
                  decoration: BoxDecoration(color: context.primaryBg, shape: BoxShape.circle),
                  child: Icon(Icons.volume_up_rounded, size: 16, color: context.primary),
                ),
              ),
            ]),
            if (ex.translation.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(_showExTr ? ex.translation : tr('st_tap_see_translation'),
                  style: TextStyle(fontSize: 12, color: _showExTr ? context.primary : context.textMuted)),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _buildTiles(_ReviewCard card, List<String> choices) {
    final n = choices.length;
    Widget row(int a, int b) => Row(children: [
          Expanded(child: _tile(a, choices[a], card)),
          const SizedBox(width: 10),
          Expanded(child: b < n ? _tile(b, choices[b], card) : const SizedBox()),
        ]);
    return Column(children: [
      row(0, 1),
      if (n > 2) ...[
        const SizedBox(height: 10),
        if (n == 3) _tile(2, choices[2], card) else row(2, 3),
      ],
    ]);
  }

  Widget _tile(int i, String choice, _ReviewCard card) {
    final (baseBg, baseShadow, shape) = _tilePalette[i % 4];
    final answered = _tappedChoice != null;
    final isCorrect = choice == card.translation;
    final isTapped = choice == _tappedChoice;
    var bg = baseBg, shadow = baseShadow;
    var opacity = 1.0;
    if (answered) {
      if (isCorrect) {
        bg = const Color(0xFF26890C);
        shadow = const Color(0xFF1C6409);
      } else if (isTapped) {
        bg = const Color(0xFFE21B3C);
        shadow = const Color(0xFFA01328);
      } else {
        opacity = 0.35;
      }
    } else if (!_optionsUnlocked) {
      opacity = 0.5; // brief post-reveal beat — visible but not yet tappable
    }
    return Opacity(
      opacity: opacity,
      child: GestureDetector(
        onTap: (answered || !_optionsUnlocked) ? null : () => _onTileTap(choice),
        child: Container(
          constraints: const BoxConstraints(minHeight: 88),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(16),
            boxShadow: [BoxShadow(color: shadow, offset: const Offset(0, 4))],
          ),
          child: Stack(children: [
            Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(shape, style: const TextStyle(color: Colors.white70, fontSize: 18)),
              const SizedBox(height: 6),
              Text(choice,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14)),
            ]),
            if (answered && isCorrect)
              const Positioned(top: 0, right: 0,
                  child: Text('✓', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 18))),
            if (answered && isTapped && !isCorrect)
              const Positioned(top: 0, right: 0,
                  child: Text('✗', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 18))),
          ]),
        ),
      ),
    );
  }

  Widget _buildGradeButtons() {
    Widget btn(bool knew, Color color, String label) => Expanded(
          child: ElevatedButton(
            onPressed: _gradeUnlocked ? () => _answer(knew) : null,
            style: ElevatedButton.styleFrom(
              backgroundColor: color, foregroundColor: Colors.white,
              disabledBackgroundColor: color.withValues(alpha: 0.35),
              disabledForegroundColor: Colors.white70,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
            child: Text(label, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
          ),
        );
    // Visible but disabled until the reveal beat elapses, so the card can't be
    // graded before the answer has actually been seen.
    return Row(children: [
      btn(false, const Color(0xFFEF4444), '${tr('not_yet')}  ✗'),
      const SizedBox(width: 12),
      btn(true, const Color(0xFF10B981), '${tr('structures_knew_it')}  ✓'),
    ]);
  }

  AppBar _appBar() => AppBar(
    backgroundColor: context.bg,
    elevation: 0,
    leading: IconButton(
      icon: Icon(Icons.arrow_back, color: context.appText),
      onPressed: () => Navigator.pop(context),
    ),
    title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(widget.dueOnly ? tr('srs_review') : tr('flashcards'),
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: context.appText)),
      Text(widget.className, style: TextStyle(fontSize: 11, color: context.textMuted)),
    ]),
    actions: [
      if (!widget.dueOnly && !_loading && !_done && _cards.isNotEmpty) ...[
        IconButton(
          icon: Icon(Icons.shuffle, color: context.primary),
          tooltip: tr('shuffle'),
          onPressed: _shuffleRemaining,
        ),
        IconButton(
          icon: Icon(Icons.settings, color: context.primary),
          onPressed: _openCardSettings,
        ),
      ],
    ],
  );

  bool get _definitionMode => _cardMode == CardMode.wordToDefinition;

  // Class words can lack a translation or definition, so each side falls back
  // to text the card does have rather than showing a blank.
  String _frontText(_ReviewCard card) =>
      _cardMode == CardMode.translationToWord && card.translation.isNotEmpty
          ? card.translation
          : card.word;

  String _backText(_ReviewCard card) {
    if (_cardMode == CardMode.translationToWord) return card.word;
    if (_definitionMode && (card.definition?.isNotEmpty ?? false)) return card.definition!;
    return card.translation;
  }

  Widget _buildFront(_ReviewCard card) => Container(
    width: double.infinity,
    decoration: BoxDecoration(
      color: context.surface,
      borderRadius: BorderRadius.circular(24),
      boxShadow: context.cardShadow,
    ),
    child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      Text(_frontText(card),
          style: TextStyle(fontSize: 32, fontWeight: FontWeight.w900, color: context.appText),
          textAlign: TextAlign.center),
      const SizedBox(height: 10),
      Text(tr('tap_to_reveal_short'), style: TextStyle(fontSize: 12, color: context.textMuted)),
    ]),
  );

  Widget _buildBack(_ReviewCard card) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(28),
    decoration: BoxDecoration(
      color: context.primary.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(24),
      border: Border.all(color: context.primary.withValues(alpha: 0.3), width: 1.5),
    ),
    child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      Text(_backText(card),
          style: TextStyle(fontSize: _definitionMode ? 20 : 28, fontWeight: FontWeight.w900, color: context.primary),
          textAlign: TextAlign.center),
      if (!_definitionMode && card.definition != null && card.definition!.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text(card.definition!,
            style: TextStyle(fontSize: 13, color: context.appText), textAlign: TextAlign.center),
      ],
      if (card.example != null && card.example!.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text('"${card.example!}"',
            style: TextStyle(fontSize: 12, fontStyle: FontStyle.italic, color: context.textMuted),
            textAlign: TextAlign.center),
        if (card.exampleTranslation != null && card.exampleTranslation!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(card.exampleTranslation!,
                style: TextStyle(fontSize: 11, color: context.textMuted), textAlign: TextAlign.center),
          ),
      ],
    ]),
  );

  Widget _scoreBox(String value, String label, Color color) => Column(children: [
    Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Text(value, style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: color)),
    ),
    const SizedBox(height: 4),
    Text(label, style: TextStyle(fontSize: 10, color: context.textMuted, fontWeight: FontWeight.w600)),
  ]);
}

class _ReviewCard {
  final String word, translation;
  final String? definition, example, exampleTranslation;
  final bool isSRS;
  final int failStreak; // consecutive stage-0 misses; drives the "struggling" hint
  final int stage; // SRS stage (dueOnly) — picks which example sentence to show
  const _ReviewCard({
    this.stage = 0,
    required this.word,
    required this.translation,
    this.definition,
    this.example,
    this.exampleTranslation,
    this.isSRS = false,
    this.failStreak = 0,
  });
}
