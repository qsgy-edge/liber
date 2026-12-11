use liber_text::sort_chinese_labels;

fn sort(labels: &[&str]) -> Vec<String> {
    sort_chinese_labels(
        labels
            .iter()
            .map(|label| label.encode_utf16().collect())
            .collect(),
    )
    .into_iter()
    .map(|label| String::from_utf16(&label).unwrap())
    .collect()
}

#[test]
fn matches_android_synthetic_order_with_utf16_ties() {
    // Frozen Legado a7d37f17 on Android 16 / ICU 76.1. Within the six
    // equal pairs, use UTF-16 rather than Android's stable input order.
    let expected = [
        "_",
        "-",
        "!",
        "！",
        ".",
        "#",
        "★",
        "☆",
        "🀄",
        "😀",
        "0",
        "02",
        "10",
        "2",
        "２",
        "9",
        "备",
        "備",
        "重庆",
        "方",
        "芳",
        "肪",
        "国",
        "國",
        "汉",
        "漢",
        "杭",
        "航",
        "合",
        "后",
        "後",
        "乐",
        "乐器",
        "乐山",
        "樂",
        "书",
        "書",
        "同",
        "桐",
        "铜",
        "銅",
        "小说10",
        "小说2",
        "小说a",
        "小说A",
        "行",
        "行长",
        "行走",
        "银行",
        "长",
        "长大",
        "长度",
        "長",
        "中",
        "中\u{200b}",
        "中\u{fe0f}",
        "重",
        "重量",
        "𠮷",
        "a",
        "A",
        "Ａ",
        "A 2",
        "a b",
        "a\u{a0}b",
        "a-b",
        "A2",
        "a备",
        "A备",
        "A合",
        "aa",
        "AA",
        "ab",
        "a\u{200b}b",
        "b",
        "B",
        "e\u{301}",
        "é",
        "E\u{301}",
        "É",
        "H汉",
        "H漢",
        "z",
        "Z",
    ];
    let mut reversed = expected;
    reversed.reverse();
    assert_eq!(sort(&expected), expected);
    assert_eq!(sort(&reversed), expected);
}

#[test]
fn keeps_distinct_original_code_units_when_primary_collation_is_equal() {
    let first = vec![0xd800];
    let second = vec![0xd801];
    let replacement = vec![0xfffd];
    assert_eq!(
        sort_chinese_labels(vec![replacement.clone(), second.clone(), first.clone()]),
        [first, second, replacement],
    );
}

#[test]
fn keeps_empty_single_and_duplicate_inputs() {
    assert!(sort(&[]).is_empty());
    assert_eq!(sort(&["合"]), ["合"]);
    assert_eq!(sort(&["合", "备", "合", "备"]), ["备", "备", "合", "合"]);
}
