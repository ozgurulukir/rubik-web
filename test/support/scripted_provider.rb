# frozen_string_literal: true

require "rubik"

class ScriptedProvider < Rubik::LLM::BaseProvider
  attr_reader :calls

  def initialize(responses = [])
    super()
    @responses = Array(responses).dup
    @calls = []
    @mutex = Mutex.new
  end

  def stream_chat(messages, opts = {}, &block)
    entry = @mutex.synchronize do
      @calls << { messages: messages.map(&:dup), opts: opts.dup }
      @responses.shift
    end

    value = entry.respond_to?(:call) ? entry.call(messages, opts) : entry
    chunks = build_chunks(value)

    if block
      chunks.each { |chunk| block.call(chunk) }
      usage = chunks.filter_map(&:usage).last || {}
      Rubik::LLM::Response.new(text: chunks.filter_map(&:text_delta).join, usage: usage, streamed: true)
    else
      chunks.to_enum
    end
  end

  private

  def build_chunks(value)
    case value
    when Rubik::LLM::Response
      [
        Rubik::LLM::Chunk.new(text_delta: value.text, usage: value.usage, raw: value.raw, done: false),
        Rubik::LLM::Chunk.new(usage: value.usage, done: true)
      ]
    when Array
      value
    else
      text = value.nil? ? "OK" : value.to_s
      [
        Rubik::LLM::Chunk.new(text_delta: text, done: false),
        Rubik::LLM::Chunk.new(done: true)
      ]
    end
  end
end
