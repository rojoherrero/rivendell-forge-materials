use opentelemetry::global;
use opentelemetry::propagation::{Extractor, Injector};
use opentelemetry::trace::TraceContextExt;
use opentelemetry::Context;
use opentelemetry_http::{HeaderExtractor, HeaderInjector};
use tonic::metadata::{KeyRef, MetadataKey, MetadataMap, MetadataValue};
use tracing_opentelemetry::OpenTelemetrySpanExt;

pub const TRACEPARENT_HEADER: &str = "traceparent";
pub const TRACESTATE_HEADER: &str = "tracestate";

/// W3C Trace Context carrier persisted in `outbox_events` rows so the
/// Transactional Outbox relay can link `PRODUCER` spans to the originating request.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TraceCarrier {
    pub traceparent: String,
    pub tracestate: String,
}

impl Injector for TraceCarrier {
    fn set(&mut self, key: &str, value: String) {
        if key.eq_ignore_ascii_case(TRACEPARENT_HEADER) {
            self.traceparent = value;
        } else if key.eq_ignore_ascii_case(TRACESTATE_HEADER) {
            self.tracestate = value;
        }
    }
}

pub(crate) struct TraceCarrierExtractor<'a> {
    pub(crate) traceparent: &'a str,
    pub(crate) tracestate: &'a str,
}

impl Extractor for TraceCarrierExtractor<'_> {
    fn get(&self, key: &str) -> Option<&str> {
        if key.eq_ignore_ascii_case(TRACEPARENT_HEADER) {
            let trimmed = self.traceparent.trim();
            (!trimmed.is_empty()).then_some(trimmed)
        } else if key.eq_ignore_ascii_case(TRACESTATE_HEADER) {
            let trimmed = self.tracestate.trim();
            (!trimmed.is_empty()).then_some(trimmed)
        } else {
            None
        }
    }

    fn keys(&self) -> Vec<&str> {
        let mut keys = Vec::with_capacity(2);
        if !self.traceparent.trim().is_empty() {
            keys.push(TRACEPARENT_HEADER);
        }
        if !self.tracestate.trim().is_empty() {
            keys.push(TRACESTATE_HEADER);
        }
        keys
    }
}

pub(crate) struct NatsHeaderExtractor<'a>(pub(crate) &'a async_nats::HeaderMap);

impl Extractor for NatsHeaderExtractor<'_> {
    fn get(&self, key: &str) -> Option<&str> {
        for (name, values) in self.0.iter() {
            if AsRef::<str>::as_ref(name).eq_ignore_ascii_case(key) {
                if let Some(first) = values.first() {
                    let val = first.as_str().trim();
                    if !val.is_empty() {
                        return Some(val);
                    }
                }
            }
        }
        None
    }

    fn keys(&self) -> Vec<&str> {
        self.0.iter().map(|(name, _)| name.as_ref()).collect()
    }
}

pub(crate) struct NatsHeaderInjector<'a>(pub(crate) &'a mut async_nats::HeaderMap);

impl Injector for NatsHeaderInjector<'_> {
    fn set(&mut self, key: &str, value: String) {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            return;
        }
        if key.eq_ignore_ascii_case(TRACEPARENT_HEADER) {
            self.0.insert(TRACEPARENT_HEADER, trimmed);
        } else if key.eq_ignore_ascii_case(TRACESTATE_HEADER) {
            self.0.insert(TRACESTATE_HEADER, trimmed);
        } else {
            self.0.insert(key.to_ascii_lowercase().as_str(), trimmed);
        }
    }
}

pub(crate) struct GrpcMetadataExtractor<'a>(pub(crate) &'a MetadataMap);

impl Extractor for GrpcMetadataExtractor<'_> {
    fn get(&self, key: &str) -> Option<&str> {
        let lowered = key.to_ascii_lowercase();
        let val = self.0.get(lowered.as_str())?;
        let trimmed = val.to_str().ok()?.trim();
        (!trimmed.is_empty()).then_some(trimmed)
    }

    fn keys(&self) -> Vec<&str> {
        self.0
            .keys()
            .filter_map(|key| match key {
                KeyRef::Ascii(ascii_key) => Some(ascii_key.as_str()),
                KeyRef::Binary(_) => None,
            })
            .collect()
    }
}

pub(crate) struct GrpcMetadataInjector<'a>(pub(crate) &'a mut MetadataMap);

impl Injector for GrpcMetadataInjector<'_> {
    fn set(&mut self, key: &str, value: String) {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            return;
        }
        let lowered = key.to_ascii_lowercase();
        let Ok(meta_key) = MetadataKey::from_bytes(lowered.as_bytes()) else {
            return;
        };
        let Ok(meta_val) = MetadataValue::try_from(trimmed) else {
            return;
        };
        self.0.insert(meta_key, meta_val);
    }
}

/// Captures the active span's W3C `traceparent` and `tracestate` values.
/// Returns empty strings when no valid OpenTelemetry span is active.
pub fn capture_current_trace_context() -> TraceCarrier {
    let cx = tracing::Span::current().context();
    capture_trace_context(&cx)
}

/// Captures W3C `traceparent` and `tracestate` from an explicit OpenTelemetry `Context`.
pub fn capture_trace_context(cx: &Context) -> TraceCarrier {
    let mut carrier = TraceCarrier::default();
    global::get_text_map_propagator(|propagator| {
        propagator.inject_context(cx, &mut carrier);
    });
    carrier
}

/// Reconstructs an OpenTelemetry `Context` from persisted W3C `traceparent`/`tracestate` strings.
pub fn extract_trace_context(traceparent: &str, tracestate: &str) -> Context {
    if traceparent.trim().is_empty() && tracestate.trim().is_empty() {
        return Context::new();
    }
    let extractor = TraceCarrierExtractor {
        traceparent,
        tracestate,
    };
    global::get_text_map_propagator(|propagator| propagator.extract(&extractor))
}

/// Extracts W3C Trace Context from incoming HTTP headers.
pub fn extract_http_headers(headers: &http::HeaderMap) -> Context {
    global::get_text_map_propagator(|propagator| propagator.extract(&HeaderExtractor(headers)))
}

/// Injects an explicit OpenTelemetry `Context` into outbound HTTP headers.
pub fn inject_http_headers(cx: &Context, headers: &mut http::HeaderMap) {
    global::get_text_map_propagator(|propagator| {
        propagator.inject_context(cx, &mut HeaderInjector(headers));
    });
}

/// Injects the active tracing span's W3C Trace Context into outbound HTTP headers.
pub fn inject_current_http_headers(headers: &mut http::HeaderMap) {
    let cx = tracing::Span::current().context();
    inject_http_headers(&cx, headers);
}

/// Extracts W3C Trace Context from incoming Tonic gRPC metadata (ASCII headers).
pub fn extract_grpc_metadata(metadata: &MetadataMap) -> Context {
    global::get_text_map_propagator(|propagator| {
        propagator.extract(&GrpcMetadataExtractor(metadata))
    })
}

/// Injects an explicit OpenTelemetry `Context` into outbound Tonic gRPC metadata.
pub fn inject_grpc_metadata(cx: &Context, metadata: &mut MetadataMap) {
    global::get_text_map_propagator(|propagator| {
        propagator.inject_context(cx, &mut GrpcMetadataInjector(metadata));
    });
}

/// Injects the active tracing span's W3C Trace Context into outbound Tonic gRPC metadata.
pub fn inject_current_grpc_metadata(metadata: &mut MetadataMap) {
    let cx = tracing::Span::current().context();
    inject_grpc_metadata(&cx, metadata);
}

/// Extracts W3C Trace Context from incoming NATS JetStream message headers (case-insensitive).
pub fn extract_nats_headers(headers: Option<&async_nats::HeaderMap>) -> Context {
    let Some(map) = headers else {
        return Context::new();
    };
    global::get_text_map_propagator(|propagator| propagator.extract(&NatsHeaderExtractor(map)))
}

/// Injects lowercase W3C `traceparent` and `tracestate` into NATS headers, omitting empty values.
pub fn inject_nats_headers(cx: &Context, headers: &mut async_nats::HeaderMap) {
    global::get_text_map_propagator(|propagator| {
        propagator.inject_context(cx, &mut NatsHeaderInjector(headers));
    });
}

/// Returns `(trace_id, span_id)` as lowercase hex strings (`32` and `16` chars)
/// when an active valid OpenTelemetry span exists, or `None` otherwise.
pub fn current_trace_and_span_ids() -> Option<(String, String)> {
    let tracing_cx = tracing::Span::current().context();
    if let Some(ids) = span_ids_from_context(&tracing_cx) {
        return Some(ids);
    }

    let ambient_cx = Context::current();
    span_ids_from_context(&ambient_cx)
}

fn span_ids_from_context(cx: &Context) -> Option<(String, String)> {
    let span = cx.span();
    let sc = span.span_context();
    if !sc.is_valid() {
        return None;
    }
    Some((sc.trace_id().to_string(), sc.span_id().to_string()))
}
