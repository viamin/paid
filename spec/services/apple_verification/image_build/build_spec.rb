# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::Build do # @spec APPLE-IMAGE-002, APPLE-IMAGE-005
  let(:recipe) { AppleVerification::ImageBuild::Recipe.call }
  let(:shell) do
    AppleVerification::Setup::Shell.new(
      capture: ->(*argv) do
        [ "/dev/disk1s1  500G  200G  300  40%  /", "", instance_double(Process::Status, success?: true) ]
      end
    )
  end

  it "refuses to build while an operator input is missing" do
    result = described_class.call(recipe: recipe, shell: shell, env: {}, runner: ->(*) { "packed" })

    expect(result.status).to eq(:gap)
    expect(result.detail).to include("the build recipe is incomplete")
  end

  it "refuses to build on a host that is not an Apple Silicon macOS" do
    complete_recipe = complete_recipe_double

    result = described_class.call(recipe: complete_recipe, shell: shell, env: operator_env, runner: ->(*) { "packed" })

    expect(result.status).to eq(:gap)
    expect(result.detail).to include("Apple Silicon macOS")
  end

  it "refuses to build without the operator-provided console and artifact inputs" do
    complete_recipe = complete_recipe_double

    result = described_class.call(recipe: complete_recipe, shell: shell, env: {}, runner: ->(*) { "packed" })

    expect(result.status).to eq(:gap)
    expect(result.detail).to include("missing operator inputs")
  end

  def operator_env
    {
      "APPLE_WORKER_CONSOLE_USER" => "admin",
      "APPLE_WORKER_CONSOLE_CREDENTIAL" => "operator-supplied",
      "APPLE_XCODE_ARTIFACT_PATH" => "/tmp/Xcode.xip"
    }
  end

  def complete_recipe_double
    instance_double(
      AppleVerification::ImageBuild::Recipe,
      complete?: true,
      gaps: [],
      name: "paid-macos-worker",
      builder: { "console" => { "user_env" => "APPLE_WORKER_CONSOLE_USER", "credential_env" => "APPLE_WORKER_CONSOLE_CREDENTIAL" } },
      capacity: { "min_free_disk_gib_before_build" => 160, "min_free_disk_gib_after_build" => 60, "download_gib" => 25 },
      disk: { "size_gib" => 80 },
      xcode: { "artifact" => { "path_env" => "APPLE_XCODE_ARTIFACT_PATH" } }
    )
  end
end
