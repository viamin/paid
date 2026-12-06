# frozen_string_literal: true

require "rails_helper"

# Research-only reference models for RDR-084. They do not implement application
# admission or establish operating coverage. This branch must never be merged.
module Rdr084Feasibility
  class Denied < StandardError; end
  Permit = Data.define(:owner, :host, :generation)

  class Fence
    attr_accessor :generation, :released

    def initialize
      @generation = 1
      @released = false
    end

    def verify!(permit, host:, memory: 0)
      valid = permit.is_a?(Permit) && permit.owner == "approved-source" &&
        permit.host == host && permit.generation == generation && !released
      raise Denied, "missing or stale ownership" unless valid
      raise Denied, "outside admitted envelope" if memory > ReviewDependencyBuild::MEMORY_BYTES
    end
  end

  module BackendBoundary
    attr_accessor :research_fence

    def create_container(config = nil, reservation_permit: nil, **options)
      research_fence.verify!(reservation_permit, host: identifier,
        memory: config.to_h.dig("HostConfig", "Memory").to_i)
      super(config, **options)
    end

    def start_container(container, reservation_permit: nil, **options)
      research_fence.verify!(reservation_permit, host: identifier)
      super(container, **options)
    end
  end

  class LaneModel
    attr_reader :running, :claim

    def initialize(protect_pending_slots: true)
      @limits = { control: 2.gigabytes, interactive: 2.gigabytes, background: 8.gigabytes }
      @slot_limits = { control: 2, interactive: 1, background: 2 }
      @protect_pending_slots = protect_pending_slots
      @running = {}
      @claim = nil
    end

    def request_image(id:, expires_at:)
      raise Denied, "claim already selected" if claim

      @claim = { id: id, bytes: ReviewDependencyBuild::MEMORY_BYTES, expires_at: expires_at }
    end

    def start(id:, lane:, bytes:, now: Time.current)
      raise Denied, "unsupported lane" unless @limits.key?(lane)

      @claim = nil if claim && claim.fetch(:expires_at) <= now
      held = lane == :background && claim && claim.fetch(:id) != id ? claim.fetch(:bytes) : 0
      held_slots = @protect_pending_slots && held.positive? ? 1 : 0
      return false if bytes > available(lane) - held || available_slots(lane) < held_slots + 1

      running[id] = { lane: lane, bytes: bytes }
      @claim = nil if claim && claim.fetch(:id) == id
      true
    end

    def finish(id)
      running.delete(id)
    end

    def available_slots(lane)
      @slot_limits.fetch(lane) - running.values.count { |entry| entry.fetch(:lane) == lane }
    end

    def available(lane)
      @limits.fetch(lane) - running.values.select { |entry| entry.fetch(:lane) == lane }.sum { |entry| entry.fetch(:bytes) }
    end
  end
end

RSpec.describe "RDR-084 admission feasibility" do
  let(:fence) { Rdr084Feasibility::Fence.new }
  let(:permit) { Rdr084Feasibility::Permit.new(owner: "approved-source", host: "local", generation: 1) }
  let(:lanes) { Rdr084Feasibility::LaneModel.new }

  def guarded_backend(klass, host: "local")
    backend = case klass.name
    when "Containers::Backends::LocalDocker"
      klass.new(identifier: host)
    when "Containers::Backends::RemoteDocker"
      klass.new(host: "https://example.invalid:2376", identifier: host,
        tls_config: { client_cert: "research-cert", client_key: "research-key", ssl_ca_file: "research-ca" })
    when "Containers::Backends::Swarm"
      klass.new(manager_host: "https://example.invalid:2376")
    end
    backend.singleton_class.prepend(Rdr084Feasibility::BackendBoundary)
    backend.research_fence = fence
    backend
  end

  [ Containers::Backends::LocalDocker, Containers::Backends::RemoteDocker, Containers::Backends::Swarm ].each do |klass|
    it "can reject an unadmitted create at the real #{klass} method boundary" do
      backend = guarded_backend(klass)
      expect { backend.create_container({}) }.to raise_error(Rdr084Feasibility::Denied, /ownership/)
    end

    it "can reject an unadmitted start at the real #{klass} method boundary" do
      backend = guarded_backend(klass)
      expect { backend.start_container(nil) }.to raise_error(Rdr084Feasibility::Denied, /ownership/)
    end
  end

  it "passes a valid admitted create through the actual local backend without leaking permit keywords" do
    backend = guarded_backend(Containers::Backends::LocalDocker)
    container = instance_double(Docker::Container)
    config = { "Image" => "approved-image", "HostConfig" => { "Memory" => 3.gigabytes } }
    allow(Docker::Container).to receive(:create).with(config).and_return(container)

    expect(backend.create_container(config, reservation_permit: permit)).to eq(container)
  end

  it "rejects a boolean presented as an admission permit" do
    backend = guarded_backend(Containers::Backends::LocalDocker)
    expect { backend.create_container({}, reservation_permit: true) }.to raise_error(Rdr084Feasibility::Denied)
  end

  it "fences an old attempt after the reservation generation changes" do
    backend = guarded_backend(Containers::Backends::LocalDocker)
    fence.generation = 2
    expect { backend.create_container({}, reservation_permit: permit) }.to raise_error(Rdr084Feasibility::Denied)
  end

  it "does not let a permit authorize creation on another physical host" do
    backend = guarded_backend(Containers::Backends::RemoteDocker, host: "another-host")
    expect { backend.create_container({}, reservation_permit: permit) }.to raise_error(Rdr084Feasibility::Denied)
  end

  it "rejects another owner's permit" do
    backend = guarded_backend(Containers::Backends::LocalDocker)
    other = permit.with(owner: "another-source")
    expect { backend.create_container({}, reservation_permit: other) }.to raise_error(Rdr084Feasibility::Denied)
  end

  it "rejects a child that would exceed the admitted envelope" do
    backend = guarded_backend(Containers::Backends::LocalDocker)
    config = { "HostConfig" => { "Memory" => 4.gigabytes } }
    expect { backend.create_container(config, reservation_permit: permit) }.to raise_error(Rdr084Feasibility::Denied, /envelope/)
  end

  it "keeps released permits unusable even if a late delivery reaches the backend" do
    backend = guarded_backend(Containers::Backends::LocalDocker)
    fence.released = true
    expect { backend.start_container(nil, reservation_permit: permit) }.to raise_error(Rdr084Feasibility::Denied)
  end

  it "admits the declared image profile as existing agents drain before a later agent refills the slot" do
    expect(lanes.start(id: :agent_a, lane: :background, bytes: 4.gigabytes)).to be(true)
    expect(lanes.start(id: :agent_b, lane: :background, bytes: 4.gigabytes)).to be(true)
    lanes.request_image(id: :image, expires_at: 1.hour.from_now)
    expect(lanes.start(id: :image, lane: :background, bytes: 3.gigabytes)).to be(false)
    lanes.finish(:agent_a)
    expect(lanes.start(id: :later_agent, lane: :background, bytes: 4.gigabytes)).to be(false)
    expect(lanes.start(id: :image, lane: :background, bytes: 3.gigabytes)).to be(true)
    expect(lanes.claim).to be_nil
    expect(lanes.available(:background)).to eq(1.gigabyte)
  end

  it "protects a project slot even when a later small agent would fit the remaining memory" do
    memory_only = Rdr084Feasibility::LaneModel.new(protect_pending_slots: false)
    [ memory_only, lanes ].each do |model|
      expect(model.start(id: :agent_a, lane: :background, bytes: 4.gigabytes)).to be(true)
      expect(model.start(id: :agent_b, lane: :background, bytes: 4.gigabytes)).to be(true)
      model.request_image(id: :image, expires_at: 1.hour.from_now)
      model.finish(:agent_a)
    end

    expect(memory_only.start(id: :later_agent, lane: :background, bytes: 1.gigabyte)).to be(true)
    expect(memory_only.start(id: :image, lane: :background, bytes: 3.gigabytes)).to be(false)
    expect(lanes.start(id: :later_agent, lane: :background, bytes: 1.gigabyte)).to be(false)
    expect(lanes.start(id: :image, lane: :background, bytes: 3.gigabytes)).to be(true)
    expect(lanes.available_slots(:background)).to eq(0)
  end

  it "preserves interactive and control-plane capacity while background is full" do
    expect(lanes.start(id: :background, lane: :background, bytes: 8.gigabytes)).to be(true)
    expect(lanes.start(id: :chat, lane: :interactive, bytes: Containers::ProvisionForChat::CHAT_DEFAULTS.fetch(:memory_bytes))).to be(true)
    expect(lanes.start(id: :cleanup, lane: :control, bytes: 1.gigabyte)).to be(true)
    expect(lanes.start(id: :chat_burst, lane: :interactive, bytes: 1.gigabyte)).to be(false)
  end

  it "allows background progress while an existing interactive allocation remains active" do
    expect(lanes.start(id: :chat, lane: :interactive, bytes: 2.gigabytes)).to be(true)
    expect(lanes.start(id: :image, lane: :background, bytes: 3.gigabytes)).to be(true)
    lanes.finish(:image)
    expect(lanes.start(id: :agent, lane: :background, bytes: 4.gigabytes)).to be(true)
    expect(lanes.running).to have_key(:chat)
  end

  it "releases an expired unstarted claim without freeing another running allocation" do
    expect(lanes.start(id: :agent, lane: :background, bytes: 4.gigabytes)).to be(true)
    lanes.request_image(id: :image, expires_at: 1.second.ago)
    expect(lanes.start(id: :next_agent, lane: :background, bytes: 4.gigabytes)).to be(true)
    expect(lanes.running).to have_key(:agent)
    expect(lanes.available(:background)).to eq(0)
  end
end
