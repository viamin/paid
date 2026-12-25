# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::Capacity do # @spec APPLE-IMAGE-005
  let(:recipe) { AppleVerification::ImageBuild::Recipe.call }

  def shell_with_free_disk(gib)
    AppleVerification::Setup::Shell.new(
      capture: ->(*argv) do
        expect(argv).to eq([ "df", "-g", "/" ])
        [ "/dev/disk1s1  500G  200G  #{gib}  40%  /", "", instance_double(Process::Status, success?: true) ]
      end
    )
  end

  it "accepts a host that satisfies the recipe's headroom" do
    report = described_class.call(recipe: recipe, shell: shell_with_free_disk(200))

    expect(report).to be_satisfied
    expect(report.free_disk_gib).to eq(200)
  end

  it "reports a host that cannot satisfy the headroom instead of pruning" do
    report = described_class.call(recipe: recipe, shell: shell_with_free_disk(120))

    expect(report).not_to be_satisfied
    expect(report.detail).to include("160 GiB")
  end

  it "accounts for the download and the provisioned disk" do
    report = described_class.call(recipe: recipe, shell: shell_with_free_disk(150))

    expect(report).not_to be_satisfied
    expect(report.detail).to include("105 GiB of image and download usage")
  end

  it "reports a host whose free disk cannot be read" do
    shell = AppleVerification::Setup::Shell.new(
      capture: ->(*argv) { [ "", "df: command not found", instance_double(Process::Status, success?: false) ] }
    )

    report = described_class.call(recipe: recipe, shell: shell)

    expect(report).not_to be_satisfied
    expect(report.detail).to include("could not be read")
  end
end
