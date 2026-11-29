# frozen_string_literal: true

LLAMACPP_FIXTURE_PATH = File.expand_path("../fixtures/llamacpp", __dir__)

def llamacpp_fixture(name)
  File.read(File.join(LLAMACPP_FIXTURE_PATH, name))
end

def llamacpp_fixture_json(name)
  JSON.parse(llamacpp_fixture(name))
end

RSpec.describe SpaceInferenceGateway::OaiNormalizer do
  subject(:normalizer) { described_class.new(advertised_model: "test-model") }

  let(:oai_ns_fixture) { fixture_json("oai_ns.json") }
  let(:oai_s_fixture)  { fixture("oai_s.txt") }

  # ── AC1: Reasoning lift, non-stream ──────────────────────────────────────
  describe "#normalize — AC1" do
    let(:result) { normalizer.normalize(oai_ns_fixture) }

    it "removes <think> and </think> from content" do
      content = result.dig("choices", 0, "message", "content")
      expect(content).not_to include("<think>")
      expect(content).not_to include("</think>")
    end

    it "places think text in reasoning_content" do
      rc = result.dig("choices", 0, "message", "reasoning_content")
      expect(rc).to be_a(String)
      expect(rc).not_to be_empty
    end

    it "reasoning_content contains actual think text" do
      rc = result.dig("choices", 0, "message", "reasoning_content")
      expect(rc).to include("Method")
    end

    it "visible content is non-empty" do
      content = result.dig("choices", 0, "message", "content")
      expect(content).not_to be_nil
      expect(content).not_to be_empty
    end
  end

  # ── AC2: Field conformance, non-stream ───────────────────────────────────
  describe "#normalize — AC2" do
    let(:result) { normalizer.normalize(oai_ns_fixture) }

    it "advertises the configured model name, not the full path" do
      expect(result["model"]).to eq("test-model")
      expect(result["model"]).not_to include("/")
    end

    it "validates against OAI_COMPLETION schema" do
      schema_result = SpaceInferenceGateway::Schemas::OAI_COMPLETION.call(result)
      expect(schema_result).to be_success
    end

    it "contains no diffusion_frame keys at top level" do
      SpaceInferenceGateway::Schemas::DIFFUSION_BANNED_KEYS.each do |key|
        expect(result.keys).not_to include(key),
                                   "expected result not to contain key #{key.inspect}"
      end
    end

    it "schema to_h strips any banned keys" do
      payload = result.merge("type" => "diffusion_frame", "block" => 0, "step" => 0, "total" => 48, "text" => "noise")
      stripped = SpaceInferenceGateway::Schemas::OAI_COMPLETION.call(payload).to_h
      SpaceInferenceGateway::Schemas::DIFFUSION_BANNED_KEYS.each do |key|
        expect(stripped.keys).not_to include(key)
      end
    end
  end

  # ── AC3: Streaming diffusion reconstruction (OpenAI) ─────────────────────
  describe "#normalize_stream_chunks — AC3" do
    let(:chunks) { normalizer.normalize_stream_chunks(oai_s_fixture) }

    it "(a) all chunks validate strict chat.completion.chunk — no diffusion extras" do
      chunks.each do |chunk|
        SpaceInferenceGateway::Schemas::DIFFUSION_BANNED_KEYS.each do |key|
          expect(chunk.keys).not_to include(key),
                                    "chunk contains banned key #{key.inspect}: #{chunk.inspect}"
        end

        schema_result = SpaceInferenceGateway::Schemas::OAI_CHUNK.call(chunk)
        expect(schema_result).to be_success,
                                 "chunk failed schema validation: #{schema_result.errors.to_h.inspect}\nchunk=#{chunk.inspect}"
      end
    end

    it "(b) concatenated delta.content EQUALS final denoised visible answer with <think> removed" do
      content_text = chunks.filter_map { |c| c.dig("choices", 0, "delta", "content") }.join
      # Exact equality against the visible text following </think> in oai_s.txt chunks
      # (id chatcmpl-427f8b35d748, the two trailing autoregressive deltas)
      expect(content_text).to eq("Thought: I will greet the user.\n\nHi!")
    end

    it "(c) think text is delivered via delta.reasoning_content" do
      reasoning_chunks = chunks.select { |c| c.dig("choices", 0, "delta", "reasoning_content") }
      expect(reasoning_chunks).not_to be_empty
      thinking_text = reasoning_chunks.map { |c| c.dig("choices", 0, "delta", "reasoning_content") }.join
      expect(thinking_text).not_to be_empty
    end

    it "(d) one consistent id across all chunks" do
      ids = chunks.map { |c| c["id"] }.uniq
      expect(ids.length).to eq(1)
    end

    it "(d) advertised model across all chunks" do
      models = chunks.map { |c| c["model"] }.uniq
      expect(models).to eq(["test-model"])
    end

    it "(d) model is advertised name, not full path" do
      chunks.each do |c|
        expect(c["model"]).not_to include("/")
      end
    end
  end

  describe "#normalize_stream_to_sse — AC3(e)" do
    let(:sse_output) { normalizer.normalize_stream_to_sse(oai_s_fixture) }

    it "(e) stream ends with data: [DONE]" do
      expect(sse_output.strip).to end_with("data: [DONE]")
    end

    it "each data: line parses as valid JSON (except [DONE])" do
      sse_output.lines.each do |line|
        next unless line.strip.start_with?("data:")

        raw = line.strip.sub(/\Adata:\s*/, "")
        next if raw == "[DONE]"

        expect { JSON.parse(raw) }.not_to raise_error
      end
    end
  end

  # ── AC6: Normal (non-diffusion) autoregressive stream ────────────────────
  describe "#normalize_stream_chunks — AC6 autoregressive passthrough" do
    let(:ar_stream) { fixture("oai_ar_s.txt") }
    let(:chunks)    { normalizer.normalize_stream_chunks(ar_stream) }

    it "all chunks pass strict schema" do
      chunks.each do |chunk|
        result = SpaceInferenceGateway::Schemas::OAI_CHUNK.call(chunk)
        expect(result).to be_success, "failed: #{result.errors.to_h.inspect}"
      end
    end

    it "no banned diffusion keys present" do
      chunks.each do |chunk|
        SpaceInferenceGateway::Schemas::DIFFUSION_BANNED_KEYS.each do |key|
          expect(chunk.keys).not_to include(key)
        end
      end
    end

    it "uses advertised model" do
      expect(chunks.map { |c| c["model"] }.uniq).to eq(["test-model"])
    end
  end

  # ── AC6: Non-reasoning response passthrough ───────────────────────────────
  describe "#normalize — AC6 non-reasoning passthrough" do
    let(:no_chain) { fixture_json("oai_nochain.json") }
    let(:result)   { normalizer.normalize(no_chain) }

    it "content passes through unchanged" do
      original = no_chain.dig("choices", 0, "message", "content")
      expect(result.dig("choices", 0, "message", "content")).to eq(original)
    end

    it "no reasoning_content key when no think tags" do
      expect(result.dig("choices", 0, "message")).not_to have_key("reasoning_content")
    end

    it "validates against schema" do
      expect(SpaceInferenceGateway::Schemas::OAI_COMPLETION.call(result)).to be_success
    end
  end

  # ── AC-O1: Non-stream real llama.cpp fixture — upstream reasoning_content consumed ─
  describe "#normalize — AC-O1 real llama.cpp non-stream" do
    let(:upstream) { llamacpp_fixture_json("oai_ns_complete_real.json") }
    let(:llama_normalizer) { described_class.new(advertised_model: "test-model", reasoning_field: "reasoning_content") }
    let(:result) { llama_normalizer.normalize(upstream) }

    it "validates OAI_COMPLETION schema" do
      expect(SpaceInferenceGateway::Schemas::OAI_COMPLETION.call(result)).to be_success
    end

    it "reasoning_content present and byte-equal to upstream" do
      expected = upstream.dig("choices", 0, "message", "reasoning_content")
      expect(result.dig("choices", 0, "message", "reasoning_content")).to eq(expected)
    end

    it "content byte-equal to upstream content" do
      expected = upstream.dig("choices", 0, "message", "content")
      expect(result.dig("choices", 0, "message", "content")).to eq(expected)
    end

    it "model is advertised alias, not gguf path" do
      expect(result["model"]).to eq("test-model")
      expect(result["model"]).not_to start_with("/")
    end

    it "no top-level timings key" do
      expect(result.keys).not_to include("timings")
    end

    it "usage carries the flat fields plus the forwarded details (I11 S6)" do
      expect(result["usage"].keys.sort).to eq(%w[completion_tokens prompt_tokens prompt_tokens_details total_tokens])
      expect(result.dig("usage", "prompt_tokens_details")).to eq({ "cached_tokens" => 0 })
    end
  end

  # ── AC-O2: Stream real llama.cpp fixture — reasoning_content relayed losslessly ─
  describe "#normalize_stream_chunks — AC-O2 real llama.cpp stream" do
    let(:fixture_text)     { llamacpp_fixture("oai_s_complete_real.txt") }
    let(:llama_normalizer) { described_class.new(advertised_model: "test-model", reasoning_field: "reasoning_content") }
    let(:chunks)           { llama_normalizer.normalize_stream_chunks(fixture_text) }

    let(:upstream_reasoning) do
      fixture_text.lines.filter_map do |line|
        stripped = line.strip
        next unless stripped.start_with?("data:")

        raw = stripped.sub(/\Adata:\s*/, "")
        next if raw == "[DONE]"

        JSON.parse(raw).dig("choices", 0, "delta", "reasoning_content")
      end.join
    end

    let(:upstream_content) do
      fixture_text.lines.filter_map do |line|
        stripped = line.strip
        next unless stripped.start_with?("data:")

        raw = stripped.sub(/\Adata:\s*/, "")
        next if raw == "[DONE]"

        JSON.parse(raw).dig("choices", 0, "delta", "content")
      end.join
    end

    it "every emitted chunk validates OAI_CHUNK" do
      chunks.each do |chunk|
        r = SpaceInferenceGateway::Schemas::OAI_CHUNK.call(chunk)
        expect(r).to be_success,
                     "chunk failed schema: #{r.errors.to_h.inspect}\nchunk=#{chunk.inspect}"
      end
    end

    it "concatenated delta.reasoning_content equals upstream" do
      output_rc = chunks.filter_map { |c| c.dig("choices", 0, "delta", "reasoning_content") }.join
      expect(output_rc).to eq(upstream_reasoning)
    end

    it "concatenated delta.content equals upstream" do
      output_content = chunks.filter_map { |c| c.dig("choices", 0, "delta", "content") }.join
      expect(output_content).to eq(upstream_content)
    end

    it "no chunk carries timings" do
      chunks.each { |c| expect(c.keys).not_to include("timings") }
    end

    it "no chunk model is a gguf path" do
      chunks.each { |c| expect(c["model"]).not_to start_with("/") }
    end

    it "SSE output ends with data: [DONE]" do
      sse = llama_normalizer.normalize_stream_to_sse(fixture_text)
      expect(sse.strip).to end_with("data: [DONE]")
    end
  end

  # ── AC-O3: Inline <think> fallback intact ─────────────────────────────────
  # The existing AC1/AC3 describe blocks above exercise this path:
  # oai_ns.json has inline <think>…</think> in content, no upstream reasoning_content key.
  # oai_s.txt has inline <think>…</think> in delta.content.
  # Both paths continue to lift think text into reasoning_content correctly.

  # ── AC3 (mlx): non-stream fixtures from spec/fixtures/mlx/ ───────────────

  MLX_OAI_FIXTURE_PATH = File.expand_path("../fixtures/mlx", __dir__) unless defined?(MLX_OAI_FIXTURE_PATH)

  def mlx_oai_fixture_json(name)
    JSON.parse(File.read(File.join(MLX_OAI_FIXTURE_PATH, name)))
  end

  def mlx_oai_fixture(name)
    File.read(File.join(MLX_OAI_FIXTURE_PATH, name))
  end

  describe "#normalize — mlx nonstream2 (AC3 conformance)" do
    let(:result) { normalizer.normalize(mlx_oai_fixture_json("nonstream2.json")) }

    it "separates reasoning into reasoning_content" do
      rc = result.dig("choices", 0, "message", "reasoning_content")
      expect(rc).to be_a(String)
      expect(rc).not_to be_empty
    end

    it "content field is present and non-empty" do
      content = result.dig("choices", 0, "message", "content")
      expect(content).to be_a(String)
      expect(content).not_to be_empty
    end

    it "content contains no reasoning text bleed" do
      content = result.dig("choices", 0, "message", "content")
      expect(content).not_to include("Thinking Process")
    end

    it "model is alias, not full path" do
      expect(result["model"]).to eq("test-model")
      expect(result["model"]).not_to include("/")
    end

    it "system_fingerprint stripped" do
      expect(result.keys).not_to include("system_fingerprint")
    end

    it "prompt_tokens_details forwarded verbatim (I11 S6 — cache truth survives the hop)" do
      expect(result.dig("usage", "prompt_tokens_details")).to eq({ "cached_tokens" => 0 })
    end

    it "usage carries the three flat fields plus the details object when upstream sends one" do
      expect(result["usage"].keys.sort).to eq(%w[completion_tokens prompt_tokens prompt_tokens_details total_tokens])
    end

    it "validates against OAI_COMPLETION schema" do
      expect(SpaceInferenceGateway::Schemas::OAI_COMPLETION.call(result)).to be_success
    end
  end

  describe "#normalize — mlx nothink (AC3 conformance, reasoning-only truncated)" do
    let(:raw)    { mlx_oai_fixture_json("nothink.json") }
    let(:result) { normalizer.normalize(raw) }

    it "reasoning_content present from upstream reasoning field" do
      expect(result.dig("choices", 0, "message", "reasoning_content")).not_to be_empty
    end

    it "model alias used" do
      expect(result["model"]).to eq("test-model")
    end

    it "no system_fingerprint" do
      expect(result.keys).not_to include("system_fingerprint")
    end
  end

  describe "#normalize_stream_chunks — mlx stream.txt (AC3 + AC6)" do
    let(:sse_text) { mlx_oai_fixture("stream.txt") }
    let(:chunks)   { normalizer.normalize_stream_chunks(sse_text) }

    it "does not raise on SSE keepalive comment lines" do
      expect { chunks }.not_to raise_error
    end

    it "produces chunks (keepalive lines silently dropped)" do
      expect(chunks).not_to be_empty
    end

    it "reasoning text appears in delta.reasoning_content" do
      rc_chunks = chunks.select { |c| c.dig("choices", 0, "delta", "reasoning_content") }
      expect(rc_chunks).not_to be_empty
    end

    it "content text appears in delta.content" do
      content_chunks = chunks.select { |c| c.dig("choices", 0, "delta", "content") }
      expect(content_chunks).not_to be_empty
    end

    it "model alias used across all chunks" do
      expect(chunks.map { |c| c["model"] }.uniq).to eq(["test-model"])
    end

    it "SSE output ends with data: [DONE]" do
      sse = normalizer.normalize_stream_to_sse(sse_text)
      expect(sse.strip).to end_with("data: [DONE]")
    end
  end

  # mlx emits tool_calls (OpenAI function-calling shape) in both non-stream
  # messages and stream deltas. The proxy must pass them through so clients can
  # TensorFold and llama-server carry thinking on the de-facto OAI key
  # (reasoning_content) on both the finished message and stream deltas, with
  # no "reasoning" key at all. The normalizer must surface it without the
  # caller configuring anything (measured on the tensorfold 1.3.2 wire:
  # thinking arrived and was silently dropped 2026-11-21).
  describe "reasoning_content-keyed upstreams (tensorfold / llama-server)" do
    let(:tf_input) do
      { "choices" => [{ "index" => 0, "finish_reason" => "stop",
                        "message" => { "role" => "assistant", "content" => "Hello!",
                                       "reasoning_content" => "Thinking Process:\n1. Parse.", }, }] }
    end

    it "surfaces reasoning_content on the finished message with default config" do
      msg = normalizer.normalize(tf_input).dig("choices", 0, "message")
      expect(msg["reasoning_content"]).to eq("Thinking Process:\n1. Parse.")
      expect(msg["content"]).to eq("Hello!")
    end

    it "routes reasoning_content stream deltas through the reasoning path" do
      stream_text = [
        'data: {"choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"step one"}}]}',
        'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Hello!"}}]}',
        'data: {"choices":[{"index":0,"finish_reason":"stop","delta":{}}]}',
        "data: [DONE]",
      ].join("\n\n")
      chunks = normalizer.normalize_stream_chunks(stream_text)
      reasoning = chunks.flat_map { |c| c.dig("choices", 0, "delta").to_h.keys }.uniq
      expect(reasoning).to include("reasoning_content")
      contents = chunks.filter_map { |c| c.dig("choices", 0, "delta", "content") }.join
      expect(contents).to eq("Hello!")
    end

    it "prefers a non-nil reasoning_content when both keys are present (mlx-vlm dual-field wire)" do
      dual = { "choices" => [{ "index" => 0, "finish_reason" => "stop",
                                "message" => { "role" => "assistant", "content" => "ok",
                                               "reasoning" => nil,
                                               "reasoning_content" => "on the oai key", }, }] }
      msg = normalizer.normalize(dual).dig("choices", 0, "message")
      expect(msg["reasoning_content"]).to eq("on the oai key")
    end

    it "still reads the configured mlx key when reasoning_content is nil" do
      mlx_shape = { "choices" => [{ "index" => 0, "finish_reason" => "stop",
                                    "message" => { "role" => "assistant", "content" => "ok",
                                                   "reasoning" => "on the mlx key",
                                                   "reasoning_content" => nil, }, }] }
      msg = normalizer.normalize(mlx_shape).dig("choices", 0, "message")
      expect(msg["reasoning_content"]).to eq("on the mlx key")
    end
  end

  # execute the call — dropping them strands the turn (finish_reason=tool_calls
  # but no tool_calls array).
  describe "tool_calls passthrough (non-stream)" do
    let(:tool_call) do
      { "type" => "function", "id" => "call_1",
        "function" => { "name" => "get_weather", "arguments" => "{\"city\":\"Tokyo\"}" }, }
    end
    let(:input) do
      { "choices" => [{ "index" => 0, "finish_reason" => "tool_calls",
                        "message" => { "role" => "assistant", "content" => "\n\n",
                                       "reasoning" => "thinking...",
                                       "tool_calls" => [tool_call], }, }] }
    end

    it "preserves tool_calls on the normalized message" do
      msg = normalizer.normalize(input).dig("choices", 0, "message")
      expect(msg["tool_calls"]).to eq([tool_call])
    end

    it "keeps finish_reason tool_calls" do
      expect(normalizer.normalize(input).dig("choices", 0, "finish_reason")).to eq("tool_calls")
    end
  end

  describe "tool_calls passthrough (stream)" do
    let(:stream_text) do
      [
        'data: {"choices":[{"index":0,"delta":{"role":"assistant","reasoning":"thinking"}}]}',
        'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"\n\n"}}]}',
        'data: {"choices":[{"index":0,"finish_reason":"tool_calls","delta":{"role":"assistant","tool_calls":[{"type":"function","id":"call_1","index":0,"function":{"name":"get_weather","arguments":"{\"city\":\"Tokyo\"}"}}]}}]}',
        "data: [DONE]",
      ].join("\n\n")
    end

    it "emits a tool_calls delta the client can read" do
      sse = normalizer.normalize_stream_to_sse(stream_text)
      chunks = sse.lines.map { |l| l.sub(/^data: /, "").strip }
                  .reject { |l| l.empty? || l == "[DONE]" }
                  .map { |l| JSON.parse(l) }
      tool_call_deltas = chunks.flat_map { |c| c["choices"] }
                               .filter_map { |c| c["delta"]["tool_calls"] }
      expect(tool_call_deltas).not_to be_empty
      expect(tool_call_deltas.first.first["function"]["name"]).to eq("get_weather")
    end

    it "emits the terminal tool_call EXACTLY ONCE — count, not presence (the I06 lesson)" do
      sse = normalizer.normalize_stream_to_sse(stream_text)
      chunks = sse.lines.map { |l| l.sub(/^data: /, "").strip }
                  .reject { |l| l.empty? || l == "[DONE]" }
                  .map { |l| JSON.parse(l) }
      tool_call_deltas = chunks.flat_map { |c| c["choices"] }
                               .filter_map { |c| c["delta"]["tool_calls"] }
      expect(tool_call_deltas.size).to eq(1)
      expect(tool_call_deltas.first.first.dig("function", "arguments")).to eq("{\"city\":\"Tokyo\"}")
      expect(chunks.count { |c| c.dig("choices", 0, "finish_reason") }).to eq(1)
    end
  end

  # ── AC4: OAI normalizer against optiq fixtures (no code change) ──────────

  OPTIQ_OAI_FIXTURE_PATH = File.expand_path("../fixtures/optiq", __dir__) unless defined?(OPTIQ_OAI_FIXTURE_PATH)

  def optiq_oai_fixture(name)
    File.read(File.join(OPTIQ_OAI_FIXTURE_PATH, name))
  end

  def optiq_oai_fixture_json(name)
    JSON.parse(optiq_oai_fixture(name))
  end

  describe "#normalize — optiq nonstream (AC4)" do
    let(:result) { normalizer.normalize(optiq_oai_fixture_json("nonstream.json")) }

    it "separates reasoning into reasoning_content" do
      rc = result.dig("choices", 0, "message", "reasoning_content")
      expect(rc).to be_a(String)
      expect(rc).not_to be_empty
    end

    it "content field is clean (no reasoning text)" do
      content = result.dig("choices", 0, "message", "content")
      expect(content).to be_a(String)
      expect(content).not_to be_empty
      expect(content).not_to include("thinking process")
    end

    it "system_fingerprint stripped" do
      expect(result.keys).not_to include("system_fingerprint")
    end

    it "prompt_tokens_details forwarded verbatim (I11 S6 — cache truth survives the hop)" do
      expect(result.dig("usage", "prompt_tokens_details")).to eq({ "cached_tokens" => 0 })
    end

    it "usage carries the three flat fields plus the details object when upstream sends one" do
      expect(result["usage"].keys.sort).to eq(%w[completion_tokens prompt_tokens prompt_tokens_details total_tokens])
    end

    it "model is advertised alias, not HF repo id" do
      expect(result["model"]).to eq("test-model")
      expect(result["model"]).not_to include("/")
    end

    it "no timings key" do
      expect(result.keys).not_to include("timings")
    end

    it "validates against OAI_COMPLETION schema" do
      expect(SpaceInferenceGateway::Schemas::OAI_COMPLETION.call(result)).to be_success
    end
  end

  describe "#normalize_stream_chunks — optiq stream (AC4)" do
    let(:chunks) { normalizer.normalize_stream_chunks(optiq_oai_fixture("stream.txt")) }

    it "does not raise on SSE keepalive comment lines" do
      expect { chunks }.not_to raise_error
    end

    it "reasoning text appears in delta.reasoning_content" do
      rc_chunks = chunks.select { |c| c.dig("choices", 0, "delta", "reasoning_content") }
      expect(rc_chunks).not_to be_empty
    end

    it "content text appears in delta.content" do
      content_chunks = chunks.select { |c| c.dig("choices", 0, "delta", "content") }
      expect(content_chunks).not_to be_empty
    end

    it "model alias used across all chunks" do
      expect(chunks.map { |c| c["model"] }.uniq).to eq(["test-model"])
    end

    it "no system_fingerprint on any chunk" do
      chunks.each { |c| expect(c.keys).not_to include("system_fingerprint") }
    end

    it "SSE output ends with data: [DONE]" do
      sse = normalizer.normalize_stream_to_sse(optiq_oai_fixture("stream.txt"))
      expect(sse.strip).to end_with("data: [DONE]")
    end

    it "all chunks validate OAI_CHUNK schema" do
      chunks.each do |chunk|
        result = SpaceInferenceGateway::Schemas::OAI_CHUNK.call(chunk)
        expect(result).to be_success, "failed: #{result.errors.to_h.inspect}"
      end
    end
  end

  # ── I06: tool-call truth on the response side (muse/ATEM wire shapes) ────
  # Fixtures are byte-identical copies of the frozen 2026-11-15 gateway-ab
  # corpus (build/glimmer-ladder/gateway-ab, space 20261110-knowledge-builder):
  # direct-1.sse.txt = the ENGINE-side wire of the failing run (complete
  # tool_call on the terminal delta + a choices:[] usage chunk);
  # gateway-1.sse.txt = the buggy gateway's client-side artifact (the same
  # complete tool_call on TWO consecutive chunks, usage chunk absent).
  # These specs COUNT — the presence-only assertions that preceded them are
  # exactly why the double emit survived review.
  MUSE_FIXTURE_PATH = File.expand_path("../fixtures/muse", __dir__) unless defined?(MUSE_FIXTURE_PATH)

  def muse_fixture(name)
    File.read(File.join(MUSE_FIXTURE_PATH, name))
  end

  # Every tool_calls array the upstream wire carries, in arrival order —
  # the byte-truth the normalizer must relay without loss or duplication.
  def muse_upstream_tool_calls(name)
    muse_fixture(name).lines.filter_map do |line|
      stripped = line.strip
      next unless stripped.start_with?("data:")

      raw = stripped.sub(/\Adata:\s*/, "")
      next if raw == "[DONE]"

      JSON.parse(raw).dig("choices", 0, "delta", "tool_calls")
    end
  end

  describe "complete tool_call on the terminal delta (muse/ATEM shape) — emitted exactly once" do
    let(:muse_normalizer) { described_class.new(advertised_model: "muse-glimmer-30b") }
    let(:chunks) { muse_normalizer.normalize_stream_chunks(muse_fixture("direct-1.sse.txt")) }
    let(:tool_call_chunks) { chunks.select { |c| c.dig("choices", 0, "delta", "tool_calls") } }
    let(:finish_chunks) { chunks.select { |c| c.dig("choices", 0, "finish_reason") } }
    let(:usage_chunks) { chunks.select { |c| c.key?("usage") } }

    it "emits EXACTLY ONE tool_calls chunk (base doubled: finish carry + verbatim passthrough)" do
      expect(tool_call_chunks.size).to eq(1)
    end

    it "the single emission is byte-identical to the engine's complete tool_call" do
      emitted = tool_call_chunks.map { |c| c.dig("choices", 0, "delta", "tool_calls") }
      expect(emitted).to eq(muse_upstream_tool_calls("direct-1.sse.txt"))
    end

    it "arguments parse to the engine's full payload (what the defect hollowed to {})" do
      args = JSON.parse(tool_call_chunks.first.dig("choices", 0, "delta", "tool_calls").first.dig("function", "arguments"))
      expect(args).to eq("query" => "Antikythera mechanism", "numResults" => 5, "includeText" => false)
    end

    it "finish_reason delivered exactly once, on the same chunk as the tool_call" do
      expect(finish_chunks.size).to eq(1)
      expect(tool_call_chunks.first.dig("choices", 0, "finish_reason")).to eq("tool_calls")
    end

    it "forwards the upstream usage chunk exactly once, sanitized to three fields" do
      expect(usage_chunks.size).to eq(1)
      expect(usage_chunks.first["choices"]).to eq([])
      expect(usage_chunks.first["usage"]).to eq("prompt_tokens" => 3078, "completion_tokens" => 267, "total_tokens" => 3345,
                                                "prompt_tokens_details" => { "cached_tokens" => 0 },)
    end

    it "every emitted chunk validates the strict OAI_CHUNK schema (usage chunk included)" do
      chunks.each do |chunk|
        result = SpaceInferenceGateway::Schemas::OAI_CHUNK.call(chunk)
        expect(result).to be_success, "chunk failed schema: #{result.errors.to_h.inspect}\nchunk=#{chunk.inspect}"
      end
    end

    it "advertises the alias, never the upstream model path" do
      expect(chunks.map { |c| c["model"] }.uniq).to eq(["muse-glimmer-30b"])
    end
  end

  describe "nulls-everywhere terminal delta (mlx ≥0.7 ships every key with explicit nulls)" do
    let(:tool_call) do
      { "type" => "function", "index" => 0, "id" => "call_9",
        "function" => { "name" => "web_search", "arguments" => "{\"query\":\"x\"}" }, }
    end
    let(:stream_text) do
      [
        { "id" => "c9", "object" => "chat.completion.chunk", "created" => 1_794_772_268, "model" => "m",
          "choices" => [{ "index" => 0,
                          "delta" => { "role" => "assistant", "content" => nil, "reasoning" => nil,
                                       "reasoning_content" => nil, "tool_calls" => nil, }, }], },
        { "id" => "c9", "object" => "chat.completion.chunk", "created" => 1_794_772_268, "model" => "m",
          "choices" => [{ "index" => 0, "finish_reason" => "tool_calls",
                          "delta" => { "role" => "assistant", "content" => nil, "reasoning" => nil,
                                       "reasoning_content" => nil, "tool_calls" => [tool_call], }, }], },
      ].map { |payload| "data: #{JSON.generate(payload)}" }.then { |lines| "#{lines.join("\n\n")}\n\ndata: [DONE]\n\n" }
    end
    let(:chunks) { normalizer.normalize_stream_chunks(stream_text) }
    let(:tool_call_chunks) { chunks.select { |c| c.dig("choices", 0, "delta", "tool_calls") } }

    it "routes by VALUE: the nulls-only delta emits one role chunk; no null payload keys relayed" do
      expect(chunks.size).to eq(2)
      expect(normalizer.normalize_stream_to_sse(stream_text)).not_to include(":null")
    end

    it "the terminal nulls-everywhere delta emits the complete tool_call EXACTLY ONCE" do
      expect(tool_call_chunks.size).to eq(1)
      expect(tool_call_chunks.first.dig("choices", 0, "delta", "tool_calls")).to eq([tool_call])
      expect(tool_call_chunks.first.dig("choices", 0, "finish_reason")).to eq("tool_calls")
    end
  end

  describe "progressive tool_calls fragments (qwen-style) — one chunk per delta, unchanged" do
    let(:fragments) do
      [
        [{ "type" => "function", "index" => 0, "id" => "call_7",
           "function" => { "name" => "get_weather", "arguments" => "" }, }],
        [{ "type" => "function", "index" => 0,
           "function" => { "name" => nil, "arguments" => "{\"city\":" }, }],
        [{ "type" => "function", "index" => 0,
           "function" => { "name" => nil, "arguments" => "\"Tokyo\"}" }, }],
      ]
    end
    let(:stream_text) do
      lines = fragments.each_with_index.map do |frags, i|
        delta = i.zero? ? { "role" => "assistant", "tool_calls" => frags } : { "tool_calls" => frags }
        payload = { "choices" => [{ "index" => 0, "delta" => delta }] }
        "data: #{JSON.generate(payload)}"
      end
      lines << %(data: {"choices":[{"index":0,"finish_reason":"tool_calls","delta":{}}]})
      (lines << "data: [DONE]").join("\n\n") << "\n\n"
    end
    let(:chunks) { normalizer.normalize_stream_chunks(stream_text) }
    let(:tool_call_chunks) { chunks.select { |c| c.dig("choices", 0, "delta", "tool_calls") } }

    it "relays ONE chunk per fragment delta — no merging, no dropping, no doubling" do
      expect(tool_call_chunks.size).to eq(fragments.size)
    end

    it "each relayed fragment is byte-identical to its upstream fragment" do
      expect(tool_call_chunks.map { |c| c.dig("choices", 0, "delta", "tool_calls") }).to eq(fragments)
    end

    it "concatenated arguments reassemble the full call exactly" do
      args = tool_call_chunks.flat_map { |c| c.dig("choices", 0, "delta", "tool_calls") }
                             .filter_map { |tc| tc.dig("function", "arguments") }.join
      expect(JSON.parse(args)).to eq("city" => "Tokyo")
    end

    it "finish_reason delivered exactly once, on its own terminal chunk" do
      finish_chunks = chunks.select { |c| c.dig("choices", 0, "finish_reason") }
      expect(finish_chunks.size).to eq(1)
      expect(finish_chunks.first.dig("choices", 0, "delta")).to eq({})
    end
  end

  describe "the doubled artifact re-fed (gateway-1.sse.txt) — no amplification, usage absent" do
    let(:muse_normalizer) { described_class.new(advertised_model: "muse-glimmer-30b") }
    let(:chunks) { muse_normalizer.normalize_stream_chunks(muse_fixture("gateway-1.sse.txt")) }

    it "emits at most one tool_calls chunk per tool_calls-bearing upstream delta (2 in → 2 out; base amplified 2 → 3)" do
      emitted = chunks.count { |c| c.dig("choices", 0, "delta", "tool_calls") }
      expect(emitted).to eq(muse_upstream_tool_calls("gateway-1.sse.txt").size)
    end

    it "usage absent upstream → no usage chunk emitted (no fabrication)" do
      expect(chunks.none? { |c| c.key?("usage") }).to be(true)
    end
  end

  # ── I11 S6: usage.prompt_tokens_details (incl. cached_tokens) survives the
  # gateway hop — BOTH serving paths, a fixture usage payload with
  # cached_tokens > 0 (the APC cache-truth observable; mlx-vlm's only
  # cache surface). Forwarded VERBATIM; absent upstream → nothing added.
  describe "usage prompt_tokens_details forwarding (I11 S6)" do
    let(:usage_payload) do
      { "prompt_tokens" => 4181, "completion_tokens" => 96,
       "total_tokens" => 4277,
       "prompt_tokens_details" => { "cached_tokens" => 4096 }, }
    end

    it "non-stream normalize forwards the details object verbatim" do
      out = normalizer.normalize({ "id" => "x", "object" => "chat.completion",
                                  "created" => 1,
                                  "choices" => [{ "index" => 0, "message" => { "role" => "assistant", "content" => "ok" },
                                                 "finish_reason" => "stop", }],
                                  "usage" => usage_payload, })
      expect(out.dig("usage", "prompt_tokens_details")).to eq({ "cached_tokens" => 4096 })
      expect(out["usage"]["prompt_tokens"]).to eq(4181)
    end

    it "non-stream normalize adds nothing when upstream omits the details" do
      out = normalizer.normalize({ "id" => "x", "object" => "chat.completion",
                                  "created" => 1,
                                  "choices" => [{ "index" => 0, "message" => { "role" => "assistant", "content" => "ok" },
                                                 "finish_reason" => "stop", }],
                                  "usage" => { "prompt_tokens" => 3, "completion_tokens" => 1, "total_tokens" => 4 }, })
      expect(out["usage"].key?("prompt_tokens_details")).to be(false)
    end

    it "the stream terminal usage chunk forwards the details object verbatim" do
      sse = "data: #{JSON.generate({ "id" => "s", "object" => "chat.completion.chunk", "created" => 1,
                                      "model" => "up",
                                      "choices" => [{ "index" => 0, "delta" => { "content" => "hi" }, "finish_reason" => nil }], })}\n\n"
      sse << "data: #{JSON.generate({ "id" => "s", "choices" => [], "usage" => usage_payload })}\n\n"
      sse << "data: [DONE]\n\n"

      chunks = normalizer.normalize_stream_chunks(sse)
      usage_chunks = chunks.select { |c| c.key?("usage") }
      expect(usage_chunks.size).to eq(1)
      expect(usage_chunks.first.dig("usage", "prompt_tokens_details")).to eq({ "cached_tokens" => 4096 })
      expect(usage_chunks.first.dig("usage", "prompt_tokens")).to eq(4181)
    end
  end
end

# The engine's runtime metadata (`tensorfold` top-level Hash — the object a
# TensorFold upstream writes on the finish chunk / whole reply; its headline
# member is kept_tool_calls, the tool-call envelopes the engine kept as
# assistant TEXT because they named an unoffered tool). The normalizer
# forwards it VERBATIM; the conformance schemas declare the key (open Hash,
# engine-owned shape); mlx-vlm replies never carry it and are unchanged.
RSpec.describe "tensorfold runtime-metadata passthrough" do
  subject(:normalizer) { SpaceInferenceGateway::OaiNormalizer.new(advertised_model: "test-model") }

  # The wire shape TF writes (openai.zig extras → reply.runtime on the finish
  # chunk; kept_tool_calls per openai_calls.zig when envelopes were kept).
  let(:kept) do
    { "kept_tool_calls" => { "unoffered" => 1, "malformed" => 0,
                             "unoffered_names" => ["edges_placeholder"], } }
  end

  describe "non-stream #normalize" do
    it "forwards the top-level tensorfold Hash verbatim when present" do
      input = {
        "id" => "chatcmpl-1", "object" => "chat.completion", "created" => 1, "model" => "up",
        "choices" => [{ "index" => 0, "finish_reason" => "stop",
                        "message" => { "role" => "assistant", "content" => "hi" }, }],
        "usage" => { "prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2 },
        "tensorfold" => kept,
      }
      out = normalizer.normalize(input)
      expect(out["tensorfold"]).to eq(kept)
      # The relayed engine object is outside the gateway-authored members
      # contract (schemas.rb NOTE): conformance validates the rest.
      expect(SpaceInferenceGateway::Schemas::OAI_COMPLETION.call(out.except("tensorfold"))).to be_success
    end

    it "adds nothing when the upstream wrote none; a non-Hash value is dropped" do
      base = {
        "id" => "chatcmpl-1", "object" => "chat.completion", "created" => 1, "model" => "up",
        "choices" => [{ "index" => 0, "finish_reason" => "stop",
                        "message" => { "role" => "assistant", "content" => "hi" }, }],
        "usage" => { "prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2 },
      }
      expect(normalizer.normalize(base)).not_to have_key("tensorfold")

      out = normalizer.normalize(base.merge("tensorfold" => "not-a-hash"))
      expect(out).not_to have_key("tensorfold")
    end
  end

  describe "stream #normalize_stream_chunks" do
    it "rides the finish chunk when the payload carries it, verbatim, and validates OAI_CHUNK" do
      sse = "data: #{JSON.generate({ "id" => "s", "object" => "chat.completion.chunk", "created" => 1, "model" => "up",
                                      "choices" => [{ "index" => 0, "delta" => { "content" => "hi" }, "finish_reason" => nil }], })}\n\n"
      sse << "data: #{JSON.generate({ "id" => "s", "object" => "chat.completion.chunk", "created" => 1, "model" => "up",
                                      "choices" => [{ "index" => 0, "delta" => {}, "finish_reason" => "stop" }],
                                      "tensorfold" => kept, })}\n\n"
      sse << "data: #{JSON.generate({ "id" => "s", "choices" => [],
                                      "usage" => { "prompt_tokens" => 3, "completion_tokens" => 1, "total_tokens" => 4 }, })}\n\n"
      sse << "data: [DONE]\n\n"

      chunks = normalizer.normalize_stream_chunks(sse)
      finish_chunks = chunks.select { |c| c.dig("choices", 0, "finish_reason") == "stop" }
      expect(finish_chunks.size).to eq(1)
      expect(finish_chunks.first["tensorfold"]).to eq(kept)
      expect(chunks.find { |c| c.key?("usage") }).not_to have_key("tensorfold")
      chunks.each do |chunk|
        expect(SpaceInferenceGateway::Schemas::OAI_CHUNK.call(chunk.except("tensorfold"))).to be_success
      end
    end

    it "rides the terminal usage chunk when the upstream put both on one payload" do
      sse = "data: #{JSON.generate({ "id" => "s", "object" => "chat.completion.chunk", "created" => 1, "model" => "up",
                                      "choices" => [{ "index" => 0, "delta" => {}, "finish_reason" => "stop" }],
                                      "usage" => { "prompt_tokens" => 3, "completion_tokens" => 1, "total_tokens" => 4 },
                                      "tensorfold" => kept, })}\n\n"
      sse << "data: [DONE]\n\n"

      chunks = normalizer.normalize_stream_chunks(sse)
      usage_chunks = chunks.select { |c| c.key?("usage") }
      expect(usage_chunks.size).to eq(1)
      expect(usage_chunks.first["tensorfold"]).to eq(kept)
    end

    it "a metadata-only payload (no choices, no usage) forwards on a bare choices:[] chunk" do
      sse = "data: #{JSON.generate({ "id" => "s", "object" => "chat.completion.chunk", "created" => 1, "model" => "up",
                                      "choices" => [], "tensorfold" => kept, })}\n\n"
      sse << "data: [DONE]\n\n"

      chunks = normalizer.normalize_stream_chunks(sse)
      expect(chunks.size).to eq(1)
      expect(chunks.first["choices"]).to eq([])
      expect(chunks.first["tensorfold"]).to eq(kept)
      expect(SpaceInferenceGateway::Schemas::OAI_CHUNK.call(chunks.first.except("tensorfold"))).to be_success
    end

    it "a stream with no tensorfold key is unchanged" do
      sse = "data: #{JSON.generate({ "id" => "s", "object" => "chat.completion.chunk", "created" => 1, "model" => "up",
                                      "choices" => [{ "index" => 0, "delta" => { "content" => "hi" }, "finish_reason" => nil }], })}\n\n"
      sse << "data: [DONE]\n\n"
      normalizer.normalize_stream_chunks(sse).each do |chunk|
        expect(chunk).not_to have_key("tensorfold")
      end
    end
  end
end
