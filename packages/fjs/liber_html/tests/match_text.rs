use liber_html::{JobOutput, JobSpec, analyze};

fn job(id: &str, rule: &str, output: JobOutput) -> JobSpec {
    JobSpec {
        id: id.into(),
        rule: rule.into(),
        parent: None,
        parent_index: None,
        output,
    }
}

fn assert_list(html: &str, rule: &str, expected: &[&str]) {
    let analysis = analyze(html, &[job("read", rule, JobOutput::TextList)]);
    let result = &analysis.jobs[0];
    assert!(result.failure.is_none(), "{rule}: {:?}", result.failure);
    assert_eq!(result.values, expected, "{rule}");
    assert_eq!(result.count, expected.len(), "{rule}");
}

#[test]
fn match_text_extracts_pseudo_elements_by_operation() {
    let html = "<div id=x data-k='same'> <b>B</b>A  &amp;amp;<!--c--> \n <i>I</i> Z</div><script>S</script><style>T</style>";
    for (rule, expected) in [
        ("@CSS:#x:matchText@text", &["A &amp;", "Z"][..]),
        ("@CSS:#x:matchText@ownText", &["A &amp;", "Z"]),
        ("@CSS:#x:matchText@textNodes", &["A &amp;", "Z"]),
        ("@CSS:#x:matchText@data-k", &["same"]),
        ("@CSS:#x:matchText@html", &["\n A &amp;amp;\n\n\n Z"]),
        ("@CSS:#x:matchText@all", &["\n A &amp;amp;\n\n\n Z"]),
        ("@CSS:script:matchText,style:matchText@all", &[""]),
        ("#x@textNodes", &["A  &amp;\nZ"]), // existing non-pseudo behavior
    ] {
        assert_list(html, rule, expected);
    }
    for (mode, expected) in [
        (JobOutput::Text, "A &\nZ"),
        (JobOutput::TextRaw, "A &amp;\nZ"),
    ] {
        let result = analyze(html, &[job("read", "@CSS:#x:matchText@text", mode)]);
        assert_eq!(result.jobs[0].values, [expected]);
        assert_eq!(result.jobs[0].count, 2);
    }
}

#[test]
fn match_text_keeps_blank_matches_distinct_from_html_without_output() {
    assert_list("<div> </div>", "@CSS:div:matchText@all", &[""]);
    assert_list("<div> </div>", "@CSS:div:matchText@html", &[]);
    assert_list("<p>&emsp;</p>", "@CSS:p:matchText@ownText", &["\u{2003}"]);
}

#[test]
fn ordinary_html_keeps_the_legacy_separator_for_filtered_roots() {
    assert_list(
        "<script>x</script><p>A</p>",
        "@CSS:script,p@html",
        &["\n<p>A</p>"],
    );
}

#[test]
fn match_text_keeps_the_entire_relative_selector() {
    let html = "<div><p><i>A</i></p></div>";
    assert_list(html, "@CSS:div:has(> p > :matchText)@text", &[]);
    assert_list(html, "@CSS:div:has(> p > i > :matchText)@text", &["A"]);
    // The legacy relative parser discards the trailing steps without MatchText.
    assert_list(html, "@CSS:div:has(> p > b)@text", &["A"]);
    assert_list(
        html,
        "@CSS:div:has(> p > b), [data-k=':matchText']@text",
        &["A"],
    );
    assert_list(html, "@CSS:div:has(> p > b):not(:matchText)@text", &[]);
}

#[test]
fn match_text_relative_selector_rejects_unknown_pseudos_before_match_text() {
    let html = "<div><p>A</p></div>";
    for rule in [
        "@CSS:div:has(> p > :unknownPseudo), p:matchText@text",
        "@CSS:div:has(> p > :unknownPseudo), p:has(> i > :matchText)@text",
    ] {
        let analysis = analyze(html, &[job("read", rule, JobOutput::TextList)]);
        let error = analysis.jobs[0].failure.as_ref().expect(rule);
        assert!(error.message.contains(":unknownPseudo"), "{error:?}");
    }
    for rule in [
        "@CSS:div:has(> p > :unknownPseudo), [data-k=':matchText']@text",
        "@CSS:div:has(> p > :unknownPseudo), p:contains(:matchText)@text",
    ] {
        assert_list(html, rule, &["A"]);
    }
}

#[test]
fn match_text_obeys_selector_order_and_rule_composition() {
    let simple = "<p>A</p>";
    let tree = "<div><p>A<br>B<i>I</i>C</p><p>D</p></div>";
    let memo = "<div><p>A<i>I</i><b>B</b><i>J</i></p></div>";
    for (html, rule, expected) in [
        (simple, "@CSS:p, :matchText@text", &["A", "A"][..]),
        (
            simple,
            "@CSS:p, :matchText.missing@text&&body p > p@ownText",
            &["A"][..],
        ),
        (
            simple,
            "@CSS:*, :matchText@text",
            &["A", "A", "A", "A", "A"][..],
        ),
        (
            memo,
            "@CSS:p:containsOwn(A) i, div > p:matchText > b@text",
            &["I", "J"][..],
        ),
        (
            memo,
            "@CSS:div > p > :matchText, p > b@text",
            &["A", "B"][..],
        ),
        (tree, "@CSS:div > p:matchText@text", &[][..]),
        (
            tree,
            "@CSS:div > p > :matchText@text",
            &["A", "B", "C", "D"][..],
        ),
        (tree, "@CSS:div p:matchText@text", &["A", "B", "C", "D"][..]),
        (tree, "@CSS:br + p:matchText@text", &["B"][..]),
        (tree, "@CSS:br ~ p:matchText@text", &["B", "C"][..]),
        (
            tree,
            "@CSS:div:has(:matchText)@text&&div > p@ownText",
            &["A B I C D", "D"][..],
        ),
        (simple, "@CSS:p:not(:matchText)@ownText", &[][..]),
        (tree, "div@p:matchText[3,0,2]@text", &["D", "A", "C"][..]),
        (
            tree,
            "div@p:matchText@text&&div > p@ownText",
            &["A", "B", "C", "D"][..],
        ),
        (
            tree,
            "div@p:matchText.missing@text||div > p@ownText",
            &[][..],
        ),
        (
            tree,
            "div > p@ownText||div@p:matchText@text",
            &["A BC", "D"][..],
        ),
        (
            tree,
            "div@p:matchText[2,0]@text%%div@i@text",
            &["C", "I", "A", "I"][..],
        ),
    ] {
        assert_list(html, rule, expected);
    }
}

fn from(id: &str, rule: &str, output: JobOutput, parent: &str, index: Option<i32>) -> JobSpec {
    JobSpec {
        parent: Some(parent.into()),
        parent_index: index,
        ..job(id, rule, output)
    }
}

#[test]
fn overlapping_collection_roots_keep_pseudo_identity_and_final_indices() {
    let analysis = analyze(
        "<div><p data-k='K'>A<br>B</p></div>",
        &[
            job("overlap", "div&&div > p", JobOutput::Elements),
            from(
                "pseudo",
                "p:matchText",
                JobOutput::CollectionCssSelect,
                "overlap",
                None,
            ),
            from(
                "again",
                ":matchText",
                JobOutput::CollectionCssSelect,
                "pseudo",
                None,
            ),
            from("second", "@ownText", JobOutput::Text, "again", Some(1)),
            from("attr", "data-k", JobOutput::RawAttribute, "pseudo", Some(0)),
        ],
    );
    for row in &analysis.jobs {
        assert!(row.failure.is_none(), "{}: {:?}", row.id, row.failure);
    }
    assert_eq!(analysis.jobs[1].count, 2);
    assert_eq!(analysis.jobs[2].count, 2);
    assert_eq!(analysis.jobs[3].values, ["B"]);
    assert_eq!(analysis.jobs[4].values, ["K"]);
}

#[test]
fn retained_document_is_an_element_context_in_following_jobs() {
    let analysis = analyze(
        "<p>A</p>",
        &[
            job("all", "@CSS:*, :matchText", JobOutput::Elements),
            from(
                "collection",
                "*",
                JobOutput::CollectionCssSelect,
                "all",
                Some(0),
            ),
            from("rule", "@CSS:*", JobOutput::Elements, "all", Some(0)),
            from("again", "@CSS:*@text", JobOutput::TextList, "all", Some(0)),
            job("implicit", "@CSS:*@text", JobOutput::TextList),
        ],
    );
    for row in &analysis.jobs {
        assert!(row.failure.is_none(), "{}: {:?}", row.id, row.failure);
    }
    assert_eq!(analysis.jobs[0].count, 6);
    assert_eq!(analysis.jobs[1].count, 6);
    assert_eq!(analysis.jobs[2].count, 6);
    assert_eq!(analysis.jobs[3].values, ["A", "A", "A", "A", "A"]);
    assert_eq!(analysis.jobs[4].values, ["A", "A", "A", "A"]);
}

#[test]
fn root_xpath_and_its_earlier_selections_ignore_css_rewrites() {
    let analysis = analyze(
        "<p>A</p>",
        &[
            job("old-xpath", "//p", JobOutput::Elements),
            job("rewrite-css", "@CSS:p:matchText@text", JobOutput::Text),
            from(
                "old-xpath-text",
                "@ownText",
                JobOutput::Text,
                "old-xpath",
                Some(0),
            ),
            job("new-xpath", "@xPaTh://p", JobOutput::Elements),
            from(
                "new-xpath-text",
                "@ownText",
                JobOutput::Text,
                "new-xpath",
                Some(0),
            ),
            job("xpath-count", "@XPath:count(//p)", JobOutput::TextList),
            job("css-text", "@CSS:p@text", JobOutput::TextList),
        ],
    );
    for row in &analysis.jobs {
        assert!(row.failure.is_none(), "{}: {:?}", row.id, row.failure);
    }
    assert_eq!(analysis.jobs[1].values, ["A"]);
    assert_eq!(analysis.jobs[2].values, ["A"]);
    assert_eq!(analysis.jobs[3].count, 1);
    assert_eq!(analysis.jobs[4].values, ["A"]);
    assert_eq!(analysis.jobs[5].values, ["1"]);
    assert_eq!(analysis.jobs[6].values, ["A", "A"]);
}

#[test]
fn xpath_positions_use_live_preorder_after_css_rewrites() {
    let html = "<div id=o>A<div id=i>B</div></div>";
    let analysis = analyze(
        html,
        &[
            job("outer", "//div[@id='o']", JobOutput::Elements),
            from(
                "rewrite",
                ":matchText",
                JobOutput::CollectionCssSelect,
                "outer",
                Some(0),
            ),
            from(
                "first",
                "@XPath:./div[1]/@id",
                JobOutput::Text,
                "outer",
                Some(0),
            ),
            from(
                "last",
                "@XPath:./div[last()]/@id",
                JobOutput::Text,
                "outer",
                Some(0),
            ),
            from(
                "reverse",
                "@XPath:./div[-2]/@id",
                JobOutput::TextList,
                "outer",
                Some(0),
            ),
            from(
                "recursive",
                "@XPath://div[last()]/@id",
                JobOutput::TextList,
                "outer",
                Some(0),
            ),
            job("untouched-css", "@CSS:div > div@id", JobOutput::TextList),
        ],
    );
    for row in &analysis.jobs {
        assert!(row.failure.is_none(), "{}: {:?}", row.id, row.failure);
    }
    assert_eq!(analysis.jobs[1].count, 2);
    assert_eq!(analysis.jobs[2].values, ["o"]);
    assert_eq!(analysis.jobs[3].values, ["i"]);
    assert_eq!(analysis.jobs[4].values, ["o"]);
    assert!(analysis.jobs[5].values.is_empty());
    assert_eq!(analysis.jobs[6].values, ["i"]);
}

#[test]
fn css_rewrites_from_xpath_elements_stay_on_the_xpath_tree() {
    let analysis = analyze(
        "<p>A</p>",
        &[
            job("old-css", "p", JobOutput::Elements),
            job("xpath", "//p", JobOutput::Elements),
            from(
                "mutate-xpath",
                "p:matchText",
                JobOutput::CollectionCssSelect,
                "xpath",
                Some(0),
            ),
            from(
                "pseudo",
                "@XPath:./text()",
                JobOutput::TextRaw,
                "mutate-xpath",
                Some(0),
            ),
            job("xpath-count", "@XPath:count(//p)", JobOutput::Text),
            from(
                "old-css-text",
                "@ownText",
                JobOutput::Text,
                "old-css",
                Some(0),
            ),
            job("root-css-text", "@CSS:p@ownText", JobOutput::TextList),
            job("mutate-css", "@CSS:p:matchText@text", JobOutput::TextRaw),
            job("repeat-xpath-count", "@XPath:count(//p)", JobOutput::Text),
        ],
    );
    for row in &analysis.jobs {
        assert!(row.failure.is_none(), "{}: {:?}", row.id, row.failure);
    }
    assert_eq!(analysis.jobs[2].count, 1);
    assert_eq!(analysis.jobs[3].values, ["A"]);
    assert_eq!(analysis.jobs[4].values, ["2"]);
    assert_eq!(analysis.jobs[5].values, ["A"]);
    assert_eq!(analysis.jobs[6].values, ["A"]);
    assert_eq!(analysis.jobs[7].values, ["A"]);
    assert_eq!(analysis.jobs[8].values, ["2"]);
}
