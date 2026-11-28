# frozen_string_literal: true

require_relative "../support/fake_upstream_server"

# Stream-overlap regression specs (2026-11-28 shakedown: leaked generations,
# zombie upstreams, pool serialization). The kquest incidents traced to a
# single structural defect: RawCompletionsStreamer held ONE session's state
# (pipe, notification, response, drain task, memoized client) in ivars on a
# process-shared instance, so a second concurrent open stomped the first —
# cross-wired pipes, a close that killed the other stream's client, a
# close-time client#close that waited on a busy pool (the drain-wait hang),
# and a wedged StreamBody#close whose ensure never released the generation
# counter. Every prior spec ran exactly one stream per streamer lifetime, so
# the whole class was invisible to the suite. These specs hold the gateway
# to its post-fix contract: per-stream session isolation, abort-on-abandon
# without pool waits, admission refusal (429) instead of silent queuing,
# and counter self-heal at engine teardown.
#
# The admission contract (F3): an alias's in-flight generation count is
# bounded by its registry entry's max_streams (default 1 — the historical
# single-stream contract, now ENFORCED with a prompt 429 instead of a hang
# or cross-talk). No alias ships max_streams > 1 today; capacity raises are
# the operator's per-arm decision.
RSpec.describe "Stream concurrency (2026-11-28 shakedown)" do
  include FakeUpstreamServer

  around do |example|
    run_in_reactor(example)
  end

  # Registry twin: default alias allows max_streams 2 so overlap is served;
  # the single-stream alias stays at the default 1.
  def concurrency_registry
    SpaceInferenceGateway::ModelRegistry.new(
      "default"  => "twin",
      "models"   => {
        "twin" => { "model_path" => "/models/twin", "max_streams" => 2 },
        "solo" => { "model_path" => "/models/solo" },
      },
    )
  end

  def make_concurrency_app(upstream:, registry: concurrency_registry)
    streamer   = SpaceInferenceGateway::RawCompletionsStreamer.new(base_url: upstream.base_url, idle_timeout: 30)
    supervisor = FakeUpstreamServer::FakeSupervisor.new(registry.default_alias, "http://unused")
    controller = SpaceInferenceGateway::ModelController.new(registry: registry, supervisor: supervisor)
    SpaceInferenceGateway::App.new(raw_streamer: streamer, controller: controller)
  end

  def sse_post(client, model)
    client.post(
      "/v1/chat/completions",
      [["content-type", "application/json"]],
      JSON.generate({ model: model, messages: [], stream: true }),
    )
  end

  # Full downstream body of a streaming response: takes over the body from
  # wherever a prior probe read left it, reads to EOF, and returns prior +
  # remainder — read_all ALONE would silently compare only the tail when a
  # test probed the first chunk earlier (the bug that masked itself as an
  # unkillable reactor wedge: the failed assertion skipped the second
  # stream's read_all, and its half-read body pinned client.close on a busy
  # pool forever).
  def read_all(response, prior: "")
    chunks = [prior]
    while (chunk = response.body.read)
      chunks << chunk
    end
    chunks.join
  end

  # ── F3 — admission: overlap refused promptly, never queued ─────────────────

  describe "F3 — max_streams 1 (default): a second concurrent stream is refused 429, not queued" do
    it "first stream completes byte-clean; second gets 429 within a second; counter nets to zero" do
      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        events = fixture("oai_s.txt").split(/(?<=\n\n)/).reject(&:empty?).first(2)
        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        release = false
        upstream.accept do |sock|
          sse_headers(sock)
          events.each do |event|
            http_chunk(sock, event)
            @task.sleep(0.3)
          end
          @task.sleep(0.05) until release
          end_chunks(sock)
        end

        app = make_concurrency_app(upstream: upstream)
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        second_client = nil

        begin
          first = @task.async { sse_post(first_client, "solo") }
          @task.sleep(0.05) until upstream.last_head # first is in flight upstream
          first_response = first.wait
          expect(first_response.status).to eq(200)

          second_client = client_for(proxy_port)
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          second_response = sse_post(second_client, "solo")
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

          # The one-stream contract, enforced: prompt refusal, never a hang.
          expect(second_response.status).to eq(429)
          expect(JSON.parse(second_response.read).dig("error", "type")).to eq("rate_limit_error")
          expect(elapsed).to be < 1

          release = true
          body = read_all(first_response)
          expect(body).to end_with("data: [DONE]\n\n")

          @task.with_timeout(3) do
            @task.sleep(0.05) until SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get.zero?
          end
          expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(0)
        ensure
          # Unblock the gated upstream FIRST: a failed assertion above must
          # not leave the test's client.close waiting on a busy pool.
          release = true
          first_client.close
          second_client&.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── F3 — served concurrency: max_streams 2 isolates two streams ────────────

  describe "F3 — max_streams 2: two concurrent streams both complete, byte-exact, no cross-talk" do
    it "each client receives its own stream's bytes and [DONE]; peak concurrency observed at 2" do
      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        all_events = fixture("oai_s.txt").split(/(?<=\n\n)/).reject(&:empty?)
        stream_a_events = all_events.first(2)
        stream_b_events = all_events.first(1) + [all_events[2]]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        accept_and_script = lambda do |events, release|
          upstream.accept do |sock|
            sse_headers(sock)
            events.each { |event| http_chunk(sock, event) }
            @task.sleep(0.05) until release.call
            end_chunks(sock)
          end
        end
        release_a = [false]
        release_b = [false]
        accept_and_script.call(stream_a_events, -> { release_a[0] })
        accept_and_script.call(stream_b_events, -> { release_b[0] })

        app = make_concurrency_app(upstream: upstream)
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        client_a = client_for(proxy_port)
        client_b = client_for(proxy_port)
        # Pre-init for the ensure's safe-navigation close below: a failed
        # assertion before the stream's read_all leaves the body unread, and
        # closing the client then would drain-wait forever on the busy pool.
        # rubocop:disable Lint/UselessAssignment
        response_a = nil
        response_b = nil
        # rubocop:enable Lint/UselessAssignment

        begin
          response_a = sse_post(client_a, "twin")
          expect(response_a.status).to eq(200)
          probe_a = response_a.body.read
          expect(probe_a).to include("data:")

          response_b = sse_post(client_b, "twin")
          expect(response_b.status).to eq(200)
          probe_b = response_b.body.read
          expect(probe_b).to include("data:")

          expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(2)

          # Both streams are now open concurrently on ONE shared streamer —
          # the state-stomping bug's exact shape. Release both; each client
          # must receive its OWN stream's full bytes (probe + remainder) and
          # a terminal DONE.
          release_a[0] = true
          release_b[0] = true

          normalizer = SpaceInferenceGateway::OaiNormalizer.new(
            advertised_model:   "twin",
            supports_reasoning: true,
          )
          expect(read_all(response_a, prior: probe_a))
            .to eq(normalizer.normalize_stream_to_sse(stream_a_events.join))
          expect(read_all(response_b, prior: probe_b))
            .to eq(normalizer.normalize_stream_to_sse(stream_b_events.join))

          @task.with_timeout(3) do
            @task.sleep(0.05) until SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get.zero?
          end
        ensure
          # Unblock the gated upstreams FIRST: a failed assertion above must
          # not leave a client.close waiting on a busy pool.
          release_a[0] = true
          release_b[0] = true
          client_a.close
          client_b.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── F2 — abandon under overlap: teardown of one stream must not disturb the other

  describe "F2 — abandoning stream A while stream B streams leaves B byte-clean" do
    it "A's upstream socket closes (engine cancel signal); B completes; counter nets out" do
      # Falcon discovers the dead downstream socket at its next keepalive
      # write — shorten it so abandonment is observed inside the test window.
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        events = fixture("oai_s.txt").split(/(?<=\n\n)/).reject(&:empty?).first(2)
        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        socks = []
        release_b = [false]
        upstream.accept do |sock|
          socks << sock
          sse_headers(sock)
          events.each { |event| http_chunk(sock, event) }
          @task.sleep(60) # A stalls after its events — only abandon ends it
        end
        upstream.accept do |sock|
          socks << sock
          sse_headers(sock)
          events.each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release_b[0]
          end_chunks(sock)
        end

        app = make_concurrency_app(upstream: upstream)
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        client_a = client_for(proxy_port)
        client_b = client_for(proxy_port)
        response_a = nil
        response_b = nil

        begin
          response_a = sse_post(client_a, "twin")
          expect(response_a.status).to eq(200)
          expect(response_a.body.read).to include("data:")

          response_b = sse_post(client_b, "twin")
          expect(response_b.status).to eq(200)
          expect(response_b.body.read).to include("data:")

          # Downstream vanish mid-stream: response then client, the kill -9 shape.
          response_a.close
          client_a.close

          # The engine's cancel-generation signal: A's upstream socket sees EOF.
          expect(upstream.observe_close(socks[0], timeout: 5)).to be true

          # B was untouched by A's teardown and completes byte-exact.
          release_b[0] = true
          body_b = read_all(response_b)
          expect(body_b).to end_with("data: [DONE]\n\n")

          @task.with_timeout(3) do
            @task.sleep(0.05) until SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get.zero?
          end
        ensure
          release_b[0] = true
          response_a&.close
          response_b&.close
          client_a&.close
          client_b.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── F2/F1 — the kquest retry shape: abandon, then immediately re-open ─────

  describe "abandon-then-retry: a fresh stream right after an abandoned one is clean" do
    it "the retry completes byte-exact; the abandoned upstream socket closes; swaps stay live" do
      # Falcon discovers the dead downstream socket at its next keepalive
      # write — shorten it so abandonment is observed inside the test window.
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        events = fixture("oai_s.txt").split(/(?<=\n\n)/).reject(&:empty?).first(2)
        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        socks = []
        release_second = [false]
        upstream.accept do |sock|
          socks << sock
          sse_headers(sock)
          http_chunk(sock, events.first)
          @task.sleep(60) # first stream stalls — abandoned below
        end
        upstream.accept do |sock|
          socks << sock
          sse_headers(sock)
          events.each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release_second[0]
          end_chunks(sock)
        end

        app = make_concurrency_app(upstream: upstream)
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        second_client = nil
        response1 = nil
        response2 = nil

        begin
          response1 = sse_post(first_client, "solo")
          expect(response1.status).to eq(200)
          expect(response1.body.read).to include("data:")

          # Session churn: the consumer dies mid-stream…
          response1.close
          first_client.close
          expect(upstream.observe_close(socks[0], timeout: 5)).to be true

          # …and its retry fires immediately on a fresh client.
          second_client = client_for(proxy_port)
          response2 = sse_post(second_client, "solo")
          expect(response2.status).to eq(200)
          expect(response2.body.read).to include("data:")

          release_second[0] = true
          body = read_all(response2)
          expect(body).to end_with("data: [DONE]\n\n")

          # The wedged-teardown leak (F1): the abandoned stream's handle must
          # be released, not wedged behind a pool-drain wait.
          @task.with_timeout(3) do
            @task.sleep(0.05) until SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get.zero?
          end
          controller = app.instance_variable_get(:@controller)
          expect(controller.ensure_active("twin")).to be_success
          second_client.close
        ensure
          release_second[0] = true
          response1&.close
          response2&.close
          first_client.close
          second_client&.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── F1 — counter self-heal at engine teardown ───────────────────────────────

  describe "F1 — generation bookkeeping self-heals at engine teardown" do
    it "unload clears leaked handles: the next request is served, never 409-bricked" do
      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        registry = concurrency_registry
        supervisor = FakeUpstreamServer::FakeSupervisor.new("twin", "http://unused")
        controller = SpaceInferenceGateway::ModelController.new(registry: registry, supervisor: supervisor)

        # A zombie's shape: slots reserved by requests whose release never
        # fired (the wedged StreamBody#close of the pre-fix teardown). The
        # active alias is the limit-2 "twin", so both reservations are
        # admitted.
        leak1 = controller.ensure_active_if_known("twin")
        leak2 = controller.ensure_active_if_known("twin")
        expect(leak1).to be_success
        expect(leak2).to be_success
        expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(2)

        # The pre-fix brick: swap refused forever by the stale count.
        expect(controller.ensure_active("solo")).to be_failure

        # A killed child has no generations: unload clears them.
        expect(controller.unload).to be_success
        expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(0)
        expect(controller.ensure_active("solo")).to be_success

        # And a late release for a cleared handle is a no-op, not a negative.
        controller.end_generation(leak1.value!)
        controller.end_generation(leak2.value!)
        expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(0)
      end
    end

    it "double release of one handle is a no-op (the gauge never goes negative)" do
      @task.with_timeout(5) do
        SpaceInferenceGateway::Metrics.reset_all
        registry   = concurrency_registry
        supervisor = FakeUpstreamServer::FakeSupervisor.new("solo", "http://unused")
        controller = SpaceInferenceGateway::ModelController.new(registry: registry, supervisor: supervisor)

        token = controller.begin_generation("twin")
        controller.end_generation(token)
        controller.end_generation(token) # StreamBody#close racing open_stream's failure ensure

        expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(0)
        expect(controller.begin_generation("solo")).to be > token # booking still works
      end
    end
  end
end
