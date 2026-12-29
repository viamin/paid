# frozen_string_literal: true

require "rails_helper"

RSpec.describe GithubClient do
  # @spec AUTO-MERGE-022
  it "creates an independent uncached client for execution-time revalidation" do
    client = described_class.new(token: "test-token")
    stub_request(:get, "https://api.github.com/repos/acme/alpha/issues/1")
      .to_return(status: 200, body: '{"state":"open"}', headers: { "Content-Type" => "application/json", "Cache-Control" => "max-age=3600" })
    fresh = client.uncached
    2.times { fresh.issue("acme/alpha", 1) }
    expect(a_request(:get, "https://api.github.com/repos/acme/alpha/issues/1")).to have_been_made.twice
    expect(fresh).not_to equal(client)
  end
end
