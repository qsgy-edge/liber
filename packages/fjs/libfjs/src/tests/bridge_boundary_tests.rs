//! Bridge conversion and QuickJS error classification.

use crate::api::error::{JsError, JsResult};
use crate::api::runtime::{JsContext, JsRuntime};
use crate::api::value::JsValue;
use rquickjs::{Context, Ctx, FromJs, IntoJs, Runtime};
use std::collections::HashMap;

fn test_with(f: impl FnOnce(Ctx)) {
    let runtime = Runtime::new().unwrap();
    let context = Context::full(&runtime).unwrap();
    context.with(f);
}

#[test]
fn test_js_roundtrip_integer_rejects_unsafe_range() {
    test_with(|ctx| {
        let err = JsValue::Integer(9_007_199_254_740_992)
            .into_js(&ctx)
            .unwrap_err();
        assert!(err.to_string().contains("safe integer range"));
    });
}

#[test]
fn jsvalue_object_roundtrip_preserves_proto_key_as_data() {
    test_with(|ctx| {
        let prototype_value = JsValue::Object(HashMap::from([(
            "polluted".to_string(),
            JsValue::Boolean(true),
        )]));
        let original = JsValue::Object(HashMap::from([
            ("__proto__".to_string(), prototype_value),
            ("value".to_string(), JsValue::Integer(42)),
        ]));

        let js_value = original.clone().into_js(&ctx).unwrap();
        let recovered = JsValue::from_js(&ctx, js_value).unwrap();

        assert_eq!(recovered, original);
    });
}

#[test]
fn test_from_js_bigint_preserves_large_value() {
    test_with(|ctx| {
        let val: rquickjs::Value = ctx
            .eval("BigInt('123456789012345678901234567890')")
            .unwrap();
        let js_val = JsValue::from_js(&ctx, val).unwrap();
        assert!(matches!(
            js_val,
            JsValue::Bigint(s) if s == "123456789012345678901234567890"
        ));
    });
}

#[test]
fn test_from_js_date_uses_intrinsic_date_semantics() {
    test_with(|ctx| {
        let val: rquickjs::Value = ctx
            .eval(
                r#"
                const date = new Date(1609459200000);
                date.getTime = () => 1;
                date
            "#,
            )
            .unwrap();
        let js_val = JsValue::from_js(&ctx, val).unwrap();
        assert!(matches!(js_val, JsValue::Date(1609459200000)));
    });
}

#[test]
fn test_from_js_date_like_object_is_not_treated_as_date() {
    test_with(|ctx| {
        let val: rquickjs::Value = ctx
            .eval(
                r#"
                ({
                    constructor: { name: 'Date' },
                    getTime() { return 1609459200000; },
                    kind: 'spoofed'
                })
            "#,
            )
            .unwrap();
        let js_val = JsValue::from_js(&ctx, val).unwrap();
        assert!(matches!(
            js_val,
            JsValue::Object(obj) if matches!(obj.get("kind"), Some(JsValue::String(kind)) if kind == "spoofed")
        ));
    });
}

#[test]
fn test_from_js_invalid_date_returns_error() {
    test_with(|ctx| {
        let val: rquickjs::Value = ctx.eval("new Date('invalid')").unwrap();
        let err = JsValue::from_js(&ctx, val).unwrap_err();
        assert!(err.to_string().contains("Invalid Date"));
    });
}

#[test]
fn test_from_js_empty_array_buffer() {
    test_with(|ctx| {
        let val: rquickjs::Value = ctx.eval("new ArrayBuffer(0)").unwrap();
        let js_val = JsValue::from_js(&ctx, val).unwrap();
        assert!(matches!(js_val, JsValue::Bytes(ref bytes) if bytes.is_empty()));
    });
}

#[test]
fn test_from_js_detached_array_buffer_is_an_error() {
    test_with(|ctx| {
        let val: rquickjs::Value = ctx
            .eval("const buf = new ArrayBuffer(8); buf.transfer(); buf")
            .unwrap();
        let result = JsValue::from_js(&ctx, val);
        assert!(result.is_err(), "detached buffer must not silently convert");
    });
}

#[test]
fn value_conversion_rejects_cyclic_array() {
    test_with(|ctx| {
        let value: rquickjs::Value = ctx
            .eval("const value = []; value.push(value); value")
            .unwrap();
        let error = JsValue::from_js(&ctx, value).unwrap_err();
        assert!(
            error.to_string().contains("cyclic JavaScript value"),
            "unexpected conversion error: {error}"
        );
    });
}

#[test]
fn value_conversion_accepts_shared_reference() {
    test_with(|ctx| {
        let value: rquickjs::Value = ctx
            .eval("const shared = { answer: 42 }; ({ left: shared, right: shared })")
            .unwrap();
        let converted = JsValue::from_js(&ctx, value).unwrap();

        assert!(matches!(
            converted,
            JsValue::Object(ref object)
                if matches!(object.get("left"), Some(JsValue::Object(left))
                    if matches!(left.get("answer"), Some(JsValue::Integer(42))))
                && matches!(object.get("right"), Some(JsValue::Object(right))
                    if matches!(right.get("answer"), Some(JsValue::Integer(42))))
        ));
    });
}

#[test]
fn value_conversion_accepts_maximum_depth() {
    test_with(|ctx| {
        let value: rquickjs::Value = ctx
            .eval(
                r#"
                    const root = [];
                    let cursor = root;
                    for (let depth = 1; depth < 128; depth++) {
                        const child = [];
                        cursor.push(child);
                        cursor = child;
                    }
                    root
                "#,
            )
            .unwrap();
        JsValue::from_js(&ctx, value).unwrap();
    });
}

#[test]
fn value_conversion_enforces_depth_limit() {
    test_with(|ctx| {
        let value: rquickjs::Value = ctx
            .eval(
                r#"
                    const root = [];
                    let cursor = root;
                    for (let depth = 1; depth < 129; depth++) {
                        const child = [];
                        cursor.push(child);
                        cursor = child;
                    }
                    root
                "#,
            )
            .unwrap();
        let error = JsValue::from_js(&ctx, value).unwrap_err();
        assert!(
            error
                .to_string()
                .contains("maximum conversion depth of 128 exceeded"),
            "unexpected conversion error: {error}"
        );
    });
}

#[test]
fn value_conversion_accepts_maximum_node_count() {
    test_with(|ctx| {
        let value: rquickjs::Value = ctx.eval("Array(99999).fill(0)").unwrap();
        let converted = JsValue::from_js(&ctx, value).unwrap();
        assert!(matches!(converted, JsValue::Array(values) if values.len() == 99_999));
    });
}

#[test]
fn value_conversion_enforces_node_limit() {
    test_with(|ctx| {
        let value: rquickjs::Value = ctx.eval("Array(100000).fill(0)").unwrap();
        let error = JsValue::from_js(&ctx, value).unwrap_err();
        assert!(
            error
                .to_string()
                .contains("maximum conversion node count of 100000 exceeded"),
            "unexpected conversion error: {error}"
        );
    });
}

#[test]
fn value_conversion_enforces_node_limit_before_array_access() {
    test_with(|ctx| {
        let value: rquickjs::Value = ctx
            .eval(
                r#"
                    const value = Array(100000);
                    Object.defineProperty(value, 0, {
                        get() { throw new Error('oversized array element was accessed'); }
                    });
                    value
                "#,
            )
            .unwrap();
        let error = JsValue::from_js(&ctx, value).unwrap_err();
        assert!(
            error
                .to_string()
                .contains("maximum conversion node count of 100000 exceeded"),
            "unexpected conversion error: {error}"
        );
    });
}

#[test]
fn test_context_eval_date_uses_captured_intrinsics() {
    let runtime = JsRuntime::new().unwrap();
    let context = JsContext::from(&runtime).unwrap();

    let result = context.eval(
        r#"
        const OriginalDate = Date;
        const date = new OriginalDate(1609459200000);
        Date.prototype.getTime = () => 1;
        globalThis.Date = function FakeDate() {};
        Date.prototype = { getTime() { return 2; } };
        date
    "#
        .to_string(),
    );

    assert!(matches!(
        result,
        crate::api::error::JsResult::Ok(JsValue::Date(1609459200000))
    ));
}

fn eval_err(code: &str) -> JsError {
    let runtime = JsRuntime::new().unwrap();
    let context = JsContext::from(&runtime).unwrap();
    match context.eval(code.to_string()) {
        JsResult::Err(err) => err,
        JsResult::Ok(value) => panic!("expected error, got {value:?}"),
    }
}

#[test]
fn test_classify_reference_error() {
    let err = eval_err("definitely_not_defined_anywhere");
    let JsError::Reference(message) = &err else {
        panic!("expected Reference, got {err:?}");
    };
    assert!(message.contains("definitely_not_defined_anywhere"));
    assert!(message.contains("not defined"));
}

#[test]
fn test_classify_type_error() {
    let err = eval_err("null.someProperty");
    let JsError::Type(message) = &err else {
        panic!("expected Type, got {err:?}");
    };
    assert!(message.contains("null"));
}

#[test]
fn test_classify_syntax_error_with_position() {
    let err = eval_err("let let = 1;");
    let JsError::Syntax { line, message, .. } = &err else {
        panic!("expected Syntax, got {err:?}");
    };
    assert_eq!(*line, Some(1));
    assert!(!message.is_empty());
}

#[test]
fn test_classify_stack_overflow() {
    let runtime = JsRuntime::new().unwrap();
    runtime.set_max_stack_size(256 * 1024);
    let context = JsContext::from(&runtime).unwrap();
    let result = context.eval("function recurse() { return recurse(); } recurse();".to_string());
    let JsResult::Err(err) = result else {
        panic!("expected error");
    };
    assert!(
        matches!(err, JsError::StackOverflow(_)),
        "expected StackOverflow, got {err:?}"
    );
}

#[test]
fn test_classify_thrown_error_object_keeps_name_and_stack() {
    let err = eval_err("function boom() { throw new Error('kaboom'); } boom();");
    let JsError::Runtime(message) = &err else {
        panic!("expected Runtime, got {err:?}");
    };
    assert!(message.contains("Error: kaboom"), "message: {message}");
    assert!(message.contains("boom"), "stack missing: {message}");
}

#[test]
fn test_classify_thrown_non_error_value() {
    let err = eval_err("throw 42;");
    let JsError::Runtime(message) = &err else {
        panic!("expected Runtime, got {err:?}");
    };
    assert!(message.contains("42"));
}

#[test]
fn test_classify_custom_error_subclass() {
    let err =
        eval_err("class MyError extends TypeError {}\nthrow new MyError('custom type failure');");
    let JsError::Type(message) = &err else {
        panic!("expected Type for TypeError subclass, got {err:?}");
    };
    assert!(message.contains("custom type failure"));
}

#[test]
fn test_classify_memory_limit() {
    let runtime = JsRuntime::new().unwrap();
    runtime.set_memory_limit(512 * 1024);
    let context = JsContext::from(&runtime).unwrap();
    let result = context.eval(
        "const chunks = []; while (true) { chunks.push(new Array(65536).fill('x')); }".to_string(),
    );
    let JsResult::Err(err) = result else {
        panic!("expected error");
    };
    assert!(
        matches!(err, JsError::MemoryLimit(_)),
        "expected MemoryLimit, got {err:?}"
    );
}

#[test]
fn test_classify_rquickjs_conversion_error() {
    let err: JsError = rquickjs::Error::FromJs {
        from: "string",
        to: "u32",
        message: Some("number too large".to_string()),
    }
    .into();
    let JsError::Conversion { from, to, message } = &err else {
        panic!("expected Conversion, got {err:?}");
    };
    assert_eq!(from, "string");
    assert_eq!(to, "u32");
    assert!(message.contains("number too large"));
}
