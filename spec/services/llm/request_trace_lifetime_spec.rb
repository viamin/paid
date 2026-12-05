# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require_relative "../../../app/services/llm/request"

RSpec.describe Llm::Request, :no_db do
  let(:probe) do
    <<~'RUBY'
      load ARGV.fetch(0)
      def trace_references
        subject = String.new("temporary").freeze
        trace = { request_id: "request" }
        Llm::Request.allocate.send(:attach_trace, subject, trace)
        [WeakRef.new(subject), WeakRef.new(Llm::Request.attempt_trace_for(subject))]
      end
      subject_reference, trace_reference = Thread.new { trace_references }.value
      5.times { GC.start(full_mark: true, immediate_sweep: true) }
      abort "frozen subject retained" if subject_reference.weakref_alive?
      abort "frozen trace retained" if trace_reference.weakref_alive?
      puts "frozen subject and trace collected"
    RUBY
  end

  # @spec LLM-ROUTING-012
  it "allows unreachable frozen responses and their traces to be collected" do
    source = File.expand_path("../../../app/services/llm/request.rb", __dir__)
    output, error, status = Open3.capture3(
      { "RUBYOPT" => nil }, RbConfig.ruby, "--disable-gems", "-e", probe, source
    )

    expect(status).to be_success, error
    expect(output).to include("frozen subject and trace collected")
  end
end
