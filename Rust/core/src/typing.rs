//! Typing Practice: the rules of one typing run, with no clock. A "word" in WPM is five characters.

use unicode_segmentation::UnicodeSegmentation;

#[derive(Clone, Debug, Default, PartialEq, uniffi::Record)]
pub struct TypingTest {
    pub words: Vec<String>,
    /// What was typed for each finished word; its count is the index of the current word.
    pub typed: Vec<String>,
    pub current: String,
    pub keystrokes: u32,
    pub mistakes: u32,
}

/// From one word to just before another.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct TypingLine {
    pub start: u32,
    pub end: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct TypingScore {
    pub wpm: u32,
    /// Every key counted, right or wrong.
    pub raw: u32,
    /// Share of keys that were right the first time; fixing a mistake doesn't undo it.
    pub accuracy: u32,
}

fn length(text: &str) -> usize {
    text.graphemes(true).count()
}

/// Adds one character. A space finishes the current word.
#[uniffi::export]
pub fn typing_key(mut test: TypingTest, key: String) -> TypingTest {
    let Some(word) = test.words.get(test.typed.len()) else { return test };
    if key == " " {
        if !test.current.is_empty() {
            test.keystrokes += 1;
            test.mistakes += u32::from(test.current != *word);
            test.typed.push(std::mem::take(&mut test.current));
        }
        return test;
    }
    let position = length(&test.current);
    if position >= length(word) + 8 {
        return test; // don't run off the line
    }
    test.keystrokes += 1;
    test.mistakes += u32::from(word.graphemes(true).nth(position) != Some(&key));
    test.current.push_str(&key);
    test
}

/// Removes one character. At the start of a word it goes back only to a word that was wrong.
#[uniffi::export]
pub fn typing_backspace(mut test: TypingTest) -> TypingTest {
    if let Some((i, _)) = test.current.grapheme_indices(true).next_back() {
        test.current.truncate(i);
    } else if test.typed.last().is_some_and(|last| *last != test.words[test.typed.len() - 1]) {
        test.current = test.typed.pop().unwrap_or_default();
    }
    test
}

/// Clears the current word, first going back to a wrong one if the current word is empty.
#[uniffi::export]
pub fn typing_delete_word(test: TypingTest) -> TypingTest {
    let test = if test.current.is_empty() { typing_backspace(test) } else { test };
    TypingTest { current: String::new(), ..test }
}

/// Characters that count: finished words typed exactly (with their space), and the right start of
/// the current word.
#[uniffi::export]
pub fn typing_correct(test: &TypingTest) -> u32 {
    let done = test.typed.iter().zip(&test.words).filter(|(t, w)| t == w).map(|(t, _)| length(t) + 1).sum::<usize>();
    let now = test.words.get(test.typed.len()).is_some_and(|w| w.starts_with(&test.current));
    (done + if now { length(&test.current) } else { 0 }) as u32
}

#[uniffi::export]
pub fn typing_score(test: &TypingTest, seconds: f64) -> TypingScore {
    let speed = |characters: u32| if seconds > 0.0 { (f64::from(characters) / 5.0 / (seconds / 60.0)).round() as u32 } else { 0 };
    let right = f64::from(test.keystrokes.saturating_sub(test.mistakes)) / f64::from(test.keystrokes.max(1));
    TypingScore {
        wpm: speed(typing_correct(test)),
        raw: speed(test.keystrokes),
        accuracy: if test.keystrokes > 0 { (right * 100.0).round() as u32 } else { 100 },
    }
}

/// Splits the words into lines of at most `width` characters.
#[uniffi::export]
pub fn typing_lines(words: Vec<String>, width: u32) -> Vec<TypingLine> {
    let (mut lines, mut start, mut used) = (vec![], 0, 0);
    for (i, word) in words.iter().enumerate() {
        let n = length(word);
        let needed = if used == 0 { n } else { used + 1 + n };
        if needed > width as usize && i > start {
            lines.push(TypingLine { start: start as u32, end: i as u32 });
            (start, used) = (i, n);
        } else {
            used = needed;
        }
    }
    if start < words.len() {
        lines.push(TypingLine { start: start as u32, end: words.len() as u32 });
    }
    lines
}

/// Random common English words, never the same one twice in a row.
#[uniffi::export]
pub fn typing_words(count: u32) -> Vec<String> {
    let common: Vec<&str> = COMMON.split_whitespace().collect();
    let mut words: Vec<&str> = Vec::with_capacity(count as usize);
    while words.len() < count as usize {
        let next = common[getrandom::u32().unwrap_or(words.len() as u32 * 7) as usize % common.len()];
        if words.last() != Some(&next) {
            words.push(next);
        }
    }
    words.into_iter().map(String::from).collect()
}

const COMMON: &str = "
the be of and a to in he have it that for they with as not on she at by this we you do but from or
which one would all will there say who make when can more if no man out other so what time up go
about than into could state only new year some take come these know see use get like then first
any work now may such give over think most even find day also after way many must look before
great back through long where much should well people down own just because good each those feel
seem how high too place little world very still nation hand old life tell write become here show
house both between need mean call develop under last right move thing general school never same
another begin while number part turn real leave might want point form off child few small since
against ask late home interest large person end open public follow during present without again
hold govern around possible head consider word program problem however lead system set order eye
plan run keep face fact group play stand increase early course change help line
";

#[cfg(test)]
mod tests {
    use super::*;

    fn typing(text: &str, words: &[&str]) -> TypingTest {
        let test = TypingTest { words: words.iter().map(|w| w.to_string()).collect(), ..Default::default() };
        text.chars().fold(test, |t, c| typing_key(t, c.into()))
    }

    #[test]
    fn counts_and_corrects() {
        let t = typing("the cat ", &["the", "cat", "sat"]);
        assert_eq!((t.typed.len(), typing_correct(&t)), (2, 8));
        assert_eq!(typing_score(&t, 60.0), TypingScore { wpm: 2, raw: 2, accuracy: 100 });
        let t = typing_key(typing_backspace(typing("tha", &["the", "cat"])), "e".into());
        assert_eq!((t.current.as_str(), t.mistakes, typing_score(&t, 0.0).accuracy), ("the", 1, 75));
        assert_eq!(typing_correct(&typing("thx ", &["the", "cat"])), 0);
        assert_eq!(typing(" ", &["the"]).keystrokes, 0);
        assert_eq!(typing("the cat x", &["the", "cat"]).keystrokes, 8); // finished
        assert_eq!(typing(&"x".repeat(99), &["the"]).current.len(), 11);
    }

    #[test]
    fn going_back() {
        assert_eq!(typing_backspace(typing("the ", &["the", "cat"])).typed.len(), 1);
        let t = typing_backspace(typing("teh ", &["the", "cat"]));
        assert_eq!((t.typed.len(), t.current.as_str()), (0, "teh"));
        let t = typing_delete_word(typing("the ca", &["the", "cat"]));
        assert_eq!((t.typed.len(), t.current.as_str()), (1, ""));
        let t = typing_delete_word(typing("teh ", &["the", "cat"]));
        assert_eq!((t.typed.len(), t.current.as_str()), (0, ""));
        assert_eq!(typing_backspace(typing("", &["the"])), typing("", &["the"]));
    }

    #[test]
    fn words_and_lines() {
        let words = ["aaaa", "bbbb", "cccc", "dd"].map(String::from).to_vec();
        assert_eq!(typing_lines(words, 9), [TypingLine { start: 0, end: 2 }, TypingLine { start: 2, end: 4 }]);
        assert_eq!(typing_lines(vec!["toolong".into()], 4).len(), 1);
        let words = typing_words(300);
        assert!(words.len() == 300 && words.windows(2).all(|w| w[0] != w[1]));
    }
}
