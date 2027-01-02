//! The search boxes inside Kitbag's own lists: case and accents don't matter.

use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};

/// Lower case without accents, so "cafe" finds "Café".
pub fn fold(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    text.nfd().filter(|c| !is_combining_mark(*c)).flat_map(char::to_lowercase).collect()
}

/// The positions of the items with a field that contains the query. Everything matches an empty one.
/// `any_order`: each word may appear anywhere in the item, instead of the query as one piece.
#[uniffi::export]
pub fn filter_items(items: Vec<Vec<String>>, query: String, any_order: bool) -> Vec<u32> {
    let q = fold(query.trim());
    let words: Vec<&str> = if any_order { q.split_whitespace().collect() } else { vec![&q] };
    items
        .iter()
        .enumerate()
        .filter(|(_, fields)| {
            let fields: Vec<String> = fields.iter().map(|f| fold(f)).collect();
            words.iter().all(|w| fields.iter().any(|f| f.contains(w)))
        })
        .map(|(i, _)| i as u32)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn find(q: &str, any: bool) -> Vec<u32> {
        let items = vec![
            vec!["Café menu".into(), "GitHub".into()],
            vec!["hello big world".into()],
            vec!["日本語".into()],
        ];
        filter_items(items, q.into(), any)
    }

    #[test]
    fn ignores_case_and_accents() {
        assert_eq!(find("cafe", false), [0]);
        assert_eq!(find(" CAFÉ ", false), [0]);
        assert_eq!(find("github", false), [0]);
        assert_eq!(find("本", false), [2]);
        assert_eq!(find("", false), [0, 1, 2]);
    }

    #[test]
    fn words_in_any_order_only_when_asked() {
        assert_eq!(find("world hello", true), [1]);
        assert!(find("world hello", false).is_empty());
        assert_eq!(find("github cafe", true), [0]);
    }
}
