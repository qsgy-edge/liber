use liber_html::{JobOutput, JobSpec, analyze};

#[test]
fn empty_xpath_body_is_not_a_legacy_data_read() {
    let analysis = analyze(
        "<script>secret</script>",
        &[
            job("scalar", "@XPath:", JobOutput::Text),
            job("list", "@XPath: ##x##y", JobOutput::TextList),
            job("elements", "@XPath: ", JobOutput::Elements),
        ],
    );
    for outcome in analysis.jobs {
        assert!(outcome.values.is_empty());
        assert_eq!(outcome.failure.unwrap().kind, "parse");
    }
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
