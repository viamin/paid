# frozen_string_literal: true

require "rails_helper"

class TemporalBuildToolsInstaller < Pathname
end

RSpec.describe TemporalBuildToolsInstaller, :no_db do # @spec TOOLCHAIN-PIN-055
  subject(:installer) { Rails.root.join("bin/install-temporal-build-tools").read }

  it "bounds and retries transient tool downloads" do
    expect(installer).to include(
      "--connect-timeout 15 --max-time 300",
      "--retry 5 --retry-all-errors --retry-delay 5"
    )
    expect(installer.scan(/^  download /).size).to eq(2)
  end
end
