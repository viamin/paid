# frozen_string_literal: true

FactoryBot.define do
  factory :review_dependency_build do
    project
    account { project.account }
    user { create(:user, :owner, account: project.account) }
    dependency_key { SecureRandom.hex(32) }
    source_revision { "a" * 40 }
    base_image { "sha256:#{'b' * 64}" }
    container_host { "local" }
    receipt { { "limits" => ReviewDependencyBuild::LIMITS } }
    manifest do
      { "version" => 1, "project_id" => project.id, "repository" => project.full_name,
       "inputs" => { "Gemfile" => "c" * 64, "Gemfile.lock" => "d" * 64 }, "base_image" => base_image,
       "ruby_version" => RUBY_VERSION, "ruby_abi" => RbConfig::CONFIG.fetch("ruby_version"),
       "platform" => Gem::Platform.local.to_s, "architecture" => "arm64", "recipe" => ReviewDependencyImages::Build.recipe_digest }
    end
  end
end
