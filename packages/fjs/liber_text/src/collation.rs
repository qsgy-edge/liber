use std::sync::LazyLock;

use icu_collator::{Collator, CollatorBorrowed, options::CollatorOptions};
use icu_locale_core::locale;

static PINYIN: LazyLock<CollatorBorrowed<'static>> = LazyLock::new(|| {
    Collator::try_new(locale!("zh-u-co-pinyin").into(), CollatorOptions::default())
        .expect("compiled ICU4X data must provide Chinese Pinyin collation")
});

/// Sorts all labels by Chinese Pinyin collation, then by original UTF-16 code
/// units for collation-equal strings. Keeps the original code units intact
/// even when the input contains an unpaired surrogate.
pub fn sort_chinese_labels(mut labels: Vec<Vec<u16>>) -> Vec<Vec<u16>> {
    if labels.len() > 1 {
        let collator = &*PINYIN;
        labels.sort_unstable_by(|a, b| collator.compare_utf16(a, b).then_with(|| a.cmp(b)));
    }
    labels
}
