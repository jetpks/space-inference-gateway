# frozen_string_literal: true

require_relative "../support/fake_upstream_server"

# Wait-queue specs (I11): the guarded SSE hold. Drives the public Rack
# surface against a real in-process Async::HTTP proxy stack and a
# hand-scripted raw-socket fake upstream — no mock of App,
# RawCompletionsStreamer, or ModelController. The contract under test: a
# streaming request that would overflow an alias's max_streams is HELD
# (immediate 200 + SSE headers, `: keepalive` comments during the hold)
# while the alias's queue is below its wait_depth; beyond the bound the
# prompt 429 rate_limit_error refusal stands with code at_capacity; every
# hold ends honestly — abandon on client close, drain at engine teardown,
# expiry at wait_timeout_s — with the existing mid-stream failure shape (the
# already-200'd stream simply ends). Every alias without wait_depth behaves
# byte-identically to the pre-queue gateway (default-0 pinned here and by
# the unamended existing suite).
RSpec.describe "Wait queue (I11)" do
  include FakeUpstreamServer

  around do |example|
    run_in_reactor(example)
  end

  # Registry twin: "held" is the alias under test (wait knobs per example);
  # "other" exists so swap-refusal-while-queued has somewhere to go.
  def wait_registry(wait_depth: nil, wait_timeout_s: nil)
    held = { "model_path" => "/models/held" }
    held["wait_depth"] = wait_depth if wait_depth
    held["wait_timeout_s"] = wait_timeout_s if wait_timeout_s
    SpaceInferenceGateway::ModelRegistry.new(
      "default" => "held",
      "models"  => { "held" => held, "other" => { "model_path" => "/models/other" } },
    )
  end

  def make_wait_app(upstream:, registry:)
    streamer = SpaceInferenceGateway::RawCompletionsStreamer.new(
      base_url: upstream.base_url, idle_timeout: 30,
    )
    supervisor = FakeUpstreamServer::FakeSupervisor.new(registry.default_alias, "http://unused")
    controller = SpaceInferenceGateway::ModelController.new(registry: registry, supervisor: supervisor)
    app = SpaceInferenceGateway::App.new(raw_streamer: streamer, controller: controller)
    [app, controller]
  end

  def sse_post(client, model, stream: true)
    client.post(
      "/v1/chat/completions",
      [["content-type", "application/json"]],
      JSON.generate({ model: model, messages: [], stream: stream }),
    )
  end

  # Full downstream body of a response, resuming from wherever a prior probe
  # read left it (see stream_concurrency_spec's note on half-read bodies).
  def read_all(response, prior: "")
    chunks = [prior]
    while (chunk = response.body.read)
      chunks << chunk
    end
    chunks.join
  end

  # Probe a response body until a chunk containing +needle+ has been seen —
  # for a stalled stream, never drain it to EOF.
  def probe_until(response, needle)
    chunks = []
    chunks << response.body.read until chunks.join.include?(needle)
    chunks.join
  end

  def events(n)
    fixture("oai_s.txt").split(/(?<=\n\n)/).reject(&:empty?).first(n)
  end

  def admissions(outcome)
    SpaceInferenceGateway::Metrics::WAIT_ADMISSIONS.get(labels: { outcome: outcome })
  end

  def wait_depth_gauge
    SpaceInferenceGateway::Metrics::WAIT_QUEUE_DEPTH.get
  end

  def await_zero_generations
    @task.with_timeout(3) do
      @task.sleep(0.05) until SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get.zero?
    end
  end

  # ── Registry keys — load-time validation, naming the offender ──────────────

  describe "registry validation" do
    def registry_with(key, value)
      SpaceInferenceGateway::ModelRegistry.new(
        "default" => "m",
        "models"  => { "m" => { "model_path" => "/models/m", key => value } },
      )
    end

    it "refuses a non-Integer wait_depth at load, naming the offender" do
      expect { registry_with("wait_depth", "2") }
        .to raise_error(ArgumentError, /wait_depth must be an Integer >= 0, got "2"/)
    end

    it "refuses a negative wait_depth at load" do
      expect { registry_with("wait_depth", -1) }
        .to raise_error(ArgumentError, /wait_depth must be an Integer >= 0/)
    end

    it "accepts wait_depth 0 and keeps it on the entry" do
      expect(registry_with("wait_depth", 0).resolve("m")[:wait_depth]).to eq(0)
    end

    it "refuses a wait_timeout_s that cannot bound a hold, naming the offender" do
      expect { registry_with("wait_timeout_s", 0) }
        .to raise_error(ArgumentError, /wait_timeout_s must be an Integer > 0, got 0/)
      expect { registry_with("wait_timeout_s", 1.5) }
        .to raise_error(ArgumentError, /wait_timeout_s must be an Integer > 0/)
    end

    it "leaves an entry without the keys untouched (defaults apply at admission)" do
      entry = SpaceInferenceGateway::ModelRegistry.new(
        "default" => "m", "models" => { "m" => { "model_path" => "/models/m" } },
      ).resolve("m")

      expect(entry).not_to have_key(:wait_depth)
      expect(entry).not_to have_key(:wait_timeout_s)
    end
  end

  # ── Default-0 byte-identity: the honest refusal keeps the at_capacity code ─

  describe "default-0 alias (no wait_depth): capacity overflow is still the prompt 429" do
    it "a second concurrent stream is refused 429 rate_limit_error code at_capacity, never queued" do
      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        release = false
        upstream.accept do |sock|
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release
          end_chunks(sock)
        end

        app, = make_wait_app(upstream: upstream, registry: wait_registry)
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        second_client = nil

        begin
          first = @task.async { sse_post(first_client, "held") }
          @task.sleep(0.05) until upstream.last_head # first is in flight upstream
          first_response = first.wait
          expect(first_response.status).to eq(200)

          second_client = client_for(proxy_port)
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          second_response = sse_post(second_client, "held")
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

          expect(second_response.status).to eq(429)
          error = JSON.parse(second_response.read).fetch("error")
          expect(error["type"]).to eq("rate_limit_error")
          expect(error["code"]).to eq("at_capacity")
          expect(elapsed).to be < 1

          release = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")
          await_zero_generations
        ensure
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

  # ── The guarded hold: immediate 200, keepalives, byte-identical stream ─────

  describe "a held request (wait_depth 2)" do
    it "returns 200 immediately, keeps alive during the hold, then streams byte-identically" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        all_events = fixture("oai_s.txt").split(/(?<=\n\n)/).reject(&:empty?)
        release = [false]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        upstream.accept do |sock|
          sse_headers(sock)
          all_events.first(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release[0]
          end_chunks(sock)
        end
        upstream.accept do |sock|
          sse_headers(sock)
          all_events.first(2).each { |event| http_chunk(sock, event) }
          end_chunks(sock)
        end

        app, = make_wait_app(upstream: upstream, registry: wait_registry(wait_depth: 2))
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        held_client  = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          # Capacity is full (max_streams 1): the second request is HELD —
          # its 200 + SSE headers return immediately (TTFB clocks satisfied).
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          held_response = sse_post(held_client, "held")
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
          expect(held_response.status).to eq(200)
          expect(held_response.headers["content-type"]).to include("text/event-stream")
          expect(elapsed).to be < 1

          # The hold is keepalive-visible, never silent: the pump's first
          # output during the hold is a `: keepalive` comment, and the queue
          # gauge tracks the waiter.
          first_chunk = held_response.body.read
          expect(first_chunk).to eq(": keepalive\n\n")
          expect(wait_depth_gauge).to eq(1)

          # Releasing the first stream frees the slot; the head waiter's
          # token is minted inside the gate and its stream continues exactly
          # as the immediate path would have pumped the same upstream script.
          release[0] = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")

          normalizer = SpaceInferenceGateway::OaiNormalizer.new(
            advertised_model:   "held",
            supports_reasoning: true,
          )
          body = read_all(held_response, prior: first_chunk)
          expect(body).to end_with("data: [DONE]\n\n")
          expect(body.gsub(": keepalive\n\n", ""))
            .to eq(normalizer.normalize_stream_to_sse(all_events.first(2).join))

          expect(admissions("admitted")).to eq(1)
          expect(SpaceInferenceGateway::Metrics::WAIT_HOLD_SECONDS.get["+Inf"]).to eq(1)
          await_zero_generations
        ensure
          release[0] = true
          first_client.close
          held_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end

    it "a third request beyond the queue depth is refused 429 at_capacity promptly" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        release = false
        upstream.accept do |sock|
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release
          end_chunks(sock)
        end
        # Serves the held request once it is granted.
        upstream.accept do |sock|
          sse_headers(sock)
          events(2).each { |event| http_chunk(sock, event) }
          end_chunks(sock)
        end

        app, = make_wait_app(upstream: upstream, registry: wait_registry(wait_depth: 1))
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client  = client_for(proxy_port)
        second_client = client_for(proxy_port)
        third_client  = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          held_response = sse_post(second_client, "held")
          expect(held_response.status).to eq(200) # held, not refused
          expect(wait_depth_gauge).to eq(1)

          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          third_response = sse_post(third_client, "held")
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
          expect(third_response.status).to eq(429)
          expect(JSON.parse(third_response.read).dig("error", "code")).to eq("at_capacity")
          expect(elapsed).to be < 1

          release = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")
          expect(read_all(held_response)).to end_with("data: [DONE]\n\n")
          await_zero_generations
        ensure
          release = true
          first_client.close
          second_client.close
          third_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── Abandon: client close while waiting ────────────────────────────────────

  describe "abandon (client close while held)" do
    it "removes the waiter from the queue, mints nothing, leaves the first stream untouched" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        contacted = [false]
        release = [false]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        upstream.accept do |sock|
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release[0]
          end_chunks(sock)
        end
        # The held request must NEVER open a connection: if the abandoned
        # waiter were still granted after the abandon, this script fires.
        upstream.accept do |sock|
          contacted[0] = true
          sse_headers(sock)
          @task.sleep(60)
        end

        app, = make_wait_app(upstream: upstream, registry: wait_registry(wait_depth: 2))
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        held_client  = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          held_response = sse_post(held_client, "held")
          expect(held_response.status).to eq(200)
          expect(wait_depth_gauge).to eq(1)

          # Downstream vanish mid-hold (kill -9 shape): response then client.
          held_response.close
          held_client.close

          @task.with_timeout(5) do
            @task.sleep(0.05) until wait_depth_gauge.zero?
          end
          expect(admissions("abandoned")).to eq(1)
          expect(contacted[0]).to be false # no token minted, no upstream touched

          release[0] = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")
          await_zero_generations
        ensure
          release[0] = true
          first_response&.close
          held_response&.close
          first_client.close
          held_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── Drain: every engine teardown empties the queue ─────────────────────────

  describe "drain (unload while held)" do
    it "ends every held stream with the silent mid-stream shape and counts drained" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        contacted = [false]
        release = [false]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        upstream.accept do |sock|
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release[0]
          end_chunks(sock)
        end
        # The held request must never be granted past a teardown: if the
        # drain missed it, this script fires.
        upstream.accept do |sock|
          contacted[0] = true
          sse_headers(sock)
          @task.sleep(60)
        end

        app, controller = make_wait_app(upstream: upstream, registry: wait_registry(wait_depth: 2))
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        held_client  = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          held_response = sse_post(held_client, "held")
          expect(held_response.status).to eq(200)
          expect(wait_depth_gauge).to eq(1)

          # Engine teardown: unload drains the queue; the held stream —
          # already 200'd — simply ends (silent EOF, no new error kind).
          expect(controller.unload).to be_success

          body = read_all(held_response)
          expect(body).not_to include("data:")
          expect(contacted[0]).to be false
          expect(admissions("drained")).to eq(1)
          expect(wait_depth_gauge).to eq(0)

          release[0] = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")
          await_zero_generations
        ensure
          release[0] = true
          first_client.close
          held_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── The wait_timeout_s valve ───────────────────────────────────────────────

  describe "the wait_timeout_s valve" do
    it "expires a hold past its budget: the stream ends silently and counts expired" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        release = [false]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        upstream.accept do |sock|
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release[0] # first stream stalls well past the valve
          end_chunks(sock)
        end

        app, = make_wait_app(
          upstream: upstream,
          registry: wait_registry(wait_depth: 2, wait_timeout_s: 1),
        )
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        held_client  = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          held_response = sse_post(held_client, "held")
          expect(held_response.status).to eq(200)

          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          body = read_all(held_response)
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

          expect(elapsed).to be >= 0.9 # bounded by the 1 s valve, not cut short
          expect(body).not_to include("data:") # silent end — keepalives only
          expect(admissions("expired")).to eq(1)
          expect(wait_depth_gauge).to eq(0)

          # Wind the first stream down inside the example so no task leaks.
          release[0] = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")
          await_zero_generations
        ensure
          # response.close before client.close (the kill -9 discipline): a
          # partially-read response leaves its connection busy in the
          # client's pool, and Client#close's wait_until_free is a native
          # wait that would freeze the whole reactor.
          release[0] = true
          first_response&.close
          held_response&.close
          first_client.close
          held_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── Single-flight boundaries: non-stream and swap ──────────────────────────

  describe "non-stream requests never wait (waiting is SSE-only)" do
    it "a buffered request at capacity gets the prompt 429 at_capacity" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        release = [false]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        upstream.accept do |sock|
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release[0]
          end_chunks(sock)
        end

        app, = make_wait_app(upstream: upstream, registry: wait_registry(wait_depth: 2))
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client  = client_for(proxy_port)
        buffer_client = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          buffered = sse_post(buffer_client, "held", stream: false)
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

          expect(buffered.status).to eq(429)
          expect(JSON.parse(buffered.read).dig("error", "code")).to eq("at_capacity")
          expect(elapsed).to be < 1
          expect(wait_depth_gauge).to eq(0) # never enqueued

          # Wind the first stream down inside the example so no task leaks.
          release[0] = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")
          await_zero_generations
        ensure
          release[0] = true
          first_response&.close
          buffered&.close
          first_client.close
          buffer_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end

    it "a swap is refused :busy while a waiter is queued" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        release = [false]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        upstream.accept do |sock|
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release[0]
          end_chunks(sock)
        end
        # Never contacted while the waiter stays queued; if a grant raced
        # the teardown, this keeps the hold task's open off a scriptless
        # upstream.
        upstream.accept do |sock|
          sse_headers(sock)
          @task.sleep(60)
        end

        app, controller = make_wait_app(upstream: upstream, registry: wait_registry(wait_depth: 2))
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        held_client  = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          held_response = sse_post(held_client, "held")
          expect(held_response.status).to eq(200)
          expect(wait_depth_gauge).to eq(1)

          swap = controller.ensure_active("other")
          expect(swap).to be_failure
          expect(swap.failure).to eq(:busy)

          # Abandon the waiter BEFORE releasing the first stream, so the
          # release finds an empty queue and grants nothing — the wind-down
          # stays task-clean.
          held_response.close
          held_client.close
          @task.with_timeout(5) do
            @task.sleep(0.05) until wait_depth_gauge.zero?
          end
          expect(admissions("abandoned")).to eq(1)

          release[0] = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")
          await_zero_generations
        ensure
          release[0] = true
          first_response&.close
          held_response&.close
          first_client.close
          held_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end

  # ── Post-admission: the opened held stream is a full citizen ───────────────

  describe "client close after admission" do
    it "cancels the upstream (the engine's cancel signal) and releases the token exactly once" do
      stub_const("SpaceInferenceGateway::App::KEEPALIVE_INTERVAL", 0.2)

      @task.with_timeout(15) do
        SpaceInferenceGateway::Metrics.reset_all
        socks = []
        release = [false]

        upstream = FakeUpstreamServer::RawUpstream.new(@task)
        upstream.accept do |sock|
          socks << sock
          sse_headers(sock)
          events(1).each { |event| http_chunk(sock, event) }
          @task.sleep(0.05) until release[0]
          end_chunks(sock)
        end
        upstream.accept do |sock|
          socks << sock
          sse_headers(sock)
          events(2).each { |event| http_chunk(sock, event) }
          @task.sleep(60) # the granted held stream stalls — only abandon ends it
        end

        app, controller = make_wait_app(upstream: upstream, registry: wait_registry(wait_depth: 2))
        proxy_port, proxy_task, proxy_bound = boot_proxy(app)
        first_client = client_for(proxy_port)
        held_client  = client_for(proxy_port)

        begin
          first_response = sse_post(first_client, "held")
          expect(first_response.status).to eq(200)
          expect(first_response.body.read).to include("data:")

          held_response = sse_post(held_client, "held")
          expect(held_response.status).to eq(200)

          release[0] = true
          expect(read_all(first_response)).to end_with("data: [DONE]\n\n")

          # Admitted: the hold task opened upstream #2 and its bytes flow
          # (probe — the stream stalls, so never drain it to EOF here).
          expect(probe_until(held_response, "data:")).to include("data:")
          expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(1)

          # Downstream vanish: the opened session closes (the engine's
          # cancel-generation signal) and the minted token is released —
          # exactly once, the gauge never negative.
          held_response.close
          expect(upstream.observe_close(socks[1], timeout: 5)).to be true
          held_client.close

          await_zero_generations
          expect(SpaceInferenceGateway::Metrics::ACTIVE_GENERATIONS.get).to eq(0)
          swap = controller.ensure_active("other")
          expect(swap).to be_success # no leaked slot, swap unbrickable
        ensure
          release[0] = true
          first_client.close
          held_client.close
          proxy_task.stop
          proxy_bound.close
          upstream.stop
        end
      end
    end
  end
end
