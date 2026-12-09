use crate::api::error::JsError;
use rquickjs::{CatchResultExt, Ctx, Exception, FromJs, Value};

pub(crate) fn sync_job_context(context: rquickjs::Context) -> JsError {
    context.with(|ctx| JsError::from_pending_exception(&ctx))
}

pub(crate) async fn async_job_context(context: rquickjs::AsyncContext) -> JsError {
    context
        .async_with(async |ctx| JsError::from_pending_exception(&ctx))
        .await
}

pub(crate) fn format_value<'js>(ctx: &Ctx<'js>, value: Value<'js>) -> String {
    if let Some(exception) = value.clone().into_object().and_then(Exception::from_object) {
        return exception.to_string();
    }

    if let Ok(message) = String::from_js(ctx, value.clone()).catch(ctx) {
        return message;
    }

    format!("{value:?}")
}
