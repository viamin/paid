# frozen_string_literal: true

require "open3"

module RepositoryUpdaterQualification
end

RSpec.describe RepositoryUpdaterQualification do
  # @spec UPGRADE-010 UPGRADE-011 UPGRADE-012 UPGRADE-013 UPGRADE-014 UPGRADE-015 UPGRADE-034 UPGRADE-035
  it "keeps the disposable cross-ecosystem fixture and structured receipt internally consistent" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e("python3", File.join(root, "spec/support/repository_updater_qualification_cases.py"))

    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
