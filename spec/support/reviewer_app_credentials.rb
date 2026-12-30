# frozen_string_literal: true

# The reviewer GitHub App resolves its ID and slug from Rails credentials, so a
# deployment that configures them changes the reviewer identity. CI decrypts
# config/credentials/test.yml.enc, which would otherwise leak that identity
# into every example that asserts the default reviewer login. Pin the reviewer
# App credential entries to unset for the suite; examples that exercise a
# configured identity re-stub them.
RSpec.configure do |config|
  config.before do
    credentials = Rails.application.credentials
    allow(credentials).to receive(:dig).and_call_original
    allow(credentials).to receive(:dig).with(:"paid-code-reviewer-app-id").and_return(nil)
    allow(credentials).to receive(:dig).with(:"paid-code-reviewer-app-slug").and_return(nil)
  end
end
