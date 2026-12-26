# frozen_string_literal: true

# Runs the RubyLLM adapters and chat wrapper against a real ruby_llm gem with the OpenAI API
# stubbed. The file name keeps it out of the default suite, which has no ruby_llm:
#
#   export BUNDLE_GEMFILE=spec/compat/Gemfile RUBY_LLM_VERSION="~> 2.0"
#   bundle install && bundle exec rspec spec/compat/ruby_llm_compat.rb
require "json"
require "tempfile"
require "ruby_llm"
require "webmock/rspec"

RSpec.describe "RubyLLM #{RubyLLM::VERSION}" do
  let(:model) { "gpt-5.4-mini" }
  let(:requests) { [] }
  let(:chat) { RubyLLM.chat(model: model) }
  let(:memory) { Engram::Memory.new(scope: "user:1") }
  let(:wrapped) { Engram.with_memory(chat, memory: memory) }
  let(:facts) { {facts: [{content: "User likes tea", kind: "preference", confidence: 0.9, importance: 0.5}]} }

  before do
    RubyLLM.configure { |config| config.openai_api_key = "test" }
    memory.add("Subscription tier is Pro")
    stub_request(:post, %r{\Ahttps://api\.openai\.com/v1/}).to_return do |request|
      body = JSON.parse(request.body)
      requests << body
      {status: 200, headers: {"Content-Type" => "application/json"},
       body: JSON.generate(reply(request.uri.path, body))}
    end
  end

  def reply(path, body)
    if path.end_with?("/embeddings")
      vector = Array.new(body.fetch("dimensions", 1536), 0.1)
      return {object: "list", model: body["model"], data: [{object: "embedding", index: 0, embedding: vector}],
              usage: {prompt_tokens: 1, total_tokens: 1}}
    end

    structured = body["response_format"] || body.dig("text", "format", "type") == "json_schema"
    text = structured ? JSON.generate(facts) : "hello"
    if path.end_with?("/responses")
      {id: "r1", object: "response", status: "completed", model: body["model"],
       output: [{type: "message", id: "m1", role: "assistant", status: "completed",
                 content: [{type: "output_text", text: text, annotations: []}]}],
       usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}
    else
      {id: "c1", object: "chat.completion", model: body["model"],
       choices: [{index: 0, finish_reason: "stop", message: {role: "assistant", content: text}}],
       usage: {prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}}
    end
  end

  def skip_unless_chat_supports(name)
    skip "ruby_llm #{RubyLLM::VERSION} has no Chat##{name}" unless chat.respond_to?(name)
  end

  # Chat Completions sends "messages" and the Responses API sends "input".
  def user_text
    expect(requests.size).to eq(1)
    messages = requests.first["messages"] || requests.first["input"]
    JSON.generate(messages.select { |message| message["role"] == "user" })
  end

  def expect_one_request_with_memory
    expect(user_text.scan("which tier?").size).to eq(1)
    expect(user_text.scan("<engram-memories>").size).to eq(1)
    expect(user_text.scan("Subscription tier is Pro").size).to eq(1)
  end

  it "sends memories with ask" do
    expect(wrapped.ask("which tier?").content).to eq("hello")
    expect_one_request_with_memory
  end

  it "sends memories with say" do
    expect(wrapped.say("which tier?").content).to eq("hello")
    expect_one_request_with_memory
  end

  it "sends memories with ask_later" do
    skip_unless_chat_supports(:ask_later)

    expect(wrapped.ask_later("which tier?")).to equal(wrapped)
    wrapped.complete
    expect_one_request_with_memory
  end

  it "sends memories with queue" do
    skip_unless_chat_supports(:queue)

    queued = wrapped.queue("which tier?")
    expect(wrapped.queued_messages).to eq([queued])
    wrapped.complete
    expect_one_request_with_memory
  end

  it "keeps memory active after fluent configuration" do
    wrapped.with_instructions("Be brief.").ask("which tier?")
    expect_one_request_with_memory
  end

  it "accepts an attachment without text" do
    Tempfile.create(["note", ".txt"]) do |file|
      file.write("tea ceremony notes")
      file.flush
      expect(wrapped.ask(with: file.path).content).to eq("hello")
    end
    expect(user_text).to include("tea ceremony notes")
    expect(user_text).not_to include("engram-memories")
  end

  it "embeds with default and requested dimensions" do
    expect(Engram::Adapters::RubyLLMEmbedder.new.embed("x").length).to eq(1536)
    expect(Engram::Adapters::RubyLLMEmbedder.new(dimensions: 256).embed("x").length).to eq(256)
    expect(requests.last["dimensions"]).to eq(256)
  end

  it "stores and recalls a fact extracted with structured output" do
    fresh = Engram::Memory.new(scope: "user:2")
    fresh.observe([{role: "user", content: "I like tea"}],
      completion: Engram::Adapters::RubyLLMCompletion.new(model: model))

    expect(fresh.recall("tea").map(&:content)).to eq(["User likes tea"])
  end
end
