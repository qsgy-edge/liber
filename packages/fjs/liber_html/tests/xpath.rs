use liber_html::{JobOutput, JobSpec, analyze};

#[test]
fn empty_xpath_body_is_not_a_legacy_data_read() {
    let analysis = analyze(
        "<script>secret</script>",
        &[
            job("scalar", "@XPath:", JobOutput::Text),
            job("list", "@XPath: ", JobOutput::TextList),
            job("elements", "@XPath: ", JobOutput::Elements),
        ],
    );
    for outcome in analysis.jobs {
        assert!(outcome.values.is_empty());
        assert_eq!(outcome.failure.unwrap().kind, "parse");
    }
}

#[test]
fn xpath_replacement_without_an_expression_uses_current_content() {
    let mut nested = job("nested", "@XPath:##x##Y", JobOutput::TextList);
    nested.parent = Some("element".into());
    nested.parent_index = Some(0);
    let analysis = analyze(
        "<P>x\n&amp;amp;</P>",
        &[
            job("scalar", "@XPath:##x##Y", JobOutput::TextRaw),
            job("list", "@XPath:##x##Y", JobOutput::TextList),
            job("element", "//p", JobOutput::Elements),
            nested,
            job("empty-pattern", "//p/text()####Y", JobOutput::TextList),
            job("empty-pattern-scalar", "//p/text()####Y", JobOutput::Text),
            job("list-empty-pattern", "@XPath:####Y", JobOutput::TextList),
            job("elements-replacement", "@XPath:##x##Y", JobOutput::Elements),
            job("scalar-empty-pattern", "@XPath:####Y", JobOutput::Text),
        ],
    );
    assert_eq!(analysis.jobs[0].values, ["<P>Y\n&amp;amp;</P>"]);
    assert_eq!(analysis.jobs[1].values, ["<P>Y", "&amp;amp;</P>"]);
    assert_eq!(analysis.jobs[3].values, ["<p>Y &amp;amp;</p>"]);
    assert_eq!(analysis.jobs[4].values, ["x &amp;"]);
    assert_eq!(analysis.jobs[5].values, ["x &"]);
    assert_eq!(analysis.jobs[6].values, ["<P>x", "&amp;amp;</P>"]);
    assert_eq!(analysis.jobs[7].failure.as_ref().unwrap().kind, "parse");
    assert_eq!(analysis.jobs[8].failure.as_ref().unwrap().kind, "parse");
}

#[test]
fn xpath_trims_scalar_values_and_function_arguments_but_not_attribute_lists() {
    let analysis = analyze(
        "<a id='a' href=' /x '></a><a id='b' href='@XPath:'></a><p>&emsp;X&emsp;</p>",
        &[
            job("scalar", "//a[@id='a']/@href", JobOutput::TextList),
            job("list", "//a/@href", JobOutput::TextList),
            job(
                "starts",
                "//a[starts-with(@href,' / ')]/@id",
                JobOutput::TextList,
            ),
            job(
                "contains",
                "//a[contains(@href,' /x  ')]/@id",
                JobOutput::TextList,
            ),
            job("equal", "//a[@href=' /x ']/@id", JobOutput::TextList),
            job("not-equal", "//a[@href!='/x']/@id", JobOutput::TextList),
            job(
                "quoted-mode",
                "//a[@href='@XPath:']/@id",
                JobOutput::TextList,
            ),
            job("text", "//p/text()", JobOutput::TextList),
            job("all", "//p/allText()", JobOutput::TextList),
        ],
    );
    let expected: &[&[&str]] = &[
        &["/x"],
        &[" /x ", "@XPath:"],
        &["a"],
        &["a"],
        &["a"],
        &["a", "b"],
        &["b"],
        &["\u{2003}X\u{2003}"],
        &["\u{2003}X\u{2003}"],
    ];
    for (outcome, expected) in analysis.jobs.iter().zip(expected) {
        assert!(outcome.failure.is_none(), "{outcome:?}");
        assert_eq!(outcome.values, *expected, "{outcome:?}");
    }
}

#[test]
fn xpath_tokens_preserve_reference_positions_and_classify_errors() {
    let analysis = analyze(
        "<p>A<i>B</i>C</p><div id=a><div id=b></div></div><div id=c></div>",
        &[
            job("spacing", "//p/text( )[2][ - 1 ]", JobOutput::TextList),
            job("fixed-text-index", "//p/text()[2][1]", JobOutput::TextList),
            job("nested-negative", "//div[-1]/@id", JobOutput::TextList),
            job("nested-last", "//div[last ()]/@id", JobOutput::TextList),
            job("nested-penultimate", "//div[- 2]/@id", JobOutput::TextList),
            job("count", "@XPath:count (//div)", JobOutput::TextList),
            job("parse", "//p[+1]", JobOutput::TextList),
            job(
                "unsupported",
                "@XPath:count(//div)+count(//p)",
                JobOutput::TextList,
            ),
            job("split-inequality", "//p[@id! = 'x']", JobOutput::TextList),
        ],
    );
    let expected: &[&[&str]] = &[&["C"], &[], &[], &[], &["b", "c"], &["3"]];
    for (outcome, expected) in analysis.jobs.iter().zip(expected) {
        assert!(outcome.failure.is_none(), "{outcome:?}");
        assert_eq!(outcome.values, *expected, "{outcome:?}");
    }
    assert_eq!(analysis.jobs[6].failure.as_ref().unwrap().kind, "parse");
    assert_eq!(
        analysis.jobs[7].failure.as_ref().unwrap().kind,
        "unsupported"
    );
    assert_eq!(analysis.jobs[8].failure.as_ref().unwrap().kind, "parse");
}

#[test]
fn xpath_recursive_html_and_all_text_terminals_use_only_the_current_selection() {
    let analysis = analyze(
        "<li>A<b>B</b>C</li>",
        &[
            job("inner", "//li//html()", JobOutput::TextList),
            job("outer", "//li//outerHtml()", JobOutput::TextList),
            job("all", "//li//allText()", JobOutput::TextList),
        ],
    );
    assert_eq!(analysis.jobs[0].values, ["A<b>B</b>C"]);
    assert_eq!(analysis.jobs[1].values, ["<li>A<b>B</b>C</li>"]);
    assert_eq!(analysis.jobs[2].values, ["ABC"]);
}

#[test]
fn xpath_limits_input_scans_even_when_the_output_is_small() {
    let html = format!(
        "<p class='{0}' data-value='{0}'>{1}X</p>",
        "a".repeat(1_000_000),
        " ".repeat(1_000_000)
    );
    let analysis = analyze(
        &html,
        &[
            job(
                "compare",
                "//p[contains(@data-value,'z')]/text()",
                JobOutput::TextList,
            ),
            job("text", "//p/text()", JobOutput::TextList),
            job("all", "//p/allText()", JobOutput::TextList),
            job("dotted", "//p.missing", JobOutput::TextList),
            job("count", "@XPath:count(//p)", JobOutput::TextList),
        ],
    );
    for outcome in &analysis.jobs[..4] {
        assert_eq!(
            outcome.failure.as_ref().map(|f| f.kind.as_str()),
            Some("runtime"),
            "{outcome:?}"
        );
        assert!(outcome.values.is_empty());
    }
    assert_eq!(analysis.jobs[4].values, ["1"]);
}

#[test]
fn xpath_budget_counts_repeated_attribute_lookups_even_when_class_is_missing() {
    let attrs = (0..1_100).map(|i| format!(" a{i}=''")).collect::<String>();
    let html = format!("<p{attrs}>X</p>");
    let rule = ["//p.missing"; 950].join("||");
    let analysis = analyze(&html, &[job("class-lookups", &rule, JobOutput::TextList)]);
    let outcome = &analysis.jobs[0];
    assert_eq!(
        outcome.failure.as_ref().map(|f| f.kind.as_str()),
        Some("runtime"),
        "{outcome:?}"
    );
}

#[test]
fn xpath_html_indent_caps_padding_at_thirty_spaces() {
    let html = format!("{}x{}", "<div>".repeat(35), "</div>".repeat(35));
    let analysis = analyze(
        &html,
        &[job(
            "outer",
            "@XPath:/body/div/outerHtml()",
            JobOutput::TextList,
        )],
    );
    let serialized = &analysis.jobs[0].values[0];
    assert!(
        serialized
            .lines()
            .any(|line| line.starts_with(&" ".repeat(30)))
    );
    assert!(
        !serialized
            .lines()
            .any(|line| line.starts_with(&" ".repeat(31)))
    );
}

const PAGE: &str = "<ul><li id='a'> A <b>B</b> C </li><li id='b'>D</li><i>other</i>\
<li id='c'></li></ul><section><li id='d'>E</li></section><script>a > b</script>";

fn job(id: &str, rule: &str, output: JobOutput) -> JobSpec {
    JobSpec {
        id: id.into(),
        rule: rule.into(),
        output,
        parent: None,
        parent_index: None,
    }
}

#[test]
fn xpath_modes_extract_attributes_using_jsoupxpath_roots() {
    let analysis = analyze(
        PAGE,
        &[
            job("explicit", "@xPaTh://li/@id", JobOutput::Text),
            job("bare", "/body/ul/li/@id", JobOutput::Text),
        ],
    );
    for outcome in &analysis.jobs {
        assert!(outcome.failure.is_none(), "{outcome:?}");
    }
    assert_eq!(analysis.jobs[0].values, ["a\nb\nc\nd"]);
    assert_eq!(analysis.jobs[1].values, ["a\nb\nc"]);
}

#[test]
fn xpath_extracts_direct_recursive_and_all_text() {
    let analysis = analyze(
        PAGE,
        &[
            job("direct", "//li/text()", JobOutput::TextList),
            job("recursive", "//li//text()", JobOutput::TextList),
            job("all", "//li/allText()", JobOutput::TextList),
            job("data", "//script/text()", JobOutput::Text),
        ],
    );
    for outcome in &analysis.jobs {
        assert!(outcome.failure.is_none(), "{outcome:?}");
    }
    assert_eq!(analysis.jobs[0].values, ["A", "C", "D", "E"]);
    assert_eq!(analysis.jobs[1].values, ["A", "B", "C", "D", "E"]);
    assert_eq!(analysis.jobs[2].values, ["A B C", "D", "", "E"]);
    assert_eq!(analysis.jobs[3].values, ["a > b"]);
}

#[test]
fn xpath_preserves_node_order_identity_and_nested_roots() {
    let mut child = job("nested", "@XPath:./b/text()", JobOutput::Text);
    child.parent = Some("nodes".into());
    child.parent_index = Some(1);
    let analysis = analyze(
        PAGE,
        &[
            job(
                "nodes",
                "//li[@id='c']|//li[@id='a']|//li[@id='a']",
                JobOutput::Elements,
            ),
            child,
            job("last", "//li[-1]/@id", JobOutput::TextList),
            job("filtered", "//li[@id='c'][1]/@id", JobOutput::TextList),
        ],
    );
    for outcome in &analysis.jobs {
        assert!(outcome.failure.is_none(), "{outcome:?}");
    }
    assert_eq!(analysis.jobs[0].count, 3);
    assert_eq!(analysis.jobs[1].values, ["B"]);
    assert_eq!(analysis.jobs[2].values, ["c", "d"]);
    assert_eq!(analysis.jobs[3].values, ["c"]);
}

#[test]
fn xpath_recursive_names_follow_jsoup_css_while_child_names_are_literal() {
    let analysis = analyze(
        "<div><a class='cover' id='matched'></a><a.cover id='custom-tag'></a></div>",
        &[
            job("recursive", "//a.cover/@id", JobOutput::TextList),
            job("child", "/body/div/a.cover/@id", JobOutput::TextList),
            job("self", "//a//./@id", JobOutput::TextList),
        ],
    );
    assert_eq!(analysis.jobs[0].values, ["matched"]);
    assert_eq!(analysis.jobs[1].values, ["custom-tag"]);
    assert_eq!(analysis.jobs[2].values, ["matched"]);
}

#[test]
fn xpath_scalar_and_list_apply_the_frozen_merge_and_replacement_rules() {
    let analysis = analyze(
        PAGE,
        &[
            job(
                "scalar-fallback",
                "//li[@id='a']/@missing||//li[@id='b']/@id",
                JobOutput::Text,
            ),
            job(
                "list-fallback",
                "//li[@id='a']/@missing||//li[@id='b']/@id",
                JobOutput::TextList,
            ),
            job(
                "interleave",
                "//missing/@id%%//section/li/@id%%//ul/li/@id",
                JobOutput::TextList,
            ),
            job(
                "no-match",
                "//missing/text()##^$##fallback",
                JobOutput::Text,
            ),
            job("list-replace", "//li[1]/@id##^##+", JobOutput::TextList),
            job("scalar-replace", "//li[1]/@id##^##+", JobOutput::Text),
            job(
                "scalar-percent",
                "//li[1]/@id%%//li[2]/@id",
                JobOutput::Text,
            ),
        ],
    );
    assert_eq!(analysis.jobs[0].values, ["b"]);
    assert_eq!(analysis.jobs[1].values, [""]);
    assert_eq!(analysis.jobs[2].values, ["d", "a"]);
    assert_eq!(analysis.jobs[3].values, ["fallback"]);
    assert_eq!(analysis.jobs[4].values, ["+a", "+d"]);
    assert_eq!(analysis.jobs[5].values, ["+a\nd"]);
    assert_eq!(
        analysis.jobs[6].failure.as_ref().unwrap().kind,
        "unsupported"
    );
}

#[test]
fn xpath_checks_predicates_and_scalar_node_conversions() {
    let analysis = analyze(
        PAGE,
        &[
            job(
                "match",
                "//*[@id][contains(@id, 'a')]/@id",
                JobOutput::TextList,
            ),
            job(
                "negative",
                "//li[@id!='a'][last()]/@id",
                JobOutput::TextList,
            ),
            job(
                "slash",
                "//li[starts-with(@id, 'b/')]/@id",
                JobOutput::TextList,
            ),
            job("all-attrs", "//@id", JobOutput::TextList),
            job("count", "@XPath:count(//li)", JobOutput::Text),
            job("inner", "//li[@id='a']/html()", JobOutput::Text),
            job("outer", "//li[@id='a']/outerHtml()", JobOutput::Text),
            job("parse", "//li[@id='unclosed]", JobOutput::Text),
            job("invalid-context", "//li/@id", JobOutput::Elements),
        ],
    );
    for outcome in &analysis.jobs[..7] {
        assert!(outcome.failure.is_none(), "{outcome:?}");
    }
    assert_eq!(analysis.jobs[0].values, ["a"]);
    assert_eq!(analysis.jobs[1].values, ["c", "d"]);
    assert!(analysis.jobs[2].values.is_empty());
    assert_eq!(analysis.jobs[3].values, ["a", "b", "c", "d"]);
    assert_eq!(analysis.jobs[4].values, ["4"]);
    assert_eq!(analysis.jobs[5].values, ["A <b>B</b> C"]);
    assert_eq!(analysis.jobs[6].values, ["<li id=\"a\">A <b>B</b> C</li>"]);
    assert_eq!(analysis.jobs[7].failure.as_ref().unwrap().kind, "parse");
    assert_eq!(
        analysis.jobs[8].failure.as_ref().unwrap().kind,
        "unsupported"
    );
}

#[test]
fn xpath_operations_compose_like_the_frozen_reader() {
    let html = "<p id='P' data-flag='&nbsp;'>one<b>two</b>three</p><i id='I'></i><script> a  > b </script>";
    let analysis = analyze(
        html,
        &[
            job(
                "merges",
                "//missing/@id&&//p/@id||//i/@id",
                JobOutput::TextList,
            ),
            job("elements", "//missing&&//p||//i", JobOutput::Elements),
            job("text-index", "//p/text()[2]", JobOutput::TextList),
            job("count", "@XPath:count(//p|//script)", JobOutput::Text),
            job("script", "//script/allText()", JobOutput::TextList),
            job("space", "//*[@data-flag]/@id", JobOutput::TextList),
        ],
    );
    for outcome in &analysis.jobs {
        assert!(outcome.failure.is_none(), "{outcome:?}");
    }
    assert_eq!(analysis.jobs[0].values, ["P"]);
    assert_eq!(analysis.jobs[1].count, 1);
    assert_eq!(analysis.jobs[2].values, ["three"]);
    assert_eq!(analysis.jobs[3].values, ["2"]);
    assert_eq!(analysis.jobs[4].values, [" a  > b "]);
    assert_eq!(analysis.jobs[5].values, ["P"]);
}

#[test]
fn xpath_does_not_return_partial_results_for_amplified_output() {
    let html = format!("<p data-value='{}'>ok</p>", "x".repeat(1_048_576));
    let attributes = ["//p/@data-value"; 9].join("&&");
    let elements = ["//p"; 9].join("|");
    let analysis = analyze(
        &html,
        &[
            job("too-many-attributes", &attributes, JobOutput::TextList),
            job("too-much-html", &elements, JobOutput::Text),
            job("independent", "//p/text()", JobOutput::Text),
        ],
    );
    for outcome in &analysis.jobs[..2] {
        assert_eq!(outcome.failure.as_ref().unwrap().kind, "runtime");
        assert!(outcome.values.is_empty());
    }
    assert_eq!(analysis.jobs[2].values, ["ok"]);
}
