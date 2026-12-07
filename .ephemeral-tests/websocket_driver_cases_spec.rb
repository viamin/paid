# frozen_string_literal: true

require "rubygems"
require "json"
require "stringio"

version, report = ARGV.shift(2)
gem "websocket-driver", "=#{version}"
require "websocket/driver"
require "rspec/core"

WebsocketProbeSocket = Struct.new(:env) do
  def url = "ws://example.test/socket"
  def write(_data); end
end

# @spec TOOLCHAIN-PIN-004 TOOLCHAIN-PIN-050
RSpec.describe WebSocket::Driver do
  let(:environment) do
    {
      "REQUEST_METHOD" => "GET", "HTTP_HOST" => "example.test",
      "HTTP_CONNECTION" => "Upgrade", "HTTP_UPGRADE" => "websocket",
      "HTTP_ORIGIN" => "http://example.test", "PATH_INFO" => "/socket",
      "HTTP_SEC_WEBSOCKET_VERSION" => "13",
      "HTTP_SEC_WEBSOCKET_KEY" => [ "test nonce bytes" ].pack("m0")
    }
  end
  let(:socket) { WebsocketProbeSocket.new(environment) }
  let(:messages) { [] }

  %w[Draft75 Draft76].each do |protocol|
    context protocol do
      let(:driver) { described_class.const_get(protocol).new(socket, max_length: 16) }

      before do
        if protocol == "Draft76"
          environment.merge!("HTTP_SEC_WEBSOCKET_KEY1" => "1 ",
            "HTTP_SEC_WEBSOCKET_KEY2" => "2 ", "rack.input" => StringIO.new("12345678"))
        end
        driver.on(:message) { |event| messages << event.data }
        driver.start
      end

      it "delivers a legitimate legacy text frame" do
        driver.parse("\x00hello\xff".b)
        expect(messages).to eq([ "hello" ])
      end

      it "releases excess legacy frame buffering" do
        driver.parse("\x00".b + ("x" * 4096))
        expect(driver.state).to eq(:closed)
        expect(driver.instance_variable_get(:@reader).instance_variable_get(:@buffer).bytesize).to eq(0)
      end
    end
  end

  context "Hybi" do
    let(:driver) { described_class::Hybi.new(socket, max_length: 128, require_masking: true) }
    let(:errors) { [] }

    before do
      driver.on(:message) { |event| messages << event.data }
      driver.on(:error) { |event| errors << event }
      driver.start
    end

    def masked_frame(opcode, payload)
      [ 0x80 | opcode, 0x80 | payload.bytesize, 0, 0, 0, 0 ].pack("C*") + payload.b
    end

    it "preserves legitimate masked text and Close acknowledgement" do
      driver.parse(masked_frame(1, "hello"))
      driver.close
      driver.parse(masked_frame(8, [ 1000 ].pack("n")))
      expect(messages).to eq([ "hello" ])
      expect(driver.state).to eq(:closed)
      expect(errors).to be_empty
    end

    it "closes oversized input while awaiting Close acknowledgement" do
      driver.close
      driver.parse([ 0x82, 0xfe, 4096 ].pack("CCn") + ("\x00" * 4) + ("x" * 4096))
      expect(driver.state).to eq(:closed)
      expect(errors.length).to eq(1)
    end

    it "does not deliver application data after sending Close" do
      driver.close
      driver.parse(masked_frame(1, "hello"))
      expect(messages).to be_empty
    end
  end
end

File.write("#{report}.metadata.json", JSON.generate(
  version: Gem.loaded_specs.fetch("websocket-driver").version.to_s,
  platform: Gem.loaded_specs.fetch("websocket-driver").platform.to_s
))
exit RSpec::Core::Runner.run([ "--options", "/dev/null", "--format", "json", "--out", report ])
