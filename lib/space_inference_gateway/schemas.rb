# frozen_string_literal: true

require "dry-schema"

module SpaceInferenceGateway
  module Schemas
    # Token usage — shared by the non-stream completion and the forwarded
    # terminal stream chunk (stream_options.include_usage). I11 S6: the
    # upstream prompt_tokens_details object (mlx-vlm's cached_tokens — the
    # APC cache-truth observable; llama.cpp also sends audio_tokens)
    # forwards VERBATIM through sanitize_usage; the strict-response
    # conformance schema declares the members this stack emits (both
    # optional; absent upstream → the key never appears).
    USAGE = Dry::Schema.JSON do
      config.validate_keys = true

      required(:prompt_tokens).filled(:integer)
      required(:completion_tokens).filled(:integer)
      required(:total_tokens).filled(:integer)
      optional(:prompt_tokens_details).schema do
        optional(:cached_tokens).value(:integer)
        optional(:audio_tokens).value(:integer)
      end
    end

    # OpenAI non-stream chat.completion
    OAI_COMPLETION = Dry::Schema.JSON do
      config.validate_keys = true

      required(:id).filled(:string)
      required(:object).filled(:string)
      required(:created).filled(:integer)
      required(:model).filled(:string)
      required(:choices).array(:hash) do
        required(:index).filled(:integer)
        required(:message).hash do
          required(:role).filled(:string)
          required(:content).maybe(:string)
          optional(:reasoning_content).maybe(:string)
          optional(:refusal).maybe(:string)
        end
        required(:finish_reason).maybe(:string)
        optional(:logprobs)
      end
      required(:usage).value(USAGE)
      optional(:system_fingerprint).maybe(:string)
      # NOTE: the top-level `tensorfold` Hash (a TensorFold upstream's
      # runtime metadata — kept_tool_calls diagnostics, cache stats) is
      # forwarded VERBATIM by the normalizer but deliberately NOT
      # declared here: with validate_keys = true dry-schema (1.17)
      # rejects every nested key of any declared Hash member, and the
      # object's shape is ENGINE-OWNED (token_sha256, cache rows,
      # kept_tool_calls, ...) — closing it here would fail every real
      # reply that grows a member. The conformance schemas are the
      # GATEWAY-authored members contract; the engine's own observable
      # rides outside it. The passthrough specs assert the key's
      # presence and validate the rest of the chunk against this schema.
    end

    # OpenAI streaming chat.completion.chunk
    OAI_CHUNK = Dry::Schema.JSON do
      config.validate_keys = true

      required(:id).filled(:string)
      required(:object).value(eql?: "chat.completion.chunk")
      required(:created).filled(:integer)
      required(:model).filled(:string)
      required(:choices).array(:hash) do
        required(:index).filled(:integer)
        required(:delta).hash do
          optional(:role).maybe(:string)
          optional(:content).maybe(:string)
          optional(:reasoning_content).maybe(:string)
          optional(:refusal).maybe(:string)
          # Streaming tool-call deltas — relayed verbatim, complete or fragment.
          optional(:tool_calls).array(:hash) do
            optional(:type).maybe(:string)
            optional(:index).maybe(:integer)
            optional(:id).maybe(:string)
            optional(:function).hash do
              optional(:name).maybe(:string)
              optional(:arguments).maybe(:string)
            end
          end
        end
        optional(:finish_reason).maybe(:string)
      end
      # Terminal usage (stream_options.include_usage): upstream sends it on a
      # final choices:[] chunk; the normalizer forwards it sanitized (USAGE).
      optional(:usage).value(USAGE)
      # NOTE: a `tensorfold` key (the engine's runtime metadata riding
      # the finish chunk) forwards verbatim and is deliberately not
      # declared — see OAI_COMPLETION.
    end

    DIFFUSION_BANNED_KEYS = %w[type block step total text].freeze

    # GET /v1/models response
    MODELS_LIST = Dry::Schema.JSON do
      config.validate_keys = true

      required(:object).value(eql?: "list")
      required(:data).array(:hash) do
        required(:id).filled(:string)
        required(:object).filled(:string)
        required(:created).filled(:integer)
        required(:owned_by).filled(:string)
      end
    end

    # GET /v1/load-progress response (proxied from upstream)
    LOAD_PROGRESS = Dry::Schema.JSON do
      config.validate_keys = true

      required(:phase).maybe(:string)
      required(:bytes_loaded).filled(:integer)
      required(:bytes_total).filled(:integer)
      required(:fraction).filled(:float)
    end

    # POST /v1/load response (synthesized after readiness poll)
    LOAD_RESPONSE = Dry::Schema.JSON do
      config.validate_keys = true

      required(:status).filled(:string)
      required(:model_path).filled(:string)
    end

    # POST /v1/unload response (synthesized)
    UNLOAD_RESPONSE = Dry::Schema.JSON do
      config.validate_keys = true

      required(:status).filled(:string)
      required(:model_path).filled(:string)
    end
  end
end
