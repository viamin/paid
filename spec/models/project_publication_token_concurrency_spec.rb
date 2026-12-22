# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe ProjectPublicationToken do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:creator) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: creator) }
  let(:token) { described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ]) }

  after { account.destroy! }

  # @spec PROJECT-PUBLICATION-003
  it "mints one replacement when two rotations race" do
    outcomes = rotate_concurrently(token)

    expect(outcomes.grep(described_class).size).to eq(1)
    expect(outcomes.grep(ArgumentError).map(&:message)).to contain_exactly("cannot rotate a revoked token")
    expect(described_class.active.where(project:).count).to eq(1)
    expect(token.reload).to be_revoked
  end

  private

  # Both threads read the credential before either rotates it, so the race
  # turns on the guard reading committed state rather than each thread's
  # stale in-memory copy.
  def rotate_concurrently(credential)
    tenant = account
    token_id = credential.id
    ready = Queue.new
    start = Queue.new
    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantContext.with(tenant) do
            loaded = described_class.find(token_id)
            ready << true
            start.pop
            loaded.rotate!
          rescue ArgumentError => error
            error
          end
        end
      end
    end

    Timeout.timeout(10) do
      2.times { ready.pop }
      2.times { start << true }
      threads.map(&:value)
    end
  ensure
    threads&.each { |thread| thread.kill.join if thread.alive? }
  end
end
