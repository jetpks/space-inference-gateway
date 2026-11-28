# frozen_string_literal: true

require "fast/completions"
require_relative "upstream_client"

module SpaceInferenceGateway
  # The streaming completions leg's transport (I06, BRIEF §3): rides
  # fast-completions' raw surface (`Fast::Completions::Client#raw_stream`) —
  # one SSE codec, one wire discipline, shared with pi. The gem parses the
  # upstream wire and yields parsed payloads; this seam feeds them to
  # OaiNormalizer#stream_events_to_sse and writes the normalized downstream
  # SSE bytes into a pipe for StreamBody.
  #
  # The control plane and the buffered non-stream path stay on UpstreamClient
  # — out of the gem's charter by design (streaming-only surface).
  #
  # Timeout mapping (the env semantics are load-bearing, BRIEF §3 — the
  # constants and their sizing rationale live on UpstreamClient):
  #   UPSTREAM_IDLE_TIMEOUT    (1400) → raw inactivity_timeout — re-armed
  #                             after every body chunk, so a stream that keeps
  #                             emitting never times out (prefill-sized gaps OK).
  #   UPSTREAM_HEADERS_TIMEOUT (300)  → raw ttfb_timeout — zombie-child
  #                             detection; also bounds the open gate below.
  #
  # Session isolation (2026-11-28 shakedown): every #open returns a private
  # Session owning its own pipe, drain task, response handle and upstream
  # client. The pre-fix streamer kept one session's state in ivars on the
  # shared instance, so concurrent opens stomped each other — cross-wired
  # pipes, a close that tore down the other stream's client, and a
  # cross-task Client#close that waited on a busy pool (the unbounded
  # "Waiting for ... pool to drain" hang that wedged StreamBody#close and
  # leaked the generation counter). Per-session clients mean one upstream
  # connection per stream; the pool-drain wait is gone entirely — the client
  # is closed only by its own drain task's ensure, after raw_stream's ensure
  # ladder has already released the connection.
  class RawCompletionsStreamer
    # Engine auth (I06): local engines typically serve unauthenticated; an
    # empty token (the default, UPSTREAM_TOKEN unset) omits the authorization
    # header entirely — byte-identical to the pre-adoption streaming wire.
    # Read per instantiation so specs and embedders can pin the env.
    def self.default_token
      ENV.fetch("UPSTREAM_TOKEN", "")
    end

    # The fast client subclass: rides the gem's request seam (0.6.0's private
    # post_raw_body — payload + the ONE POST) to recover the two observables
    # raw_stream's block contract cannot express: the response object itself
    # (needed to abandon the upstream connection on downstream close — the
    # engine's cancel-generation signal) and the moment its status line +
    # headers arrive (the pre-adoption open gate — keepalives must reach pi
    # during prefill silence, BEFORE the first event; pi aborts at its 300s
    # idle timeout, and optiq spends minutes in prefill emitting zero bytes).
    # If a future gem rename removes the seam, this override stops firing and
    # the open gate falls back to the first event: degraded prefill
    # keepalives, never a hang — and the keepalive spec pins the seam.
    class SignallingClient < Fast::Completions::Client
      def initialize(on_response:, **rest)
        super(**rest)
        @on_response = on_response
      end

      private

      def post_raw_body(body, watchdog)
        response = super
        @on_response.call(response)
        response
      end
    end

    # base_url: String or any callable (#call → String), resolved per open —
    # engine swaps change the URL between requests.
    # idle_timeout / headers_timeout: same names and env-derived defaults as
    # UpstreamClient (whose constants carry the sizing rationale).
    # token: UPSTREAM_TOKEN by default; empty/nil omits the authorization
    # header (the raw surface's api_key: nil discipline).
    def initialize(base_url:, token: self.class.default_token,
                   idle_timeout: UpstreamClient::UPSTREAM_IDLE_TIMEOUT,
                   headers_timeout: UpstreamClient::UPSTREAM_HEADERS_TIMEOUT)
      @base_url        = base_url
      @token           = token
      @idle_timeout    = idle_timeout
      @headers_timeout = headers_timeout
    end

    # Opens a streaming completions request on the raw surface. Blocks the
    # calling fiber until the upstream response headers arrive (or a failure
    # raises the raw surface's own error — Fast::Completions::ApiError |
    # TimeoutError | ConnectionError — for the caller to relay), then returns
    # the session handle: #read_io for the downstream SSE pipe, #close to
    # abandon. The drain task keeps normalizing into the pipe after this
    # returns; the terminal "data: [DONE]" always lands, even for an
    # event-free 2xx body. Mid-stream failures (after headers) surface as a
    # silent pipe EOF — the SSE stream, already 200'd, can only end — with
    # the inactivity timeout observable in /metrics.
    def open(body_str, normalizer:, observer: nil)
      Session.new(
        base_url:       "#{resolve_base_url.chomp("/")}/v1",
        token:          @token,
        idle_timeout:   @idle_timeout,
        headers_timeout: @headers_timeout,
      ).open(body_str, normalizer: normalizer, observer: observer)
    end

    private

    def resolve_base_url
      @base_url.respond_to?(:call) ? @base_url.call : @base_url
    end

    # One per stream. Holds the pipe, the drain task, the captured response
    # and the per-stream upstream client — nothing here is shared between
    # concurrent streams. All state lives on the session; the streamer above
    # is stateless configuration.
    class Session
      def initialize(base_url:, token:, idle_timeout:, headers_timeout:)
        # The per-stream upstream client: one connection per stream, built
        # here (cheap — no socket until the POST) so the signalling callback
        # can bind to THIS session from the start.
        @client = SignallingClient.new(
          base_url:    base_url,
          api_key:     token.to_s.empty? ? nil : token,
          on_response: method(:on_upstream_response),
        )
        @idle_timeout = idle_timeout
        @headers_timeout = headers_timeout
        @closed         = false
        @started        = false
        @response       = nil
      end

      # (docstring carried from the pre-session streamer — the contract is
      # unchanged, only the state ownership is.)
      def open(body_str, normalizer:, observer: nil)
        @read_io, @write_io = IO.pipe
        @notification = Async::Notification.new
        @open_error = nil

        client = @client

        @drain_task = Async::Task.current.async do
          event_source = lambda do |&sink|
            client.raw_stream(body_str, ttfb_timeout: @headers_timeout,
                                        inactivity_timeout: @idle_timeout,) do |item|
              mark_started # belt alongside the headers signal: covers a seam rename
              sink.call(item)
            end
          end
          begin
            normalizer.stream_events_to_sse(event_source, observer: observer) { |chunk| @write_io.write(chunk) }
          rescue StandardError => e
            if @started
              Metrics::UPSTREAM_ERRORS.increment(labels: { status: "504" }) if e.is_a?(Fast::Completions::TimeoutError)
            else
              @open_error = e
              mark_started
            end
          ensure
            @write_io.close unless @write_io.closed?
            # The ONLY place the client is retired: this task's own ensure,
            # on its own unwind — never a foreign task's (the pre-fix
            # StreamBody#close closed the shared client, and Client#close's
            # unbounded wait_until_free on a busy pool hung the whole
            # teardown). But the gem's Client#close is NOT used even here:
            # it drain-WAITS first (wait_until_free — a native condition
            # variable the reactor can neither cancel nor bound, the exact
            # "Waiting for ... pool to drain" wedge seen in the 2026-11-28
            # shakedown), and it never stops the pool's gardener task when
            # interrupted. Instead: retire the idle connections directly
            # (prune never waits on busy ones — the busy connection belongs
            # to THIS task's raw_stream, which has already returned or
            # discarded it by now), then close the now-empty pool — instant,
            # and it stops the gardener.
            Session.retire_client(client)
          end
        end

        @notification.wait
        if @open_error
          close # idempotent: stops the drain task, closes the pipe
          raise @open_error
        end
        self
      end

      # Idempotent teardown, never blocking: stop the drain task first (its
      # cancelled read unwinds raw_stream's own ensure ladder, which cannot
      # drain the body on a cancelled task), then close the captured response
      # — public API, "closes the connection as quickly as possible,
      # discarding the body" — which closes the SOCKET: the
      # downstream-abandon signal the engine relies on to cancel generation.
      # Both pipe ends close last. The client is deliberately NOT retired
      # here: its pool's only connection is either busy in the drain task
      # (which this stop just cancelled) or already released — retiring it
      # from this foreign task is the unbounded pool-drain wait, and the
      # drain task's own ensure owns the client regardless of why it ended
      # (abandon, completion, failure, Falcon task cancellation).
      def close
        return if @closed

        @closed = true
        begin
          @drain_task&.stop
          @response&.close
        ensure
          @write_io.close unless @write_io&.closed?
          @read_io.close unless @read_io&.closed?
        end
      end

      attr_reader :read_io

      # The open gate (I06): unblocks #open exactly once — at upstream 2xx
      # headers receipt (the signalling client), else at the first raw
      # event, else on failure. A non-2xx response never opens the gate:
      # the signalling client captures nothing and raw_stream raises the
      # mapped ApiError immediately after the seam returns; the drain
      # rescue routes it to the open error path, which signals with the
      # error latched.
      def on_upstream_response(response)
        return unless (200...300).cover?(response.status)

        @response = response
        mark_started
      end

      def mark_started
        return if @started

        @started = true
        @notification.signal
      end

      # Non-blocking client retirement (see the drain task's ensure):
      # prune the pool's idle connections, then close the now-empty pool —
      # which also stops the gardener task the pool started for the
      # connection. Never calls Client#close: its wait_until_free is a
      # native condition-variable wait the reactor can neither cancel nor
      # bound — a wedge under stream overlap, and the one place the
      # "Waiting for ... pool to drain" production warnings came from.
      def self.retire_client(client)
        pool = client.pool
        pool.prune(0)
        pool.close
      rescue StandardError
        nil
      end
    end
    private_constant :Session
  end
end
