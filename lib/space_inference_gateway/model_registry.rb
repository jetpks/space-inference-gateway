# frozen_string_literal: true

require "yaml"
require_relative "mlx_vlm_flags"
require_relative "tensorfold_flags"

module SpaceInferenceGateway
  class ModelRegistry
    DEFAULT_CONFIG_PATH = File.expand_path("../../config/models.yml", __dir__)

    def self.load(path: ENV.fetch("MODEL_CONFIG_PATH", DEFAULT_CONFIG_PATH))
      raw = YAML.safe_load_file(path, symbolize_names: false)
      new(raw)
    end

    # Path-valued entry keys get `~` expanded (and made absolute) so config can
    # use `~/...` — argv goes straight to exec, which never expands a shell `~`.
    # `model` is NOT a path key: it is the HF repo id (or local path) mlx_lm.server
    # loads via --model, and must be passed through verbatim (no ~ expansion).
    PATH_KEYS = %i[venv gguf binary].freeze

    def initialize(config)
      @default = config["default"]
      @models  = (config["models"] || {}).transform_values do |v|
        entry = v.transform_keys(&:to_sym)
        PATH_KEYS.each { |k| entry[k] = File.expand_path(entry[k]) if entry[k] }
        validate_penalties!(entry)
        validate_max_streams!(entry)
        validate_wait_depth!(entry)
        validate_wait_timeout_s!(entry)
        TensorfoldFlags.validate!(entry) if entry[:engine].to_s == "tensorfold"
        entry
      end
    end

    # max_streams (admission, 2026-11-28 shakedown): the per-alias cap on
    # in-flight generations enforced by ModelController#reserve_generation.
    # Default 1 — the historical one-stream contract, now a prompt 429
    # instead of a hang. Same policy as penalties: a key that reads as a
    # tuned knob but cannot act is refused at load, naming the offender.
    def validate_max_streams!(entry)
      declared = entry[:max_streams]
      return if declared.nil?

      return if declared.is_a?(Integer) && declared >= 1

      raise ArgumentError,
            "max_streams must be an Integer >= 1, got #{declared.inspect}"
    end
    private :validate_max_streams!

    # wait_depth (I11): the per-alias bound on how many streaming requests
    # may be HELD in the wait queue beyond max_streams before refusal.
    # Default 0 — byte-identical behavior for every alias that doesn't opt
    # in: a capacity overflow stays the prompt 429 it has been since the
    # 2026-11-28 shakedown. Same policy as max_streams: a key that reads as
    # a tuned knob but cannot act is refused at load, naming the offender.
    def validate_wait_depth!(entry)
      declared = entry[:wait_depth]
      return if declared.nil?

      return if declared.is_a?(Integer) && declared >= 0

      raise ArgumentError,
            "wait_depth must be an Integer >= 0, got #{declared.inspect}"
    end
    private :validate_wait_depth!

    # wait_timeout_s (I11): the per-alias valve bounding every hold — an
    # expired waiter is removed from the queue and its already-200'd stream
    # ends with the existing mid-stream failure shape. Default 900 s: a held
    # head-of-queue request waits at most wait_depth generations, each
    # minutes on flash-next, so 900 s bounds a whole hold, not a turn.
    def validate_wait_timeout_s!(entry)
      declared = entry[:wait_timeout_s]
      return if declared.nil?

      return if declared.is_a?(Integer) && declared.positive?

      raise ArgumentError,
            "wait_timeout_s must be an Integer > 0, got #{declared.inspect}"
    end
    private :validate_wait_timeout_s!

    # A penalty key the engine does not accept would be dropped in silence,
    # leaving config that reads as a tuned knob and does nothing - the same
    # class of untruthful configuration as a declared key that applies on
    # only one path. Fail at load instead, naming the offender.
    def validate_penalties!(entry)
      declared = entry[:penalties]
      return if declared.nil?
      raise ArgumentError, "penalties: must be a mapping, got #{declared.class}" unless declared.is_a?(Hash)

      unknown = declared.keys.map(&:to_s) - MlxVlmFlags::REQUEST_PENALTIES
      return if unknown.empty?

      raise ArgumentError,
            "unknown penalties key(s): #{unknown.join(", ")}. " \
            "Known: #{MlxVlmFlags::REQUEST_PENALTIES.join(", ")}"
    end
    private :validate_penalties!

    # Returns the entry Hash for alias_name, or nil if unknown.
    # Callers that need a Result monad should map nil → Failure(:unknown_model).
    def resolve(alias_name)
      @models[alias_name]
    end

    def default_alias
      @default
    end

    def aliases
      @models.keys
    end
  end
end
