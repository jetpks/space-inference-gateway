# frozen_string_literal: true

require "async/semaphore"
require "dry/monads"
require_relative "metrics"

module SpaceInferenceGateway
  class ModelController
    include Dry::Monads[:result]

    # Consecutive generation-path failures — no response at all, from either
    # a streaming open (headers-phase timeout) or a buffered call (whole-call
    # timeout) — before restarting the active child. This is the
    # stream-agnostic request-path zombie watchdog (I04, widened I09): a
    # child that accepts TCP and answers /health but whose generate thread
    # has died will hang on every real request regardless of streaming, so
    # both App#open_stream and App#note_generation_outcome feed it. Any
    # response at all (any status, streaming or buffered) resets the count;
    # a stream that already opened and produced output before stalling
    # (mid-stream idle timeout) never touches it — see App::StreamBody.
    ZOMBIE_RESTART_THRESHOLD = Integer(ENV.fetch("ZOMBIE_RESTART_THRESHOLD", "2"))

    # Default per-alias in-flight generation limit (see #reserve_generation).
    DEFAULT_MAX_STREAMS = 1

    attr_reader :registry

    def initialize(registry:, supervisor:)
      @registry            = registry
      @supervisor          = supervisor
      # Generation bookkeeping (2026-11-28 shakedown): a token → alias map,
      # not a bare counter. A counter leaks permanently when a release never
      # fires (client gone mid-stream, wedged teardown); a token set is
      # self-healing — every engine teardown (unload, stop, zombie restart)
      # clears it (a killed child has no generations), and a late release of
      # a cleared token is a no-op instead of driving the count negative.
      # Swap-busy is "the set is non-empty"; per-alias admission is "the
      # set has reached the alias's max_streams".
      @generations         = {}
      @generation_seq      = 0
      @zombie_streak       = 0
      # Serializes every engine-transition decision (active/busy check +
      # swap + generation reservation) so they are atomic with respect to
      # each other — the fix for both the swap TOCTOU (AC1) and the
      # cross-alias busy-guard race (AC2): a concurrent decision can only run
      # once the previous one (including its reservation, when it makes one)
      # has fully completed.
      @transition_gate = Async::Semaphore.new(1)
    end

    def active_alias   = @supervisor.active_alias
    def child_pid      = @supervisor.pid
    def child_running? = @supervisor.running?

    def models_list
      @registry.aliases.map do |a|
        { "id" => a, "object" => "model", "created" => 0, "owned_by" => "local" }
      end
    end

    def active_mode
      entry    = @registry.resolve(@supervisor.active_alias)
      supports = entry ? entry[:supports_reasoning] != false : true
      { supports_reasoning: supports }
    end

    def base_url
      @supervisor.base_url
    end

    # Lazy auto-swap on the request's `model` field, reserving a generation
    # slot atomically with the active/busy decision (AC2). Real clients
    # (Claude Code, opencode) send their own model names, not our registry
    # aliases, so an unknown/nil name must still be served: keep whatever is
    # already running, else start the default. A known alias swaps to it.
    def ensure_active_if_known(alias_name)
      return ensure_active(alias_name, reserve: true) if alias_name && @registry.resolve(alias_name)

      @transition_gate.acquire { ensure_running_default(reserve: true) }
    end

    # Explicit load — Failure(:unknown_model) for unregistered aliases.
    # reserve: true additionally counts a generation atomically with the
    # decision (used via #ensure_active_if_known above, for the request
    # path); POST /v1/load is a pure control-plane operation with no
    # generation to follow, so it uses the default reserve: false.
    def ensure_active(alias_name, reserve: false)
      return Failure(:unknown_model) unless @registry.resolve(alias_name)

      @transition_gate.acquire { ensure_active_locked(alias_name, reserve: reserve) }
    end

    # Stop the supervisor; return UNLOAD_RESPONSE-shaped Success. The killed
    # child's in-flight generations are dead — their bookkeeping goes with it
    # (any late release of a cleared token is a no-op, never a decrement).
    def unload(provided_path = nil)
      entry = @registry.resolve(@supervisor.active_alias)
      path  = entry&.fetch(:gguf, nil) || entry&.fetch(:model_path, nil) || provided_path.to_s
      @transition_gate.acquire do
        @supervisor.stop
        clear_generations
      end
      Metrics::SWAP_RESULTS.increment(labels: { operation: "unload", result: "success" })
      Success({ "status" => "unloaded", "model_path" => path })
    end

    # Tears down the running engine for process shutdown (SIGTERM/SIGINT —
    # see bin/space-inference-gateway).
    def stop_engine
      @transition_gate.acquire do
        @supervisor.stop
        clear_generations
      end
    end

    # Synthesize readiness from supervisor state (LOAD_PROGRESS-schema-valid).
    def fetch_load_progress
      if @supervisor.running?
        Success({ "phase" => "ready", "bytes_loaded" => 0, "bytes_total" => 0, "fraction" => 1.0 })
      else
        Success({ "phase" => nil, "bytes_loaded" => 0, "bytes_total" => 0, "fraction" => 0.0 })
      end
    end

    # Reserves a generation slot against alias_name (default: the active
    # child). Returns the token the caller must hand to #end_generation —
    # exactly once; a double release is a no-op.
    def begin_generation(alias_name = @supervisor.active_alias)
      @generation_seq += 1
      @generations[@generation_seq] = alias_name
      Metrics::ACTIVE_GENERATIONS.set(@generations.size)
      @generation_seq
    end

    # Releases the slot reserved by #begin_generation. Idempotent: a token
    # already released or cleared by an engine teardown is a no-op, so a
    # racing StreamBody#close can never drive the gauge negative. (key? first,
    # then delete — Hash#delete returns the deleted VALUE, which is falsy for a
    # nil alias reservation and would masquerade as "not found"; and with no
    # checkpoint between them the pair is atomic in the reactor.)
    def end_generation(token)
      return unless @generations.key?(token)

      @generations.delete(token)
      Metrics::ACTIVE_GENERATIONS.set(@generations.size)
    end

    # with_generation for callers that bracket the pair themselves (the
    # buffered test-seam path): reserves, yields, releases.
    def with_generation(alias_name = @supervisor.active_alias)
      token = begin_generation(alias_name)
      yield
    ensure
      end_generation(token)
    end

    # Resets the zombie-failure streak — any generation that receives a real
    # response, streaming (any status) or buffered (any status other than a
    # synthesized connection timeout), counts as evidence the child is alive.
    def note_generation_success
      @zombie_streak = 0
    end

    # Counts a generation-path failure — a streaming open that never
    # received headers, or a buffered call that timed out before a response
    # arrived. At ZOMBIE_RESTART_THRESHOLD consecutive occurrences, restarts
    # the active child directly through the supervisor's stop->spawn->
    # readiness machinery — bypassing the :busy guard, since a zombied child
    # dooms any in-flight generations anyway. The streak resets immediately
    # (before the restart's own await), so concurrent failures racing to the
    # threshold cannot stack restarts. A no-op if no child is running — the
    # lazy ensure-active path owns that case.
    def note_generation_failure
      return unless @supervisor.running?

      @zombie_streak += 1
      return if @zombie_streak < ZOMBIE_RESTART_THRESHOLD

      @zombie_streak = 0
      @transition_gate.acquire { restart_active_engine }
    end

    private

    def ensure_running_default(reserve:)
      if @supervisor.running?
        return reserve ? reserve_generation(@supervisor.active_alias) : Success(nil)
      end

      ensure_active_locked(@registry.default_alias, reserve: reserve)
    end

    # Runs inside @transition_gate: the active/busy decision, the transition,
    # and (when reserving) the generation count are atomic with respect to
    # every other decision. This closes the TOCTOU where a concurrent
    # cross-alias swap, admitted while nothing had been counted yet, would
    # only re-validate busy-ness at admission time and could still kill an
    # engine that gained a real generation while it waited its turn.
    def ensure_active_locked(alias_name, reserve:)
      if @supervisor.active_alias == alias_name && @supervisor.running?
        return reserve ? reserve_generation(alias_name) : Success(nil)
      end
      return Failure(:busy) unless @generations.empty?

      result = map_supervisor_result(@supervisor.swap(to: alias_name))
      record_swap_metric("load", result)
      return result if result.failure?

      reserve ? reserve_generation(alias_name) : Success(nil)
    end

    # Reserves a generation slot against alias_name, refusing at the alias's
    # in-flight limit (registry max_streams, default 1). Runs inside the
    # transition gate, so the capacity decision + reservation are atomic
    # with the active/busy/swap decision. Admission is the 2026-11-28 fix
    # for the silent-queue hang: a request that would overlap beyond the
    # alias's limit gets a prompt Failure(:overloaded) → HTTP 429, never a
    # wait behind the live stream. Swaps require an empty set (above), so
    # every live reservation is against the active alias — the set size IS
    # the per-alias count.
    def reserve_generation(alias_name)
      return Failure(:overloaded) if @generations.size >= max_streams_for(alias_name)

      Success(begin_generation(alias_name))
    end

    def max_streams_for(alias_name)
      entry = @registry.resolve(alias_name)
      (entry && entry[:max_streams]) || DEFAULT_MAX_STREAMS
    end

    # Engine teardown kills the child; its in-flight generations die with
    # it and their slots are released here. Late #end_generation calls for
    # cleared tokens are no-ops.
    def clear_generations
      @generations.clear
      Metrics::ACTIVE_GENERATIONS.set(0)
    end

    def restart_active_engine
      alias_name = @supervisor.active_alias
      clear_generations # the restarted child's in-flight generations are dead
      result = map_supervisor_result(@supervisor.swap(to: alias_name))
      record_swap_metric("zombie_restart", result)
      Metrics::CHILD_ZOMBIE_RESTARTS.increment
      result
    end

    def record_swap_metric(operation, result)
      label = result.success? ? "success" : result.failure.to_s
      Metrics::SWAP_RESULTS.increment(labels: { operation: operation, result: label })
    end

    def map_supervisor_result(result)
      return Success() if result.success?

      case result.failure
      when :readiness_timeout then Failure(:timeout)
      when :unknown_model     then Failure(:unknown_model)
      else                         Failure(:upstream_error)
      end
    end
  end
end
