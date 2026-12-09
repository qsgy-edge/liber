//! # Engine Tests
//!
//! Tests for JsEngine lifecycle, inline evaluation and bridge communication.
use super::runtime_architecture_tests::{JOB_TIMEOUT, engine_with_pending_job, wait_for_host_job};
use crate::api::engine::JsEngine;
use crate::api::error::JsResult;
use crate::api::module::GlobalAttachment;
use crate::api::runtime::{JsAsyncContext, JsAsyncRuntime};
use crate::api::source::{JsBuiltinOptions, JsCode};
use crate::api::value::JsValue;
use crate::runtime::shutdown::RuntimeShutdown;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Condvar, Mutex, OnceLock};

fn failing_global_attachment(_ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    Err(rquickjs::Error::new_from_js_message(
        "global attachment",
        "context",
        "forced failure for init rollback",
    ))
}

#[derive(Default)]
struct BlockingInitState {
    enabled: bool,
    started: bool,
    release: bool,
}

static BLOCKING_INIT_ATTACHMENT: OnceLock<(Mutex<BlockingInitState>, Condvar)> = OnceLock::new();

fn blocking_global_attachment(_ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    let (lock, condvar) = BLOCKING_INIT_ATTACHMENT
        .get_or_init(|| (Mutex::new(BlockingInitState::default()), Condvar::new()));
    let mut state = lock.lock().unwrap();

    if !state.enabled {
        return Ok(());
    }

    state.started = true;
    condvar.notify_all();

    while !state.release {
        state = condvar.wait(state).unwrap();
    }

    state.enabled = false;
    Ok(())
}

fn prepare_blocking_init_attachment() {
    let (lock, _) = BLOCKING_INIT_ATTACHMENT
        .get_or_init(|| (Mutex::new(BlockingInitState::default()), Condvar::new()));
    let mut state = lock.lock().unwrap();
    *state = BlockingInitState {
        enabled: true,
        started: false,
        release: false,
    };
}

fn wait_for_blocking_init_start() {
    let (lock, condvar) = BLOCKING_INIT_ATTACHMENT
        .get_or_init(|| (Mutex::new(BlockingInitState::default()), Condvar::new()));
    let mut state = lock.lock().unwrap();
    while !state.started {
        state = condvar.wait(state).unwrap();
    }
}

fn release_blocking_init_attachment() {
    let (lock, condvar) = BLOCKING_INIT_ATTACHMENT
        .get_or_init(|| (Mutex::new(BlockingInitState::default()), Condvar::new()));
    let mut state = lock.lock().unwrap();
    state.release = true;
    condvar.notify_all();
}

// ============================================================================
// Engine Lifecycle Tests
// ============================================================================

#[tokio::test]
async fn async_engine_eval_normalizes_nested_promises() {
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    for code in [
        "await Promise.resolve(42)",
        "await Promise.resolve(Promise.resolve(42))",
    ] {
        let evaluated = engine
            .eval(JsCode::Code(code.to_string()), None)
            .await
            .unwrap();
        assert!(matches!(evaluated, JsValue::Integer(42)));
    }
    engine.close().await.unwrap();
}

#[tokio::test]
async fn value_conversion_errors_are_structured_at_engine_boundary() {
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let error = engine
        .eval(
            JsCode::Code("const value = {}; value.self = value; value".to_string()),
            None,
        )
        .await
        .unwrap_err();

    assert!(matches!(
        error,
        crate::api::error::JsError::Conversion {
            ref message,
            ..
        } if message.contains("cyclic JavaScript value")
    ));
}

#[tokio::test]
async fn test_engine_create() {
    let engine = JsEngine::create(None, None, None).await;
    assert!(engine.is_ok());
}

#[tokio::test]
async fn test_engine_create_owns_default_runtime_and_context() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    engine.init_without_bridge().await.unwrap();
    let result = engine
        .eval(JsCode::Code("1 + 1".to_string()), None)
        .await
        .unwrap();

    assert!(matches!(result, JsValue::Integer(2)));
}

#[tokio::test]
async fn all_creation_paths_reject_every_enabled_builtin() {
    use crate::api::error::JsError;
    use crate::api::runtime::JsRuntime;

    let flags: [(&str, fn(&mut JsBuiltinOptions)); 30] = [
        ("abort", |options| options.abort = Some(true)),
        ("assert", |options| options.assert = Some(true)),
        ("async_hooks", |options| options.async_hooks = Some(true)),
        ("buffer", |options| options.buffer = Some(true)),
        ("child_process", |options| {
            options.child_process = Some(true)
        }),
        ("console", |options| options.console = Some(true)),
        ("crypto", |options| options.crypto = Some(true)),
        ("dgram", |options| options.dgram = Some(true)),
        ("dns", |options| options.dns = Some(true)),
        ("events", |options| options.events = Some(true)),
        ("exceptions", |options| options.exceptions = Some(true)),
        ("fetch", |options| options.fetch = Some(true)),
        ("fs", |options| options.fs = Some(true)),
        ("https", |options| options.https = Some(true)),
        ("intl", |options| options.intl = Some(true)),
        ("navigator", |options| options.navigator = Some(true)),
        ("net", |options| options.net = Some(true)),
        ("os", |options| options.os = Some(true)),
        ("path", |options| options.path = Some(true)),
        ("perf_hooks", |options| options.perf_hooks = Some(true)),
        ("process", |options| options.process = Some(true)),
        ("stream_web", |options| options.stream_web = Some(true)),
        ("string_decoder", |options| {
            options.string_decoder = Some(true)
        }),
        ("temporal", |options| options.temporal = Some(true)),
        ("timers", |options| options.timers = Some(true)),
        ("tty", |options| options.tty = Some(true)),
        ("url", |options| options.url = Some(true)),
        ("util", |options| options.util = Some(true)),
        ("zlib", |options| options.zlib = Some(true)),
        ("json", |options| options.json = Some(true)),
    ];
    let expected =
        JsError::runtime("LLRT builtins have been retired; no builtin flags may be enabled");
    let mut requests = vec![
        ("all", JsBuiltinOptions::all()),
        ("essential", JsBuiltinOptions::essential()),
        ("web", JsBuiltinOptions::web()),
        ("node", JsBuiltinOptions::node()),
    ];
    for (name, enable) in flags {
        let mut options = JsBuiltinOptions::none();
        enable(&mut options);
        requests.push((name, options));
    }
    for (name, options) in requests {
        assert_eq!(
            JsEngine::create(Some(options.clone()), None, None)
                .await
                .err(),
            Some(expected.clone()),
            "engine accepted {name}",
        );
        assert_eq!(
            JsAsyncRuntime::create(Some(options.clone()), None)
                .await
                .err(),
            Some(expected.clone()),
            "async runtime accepted {name}",
        );
        assert_eq!(
            JsRuntime::create(Some(options), None).await.err(),
            Some(expected.clone()),
            "sync runtime accepted {name}",
        );
    }
}

#[tokio::test]
async fn all_creation_paths_accept_disabled_builtins() {
    use crate::api::runtime::JsRuntime;

    let options = JsBuiltinOptions {
        timers: Some(false),
        json: Some(false),
        ..JsBuiltinOptions::none()
    };
    assert!(JsRuntime::create(Some(options.clone()), None).await.is_ok());
    let runtime = JsAsyncRuntime::create(Some(options.clone()), None)
        .await
        .unwrap();
    runtime.stop_driver().await;
    let engine = JsEngine::create(Some(options), None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine
        .eval(
            JsCode::Code("typeof setTimeout + ':' + JSON.parse('42')".to_string()),
            None,
        )
        .await
        .unwrap();
    assert!(matches!(result, JsValue::String(ref value) if value == "undefined:42"));
    engine.close().await.unwrap();
}

#[tokio::test]
async fn test_engine_create_applies_runtime_options_before_init() {
    let engine = JsEngine::create(
        Some(JsBuiltinOptions::none()),
        None,
        Some(crate::api::engine::JsEngineRuntimeOptions {
            memory_limit: Some(1024 * 1024),
            gc_threshold: Some(256 * 1024),
            max_stack_size: Some(128 * 1024),
            info: Some("engine-runtime".to_string()),
        }),
    )
    .await
    .unwrap();

    let usage = engine.memory_usage().await.unwrap();
    assert!(usage.total_memory() >= 0);
}

#[tokio::test]
async fn test_engine_initial_state() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    assert!(!engine.closed());
    assert!(!engine.running());
}

#[tokio::test]
async fn test_engine_runtime_proxy_methods_work_before_init() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    let pending = engine.is_job_pending().await.unwrap();
    let usage = engine.memory_usage().await.unwrap();
    engine.set_memory_limit(1024 * 1024).await.unwrap();
    engine.set_gc_threshold(256 * 1024).await.unwrap();
    engine.set_max_stack_size(128 * 1024).await.unwrap();
    engine.set_info("before-init".to_string()).await.unwrap();
    engine.run_gc().await.unwrap();
    engine.idle().await.unwrap();
    let progressed = engine.execute_pending_job().await.unwrap();

    assert!(!pending);
    assert!(usage.total_memory() >= 0);
    assert!(!progressed);
}

#[tokio::test]
async fn test_engine_init_without_bridge() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    let result = engine.init_without_bridge().await;
    assert!(result.is_ok());
    assert!(engine.running());
    assert!(!engine.closed());
}

#[tokio::test]
async fn test_engine_init_failure_rolls_back_state() {
    let runtime = JsAsyncRuntime {
        rt: rquickjs::AsyncRuntime::new().unwrap(),
        global_attachment: Some(
            GlobalAttachment::default().add_function(failing_global_attachment),
        ),
        driver: crate::runtime::driver::DriverController::default(),
        shutdown: RuntimeShutdown::default(),
        cleaned: Arc::new(AtomicBool::new(false)),
        runtime_lifetime: Some(Arc::new(())),
    };
    let context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::new_for_test(runtime, context);

    let first_error = engine.init_without_bridge().await.unwrap_err();
    assert!(
        first_error
            .to_string()
            .contains("Failed to attach global context")
    );
    assert!(!engine.running());

    let second_error = engine.init_without_bridge().await.unwrap_err();
    assert!(
        second_error
            .to_string()
            .contains("Failed to attach global context")
    );
    assert!(!engine.running());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_engine_runtime_proxy_methods_fail_while_initializing() {
    prepare_blocking_init_attachment();

    let runtime = JsAsyncRuntime {
        rt: rquickjs::AsyncRuntime::new().unwrap(),
        global_attachment: Some(
            GlobalAttachment::default().add_function(blocking_global_attachment),
        ),
        driver: crate::runtime::driver::DriverController::default(),
        shutdown: RuntimeShutdown::default(),
        cleaned: Arc::new(AtomicBool::new(false)),
        runtime_lifetime: Some(Arc::new(())),
    };
    let context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = std::sync::Arc::new(JsEngine::new_for_test(runtime, context));

    let init_engine = engine.clone();
    let init_task = tokio::spawn(async move { init_engine.init_without_bridge().await });

    tokio::task::spawn_blocking(wait_for_blocking_init_start)
        .await
        .unwrap();

    let usage_error = engine.memory_usage().await;
    assert!(matches!(usage_error, Err(ref error) if error.to_string().contains("initializing")));

    let limit_error = engine.set_memory_limit(1024).await.unwrap_err();
    assert!(limit_error.to_string().contains("initializing"));

    // close() always wins, even while init is still in flight; the blocked
    // init observes the CLOSED state when it tries to commit and fails.
    let close_engine = engine.clone();
    let close_task = tokio::spawn(async move { close_engine.close().await });

    // Barrier instead of a race: `begin_close` commits CLOSED before close()
    // touches the runtime, so waiting for `closed()` guarantees that the
    // released init cannot commit RUNNING first. Yielding to the runtime is
    // what lets the close task run; the bound only stops a wedged close from
    // hanging the test.
    for _ in 0..100_000 {
        if engine.closed() {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert!(
        engine.closed(),
        "close() should commit CLOSED while init is in flight"
    );

    release_blocking_init_attachment();

    close_task.await.unwrap().unwrap();
    let init_error = init_task.await.unwrap().unwrap_err();
    assert!(
        init_error
            .to_string()
            .contains("Failed to finalize engine initialization"),
        "{init_error}"
    );
    assert!(engine.closed());
}

#[tokio::test]
async fn test_engine_init_with_bridge() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    let result = engine
        .init(|value| {
            Box::pin(async move {
                // Echo back the value
                JsResult::Ok(value)
            })
        })
        .await;

    assert!(result.is_ok());
    assert!(engine.running());
    engine.close().await.unwrap();
}

#[tokio::test]
async fn test_engine_double_init_fails() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    let result1 = engine.init_without_bridge().await;
    assert!(result1.is_ok());

    let result2 = engine.init_without_bridge().await;
    assert!(result2.is_err());
}

#[tokio::test]
async fn test_engine_close() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    engine.init_without_bridge().await.unwrap();
    let result = engine.close().await;

    assert!(result.is_ok());
    assert!(engine.closed());
    assert!(!engine.running());
}

#[tokio::test]
async fn test_engine_double_close_is_idempotent() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    engine.init_without_bridge().await.unwrap();
    engine.close().await.unwrap();

    let result = engine.close().await;
    assert!(result.is_ok());
    assert!(engine.closed());
    assert!(!engine.running());
}

#[tokio::test]
async fn test_engine_close_marks_engine_closed() {
    let engine = JsEngine::create(None, None, None).await.unwrap();

    engine.init_without_bridge().await.unwrap();
    engine.close().await.unwrap();

    assert!(engine.closed());
    assert!(!engine.running());
}

#[tokio::test]
async fn test_engine_close_drains_pending_runtime_work() {
    let (done_tx, mut done_rx) = tokio::sync::oneshot::channel();
    let (engine, mut started, release) = engine_with_pending_job(done_tx).await;
    let runtime = engine.runtime_for_test();
    runtime.stop_driver().await;
    let scheduled = engine
        .eval(
            JsCode::Code("__fjsHostJob().then(__fjsHostJobDone); 'scheduled'".into()),
            None,
        )
        .await
        .unwrap();
    assert!(matches!(scheduled, JsValue::String(ref value) if value == "scheduled"));
    assert!(engine.is_job_pending().await.unwrap());
    assert_eq!(
        started.try_recv(),
        Err(tokio::sync::oneshot::error::TryRecvError::Empty)
    );

    let close = engine.close_gracefully();
    tokio::pin!(close);
    tokio::select! {
        biased;
        result = &mut close => panic!("close returned without polling the pending job: {result:?}"),
        () = wait_for_host_job(started) => {}
    }
    release.send(()).unwrap();
    tokio::time::timeout(JOB_TIMEOUT, close)
        .await
        .unwrap()
        .unwrap();

    assert_eq!(done_rx.try_recv(), Ok(()), "close must drain the callback");
    assert!(!runtime.is_job_pending().await);
}

#[tokio::test]
async fn test_engine_runtime_proxy_methods_fail_after_close() {
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.close().await.unwrap();

    assert!(engine.memory_usage().await.is_err());
    assert!(engine.set_memory_limit(1024).await.is_err());
    assert!(engine.run_gc().await.is_err());
}

// ============================================================================
// Engine Evaluation Tests
// ============================================================================

#[tokio::test]
async fn test_engine_eval_simple() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine.eval(JsCode::Code("1 + 1".to_string()), None).await;
    assert!(result.is_ok());
    let value = result.unwrap();
    assert!(matches!(value, JsValue::Integer(2)));
}

#[tokio::test]
async fn test_engine_eval_string() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine
        .eval(JsCode::Code("'hello world'".to_string()), None)
        .await;
    assert!(result.is_ok());
    let value = result.unwrap();
    assert!(matches!(value, JsValue::String(s) if s == "hello world"));
}

#[tokio::test]
async fn test_engine_eval_async() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine
        .eval(JsCode::Code("Promise.resolve(42)".to_string()), None)
        .await;
    assert!(result.is_ok());
    let value = result.unwrap();
    assert!(matches!(value, JsValue::Integer(42)));
}

#[tokio::test]
async fn test_engine_eval_progresses_detached_host_work_automatically() {
    let (done_tx, done_rx) = tokio::sync::oneshot::channel();
    let (engine, started, release) = engine_with_pending_job(done_tx).await;
    let result = engine
        .eval(
            JsCode::Code("__fjsHostJob().then(__fjsHostJobDone); 'scheduled'".into()),
            None,
        )
        .await
        .unwrap();
    assert!(matches!(result, JsValue::String(ref value) if value == "scheduled"));

    wait_for_host_job(started).await;
    release.send(()).unwrap();
    wait_for_host_job(done_rx).await;
    engine.idle().await.unwrap();
    assert!(!engine.is_job_pending().await.unwrap());
    engine.close().await.unwrap();
}

#[tokio::test]
async fn test_engine_eval_before_init_fails() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();

    let result = engine.eval(JsCode::Code("1 + 1".to_string()), None).await;
    assert!(result.is_err());
}

#[tokio::test]
async fn test_engine_eval_after_close_fails() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();

    engine.init_without_bridge().await.unwrap();
    engine.close().await.unwrap();

    let result = engine.eval(JsCode::Code("1 + 1".to_string()), None).await;
    assert!(result.is_err());
}

#[tokio::test]
async fn test_engine_eval_syntax_error() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine
        .eval(JsCode::Code("function {".to_string()), None)
        .await;
    assert!(result.is_err());
}

#[tokio::test]
async fn test_engine_eval_runtime_error() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine
        .eval(JsCode::Code("undefinedVariable".to_string()), None)
        .await;
    assert!(result.is_err());
}

#[tokio::test]
async fn test_engine_eval_throw_error() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine
        .eval(
            JsCode::Code("throw new Error('test error')".to_string()),
            None,
        )
        .await;
    assert!(result.is_err());
}

#[tokio::test]
async fn test_engine_eval_rejected_promise() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine.init_without_bridge().await.unwrap();

    let result = engine
        .eval(
            JsCode::Code("Promise.reject(new Error('rejected'))".to_string()),
            None,
        )
        .await;
    assert!(result.is_err());
}

// ============================================================================
// Engine Bridge Tests
// ============================================================================

#[tokio::test]
async fn test_engine_bridge_call() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();

    engine
        .init(|value| {
            Box::pin(async move {
                // Double the integer if passed
                match value {
                    JsValue::Integer(n) => JsResult::Ok(JsValue::Integer(n * 2)),
                    _ => JsResult::Ok(value),
                }
            })
        })
        .await
        .unwrap();

    let result = engine
        .eval(JsCode::Code("fjs.bridge_call(21)".to_string()), None)
        .await;

    assert!(result.is_ok());
    let value = result.unwrap();
    assert!(matches!(value, JsValue::Integer(42)));
    engine.close().await.unwrap();
}

#[tokio::test]
async fn test_engine_bridge_call_with_object() {
    let runtime = JsAsyncRuntime::new().unwrap();
    let _context = JsAsyncContext::from(&runtime).await.unwrap();
    let engine = JsEngine::create(None, None, None).await.unwrap();

    engine
        .init(|value| {
            Box::pin(async move {
                // Return the value as-is
                JsResult::Ok(value)
            })
        })
        .await
        .unwrap();

    let result = engine
        .eval(
            JsCode::Code("fjs.bridge_call({name: 'test', value: 42})".to_string()),
            None,
        )
        .await;

    assert!(result.is_ok());
    let value = result.unwrap();
    assert!(value.is_object());
    engine.close().await.unwrap();
}
#[tokio::test]
async fn bridge_calls_can_chain_results() {
    let engine = JsEngine::create(None, None, None).await.unwrap();
    engine
        .init(|value| {
            Box::pin(async move {
                match value {
                    JsValue::Integer(n) => JsResult::Ok(JsValue::Integer(n + 1)),
                    _ => JsResult::Ok(value),
                }
            })
        })
        .await
        .unwrap();

    let result = engine
        .eval(
            JsCode::Code(
                "await fjs.bridge_call(await fjs.bridge_call(await fjs.bridge_call(1)))"
                    .to_string(),
            ),
            None,
        )
        .await
        .unwrap();

    assert!(matches!(result, JsValue::Integer(4)));
    engine.close().await.unwrap();
}
