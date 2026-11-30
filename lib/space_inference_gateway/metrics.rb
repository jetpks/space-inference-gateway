# frozen_string_literal: true

require "fast/prometheus"
require "fast/prometheus/formats/text"

module SpaceInferenceGateway
  module Metrics # rubocop:disable Metrics/ModuleLength
    REGISTRY = Fast::Prometheus::Registry.new

    REQUESTS = REGISTRY.counter(
      :sig_requests_total,
      docstring: "Total inference requests",
      labels: %i[stream],
    )

    REQUEST_DURATION = REGISTRY.histogram(
      :sig_request_duration_seconds,
      docstring: "Inference request duration in seconds",
      labels: %i[stream],
      buckets: [0.1, 0.5, 1, 2, 5, 10, 30, 60, 120, 300],
    )

    CHILD_UP = REGISTRY.gauge(
      :sig_child_up,
      docstring: "1 if the inference child process is running, 0 otherwise",
    )

    CHILD_PID = REGISTRY.gauge(
      :sig_child_pid,
      docstring: "PID of the inference child process, 0 when not running",
    )

    CHILD_RSS_BYTES = REGISTRY.gauge(
      :sig_child_rss_bytes,
      docstring: "RSS of the inference child process in bytes (ps -o rss=), 0 when not running",
    )

    CHILD_STARTS = REGISTRY.counter(
      :sig_child_starts_total,
      docstring: "Total number of inference child process starts",
    )

    CHILD_ZOMBIE_RESTARTS = REGISTRY.counter(
      :sig_child_zombie_restarts_total,
      docstring: "Total number of watchdog-triggered child restarts after consecutive zombie detections",
    )

    SWAP_RESULTS = REGISTRY.counter(
      :sig_model_operation_results_total,
      docstring: "Model load/unload operation results",
      labels: %i[operation result],
    )

    ACTIVE_GENERATIONS = REGISTRY.gauge(
      :sig_active_generations,
      docstring: "Number of active streaming generations in flight",
    )

    WAIT_QUEUE_DEPTH = REGISTRY.gauge(
      :sig_wait_queue_depth,
      docstring: "Streaming requests currently held in per-alias wait queues",
    )

    WAIT_ADMISSIONS = REGISTRY.counter(
      :sig_wait_admissions_total,
      docstring: "Wait-queue outcomes by how each hold ended",
      labels: %i[outcome],
    )

    WAIT_HOLD_SECONDS = REGISTRY.histogram(
      :sig_wait_hold_seconds,
      docstring: "Seconds each request spent held before admission or a " \
                 "terminal outcome (abandoned/drained/expired)",
      buckets: [0.1, 0.5, 1, 2, 5, 10, 30, 60, 120, 300, 600, 900],
    )

    ACTIVE_MODEL_INFO = REGISTRY.gauge(
      :sig_active_model_info,
      docstring: "Active model info (alias and engine); value is always 1 when loaded",
      labels: %i[alias engine],
    )

    UPSTREAM_ERRORS = REGISTRY.counter(
      :sig_upstream_errors_total,
      docstring: "Upstream errors relayed to clients",
      labels: %i[status],
    )

    KEEPALIVE_COMMENTS = REGISTRY.counter(
      :sig_keepalive_comments_total,
      docstring: "SSE keepalive comments emitted during upstream silence",
    )

    GENERATION_PHASE = REGISTRY.gauge(
      :sig_generation_phase,
      docstring: "Streaming generations currently in each phase (streaming only)",
      labels: %i[phase],
    )
    GENERATION_PHASE.set(0, labels: { phase: "prefill" })
    GENERATION_PHASE.set(0, labels: { phase: "decode" })

    STREAM_DELTAS = REGISTRY.counter(
      :sig_stream_deltas_total,
      docstring: "Streamed delta events by channel; delta approximates a token " \
                 "for the token-by-token mlx/optiq upstreams",
      labels: %i[channel],
    )

    TIME_TO_FIRST_TOKEN = REGISTRY.histogram(
      :sig_time_to_first_token_seconds,
      docstring: "Time from stream open to the first observed delta (prefill duration)",
      buckets: [0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 120, 300, 600],
    )

    USAGE_TOKENS = REGISTRY.counter(
      :sig_usage_tokens_total,
      docstring: "Authoritative upstream-reported token usage; never fabricated " \
                 "(streaming contributes nothing when the upstream omits usage)",
      labels: %i[kind],
    )

    GENERATION_STOPS = REGISTRY.counter(
      :sig_generation_stops_total,
      docstring: "Generation end-of-output events by the upstream's verbatim stop/finish reason",
      labels: %i[stop_reason],
    )

    def self.render
      Fast::Prometheus::Formats::Text.render(REGISTRY.collect)
    end

    # Reads the child process RSS in bytes via `ps -o rss= -p <pid>` (macOS/Linux).
    # Returns 0 when no child pid is present or the ps call fails.
    def self.child_rss_bytes(pid)
      return 0 unless pid

      output = `ps -o rss= -p #{Integer(pid)}`.strip
      output.empty? ? 0 : output.to_i * 1024
    rescue StandardError
      0
    end

    # Updates the active-model info gauge when the active model changes.
    # Clears the previous label combo (sets it to 0) before setting the new one to 1,
    # so at most one label combination has value 1 at any time.
    def self.update_model_info(alias_name, engine)
      new_labels = { alias: alias_name.to_s, engine: engine.to_s }
      ACTIVE_MODEL_INFO.set(0, labels: @last_info_labels) if @last_info_labels && @last_info_labels != new_labels
      ACTIVE_MODEL_INFO.set(1, labels: new_labels)
      @last_info_labels = new_labels
    end

    # Resets all metric stores to zero. Use in tests to ensure isolation.
    def self.reset_all
      REGISTRY.metrics.each do |m|
        m.instance_variable_get(:@store).instance_variable_set(:@data, {})
      end
      @last_info_labels = nil
    end
  end
end
