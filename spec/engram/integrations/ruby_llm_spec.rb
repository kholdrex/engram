# frozen_string_literal: true

RSpec.describe Engram::Integrations::RubyLLM::MemoryChat do
  let(:memory) { Engram::Memory.new(scope: "u:1") }
  let(:chat) do
    Class.new do
      attr_reader :requests

      def initialize
        @requests = []
      end

      def ask(message, **options)
        @requests << [message, options]
        yield "first" if block_given?
        yield "second" if block_given?
        :complete_response
      end

      def with_instructions(instructions)
        @instructions = instructions
        self
      end

      def model
        :model
      end
    end.new
  end

  it "forwards streaming chunks, request options, and the final response" do
    memory.add("User likes tea")
    wrapped = Engram.with_memory(chat, memory: memory)
    chunks = []

    result = wrapped.ask("User likes tea", with: ["image.png"]) { |chunk| chunks << chunk }

    expect(chunks).to eq(%w[first second])
    expect(result).to eq(:complete_response)
    expect(chat.requests.size).to eq(1)
    expect(chat.requests.first.first).to include("<engram-memories>")
    expect(chat.requests.first.last).to eq(with: ["image.png"])
  end

  it "keeps memory active when chaining fluent chat configuration" do
    memory.add("User likes tea")
    wrapped = Engram.with_memory(chat, memory: memory)

    expect(wrapped.with_instructions("Be concise")).to equal(wrapped)
    wrapped.with_instructions("Be concise").ask("User likes tea")

    expect(chat.requests.first.first).to include("<engram-memories>")
    expect(wrapped.model).to eq(:model)
    expect(wrapped).to respond_to(:with_instructions)
    expect(wrapped).not_to respond_to(:nonexistent)
    expect { wrapped.nonexistent }.to raise_error(NoMethodError)
  end

  it "passes memory controls through without sending them as provider options" do
    memory.add("User likes tea", kind: :preference)
    memory.add("User likes tea", kind: :fact)
    wrapped = Engram.with_memory(chat, memory: memory, limit: 2,
      kinds: [:preference], min_similarity: 0.9, max_bytes: 200)

    wrapped.ask("User likes tea")

    prompt, options = chat.requests.first
    expect(prompt).to include('kind="preference"')
    expect(prompt).not_to include('kind="fact"')
    expect(prompt.bytesize - "User likes tea".bytesize).to be <= 200
    expect(options).to eq({})
  end

  it "uses configured defaults and lets callers disable them" do
    memory.add("User likes tea")
    Engram.config.injection_max_bytes = 0
    Engram.with_memory(chat, memory: memory).ask("User likes tea")
    Engram.with_memory(chat, memory: memory, max_bytes: nil).ask("User likes tea")

    expect(chat.requests.first.first).to eq("User likes tea")
    expect(chat.requests.last.first).to include("<engram-memories>")
  end

  it "propagates streaming errors without retrying the provider request" do
    wrapped = Engram.with_memory(chat, memory: memory)

    expect { wrapped.ask("q") { raise "consumer disconnected" } }
      .to raise_error(RuntimeError, "consumer disconnected")
    expect(chat.requests.size).to eq(1)
  end

  describe "other ways to send a message" do
    let(:sent) { [] }
    let(:chat) do
      log = sent
      Class.new do
        define_method(:ask) do |message = nil, with: nil, &block|
          log << [:ask, message, {with: with}.compact]
          block&.call("chunk")
          :response
        end
        define_method(:say) do |message = nil, with: nil, &block|
          log << [:say, message, {with: with}.compact]
          block&.call("chunk")
          :response
        end
        define_method(:ask_later) do |message = nil, with: nil|
          log << [:ask_later, message, {with: with}.compact]
          self
        end
        define_method(:queue) do |message = nil, with: nil, steer: true, sender: nil|
          log << [:queue, message, {with: with, steer: steer, sender: sender}.compact]
          :queued_message
        end
        define_method(:add_message) { |message| log << [:add_message, message, {}] }
      end.new
    end
    let(:wrapped) { Engram.with_memory(chat, memory: memory) }

    before { memory.add("User likes tea") }

    %i[ask say ask_later queue].each do |name|
      it "adds memories once to text sent with #{name}" do
        wrapped.public_send(name, "User likes tea", with: "a.png")

        expect(sent.size).to eq(1)
        expect(sent.first[0]).to eq(name)
        expect(sent.first[1]).to start_with("User likes tea\n\n")
        expect(sent.first[1].scan("<engram-memories>").size).to eq(1)
        expect(sent.first[2]).to include(with: "a.png")
      end

      it "forwards an attachment without text through #{name} without recalling" do
        expect(memory).not_to receive(:inject_into)

        wrapped.public_send(name, with: "a.png")

        expect(sent.first[1]).to be_nil
        expect(sent.first[2]).to include(with: "a.png")
      end

      it "leaves structured messages unchanged in #{name}" do
        structured = Struct.new(:messages).new(["hi"])
        expect(memory).not_to receive(:inject_into)

        wrapped.public_send(name, structured)

        expect(sent.first[1]).to equal(structured)
      end

      it "rejects a blank message without attachments in #{name}" do
        no_photos = Struct.new(:attached?).new(false) # an Active Storage association without files
        without_injection = Engram.with_memory(chat, memory: memory, max_bytes: 0)

        [wrapped, without_injection].each do |target|
          [[], [nil], [" \n"]].each do |args|
            expect { target.public_send(name, *args) }.to raise_error(ArgumentError, /non-empty/)
          end
          [[], "", [""], {images: []}, no_photos].each do |empty|
            expect { target.public_send(name, "", with: empty) }.to raise_error(ArgumentError, /non-empty/)
          end
        end
        expect(sent).to be_empty
      end

      it "applies the wrapper's memory controls to #{name}" do
        memory.add("User likes tea", kind: :preference)
        filtered = Engram.with_memory(chat, memory: memory, kinds: [:preference])

        filtered.public_send(name, "User likes tea")

        expect(sent.first[1]).to include('kind="preference"')
        expect(sent.first[1]).not_to include('kind="fact"')
      end
    end

    it "forwards Active Storage attachments without text" do
      photos = Struct.new(:attached?).new(true)

      wrapped.ask(with: photos)

      expect(sent).to eq([[:ask, nil, {with: photos}]])
    end

    it "streams through say" do
      chunks = []

      expect(wrapped.say("User likes tea") { |chunk| chunks << chunk }).to eq(:response)
      expect(chunks).to eq(["chunk"])
    end

    it "keeps the wrapper after ask_later and returns the queued message from queue" do
      expect(wrapped.ask_later("User likes tea")).to equal(wrapped)
      expect(wrapped.queue("User likes tea", steer: false, sender: "ann")).to eq(:queued_message)
      expect(sent.last[2]).to eq(steer: false, sender: "ann")
    end

    it "does not change messages added directly to the history" do
      wrapped.add_message("User likes tea")

      expect(sent).to eq([[:add_message, "User likes tea", {}]])
    end
  end

  it "does not offer message methods the wrapped chat lacks" do
    wrapped = Engram.with_memory(chat, memory: memory)

    %i[ask_later queue].each do |name|
      expect(wrapped).not_to respond_to(name)
      expect { wrapped.public_send(name, "q") }.to raise_error(NoMethodError)
    end
  end
end
