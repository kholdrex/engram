# frozen_string_literal: true

module Engram
  module Integrations
    module RubyLLM
      # Wraps a RubyLLM chat so every text message sent through it (`ask`, `say`, `ask_later`,
      # `queue`) is preceded by recall + inject.
      #
      #   chat = Engram.with_memory(RubyLLM.chat, memory: current_user.memory)
      #   chat.ask("why am I rate limited?")  # recall + inject happen automatically
      class MemoryChat
        # Forwarded only when the wrapped chat has them; RubyLLM 1.x has no ask_later or queue.
        DELEGATED_MESSAGE_METHODS = %i[say ask_later queue].freeze
        private_constant :DELEGATED_MESSAGE_METHODS

        def initialize(chat, memory:, limit: Engram.config.default_limit, kinds: nil,
          min_similarity: Engram.config.recall_min_similarity, max_bytes: Engram.config.injection_max_bytes)
          @chat = chat
          @memory = memory
          @limit = limit
          @kinds = kinds
          @min_similarity = min_similarity
          @max_bytes = max_bytes
        end

        def ask(message = nil, **opts, &block)
          @chat.ask(with_memories(message, opts[:with]), **opts, &block)
        end

        def method_missing(name, *args, **kwargs, &block)
          return super unless @chat.respond_to?(name)

          args[0] = with_memories(args[0], kwargs[:with]) if DELEGATED_MESSAGE_METHODS.include?(name)
          result = @chat.public_send(name, *args, **kwargs, &block)
          result.equal?(@chat) ? self : result
        end

        def respond_to_missing?(name, include_private = false)
          @chat.respond_to?(name, include_private) || super
        end

        private

        # Structured messages (RubyLLM::Content, MCP prompts) and attachments without text have no
        # query to recall with, so they go through as they are.
        def with_memories(message, attachments)
          return message unless message.nil? || message.is_a?(String)

          if message.to_s.strip.empty?
            return message if attached?(attachments)

            raise ArgumentError, "message must be a non-empty string when nothing is attached"
          end

          @memory.inject_into(message, query: message, limit: @limit,
            kinds: @kinds, min_similarity: @min_similarity, max_bytes: @max_bytes)
        end

        # RubyLLM drops blank entries, such as the [""] a Rails file field submits when left empty.
        def attached?(attachments)
          case attachments
          when nil then false
          when String then !attachments.strip.empty?
          when Array then attachments.any? { |attachment| attached?(attachment) }
          when Hash then attached?(attachments.values)
          else !attachments.respond_to?(:attached?) || attachments.attached?
          end
        end
      end
    end
  end

  # Convenience entrypoint.
  def self.with_memory(chat, memory:, limit: config.default_limit, kinds: nil,
    min_similarity: config.recall_min_similarity, max_bytes: config.injection_max_bytes)
    Integrations::RubyLLM::MemoryChat.new(chat, memory: memory, limit: limit, kinds: kinds,
      min_similarity: min_similarity, max_bytes: max_bytes)
  end
end
