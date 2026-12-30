use std::io;
use std::sync::{Arc, Mutex};

use opentelemetry::global;
use opentelemetry::trace::{
    SpanContext, SpanId, TraceContextExt, TraceFlags, TraceId, TraceState, TracerProvider as _,
};
use opentelemetry::Context;
use opentelemetry_sdk::propagation::TraceContextPropagator;
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use prost::Message;
use tonic::metadata::{MetadataMap, MetadataValue};
use tracing_opentelemetry::OpenTelemetrySpanExt;
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::Registry;

use crate::config::{LoggingConfig, ObservabilityConfig};
use crate::gen::forge::common::v1::EventMetadata;
use crate::gen::forge::materials::v1::{
    MaterialCreated, MaterialQuantity, ReserveMaterialsRequest,
};

use super::log_format::otel_json_fmt_layer;
use super::otlp_logs::{build_logger_provider, is_internal_telemetry_target, logs_endpoint};
use super::propagation::{
    capture_current_trace_context, capture_trace_context, current_trace_and_span_ids,
    extract_grpc_metadata, extract_http_headers, extract_nats_headers, extract_trace_context,
    inject_current_grpc_metadata, inject_current_http_headers, inject_grpc_metadata,
    inject_http_headers, inject_nats_headers, TRACEPARENT_HEADER, TRACESTATE_HEADER,
};
use super::tracer::{
    build_sampler, build_tracer_provider, build_tracing_subscriber, traces_endpoint, TracerGuard,
};

#[derive(Clone, Default)]
struct SharedBuffer(Arc<Mutex<Vec<u8>>>);

impl SharedBuffer {
    fn as_string(&self) -> String {
        String::from_utf8(self.0.lock().unwrap().clone()).unwrap()
    }
}

struct BufferWriter(Arc<Mutex<Vec<u8>>>);

impl io::Write for BufferWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for SharedBuffer {
    type Writer = BufferWriter;

    fn make_writer(&'a self) -> Self::Writer {
        BufferWriter(Arc::clone(&self.0))
    }
}

fn sample_remote_context() -> Context {
    let trace_id = TraceId::from_hex("0af7651916cd43dd8448eb211c80319c").unwrap();
    let span_id = SpanId::from_hex("b7ad6b7169203331").unwrap();
    let trace_state = TraceState::from_key_value(vec![("forge", "rivendell")]).unwrap();
    let sc = SpanContext::new(trace_id, span_id, TraceFlags::SAMPLED, true, trace_state);
    Context::new().with_remote_span_context(sc)
}

fn noop_obs_config() -> ObservabilityConfig {
    ObservabilityConfig {
        service_name: "rivendell-forge-materials".to_string(),
        otlp_endpoint: String::new(),
        sampler: "parentbased_always_on".to_string(),
        sampler_arg: 1.0,
    }
}

#[test]
fn endpoint_normalization_handles_trailing_slashes_and_idempotence() {
    assert_eq!(
        traces_endpoint("http://otel-lgtm:4318"),
        "http://otel-lgtm:4318/v1/traces"
    );
    assert_eq!(
        traces_endpoint("http://otel-lgtm:4318///"),
        "http://otel-lgtm:4318/v1/traces"
    );
    assert_eq!(
        traces_endpoint("http://otel-lgtm:4318/v1/traces"),
        "http://otel-lgtm:4318/v1/traces"
    );

    assert_eq!(
        logs_endpoint("http://otel-lgtm:4318"),
        "http://otel-lgtm:4318/v1/logs"
    );
    assert_eq!(
        logs_endpoint("http://otel-lgtm:4318/"),
        "http://otel-lgtm:4318/v1/logs"
    );
    assert_eq!(
        logs_endpoint("http://otel-lgtm:4318/v1/logs"),
        "http://otel-lgtm:4318/v1/logs"
    );
}

#[test]
fn build_sampler_accepts_all_standard_names_and_rejects_invalid() {
    for name in [
        "always_on",
        "ALWAYS_OFF",
        "traceidratio",
        "parentbased_always_on",
        "parentbased_always_off",
        "parentbased_traceidratio",
    ] {
        assert!(build_sampler(name, 0.5).is_ok(), "sampler {name}");
    }

    assert!(build_sampler("unknown", 1.0).is_err());
    assert!(build_sampler("always_on", -0.1).is_err());
    assert!(build_sampler("always_on", 1.1).is_err());
    assert!(build_sampler("always_on", f64::NAN).is_err());
}

#[tokio::test]
async fn noop_mode_builds_no_exporters_and_shuts_down_cleanly() {
    let obs = noop_obs_config();
    assert!(build_tracer_provider(&obs).unwrap().is_none());
    assert!(build_logger_provider(&obs).unwrap().is_none());

    let tmp = tempfile::tempdir().unwrap();
    let log_cfg = LoggingConfig {
        dir: tmp.path().to_string_lossy().to_string(),
        level: "info".to_string(),
    };
    let (_sub, guard) = build_tracing_subscriber(&obs, &log_cfg).unwrap();
    assert!(!guard.is_enabled());
    guard.shutdown().await;

    let entries: Vec<_> = std::fs::read_dir(tmp.path())
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().to_string())
        .collect();
    assert!(
        entries
            .iter()
            .any(|name| name.starts_with("materials-") && name.ends_with(".log")),
        "expected materials-YYYY-MM-DD.log in {entries:?}"
    );

    let noop = TracerGuard::noop();
    assert!(!noop.is_enabled());
    noop.shutdown().await;
}

#[tokio::test]
async fn enabled_mode_constructs_tracer_and_logger_providers() {
    let obs = ObservabilityConfig {
        service_name: "rivendell-forge-materials".to_string(),
        otlp_endpoint: "http://127.0.0.1:4318".to_string(),
        sampler: "parentbased_always_on".to_string(),
        sampler_arg: 1.0,
    };
    let log_cfg = LoggingConfig {
        dir: String::new(),
        level: "debug".to_string(),
    };
    let (_sub, guard) = build_tracing_subscriber(&obs, &log_cfg).unwrap();
    assert!(guard.is_enabled());
    guard.shutdown().await;
}

#[test]
fn internal_telemetry_target_filter_blocks_feedback_loops() {
    assert!(is_internal_telemetry_target("opentelemetry_sdk::logs"));
    assert!(is_internal_telemetry_target("hyper::client"));
    assert!(is_internal_telemetry_target("reqwest::connect"));
    assert!(is_internal_telemetry_target("h2::codec"));
    assert!(!is_internal_telemetry_target(
        "rivendell_forge_materials::app"
    ));
}

#[test]
fn w3c_propagation_roundtrips_across_carrier_http_nats_and_grpc_metadata() {
    global::set_text_map_propagator(TraceContextPropagator::new());
    let cx = sample_remote_context();

    // 1. Outbox TraceCarrier
    let carrier = capture_trace_context(&cx);
    assert_eq!(
        carrier.traceparent,
        "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"
    );
    assert_eq!(carrier.tracestate, "forge=rivendell");
    let extracted_carrier = extract_trace_context(&carrier.traceparent, &carrier.tracestate);
    assert_eq!(
        extracted_carrier
            .span()
            .span_context()
            .trace_id()
            .to_string(),
        "0af7651916cd43dd8448eb211c80319c"
    );
    assert!(!extract_trace_context("", "  ")
        .span()
        .span_context()
        .is_valid());

    // 2. HTTP HeaderMap
    let mut http_headers = http::HeaderMap::new();
    inject_http_headers(&cx, &mut http_headers);
    let extracted_http = extract_http_headers(&http_headers);
    assert_eq!(
        extracted_http.span().span_context().span_id().to_string(),
        "b7ad6b7169203331"
    );

    // 3. NATS HeaderMap (including mixed-case extraction & empty Option)
    let mut nats_headers = async_nats::HeaderMap::new();
    inject_nats_headers(&cx, &mut nats_headers);
    assert_eq!(
        nats_headers.get(TRACEPARENT_HEADER).map(|v| v.as_str()),
        Some("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01")
    );
    assert_eq!(
        nats_headers.get(TRACESTATE_HEADER).map(|v| v.as_str()),
        Some("forge=rivendell")
    );
    let extracted_nats = extract_nats_headers(Some(&nats_headers));
    assert_eq!(
        extracted_nats.span().span_context().trace_id().to_string(),
        "0af7651916cd43dd8448eb211c80319c"
    );
    assert!(!extract_nats_headers(None).span().span_context().is_valid());

    // 4. Tonic gRPC MetadataMap (including binary metadata ignored safely)
    let mut grpc_meta = MetadataMap::new();
    grpc_meta.insert_bin("custom-bin", MetadataValue::from_bytes(b"\x00\xff"));
    inject_grpc_metadata(&cx, &mut grpc_meta);
    assert_eq!(
        grpc_meta
            .get(TRACEPARENT_HEADER)
            .and_then(|v| v.to_str().ok()),
        Some("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01")
    );
    assert_eq!(
        grpc_meta
            .get(TRACESTATE_HEADER)
            .and_then(|v| v.to_str().ok()),
        Some("forge=rivendell")
    );
    let extracted_grpc = extract_grpc_metadata(&grpc_meta);
    assert_eq!(
        extracted_grpc.span().span_context().trace_id().to_string(),
        "0af7651916cd43dd8448eb211c80319c"
    );
    assert_eq!(
        extracted_grpc.span().span_context().span_id().to_string(),
        "b7ad6b7169203331"
    );
}

#[test]
fn otel_json_format_injects_trace_and_span_ids_when_span_is_active() {
    global::set_text_map_propagator(TraceContextPropagator::new());
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter)
        .build();
    let tracer = provider.tracer("materials-test");

    let buffer = SharedBuffer::default();
    let subscriber = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(tracer))
        .with(otel_json_fmt_layer().with_writer(buffer.clone()));

    tracing::subscriber::with_default(subscriber, || {
        tracing::info!("outside span");

        let span = tracing::info_span!("reserve_materials");
        let _ = span.set_parent(sample_remote_context());
        let _enter = span.enter();

        let (trace_id, span_id) = current_trace_and_span_ids().expect("valid active span IDs");
        assert_eq!(trace_id, "0af7651916cd43dd8448eb211c80319c");
        assert_eq!(span_id.len(), 16);

        let carrier = capture_current_trace_context();
        assert!(carrier.traceparent.contains(&trace_id));

        let mut headers = http::HeaderMap::new();
        inject_current_http_headers(&mut headers);
        assert!(headers.contains_key(TRACEPARENT_HEADER));

        let mut meta = MetadataMap::new();
        inject_current_grpc_metadata(&mut meta);
        assert!(meta.contains_key(TRACEPARENT_HEADER));

        tracing::info!(material = "mithril_ingot", "inside span");
    });

    let output = buffer.as_string();
    let lines: Vec<serde_json::Value> = output
        .lines()
        .map(|line| serde_json::from_str(line).expect("valid JSONL"))
        .collect();
    assert_eq!(lines.len(), 2);
    assert!(lines[0].get("trace_id").is_none());
    assert!(lines[0].get("span_id").is_none());
    assert_eq!(
        lines[1].get("trace_id").and_then(|v| v.as_str()),
        Some("0af7651916cd43dd8448eb211c80319c")
    );
    assert_eq!(
        lines[1]
            .get("span_id")
            .and_then(|v| v.as_str())
            .map(str::len),
        Some(16)
    );
}

#[test]
fn generated_protobuf_messages_encode_and_decode_cleanly() {
    let req = ReserveMaterialsRequest {
        reservation_key: "commission:abc".to_string(),
        commission_id: "abc".to_string(),
        items: vec![MaterialQuantity {
            material_id: "mat-1".to_string(),
            quantity: 3,
        }],
        ttl_seconds: 600,
        reason: "forge-blade".to_string(),
    };
    let encoded = req.encode_to_vec();
    let decoded = ReserveMaterialsRequest::decode(encoded.as_slice()).unwrap();
    assert_eq!(decoded, req);

    let ev = MaterialCreated {
        metadata: Some(EventMetadata {
            event_id: "evt-1".to_string(),
            event_type: "forge.materials.v1.created".to_string(),
            occurred_at: None,
            producer: "rivendell-forge-materials".to_string(),
            correlation_id: "req-1".to_string(),
            causation_id: String::new(),
        }),
        material_id: "mat-1".to_string(),
        code: "mithril_ingot".to_string(),
        name: "Mithril Ingot".to_string(),
        category: 1,
        unit: 1,
        rarity: 3,
        initial_quantity: 12,
        low_stock_threshold: 5,
    };
    let ev_decoded = MaterialCreated::decode(ev.encode_to_vec().as_slice()).unwrap();
    assert_eq!(ev_decoded, ev);
}
