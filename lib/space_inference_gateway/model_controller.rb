# frozen_string_literal: true

require "async/condition"
require "async/semaphore"
require "dry/monads"
require_relative "metrics"

module SpaceInferenceGateway
  # Grown by I11's wait-queue machinery (reserve_or_wait, the per-alias
  # FIFO queue, mint-on-release inside the gate, drain-on-teardown) —
  # features, not drift.
  class ModelController # rubocop:disable Metrics/ClassLength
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

    # Wait-queue defaults (I11). wait_depth 0 means the alias never queues:
    # a capacity overflow stays the prompt 429 it has been since the
    # 2026-11-28 shakedown — byte-identical behavior for every alias that
    # doesn't opt in. wait_timeout_s bounds every hold (900 s bounds a whole
    # hold, not a turn — see the registry validation comment).
    DEFAULT_WAIT_DEPTH = 0
    DEFAULT_WAIT_TIMEOUT_S = 900

    # A queued streaming request (I11): the handle #reserve_or_wait returns
    # instead of a token. `state` transitions — all INSIDE the transition
    # gate — are the verdict of the wait: :waiting (queued, FIFO), :granted
    # (a token was minted and the condition signalled), :abandoned (the
    # client closed while waiting), :drained (engine teardown emptied the
    # queue), :expired (the wait_timeout_s valve fired). A woken hold task
    # reads `state` to decide between opening the upstream and ending the
    # already-200'd stream as a silent EOF.
    Waiter = Struct.new(
      :alias_name, :condition, :state, :token, :timeout_s, :enqueued_at,
      keyword_init: true,
    )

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
      # Wait-queue bookkeeping (I11): per-alias FIFO of streaming requests
      # held beyond max_streams (each alias's wait_depth bounds its queue).
      # The queue only ORDERS — the transition gate GRANTS: every release
      # (end_generation) mints the head waiter's token inside the gate, so
      # the freed-between-429-and-enqueue race is closed by construction.
      @wait_queues = {}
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

    # The streaming leg's admission decision (I11, frozen seam name). Runs
    # INSIDE the transition gate, after the active/busy/swap decision:
    # capacity available → Success(token) — the immediate path, byte-identical
    # to the pre-queue behavior; capacity overflow with the alias's queue
    # below its wait_depth → Success(Waiter) — enqueued FIFO, per alias;
    # beyond that → Failure(:overloaded), the prompt 429. A swap refusal
    # (:busy) is NOT queueable — the queue holds requests for the alias that
    # is already serving. The wait itself happens OUTSIDE the gate, in the
    # request's hold task — only these state transitions take the gate, so a
    # waiting hold task never blocks the reactor or the gate.
    def reserve_or_wait(alias_name)
      @transition_gate.acquire do
        known = alias_name && @registry.resolve(alias_name)
        result =
          if known
            ensure_active_locked(alias_name, reserve: true)
          else
            ensure_running_default(reserve: true)
          end

        if result.failure? && result.failure == :overloaded
          # The queue is keyed by the alias whose capacity overflowed: the
          # named alias when known, else the active alias the unknown name
          # was served by (the only case an unknown name can overflow — see
          # ensure_running_default).
          enqueue_waiter(known ? alias_name : @supervisor.active_alias)
        else
          result
        end
      end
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
    #
    # I11: the release now ALSO mints the head waiter's token and signals
    # it, INSIDE the gate — atomic with the release, so a slot freed between
    # a 429 and an enqueue can never be handed to a new arrival ahead of the
    # queued order (the freed-between-429-and-enqueue race is closed by
    # construction). The gate acquisition is what makes this atomic; every
    # release path — StreamBody#close, the failure ladders, WaitBody#close —
    # funnels through here.
    def end_generation(token)
      @transition_gate.acquire { release_generation(token) }
    end

    # A waiter abandon (C5): WaitBody#close while the request is still
    # waiting removes it from the queue and signals it — INSIDE the gate; no
    # token is minted; the queue shrinks. Idempotent: only a still-waiting
    # waiter is removable, so a race with a grant or a teardown drain lands
    # here as a no-op.
    def abandon_waiter(waiter)
      @transition_gate.acquire { remove_waiter(waiter, :abandoned) }
    end

    # The wait_timeout_s valve (C6): an expired waiter is removed and
    # signalled expired — same shape and idempotency as the abandon.
    def expire_waiter(waiter)
      @transition_gate.acquire { remove_waiter(waiter, :expired) }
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
      # I11: a swap is refused :busy while any waiters are queued, exactly
      # as while generations are in flight — the queue is the active alias's
      # admission state, and a swap would strand its waiters against a
      # different child.
      return Failure(:busy) unless @generations.empty? && no_waiters_queued?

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

    # ── The wait queue (I11) ──────────────────────────────────────────────

    # Enqueues a FIFO waiter for alias_name, or refuses :overloaded once the
    # alias's wait_depth is reached (the default-0 case never enqueues: the
    # refusal is byte-identical to the pre-queue behavior). Runs INSIDE the
    # gate, called from #reserve_or_wait on a capacity overflow.
    def enqueue_waiter(alias_name)
      queue = (@wait_queues[alias_name] ||= [])
      return Failure(:overloaded) if queue.size >= wait_depth_for(alias_name)

      waiter = Waiter.new(
        alias_name:  alias_name,
        condition:   Async::Condition.new,
        state:       :waiting,
        token:       nil,
        timeout_s:   wait_timeout_for(alias_name),
        enqueued_at: Process.clock_gettime(Process::CLOCK_MONOTONIC),
      )
      queue.push(waiter)
      set_wait_queue_depth
      Success(waiter)
    end

    # Mints the head waiter's token and signals it — runs INSIDE the gate,
    # from the release path (see #end_generation). Loops while capacity
    # remains so a multi-slot alias (max_streams > 1) grants every waiter a
    # batch release frees. A signal with no waiter still listening (the hold
    # task was cancelled a moment earlier) is a no-op, and the minted token
    # is released by that task's ensure ladder — idempotent either way.
    def grant_head_waiters(alias_name)
      queue = @wait_queues[alias_name]
      return unless queue

      while @generations.size < max_streams_for(alias_name) && !queue.empty?
        waiter = queue.shift
        waiter.token = begin_generation(alias_name)
        waiter.state = :granted
        observe_wait_outcome(waiter, "admitted")
        waiter.condition.signal
      end
      set_wait_queue_depth
    end

    # Removes a still-waiting waiter with the given terminal outcome
    # (abandoned | expired). Runs INSIDE the gate (see #abandon_waiter /
    # #expire_waiter). The signal wakes the hold task only to find its
    # waiter no longer :granted — it ends the stream as a silent EOF.
    def remove_waiter(waiter, outcome)
      return if waiter.state != :waiting

      @wait_queues[waiter.alias_name]&.delete(waiter)
      waiter.state = outcome
      observe_wait_outcome(waiter, outcome)
      set_wait_queue_depth
      waiter.condition.signal
    end

    # Every clear_generations call site drains every queue (C3). Runs INSIDE
    # the gate.
    def drain_wait_queues
      @wait_queues.each_value do |queue|
        until queue.empty?
          waiter = queue.shift
          waiter.state = :drained
          observe_wait_outcome(waiter, "drained")
          waiter.condition.signal
        end
      end
      set_wait_queue_depth
    end

    # The admissions counter's four outcome labels are exactly
    # admitted/abandoned/drained/expired (D5); the hold-seconds histogram is
    # observed at every wait outcome.
    def observe_wait_outcome(waiter, outcome)
      Metrics::WAIT_ADMISSIONS.increment(labels: { outcome: outcome })
      Metrics::WAIT_HOLD_SECONDS.observe(
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - waiter.enqueued_at,
      )
    end

    def set_wait_queue_depth
      Metrics::WAIT_QUEUE_DEPTH.set(@wait_queues.values.sum(&:size))
    end

    def no_waiters_queued?
      @wait_queues.all? { |_, queue| queue.empty? }
    end

    def wait_depth_for(alias_name)
      entry = @registry.resolve(alias_name)
      (entry && entry[:wait_depth]) || DEFAULT_WAIT_DEPTH
    end

    def wait_timeout_for(alias_name)
      entry = @registry.resolve(alias_name)
      (entry && entry[:wait_timeout_s]) || DEFAULT_WAIT_TIMEOUT_S
    end

    # The release proper, always called from INSIDE the transition gate:
    # #end_generation wraps it in the gate, and the gate-internal paths
    # (clear_generations) share the no-reentrancy discipline. See
    # #end_generation for the idempotency law and the mint-on-release
    # extension.
    def release_generation(token)
      return unless @generations.key?(token)

      alias_name = @generations[token]
      @generations.delete(token)
      Metrics::ACTIVE_GENERATIONS.set(@generations.size)
      grant_head_waiters(alias_name)
    end

    # Engine teardown kills the child; its in-flight generations die with
    # it and their slots are released here. Late #end_generation calls for
    # cleared tokens are no-ops. I11: the teardown also DRAINS every queue —
    # the killed child's waiters are as dead as its generations. Each waiter
    # is signalled drained and its already-200'd held stream ends with the
    # existing mid-stream failure shape (silent EOF, wire item A3), counted
    # with the `drained` outcome label. Runs INSIDE the gate (every call
    # site: unload, stop_engine, zombie restart), so this is the private
    # release path — never #end_generation, which would re-acquire the gate
    # and deadlock the non-reentrant semaphore.
    def clear_generations
      @generations.clear
      Metrics::ACTIVE_GENERATIONS.set(0)
      drain_wait_queues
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
